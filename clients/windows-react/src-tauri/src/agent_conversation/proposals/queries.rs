use super::*;

pub(super) fn load_creation_proposals(
    connection: &Connection,
    owner_user_id: &str,
    room_id: &str,
    output: &mut Vec<AgentStaffingProposal>,
) -> Result<(), String> {
    let mut statement = connection
        .prepare(
            "SELECT id, proposer_agent_id, draft_json, status, created_at_unix_ms \
             FROM local_agent_creation_proposals WHERE owner_user_id = ?1 AND room_id = ?2 \
             AND status = 'pending' ORDER BY created_at_unix_ms, id LIMIT 1000",
        )
        .map_err(|_| proposal_store_error())?;
    let rows = statement
        .query_map(params![owner_user_id, room_id], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, i64>(4)?,
            ))
        })
        .map_err(|_| proposal_store_error())?;
    for row in rows {
        let (id, proposer, draft_json, status, created_at) =
            row.map_err(|_| proposal_store_error())?;
        let draft: AgentCreationProposalDraft =
            serde_json::from_str(&draft_json).map_err(|_| proposal_store_error())?;
        validate_creation_draft(&draft)?;
        output.push(AgentStaffingProposal {
            id,
            kind: "agentCreation".into(),
            source_room_id: room_id.to_owned(),
            proposer_agent_id: proposer,
            status,
            name: Some(draft.name),
            role: Some(draft.role),
            responsibility: Some(draft.responsibility),
            role_prompt: Some(draft.role_prompt),
            thinking_level: draft.thinking_level,
            profession_key: Some(draft.profession_key),
            rationale: Some(draft.rationale),
            target_team_id: None,
            target_agent_id: None,
            reason: None,
            handoff_plan: None,
            created_at_unix_ms: created_at,
        });
    }
    Ok(())
}

pub(super) fn load_membership_proposals(
    connection: &Connection,
    owner_user_id: &str,
    room_id: &str,
    output: &mut Vec<AgentStaffingProposal>,
) -> Result<(), String> {
    let mut statement = connection
        .prepare(
            "SELECT id, proposer_agent_id, draft_json, status, created_at_unix_ms \
             FROM local_agent_membership_proposals WHERE owner_user_id = ?1 AND source_room_id = ?2 \
             AND status = 'pending' ORDER BY created_at_unix_ms, id LIMIT 1000",
        )
        .map_err(|_| proposal_store_error())?;
    let rows = statement
        .query_map(params![owner_user_id, room_id], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, i64>(4)?,
            ))
        })
        .map_err(|_| proposal_store_error())?;
    for row in rows {
        let (id, proposer, draft_json, status, created_at) =
            row.map_err(|_| proposal_store_error())?;
        let draft: AgentMembershipProposalDraft =
            serde_json::from_str(&draft_json).map_err(|_| proposal_store_error())?;
        validate_membership_draft(&draft)?;
        output.push(AgentStaffingProposal {
            id,
            kind: "existingAgentMembership".into(),
            source_room_id: room_id.to_owned(),
            proposer_agent_id: proposer,
            status,
            name: None,
            role: Some(draft.role),
            responsibility: Some(draft.responsibility),
            role_prompt: None,
            thinking_level: None,
            profession_key: None,
            rationale: None,
            target_team_id: Some(draft.target_team_room_id),
            target_agent_id: Some(draft.target_agent_id),
            reason: None,
            handoff_plan: None,
            created_at_unix_ms: created_at,
        });
    }
    Ok(())
}

pub(super) fn load_removal_proposals(
    connection: &Connection,
    owner_user_id: &str,
    room_id: &str,
    output: &mut Vec<AgentStaffingProposal>,
) -> Result<(), String> {
    let mut statement = connection
        .prepare(
            "SELECT id, proposer_agent_id, draft_json, status, created_at_unix_ms \
             FROM local_agent_removal_proposals WHERE owner_user_id = ?1 AND room_id = ?2 \
             AND status = 'pending' ORDER BY created_at_unix_ms, id LIMIT 1000",
        )
        .map_err(|_| proposal_store_error())?;
    let rows = statement
        .query_map(params![owner_user_id, room_id], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, i64>(4)?,
            ))
        })
        .map_err(|_| proposal_store_error())?;
    for row in rows {
        let (id, proposer, draft_json, status, created_at) =
            row.map_err(|_| proposal_store_error())?;
        let draft: AgentRemovalProposalDraft =
            serde_json::from_str(&draft_json).map_err(|_| proposal_store_error())?;
        validate_removal_draft(&draft)?;
        output.push(AgentStaffingProposal {
            id,
            kind: "agentRemoval".into(),
            source_room_id: room_id.to_owned(),
            proposer_agent_id: proposer,
            status,
            name: None,
            role: None,
            responsibility: None,
            role_prompt: None,
            thinking_level: None,
            profession_key: None,
            rationale: None,
            target_team_id: Some(room_id.to_owned()),
            target_agent_id: Some(draft.target_agent_id),
            reason: Some(draft.reason),
            handoff_plan: Some(draft.handoff_plan),
            created_at_unix_ms: created_at,
        });
    }
    Ok(())
}

pub(super) fn require_source_room(
    connection: &Connection,
    owner_user_id: &str,
    source_room_id: &str,
) -> Result<(), String> {
    let exists: bool = connection
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM project_agent_rooms WHERE owner_user_id = ?1 \
             AND id = ?2 AND status = 'active')",
            params![owner_user_id, source_room_id],
            |row| row.get(0),
        )
        .map_err(|_| proposal_store_error())?;
    if !exists {
        return Err("提案来源会话不存在或已停用。".into());
    }
    Ok(())
}

pub(super) fn require_staff_permission(skill_ids: &[String]) -> Result<(), String> {
    let values = skill_ids
        .iter()
        .map(String::as_str)
        .collect::<std::collections::HashSet<_>>();
    if values.contains(LEGACY_PROJECT_STEWARD)
        || (values.contains(STAFF_HIRE) && values.contains(STAFF_TERMINATE))
    {
        Ok(())
    } else {
        Err("The current Agent does not have staff-management permission.".into())
    }
}
