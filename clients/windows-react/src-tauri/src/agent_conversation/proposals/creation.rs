use super::*;

impl AgentConversationStore {
    pub(crate) fn create_agent_membership_proposal(
        &self,
        owner_user_id: &str,
        run_id: &str,
        request_key: &str,
        team_reference: &str,
        target_agent_reference: &str,
        role: &str,
        responsibility: &str,
        now_unix_ms: i64,
    ) -> Result<(AgentCommunicationToolBinding, Value), String> {
        validate_text(role, 160, false).map_err(|_| proposal_input_error())?;
        validate_text(responsibility, 8_000, true).map_err(|_| proposal_input_error())?;
        validate_text(team_reference, 600, false).map_err(|_| proposal_input_error())?;
        validate_text(target_agent_reference, 600, false).map_err(|_| proposal_input_error())?;
        validate_proposal_request(run_id, request_key, now_unix_ms)?;
        reject_link_or_non_file(&self.database)?;
        let mut connection = open_database(&self.database, false)?;
        let transaction = connection
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| proposal_store_error())?;
        let binding = load_proposal_run_binding(&transaction, owner_user_id, run_id)?;
        require_staff_permission(&binding.default_skill_ids)?;
        let target_team_room_id =
            resolve_staffing_team_reference(&transaction, owner_user_id, run_id, team_reference)?;
        let target_agent_id =
            resolve_agent_reference(&transaction, owner_user_id, run_id, target_agent_reference)?;
        let already_member: bool = transaction
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM project_agent_room_members WHERE owner_user_id = ?1 \
                 AND room_id = ?2 AND agent_id = ?3 AND status = 'active')",
                params![owner_user_id, target_team_room_id, target_agent_id],
                |row| row.get(0),
            )
            .map_err(|_| proposal_store_error())?;
        if already_member {
            return Err("The Agent is already an active member of the target team.".into());
        }
        let draft = AgentMembershipProposalDraft {
            target_team_room_id,
            target_agent_id,
            role: role.to_owned(),
            responsibility: responsibility.to_owned(),
        };
        let draft_json = canonical_json(&draft)?;
        if let Some(existing) = existing_draft(
            &transaction,
            "local_agent_membership_proposals",
            "source_room_id",
            owner_user_id,
            &binding.communication.room_id,
            &binding.communication.agent_id,
            &binding.delivery_id,
            request_key,
        )? {
            if existing != draft_json {
                return Err("The proposal invocation ID was reused with different input.".into());
            }
            transaction.commit().map_err(|_| proposal_store_error())?;
            return Ok((
                binding.communication,
                proposal_acknowledgement("existing_agent_membership", "现有 Agent 入队提案"),
            ));
        }
        transaction
            .execute(
                r#"
                INSERT INTO local_agent_membership_proposals (
                    owner_user_id, id, source_room_id, proposer_agent_id,
                    source_delivery_id, request_key, draft_json, status,
                    created_at_unix_ms, resolved_at_unix_ms
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 'pending', ?8, NULL)
                "#,
                params![
                    owner_user_id,
                    identifier("proposal"),
                    binding.communication.room_id,
                    binding.communication.agent_id,
                    binding.delivery_id,
                    request_key,
                    draft_json,
                    now_unix_ms,
                ],
            )
            .map_err(|_| proposal_store_error())?;
        transaction.commit().map_err(|_| proposal_store_error())?;
        Ok((
            binding.communication,
            proposal_acknowledgement("existing_agent_membership", "现有 Agent 入队提案"),
        ))
    }

    pub(crate) fn create_agent_removal_proposal(
        &self,
        owner_user_id: &str,
        run_id: &str,
        request_key: &str,
        target_agent_reference: &str,
        reason: &str,
        handoff_plan: &str,
        now_unix_ms: i64,
    ) -> Result<(AgentCommunicationToolBinding, Value), String> {
        validate_text(target_agent_reference, 600, false).map_err(|_| proposal_input_error())?;
        validate_text(reason, 4_000, false).map_err(|_| proposal_input_error())?;
        validate_text(handoff_plan, 8_000, true).map_err(|_| proposal_input_error())?;
        validate_proposal_request(run_id, request_key, now_unix_ms)?;
        reject_link_or_non_file(&self.database)?;
        let mut connection = open_database(&self.database, false)?;
        let transaction = connection
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| proposal_store_error())?;
        let binding = load_proposal_run_binding(&transaction, owner_user_id, run_id)?;
        require_staff_permission(&binding.default_skill_ids)?;
        if binding.communication.conversation_kind != "project_team" {
            return Err("Member removal proposals are available only in project teams.".into());
        }
        let target_agent_id =
            resolve_agent_reference(&transaction, owner_user_id, run_id, target_agent_reference)?;
        if target_agent_id == binding.communication.agent_id {
            return Err("An Agent cannot propose removing itself from the current team.".into());
        }
        let active_member: bool = transaction
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM project_agent_room_members WHERE owner_user_id = ?1 \
                 AND room_id = ?2 AND agent_id = ?3 AND status = 'active')",
                params![
                    owner_user_id,
                    binding.communication.room_id,
                    target_agent_id
                ],
                |row| row.get(0),
            )
            .map_err(|_| proposal_store_error())?;
        if !active_member {
            return Err("The target Agent is not an active member of this team.".into());
        }
        let draft = AgentRemovalProposalDraft {
            target_agent_id,
            reason: reason.to_owned(),
            handoff_plan: handoff_plan.to_owned(),
        };
        let draft_json = canonical_json(&draft)?;
        if let Some(existing) = existing_draft(
            &transaction,
            "local_agent_removal_proposals",
            "room_id",
            owner_user_id,
            &binding.communication.room_id,
            &binding.communication.agent_id,
            &binding.delivery_id,
            request_key,
        )? {
            if existing != draft_json {
                return Err("The proposal invocation ID was reused with different input.".into());
            }
            transaction.commit().map_err(|_| proposal_store_error())?;
            return Ok((
                binding.communication,
                proposal_acknowledgement("agent_removal", "团队成员移出提案"),
            ));
        }
        transaction
            .execute(
                r#"
                INSERT INTO local_agent_removal_proposals (
                    owner_user_id, id, room_id, proposer_agent_id, source_delivery_id,
                    request_key, draft_json, status, created_at_unix_ms, resolved_at_unix_ms
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 'pending', ?8, NULL)
                "#,
                params![
                    owner_user_id,
                    identifier("proposal"),
                    binding.communication.room_id,
                    binding.communication.agent_id,
                    binding.delivery_id,
                    request_key,
                    draft_json,
                    now_unix_ms,
                ],
            )
            .map_err(|_| proposal_store_error())?;
        transaction.commit().map_err(|_| proposal_store_error())?;
        Ok((
            binding.communication,
            proposal_acknowledgement("agent_removal", "团队成员移出提案"),
        ))
    }

    pub(crate) fn list_agent_staffing_proposals(
        &self,
        owner_user_id: &str,
        source_room_id: &str,
    ) -> Result<Vec<AgentStaffingProposal>, String> {
        validate_identifier(source_room_id).map_err(|_| proposal_input_error())?;
        reject_link_or_non_file(&self.database)?;
        let connection = open_database(&self.database, true)?;
        require_source_room(&connection, owner_user_id, source_room_id)?;
        let mut proposals = Vec::new();
        load_creation_proposals(&connection, owner_user_id, source_room_id, &mut proposals)?;
        load_membership_proposals(&connection, owner_user_id, source_room_id, &mut proposals)?;
        load_removal_proposals(&connection, owner_user_id, source_room_id, &mut proposals)?;
        proposals.sort_by(|left, right| {
            left.created_at_unix_ms
                .cmp(&right.created_at_unix_ms)
                .then_with(|| left.id.cmp(&right.id))
        });
        Ok(proposals)
    }

    pub(crate) fn pending_creation_model(
        &self,
        owner_user_id: &str,
        source_room_id: &str,
        proposal_id: &str,
    ) -> Result<(String, Option<String>), String> {
        reject_link_or_non_file(&self.database)?;
        let connection = open_database(&self.database, true)?;
        let draft_json = connection
            .query_row(
                "SELECT draft_json FROM local_agent_creation_proposals WHERE owner_user_id = ?1 \
                 AND room_id = ?2 AND id = ?3 AND status = 'pending'",
                params![owner_user_id, source_room_id, proposal_id],
                |row| row.get::<_, String>(0),
            )
            .optional()
            .map_err(|_| proposal_store_error())?
            .ok_or_else(proposal_conflict)?;
        let draft: AgentCreationProposalDraft =
            serde_json::from_str(&draft_json).map_err(|_| proposal_store_error())?;
        validate_creation_draft(&draft)?;
        Ok((draft.model_config_id, draft.thinking_level))
    }

    pub(crate) fn resolve_agent_staffing_proposal(
        &self,
        owner_user_id: &str,
        source_room_id: &str,
        proposal_id: &str,
        kind: &str,
        approved: bool,
        now_unix_ms: i64,
    ) -> Result<AgentStaffingResolution, String> {
        validate_identifier(source_room_id).map_err(|_| proposal_input_error())?;
        validate_identifier(proposal_id).map_err(|_| proposal_input_error())?;
        if now_unix_ms < 0 {
            return Err(proposal_input_error());
        }
        reject_link_or_non_file(&self.database)?;
        let mut connection = open_database(&self.database, false)?;
        let transaction = connection
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| proposal_store_error())?;
        require_source_room(&transaction, owner_user_id, source_room_id)?;
        let resolution = match kind {
            "agentCreation" => resolve_creation(
                &transaction,
                owner_user_id,
                source_room_id,
                proposal_id,
                approved,
                now_unix_ms,
            )?,
            "existingAgentMembership" => resolve_membership(
                &transaction,
                owner_user_id,
                source_room_id,
                proposal_id,
                approved,
                now_unix_ms,
            )?,
            "agentRemoval" => resolve_removal(
                &transaction,
                owner_user_id,
                source_room_id,
                proposal_id,
                approved,
                now_unix_ms,
            )?,
            _ => return Err(proposal_input_error()),
        };
        transaction.commit().map_err(|_| proposal_store_error())?;
        Ok(resolution)
    }
}
