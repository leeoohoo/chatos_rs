use super::*;

pub(super) fn existing_draft(
    transaction: &Transaction<'_>,
    table: &str,
    room_column: &str,
    owner_user_id: &str,
    room_id: &str,
    proposer_agent_id: &str,
    source_delivery_id: &str,
    request_key: &str,
) -> Result<Option<String>, String> {
    if !matches!(
        (table, room_column),
        ("local_agent_creation_proposals", "room_id")
            | ("local_agent_removal_proposals", "room_id")
            | ("local_agent_membership_proposals", "source_room_id")
    ) {
        return Err(proposal_store_error());
    }
    transaction
        .query_row(
            &format!(
                "SELECT draft_json FROM {table} WHERE owner_user_id = ?1 AND {room_column} = ?2 \
                 AND proposer_agent_id = ?3 AND source_delivery_id = ?4 AND request_key = ?5"
            ),
            params![
                owner_user_id,
                room_id,
                proposer_agent_id,
                source_delivery_id,
                request_key
            ],
            |row| row.get(0),
        )
        .optional()
        .map_err(|_| proposal_store_error())
}

pub(super) fn resolve_creation(
    transaction: &Transaction<'_>,
    owner_user_id: &str,
    source_room_id: &str,
    proposal_id: &str,
    approved: bool,
    now_unix_ms: i64,
) -> Result<AgentStaffingResolution, String> {
    let (proposer_agent_id, draft_json, conversation_kind): (String, String, String) = transaction
        .query_row(
            r#"
            SELECT proposal.proposer_agent_id, proposal.draft_json, room.conversation_kind
            FROM local_agent_creation_proposals proposal
            JOIN project_agent_rooms room
              ON room.owner_user_id = proposal.owner_user_id AND room.id = proposal.room_id
            WHERE proposal.owner_user_id = ?1 AND proposal.room_id = ?2
              AND proposal.id = ?3 AND proposal.status = 'pending'
              AND room.status = 'active'
            "#,
            params![owner_user_id, source_room_id, proposal_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .optional()
        .map_err(|_| proposal_store_error())?
        .ok_or_else(proposal_conflict)?;
    let draft: AgentCreationProposalDraft =
        serde_json::from_str(&draft_json).map_err(|_| proposal_store_error())?;
    validate_creation_draft(&draft)?;
    let mut created_agent_id = None;
    let mut affected_team_id = None;
    if approved {
        let agent_id = identifier("agent");
        transaction
            .execute(
                r#"
                INSERT INTO local_agent_profiles (
                    owner_user_id, id, name, description, role_prompt, model_config_id,
                    thinking_level, profession_key, default_plugin_ids_json,
                    default_skill_ids_json, heartbeat_enabled, heartbeat_interval_seconds,
                    heartbeat_prompt, last_heartbeat_at_unix_ms, next_heartbeat_at_unix_ms,
                    avatar_data, status, created_at_unix_ms, updated_at_unix_ms
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, '[]', '[]', 0, 900, '',
                          NULL, NULL, NULL, 'active', ?9, ?9)
                "#,
                params![
                    owner_user_id,
                    agent_id,
                    draft.name,
                    draft.responsibility,
                    draft.role_prompt,
                    draft.model_config_id,
                    draft.thinking_level,
                    draft.profession_key,
                    now_unix_ms,
                ],
            )
            .map_err(|_| proposal_store_error())?;
        if conversation_kind == "project_team" {
            transaction
                .execute(
                    r#"
                    INSERT INTO project_agent_room_members (
                        owner_user_id, room_id, agent_id, role, responsibility,
                        plugin_allowlist_json, status, joined_at_unix_ms
                    ) VALUES (?1, ?2, ?3, ?4, ?5, '[]', 'active', ?6)
                    "#,
                    params![
                        owner_user_id,
                        source_room_id,
                        agent_id,
                        draft.role,
                        draft.responsibility,
                        now_unix_ms,
                    ],
                )
                .map_err(|_| proposal_store_error())?;
            transaction
                .execute(
                    "UPDATE project_agent_rooms SET default_agent_id = COALESCE(default_agent_id, ?1), \
                     updated_at_unix_ms = max(updated_at_unix_ms, ?2) WHERE owner_user_id = ?3 \
                     AND id = ?4 AND status = 'active' AND conversation_kind = 'project_team'",
                    params![agent_id, now_unix_ms, owner_user_id, source_room_id],
                )
                .map_err(|_| proposal_store_error())?;
            affected_team_id = Some(source_room_id.to_owned());
        } else if !matches!(
            conversation_kind.as_str(),
            "human_agent_direct" | "agent_agent_direct"
        ) {
            return Err(proposal_conflict());
        }
        created_agent_id = Some(agent_id);
    }
    let status = if approved { "approved" } else { "rejected" };
    let changed = transaction
        .execute(
            "UPDATE local_agent_creation_proposals SET status = ?1, created_agent_id = ?2, \
             resolved_at_unix_ms = ?3 WHERE owner_user_id = ?4 AND room_id = ?5 AND id = ?6 \
             AND status = 'pending'",
            params![
                status,
                created_agent_id,
                now_unix_ms,
                owner_user_id,
                source_room_id,
                proposal_id
            ],
        )
        .map_err(|_| proposal_store_error())?;
    if changed != 1 {
        return Err(proposal_conflict());
    }
    enqueue_resolution_notification(
        transaction,
        owner_user_id,
        source_room_id,
        &proposer_agent_id,
        proposal_id,
        "新 Agent 创建提案",
        approved,
        now_unix_ms,
    )?;
    Ok(AgentStaffingResolution {
        proposal_id: proposal_id.to_owned(),
        kind: "agentCreation".into(),
        status: status.into(),
        source_room_id: source_room_id.to_owned(),
        affected_team_id,
        created_agent_id,
    })
}

pub(super) fn resolve_membership(
    transaction: &Transaction<'_>,
    owner_user_id: &str,
    source_room_id: &str,
    proposal_id: &str,
    approved: bool,
    now_unix_ms: i64,
) -> Result<AgentStaffingResolution, String> {
    let (proposer_agent_id, draft_json): (String, String) = transaction
        .query_row(
            "SELECT proposer_agent_id, draft_json FROM local_agent_membership_proposals \
             WHERE owner_user_id = ?1 AND source_room_id = ?2 AND id = ?3 AND status = 'pending'",
            params![owner_user_id, source_room_id, proposal_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(|_| proposal_store_error())?
        .ok_or_else(proposal_conflict)?;
    let draft: AgentMembershipProposalDraft =
        serde_json::from_str(&draft_json).map_err(|_| proposal_store_error())?;
    validate_membership_draft(&draft)?;
    if approved {
        let (status, profession): (Option<String>, String) = transaction
            .query_row(
                "SELECT member.status, profile.profession_key FROM local_agent_profiles profile \
                 LEFT JOIN project_agent_room_members member ON member.owner_user_id = profile.owner_user_id \
                   AND member.agent_id = profile.id AND member.room_id = ?2 \
                 WHERE profile.owner_user_id = ?1 AND profile.id = ?3 AND profile.status = 'active' \
                   AND EXISTS(SELECT 1 FROM project_agent_rooms room WHERE room.owner_user_id = ?1 \
                     AND room.id = ?2 AND room.status = 'active' AND room.conversation_kind = 'project_team')",
                params![owner_user_id, draft.target_team_room_id, draft.target_agent_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(|_| proposal_store_error())?
            .ok_or_else(proposal_conflict)?;
        match status.as_deref() {
            Some("active") => return Err(proposal_conflict()),
            Some("removed") => {
                transaction
                    .execute(
                        "UPDATE project_agent_room_members SET role = ?1, responsibility = ?2, \
                         plugin_allowlist_json = '[]', status = 'active', joined_at_unix_ms = ?3 \
                         WHERE owner_user_id = ?4 AND room_id = ?5 AND agent_id = ?6 \
                           AND status = 'removed'",
                        params![
                            draft.role,
                            draft.responsibility,
                            now_unix_ms,
                            owner_user_id,
                            draft.target_team_room_id,
                            draft.target_agent_id
                        ],
                    )
                    .map_err(|_| proposal_store_error())?;
            }
            None => {
                transaction
                    .execute(
                        r#"
                        INSERT INTO project_agent_room_members (
                            owner_user_id, room_id, agent_id, role, responsibility,
                            plugin_allowlist_json, status, joined_at_unix_ms
                        ) VALUES (?1, ?2, ?3, ?4, ?5, '[]', 'active', ?6)
                        "#,
                        params![
                            owner_user_id,
                            draft.target_team_room_id,
                            draft.target_agent_id,
                            draft.role,
                            draft.responsibility,
                            now_unix_ms
                        ],
                    )
                    .map_err(|_| proposal_store_error())?;
            }
            _ => return Err(proposal_store_error()),
        }
        let assign_manager = profession == "project_manager";
        transaction
            .execute(
                "UPDATE project_agent_rooms SET default_agent_id = COALESCE(default_agent_id, ?1), \
                 project_manager_agent_id = CASE WHEN project_manager_agent_id IS NULL AND ?2 = 1 \
                   THEN ?1 ELSE project_manager_agent_id END, updated_at_unix_ms = max(updated_at_unix_ms, ?3) \
                 WHERE owner_user_id = ?4 AND id = ?5 AND status = 'active' \
                   AND conversation_kind = 'project_team'",
                params![
                    draft.target_agent_id,
                    i64::from(assign_manager),
                    now_unix_ms,
                    owner_user_id,
                    draft.target_team_room_id
                ],
            )
            .map_err(|_| proposal_store_error())?;
    }
    let status = if approved { "approved" } else { "rejected" };
    let changed = transaction
        .execute(
            "UPDATE local_agent_membership_proposals SET status = ?1, resolved_at_unix_ms = ?2 \
             WHERE owner_user_id = ?3 AND source_room_id = ?4 AND id = ?5 AND status = 'pending'",
            params![
                status,
                now_unix_ms,
                owner_user_id,
                source_room_id,
                proposal_id
            ],
        )
        .map_err(|_| proposal_store_error())?;
    if changed != 1 {
        return Err(proposal_conflict());
    }
    enqueue_resolution_notification(
        transaction,
        owner_user_id,
        source_room_id,
        &proposer_agent_id,
        proposal_id,
        "现有 Agent 加入团队提案",
        approved,
        now_unix_ms,
    )?;
    Ok(AgentStaffingResolution {
        proposal_id: proposal_id.to_owned(),
        kind: "existingAgentMembership".into(),
        status: status.into(),
        source_room_id: source_room_id.to_owned(),
        affected_team_id: approved.then_some(draft.target_team_room_id),
        created_agent_id: None,
    })
}

pub(super) fn resolve_removal(
    transaction: &Transaction<'_>,
    owner_user_id: &str,
    source_room_id: &str,
    proposal_id: &str,
    approved: bool,
    now_unix_ms: i64,
) -> Result<AgentStaffingResolution, String> {
    let (proposer_agent_id, draft_json, default_agent_id, manager_agent_id): (
        String,
        String,
        Option<String>,
        Option<String>,
    ) = transaction
        .query_row(
            r#"
            SELECT proposal.proposer_agent_id, proposal.draft_json,
                   room.default_agent_id, room.project_manager_agent_id
            FROM local_agent_removal_proposals proposal
            JOIN project_agent_rooms room
              ON room.owner_user_id = proposal.owner_user_id AND room.id = proposal.room_id
            WHERE proposal.owner_user_id = ?1 AND proposal.room_id = ?2
              AND proposal.id = ?3 AND proposal.status = 'pending'
              AND room.status = 'active' AND room.conversation_kind = 'project_team'
            "#,
            params![owner_user_id, source_room_id, proposal_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .optional()
        .map_err(|_| proposal_store_error())?
        .ok_or_else(proposal_conflict)?;
    let draft: AgentRemovalProposalDraft =
        serde_json::from_str(&draft_json).map_err(|_| proposal_store_error())?;
    validate_removal_draft(&draft)?;
    if approved {
        if manager_agent_id.as_deref() == Some(&draft.target_agent_id) {
            return Err("请先指定新的项目经理，再批准移出当前项目经理。".into());
        }
        transaction
            .execute(
                "UPDATE project_agent_deliveries SET status = CASE WHEN status = 'pending' \
                 THEN 'cancelled' ELSE 'failed' END, last_error = '成员已由 Human 确认移出当前团队。', \
                 completed_at_unix_ms = ?1 WHERE owner_user_id = ?2 AND room_id = ?3 \
                 AND target_agent_id = ?4 AND status IN ('pending', 'running')",
                params![now_unix_ms, owner_user_id, source_room_id, draft.target_agent_id],
            )
            .map_err(|_| proposal_store_error())?;
        let changed = transaction
            .execute(
                "UPDATE project_agent_room_members SET status = 'removed' WHERE owner_user_id = ?1 \
                 AND room_id = ?2 AND agent_id = ?3 AND status = 'active'",
                params![owner_user_id, source_room_id, draft.target_agent_id],
            )
            .map_err(|_| proposal_store_error())?;
        if changed != 1 {
            return Err(proposal_conflict());
        }
        if default_agent_id.as_deref() == Some(&draft.target_agent_id) {
            let replacement = transaction
                .query_row(
                    "SELECT agent_id FROM project_agent_room_members WHERE owner_user_id = ?1 \
                     AND room_id = ?2 AND status = 'active' ORDER BY joined_at_unix_ms, agent_id LIMIT 1",
                    params![owner_user_id, source_room_id],
                    |row| row.get::<_, String>(0),
                )
                .optional()
                .map_err(|_| proposal_store_error())?;
            transaction
                .execute(
                    "UPDATE project_agent_rooms SET default_agent_id = ?1, updated_at_unix_ms = ?2 \
                     WHERE owner_user_id = ?3 AND id = ?4 AND status = 'active'",
                    params![replacement, now_unix_ms, owner_user_id, source_room_id],
                )
                .map_err(|_| proposal_store_error())?;
        }
    }
    let status = if approved { "approved" } else { "rejected" };
    let changed = transaction
        .execute(
            "UPDATE local_agent_removal_proposals SET status = ?1, resolved_at_unix_ms = ?2 \
             WHERE owner_user_id = ?3 AND room_id = ?4 AND id = ?5 AND status = 'pending'",
            params![
                status,
                now_unix_ms,
                owner_user_id,
                source_room_id,
                proposal_id
            ],
        )
        .map_err(|_| proposal_store_error())?;
    if changed != 1 {
        return Err(proposal_conflict());
    }
    enqueue_resolution_notification(
        transaction,
        owner_user_id,
        source_room_id,
        &proposer_agent_id,
        proposal_id,
        "Agent 移出团队提案",
        approved,
        now_unix_ms,
    )?;
    Ok(AgentStaffingResolution {
        proposal_id: proposal_id.to_owned(),
        kind: "agentRemoval".into(),
        status: status.into(),
        source_room_id: source_room_id.to_owned(),
        affected_team_id: approved.then_some(source_room_id.to_owned()),
        created_agent_id: None,
    })
}
