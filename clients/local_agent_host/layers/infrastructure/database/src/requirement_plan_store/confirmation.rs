// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

pub(crate) async fn confirm(
    store: &PostgresClientStorage,
    command: &IdempotentCommand,
    confirm: &ConfirmRequirementPlanCommand,
    now: i64,
) -> Result<LocalRequirementPlan, ClientStorageError> {
    confirm
        .validate()
        .map_err(ClientStorageError::InvalidState)?;
    let mut connection = store.acquire_write().await.db()?;
    PostgresClientStorage::begin_write(&mut connection).await?;
    let result = async {
        if let Some(replay) = PostgresClientStorage::replay(&mut connection, command).await? { return Ok(replay); }
        let mut plan = get(&mut connection, &confirm.owner_user_id, &confirm.survey_id, None).await?
            .ok_or_else(|| ClientStorageError::NotFound(confirm.survey_id.clone()))?;
        if plan.revision != confirm.expected_revision {
            return Err(ClientStorageError::Conflict("plan changed; review the latest revision before confirming".into()));
        }
        let source = PostgresClientStorage::fetch_run_on(&mut connection, &plan.source_run_id).await?
            .ok_or_else(|| ClientStorageError::NotFound(plan.source_run_id.clone()))?;
        if plan.confirmed_at_unix_ms.is_none() {
            // A main turn intentionally stops *before* success for this review.
            // Other waiting_user states (e.g. AskUser) cannot be advanced by confirmation.
            if source.status != LocalAgentRunStatus::Succeeded &&
                !(source.status == LocalAgentRunStatus::WaitingUser && source.profile_key == "main_chat"
                    && super::waiting_for_revision(&mut connection, &plan).await?) {
                return Err(ClientStorageError::Conflict("this revision is not ready for review".into()));
            }
            let (mut coordinator, coordinator_turn_id, coordinator_conversation_id) =
                find_plan_coordinator(&mut connection, &plan, &source).await?.ok_or_else(|| {
                    ClientStorageError::InvalidState(
                        "requirement plan has no resumable coordinator conversation turn".into(),
                    )
                })?;
            if !matches!(
                coordinator.status,
                LocalAgentRunStatus::WaitingUser
                    | LocalAgentRunStatus::Succeeded
                    | LocalAgentRunStatus::Failed
            ) {
                return Err(ClientStorageError::Conflict(
                    "the plan coordinator is not ready to resume".into(),
                ));
            }
            // A completed conversation turn does not invalidate a human confirmation.
            // The unique active-turn constraint still prevents resuming alongside another turn.
            let can_resume_coordinator: bool = sqlx::query_scalar(
                "SELECT NOT EXISTS (SELECT 1 FROM local_conversation_turns
                 WHERE conversation_id = $1 AND turn_id <> $2 AND status = 'running')",
            )
            .bind(&coordinator_conversation_id)
            .bind(&coordinator_turn_id)
            .fetch_one(&mut *connection)
            .await
            .db()?;
            sqlx::query("UPDATE local_requirement_plans SET confirmed_at_unix_ms = $1, \
                lifecycle_status = 'confirmed' \
                WHERE owner_user_id = $2 AND plan_id = $3 AND revision = $4 AND confirmed_at_unix_ms IS NULL")
                .bind(now).bind(&plan.owner_user_id).bind(&plan.plan_id).bind(plan.revision as i64)
                .execute(&mut *connection).await.db()?;
            let transitioned = sqlx::query(
                "UPDATE local_requirement_workflow_heads \
                 SET state = 'confirmed_ready', version = version + 1, updated_at_unix_ms = $1 \
                 WHERE owner_user_id = $2 AND project_resource_id = $3 \
                   AND source_conversation_id = $4 AND plan_id = $5 AND plan_revision = $6 \
                   AND state = 'pending_draft' \
                   AND ($7 IS NULL OR (markdown_sha256 = $8 AND version = $9))",
            )
            .bind(now)
            .bind(&plan.owner_user_id)
            .bind(&plan.project_resource_id)
            .bind(&plan.source_conversation_id)
            .bind(&plan.plan_id)
            .bind(plan.revision as i64)
            .bind(confirm.expected_markdown_sha256.as_deref())
            .bind(confirm.expected_markdown_sha256.as_deref())
            .bind(confirm.expected_binding_version.map(|version| version as i64))
            .execute(&mut *connection)
            .await
            .db()?;
            if transitioned.rows_affected() != 1 {
                return Err(ClientStorageError::Conflict(
                    "requirement workflow head changed before plan confirmation".into(),
                ));
            }
            plan.confirmed_at_unix_ms = Some(now);
            PostgresClientStorage::insert_event(&mut connection, &uuid::Uuid::new_v4().to_string(), &plan.source_run_id,
                "requirement_plan_confirmed", &json!({"survey_id": plan.source_survey_id, "revision": plan.revision}), now).await?;
            if source.owner_entity_type == "task" {
                write_back_task_plan_review(&mut connection, &plan, &coordinator_turn_id, now).await?;
            } else {
                super::super::requirement_survey_store::write_back_main_chat_survey_status(
                    &mut connection,
                    &plan.source_survey_id,
                    "plan_confirmed",
                    now,
                ).await?;
            }
            if can_resume_coordinator && plan_confirmation_resumes(&mut connection, &source).await? {
                let mut binding = latest_workflow_binding_for_scope(
                    &mut connection,
                    &plan.owner_user_id,
                    &plan.project_resource_id,
                    &plan.source_conversation_id,
                )
                .await?
                .ok_or_else(|| ClientStorageError::Conflict(
                    "confirmed workflow head is missing before dispatch".into(),
                ))?;
                binding["confirmed_for_this_run"] = json!(true);
                // The same confirmation advances both the workflow head and this Run's dispatch.
                // A stale Turn-start binding must not survive beside the newly confirmed plan.
                let resolved_replan_task_ids = retire_replans_resolved_by_confirmation(
                    &mut connection,
                    &mut coordinator,
                    &source,
                ).await?;
                let plan_value = serde_json::to_value(&plan)?;
                let input = coordinator
                .input
                .as_object_mut()
                .ok_or_else(|| {
                    ClientStorageError::InvalidState(
                        "plan coordinator input must be an object".into(),
                    )
                })?;
                input.insert("requirement_plan".into(), plan_value.clone());
                input.insert("requirement_plan_binding".into(), binding);
                let requested = json!({
                "type": "resume",
                "reason": "requirement_plan_confirmed",
                "input": {
                    "control_event": {
                        "type": "requirement_plan_confirmed",
                        "plan_id": plan.plan_id,
                        "revision": plan.revision,
                        "confirmed_at_unix_ms": plan.confirmed_at_unix_ms,
                        "resolved_replan_task_ids": resolved_replan_task_ids,
                    },
                    "requirement_plan": plan_value,
                }
                });
                let continuation = super::super::run_continuation::for_resume(
                &mut connection,
                &coordinator,
                &requested,
            )
                .await?;
                let resumed = sqlx::query(
                "UPDATE local_agent_runs SET input_json = $1, status = 'continuation_ready', \
                 version = version + 1, continuation_input_json = $2, \
                 terminal_outcome_json = NULL, claim_token = NULL, claim_until_unix_ms = NULL, \
                 updated_at_unix_ms = $3 \
                 WHERE run_id = $4 AND version = $5 \
                   AND status IN ('waiting_user','succeeded','failed')",
            )
            .bind(serde_json::to_string(&coordinator.input)?)
            .bind(serde_json::to_string(&continuation)?)
            .bind(now)
            .bind(&coordinator.run_id)
            .bind(coordinator.version as i64)
            .execute(&mut *connection)
            .await
                .db()?;
                if resumed.rows_affected() != 1 {
                    return Err(ClientStorageError::Conflict(
                        "the plan coordinator changed while confirmation was being applied".into(),
                    ));
                }
                let reopened = sqlx::query(
                "UPDATE local_conversation_turns SET status = 'running', updated_at_unix_ms = $1 \
                 WHERE turn_id = $2 AND run_id = $3 AND status IN ('running','succeeded','failed')",
            )
            .bind(now)
            .bind(&coordinator_turn_id)
            .bind(&coordinator.run_id)
            .execute(&mut *connection)
            .await
                .db()?;
                if reopened.rows_affected() != 1 {
                    return Err(ClientStorageError::Conflict(
                        "the plan coordinator turn changed while confirmation was being applied".into(),
                    ));
                }
                sqlx::query(
                "UPDATE local_conversations SET version = version + 1, updated_at_unix_ms = $1 \
                 WHERE conversation_id = $2",
            )
            .bind(now)
            .bind(&coordinator_conversation_id)
            .execute(&mut *connection)
            .await
                .db()?;
                PostgresClientStorage::insert_event(
                &mut connection,
                &format!("requirement-plan-dispatch:{}:{}", plan.plan_id, plan.revision),
                &coordinator.run_id,
                "requirement_plan_dispatch_scheduled",
                &json!({
                    "survey_id": plan.source_survey_id,
                    "plan_id": plan.plan_id,
                    "revision": plan.revision,
                    "conversation_id": coordinator_conversation_id,
                    "turn_id": coordinator_turn_id,
                }),
                now,
            )
                .await?;
            }
        }
        PostgresClientStorage::record_receipt(&mut connection, command, &plan, now).await?;
        Ok(plan)
    }.await;
    PostgresClientStorage::finish_write(&mut connection, result).await
}

pub(super) async fn write_back_task_plan_review(
    connection: &mut PgConnection,
    plan: &LocalRequirementPlan,
    turn_id: &str,
    now: i64,
) -> Result<(), ClientStorageError> {
    let pending = plan.confirmed_at_unix_ms.is_none();
    let message_id = format!("plan-review-status:{}", plan.plan_id);
    let content = json!({
        "type": "requirement_survey_status",
        "survey_title": plan.title,
        "status": if pending { "plan_waiting" } else { "plan_confirmed" },
        "plan_revision": plan.revision,
    });
    let metadata = json!({
        "kind": "requirement_survey_status",
        "survey_id": plan.source_survey_id,
    });
    let ordinal = super::super::conversation_store::next_message_ordinal(
        connection,
        &plan.source_conversation_id,
    )
    .await?;
    let notice_turn_id: String = sqlx::query_scalar(
        "INSERT INTO local_conversation_messages(\
         message_id, conversation_id, turn_id, ordinal, role, content_json, metadata_json, created_at_unix_ms) \
         VALUES($1, $2, $3, $4, 'assistant', $5, $6, $7) \
         ON CONFLICT(message_id) DO UPDATE SET \
            content_json = excluded.content_json, metadata_json = excluded.metadata_json, \
            ordinal = CASE WHEN $8 THEN excluded.ordinal ELSE local_conversation_messages.ordinal END, \
            created_at_unix_ms = CASE WHEN $9 THEN excluded.created_at_unix_ms ELSE local_conversation_messages.created_at_unix_ms END \
         RETURNING turn_id",
    )
    .bind(&message_id)
    .bind(&plan.source_conversation_id)
    .bind(turn_id)
    .bind(ordinal)
    .bind(content.to_string())
    .bind(metadata.to_string())
    .bind(now)
    .bind(pending)
    .bind(pending)
    .fetch_one(&mut *connection)
    .await
    .db()?;
    sqlx::query("UPDATE local_conversations SET version = version + 1, updated_at_unix_ms = $1 WHERE conversation_id = $2")
        .bind(now)
        .bind(&plan.source_conversation_id)
        .execute(&mut *connection)
        .await
        .db()?;
    PostgresClientStorage::insert_event(
        connection,
        &uuid::Uuid::new_v4().to_string(),
        &plan.source_run_id,
        "requirement_plan_review_written_back",
        &json!({"conversation_id": plan.source_conversation_id, "turn_id": notice_turn_id}),
        now,
    )
    .await?;
    Ok(())
}

async fn retire_replans_resolved_by_confirmation(
    connection: &mut PgConnection,
    coordinator: &mut LocalAgentRunRecord,
    source: &LocalAgentRunRecord,
) -> Result<Vec<String>, ClientStorageError> {
    // Only a confirmed replacement Task can retire a previous Task's replan. A plan
    // from the same conversation alone says nothing about other outstanding blockers.
    if source.owner_entity_type != "task" {
        return Ok(Vec::new());
    }
    let Some(recovery) = coordinator.input.get_mut("task_graph_recovery") else {
        return Ok(Vec::new());
    };
    let Some(graph_id) = recovery.get("graph_id").and_then(Value::as_str) else {
        return Ok(Vec::new());
    };
    let Some(graph) = super::super::task_graph_store::fetch_graph(connection, graph_id).await?
    else {
        return Ok(Vec::new());
    };
    if graph.owner_user_id != coordinator.owner_user_id
        || graph.source_entity_type != coordinator.owner_entity_type
        || graph.source_entity_id != coordinator.owner_entity_id
    {
        return Ok(Vec::new());
    }
    let Some(tasks) = recovery.get_mut("tasks").and_then(Value::as_array_mut) else {
        return Ok(Vec::new());
    };
    let mut resolved = Vec::new();
    tasks.retain(|entry| {
        if entry
            .pointer("/blocker/classification")
            .and_then(Value::as_str)
            != Some("replan_required")
        {
            return true;
        }
        if let Some(task) = graph.tasks.iter().find(|task| {
            entry["task_id"].as_str() == Some(task.task_id.as_str())
                && task.replacement_task_ids.contains(&source.owner_entity_id)
        }) {
            resolved.push(task.task_id.clone());
            return false;
        }
        true
    });
    // Preserve the generation and terminal signature used to deduplicate graph callbacks.
    Ok(resolved)
}

async fn plan_confirmation_resumes(
    connection: &mut PgConnection,
    source: &LocalAgentRunRecord,
) -> Result<bool, ClientStorageError> {
    if source.owner_entity_type != "task" {
        return Ok(true);
    }
    let action: Option<String> = sqlx::query_scalar::<_, Option<String>>(
        "SELECT payload_field(input_json, '$.after_plan_confirmation') \
         FROM local_tasks WHERE task_id = $1",
    )
    .bind(&source.owner_entity_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?
    .flatten();
    Ok(action.as_deref() != Some("deliver_plan"))
}
