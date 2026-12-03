// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, IdempotentCommand, SqliteClientStorage, SqliteResultExt};
use chatos_local_agent_protocol::{
    ConfirmRequirementPlanCommand, CreateTaskGraphCommand, LocalAgentRunRecord,
    LocalAgentRunStatus, LocalPluginTaskPolicy, LocalRequirementPlan,
    RequirementWorkflowTransition, SaveRequirementPlanCommand,
    TransitionRequirementWorkflowCommand, LOCAL_AGENT_DECIDE_TASK_ROUTE_TOOL_NAME,
    LOCAL_AGENT_MAX_INPUT_BYTES, LOCAL_REQUIREMENT_PLAN_MAX_BYTES,
};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use sqlx::{sqlite::SqliteRow, Row, SqliteConnection};

const SELECT: &str = "SELECT owner_user_id, plan_id, revision, project_resource_id, \
    source_conversation_id, source_survey_id, source_run_id, title, markdown, \
    created_at_unix_ms, confirmed_at_unix_ms, consumed_at_unix_ms \
    FROM local_requirement_plans";

pub(super) async fn get(
    connection: &mut SqliteConnection,
    owner: &str,
    survey: &str,
    revision: Option<u64>,
) -> Result<Option<LocalRequirementPlan>, ClientStorageError> {
    let revision = revision
        .map(|value| {
            i64::try_from(value)
                .map_err(|_| ClientStorageError::InvalidState("plan revision overflow".into()))
        })
        .transpose()?;
    let query = format!(
        "{SELECT} WHERE owner_user_id = ? AND plan_id = (\
           SELECT plan_id FROM local_plan_evidence \
           WHERE owner_user_id = ? AND survey_id = ?\
         ) AND (? IS NULL OR revision = ?) ORDER BY revision DESC LIMIT 1"
    );
    sqlx::query(sqlx::AssertSqlSafe(query))
        .bind(owner)
        .bind(owner)
        .bind(survey)
        .bind(revision)
        .bind(revision)
        .fetch_optional(&mut *connection)
        .await
        .db()?
        .as_ref()
        .map(decode)
        .transpose()
}

pub(super) async fn latest_for_scope(
    connection: &mut SqliteConnection,
    owner: &str,
    scope_id: &str,
    conversation_id: &str,
) -> Result<Option<LocalRequirementPlan>, ClientStorageError> {
    let query = format!(
        "{SELECT} WHERE owner_user_id = ? \
          AND project_resource_id = ? AND source_conversation_id = ? \
          AND confirmed_at_unix_ms IS NOT NULL AND consumed_at_unix_ms IS NULL \
          AND EXISTS (SELECT 1 FROM local_requirement_workflow_heads head \
            WHERE head.owner_user_id = local_requirement_plans.owner_user_id \
              AND head.project_resource_id = local_requirement_plans.project_resource_id \
              AND head.source_conversation_id = local_requirement_plans.source_conversation_id \
              AND head.plan_id = local_requirement_plans.plan_id \
              AND head.plan_revision = local_requirement_plans.revision \
              AND head.state = 'confirmed_ready') LIMIT 1"
    );
    sqlx::query(sqlx::AssertSqlSafe(query))
        .bind(owner)
        .bind(scope_id)
        .bind(conversation_id)
        .fetch_optional(&mut *connection)
        .await
        .db()?
        .as_ref()
        .map(decode)
        .transpose()
}

/// Returns the latest workflow revision even when it is still a draft or has
/// already been consumed. This is a non-authorizing binding: callers use it to
/// prevent duplicate planning/survey workflows and to fence older confirmed
/// revisions, never as permission to execute the plan.
pub(super) async fn latest_workflow_binding_for_scope(
    connection: &mut SqliteConnection,
    owner: &str,
    scope_id: &str,
    conversation_id: &str,
) -> Result<Option<Value>, ClientStorageError> {
    let row = sqlx::query(
        "SELECT head.workflow_id, head.plan_id, head.plan_revision AS revision, \
                head.markdown_sha256, head.source_task_id, head.source_survey_id, \
                head.source_run_id, head.state, head.version, head.updated_at_unix_ms, \
                plan.lifecycle_status, plan.title, plan.markdown, plan.created_at_unix_ms, \
                plan.confirmed_at_unix_ms, plan.consumed_at_unix_ms \
         FROM local_requirement_workflow_heads head \
         LEFT JOIN local_requirement_plans plan \
           ON plan.owner_user_id = head.owner_user_id \
          AND plan.plan_id = head.plan_id AND plan.revision = head.plan_revision \
         WHERE head.owner_user_id = ? AND head.project_resource_id = ? \
           AND head.source_conversation_id = ? LIMIT 1",
    )
    .bind(owner)
    .bind(scope_id)
    .bind(conversation_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    let Some(row) = row else {
        return Ok(None);
    };
    let revision: Option<i64> = row.try_get("revision").db()?;
    let lifecycle_status: Option<String> = row.try_get("lifecycle_status").db()?;
    let consumed_at_unix_ms: Option<i64> = row.try_get("consumed_at_unix_ms").db()?;
    let state: String = row.try_get("state").db()?;
    let source_task_id: Option<String> = row.try_get("source_task_id").db()?;
    let verified_task_evidence = if let Some(task_id) = source_task_id.as_deref() {
        verified_workflow_task_evidence(connection, task_id)
            .await?
            .map(|evidence| evidence.value)
    } else {
        None
    };
    Ok(Some(json!({
        "binding_version": row.try_get::<i64, _>("version").db()?,
        "project_resource_id": scope_id,
        "source_conversation_id": conversation_id,
        "workflow_id": row.try_get::<String, _>("workflow_id").db()?,
        "plan_id": row.try_get::<Option<String>, _>("plan_id").db()?,
        "revision": revision.map(u64::try_from).transpose()
            .map_err(|_| ClientStorageError::InvalidState("invalid plan revision".into()))?,
        "markdown_sha256": row.try_get::<Option<String>, _>("markdown_sha256").db()?,
        "source_task_id": source_task_id,
        "source_survey_id": row.try_get::<Option<String>, _>("source_survey_id").db()?,
        "source_run_id": row.try_get::<Option<String>, _>("source_run_id").db()?,
        "state": state,
        "lifecycle_status": lifecycle_status,
        "title": row.try_get::<Option<String>, _>("title").db()?,
        "markdown": row.try_get::<Option<String>, _>("markdown").db()?,
        "created_at_unix_ms": row.try_get::<Option<i64>, _>("created_at_unix_ms").db()?,
        "confirmed_at_unix_ms": row.try_get::<Option<i64>, _>("confirmed_at_unix_ms").db()?,
        "consumed_at_unix_ms": consumed_at_unix_ms,
        "updated_at_unix_ms": row.try_get::<i64, _>("updated_at_unix_ms").db()?,
        "verified_task_evidence": verified_task_evidence,
        "context_authority": "host_workflow_state_non_authorizing_candidate"
    })))
}

pub(super) async fn release_cancelled_planning_head(
    connection: &mut SqliteConnection,
    task_id: &str,
    now: i64,
) -> Result<(), ClientStorageError> {
    sqlx::query(
        "UPDATE local_requirement_workflow_heads AS head
         SET state = 'abandoned', version = version + 1, updated_at_unix_ms = ?
         WHERE head.state = 'planning' AND head.source_task_id = ?
           AND EXISTS (
               SELECT 1 FROM local_tasks task JOIN local_task_graphs graph USING (graph_id)
               WHERE task.task_id = head.source_task_id AND task.status = 'cancelled'
                 AND graph.owner_user_id = head.owner_user_id
           )",
    )
    .bind(now)
    .bind(task_id)
    .execute(&mut *connection)
    .await
    .db()?;
    Ok(())
}

pub(super) async fn repair_cancelled_planning_head_for_scope(
    connection: &mut SqliteConnection,
    owner: &str,
    scope: &str,
    conversation: &str,
    now: i64,
) -> Result<(), ClientStorageError> {
    let task_id: Option<String> = sqlx::query_scalar(
        "SELECT source_task_id FROM local_requirement_workflow_heads
         WHERE owner_user_id = ? AND project_resource_id = ? AND source_conversation_id = ?
           AND state = 'planning' AND source_task_id IS NOT NULL",
    )
    .bind(owner)
    .bind(scope)
    .bind(conversation)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    if let Some(task_id) = task_id {
        release_cancelled_planning_head(connection, &task_id, now).await?;
    }
    Ok(())
}

pub(super) async fn save(
    store: &SqliteClientStorage,
    command: &IdempotentCommand,
    save: &SaveRequirementPlanCommand,
    now: i64,
) -> Result<LocalRequirementPlan, ClientStorageError> {
    save.validate().map_err(ClientStorageError::InvalidState)?;
    let mut connection = store.acquire_write().await.db()?;
    SqliteClientStorage::begin_immediate(&mut connection).await?;
    let result = async {
        if let Some(replay) = SqliteClientStorage::replay(&mut connection, command).await? { return Ok(replay); }
        let run = SqliteClientStorage::fetch_run_on(&mut connection, &save.source_run_id).await?
            .ok_or_else(|| ClientStorageError::NotFound(save.source_run_id.clone()))?;
        if run.owner_user_id != save.owner_user_id { return Err(ClientStorageError::NotFound(save.source_run_id.clone())); }
        ensure_direct_plan_review_survey(&mut connection, save, &run, now).await?;
        let survey = sqlx::query("SELECT project_resource_id, source_conversation_id, source_run_id, source_task_id, title \
            FROM local_requirement_surveys WHERE owner_user_id = ? AND survey_id = ? AND status = 'resolved'")
            .bind(&save.owner_user_id).bind(&save.survey_id).fetch_optional(&mut *connection).await.db()?
            .ok_or_else(|| ClientStorageError::NotFound(save.survey_id.clone()))?;
        let project: String = survey.try_get("project_resource_id").db()?;
        let mut conversation: String = survey.try_get("source_conversation_id").db()?;
        let survey_source_run: String = survey.try_get("source_run_id").db()?;
        let survey_source_task: Option<String> = survey.try_get("source_task_id").db()?;
        let authorized_revision_run = if run.profile_key == "task_execution"
            && run.owner_entity_type == "task"
            && survey_source_task.as_deref() == Some(run.owner_entity_id.as_str())
            && survey_source_run != run.run_id
        {
            is_exact_workflow_revision_run(
                &mut connection,
                &run,
                &save.survey_id,
                &project,
                &conversation,
            )
            .await?
        } else {
            false
        };
        match (run.profile_key.as_str(), run.owner_entity_type.as_str()) {
            ("main_chat", "conversation_turn") => {
                let valid: Option<String> = sqlx::query_scalar("SELECT c.conversation_id FROM local_conversation_turns t JOIN local_conversations c \
                    ON c.conversation_id = t.conversation_id WHERE t.run_id = ? AND t.turn_id = ? AND c.owner_user_id = ? \
                    AND CASE WHEN c.resource_kind = 'project' THEN c.resource_id \
                             ELSE 'conversation:' || c.conversation_id END = ?")
                    .bind(&run.run_id).bind(&run.owner_entity_id).bind(&run.owner_user_id).bind(&project)
                    .fetch_optional(&mut *connection).await.db()?;
                conversation = valid.ok_or_else(|| ClientStorageError::InvalidState("plan source Run belongs to another resource or conversation".into()))?;
            }
            ("task_execution", "task")
                if survey_source_task.as_deref() == Some(run.owner_entity_id.as_str())
                    && (survey_source_run == run.run_id || authorized_revision_run) => {}
            ("task_execution", "conversation_turn") if run.input.get("team_executor_context")
                .and_then(Value::as_object)
                .is_some_and(|team| {
                    team.get("todo_id").and_then(Value::as_str)
                        == survey_source_task.as_deref()
                        && team.get("project_id").and_then(Value::as_str) == Some(project.as_str())
                }) => {
                let source_conversation = run.input.get("conversation_id").and_then(Value::as_str)
                    .ok_or_else(|| ClientStorageError::InvalidState("team plan source Run has no conversation".into()))?;
                let valid: Option<String> = sqlx::query_scalar("SELECT c.conversation_id FROM local_conversation_turns t JOIN local_conversations c \
                    ON c.conversation_id = t.conversation_id WHERE t.run_id = ? AND t.turn_id = ? AND c.owner_user_id = ? \
                    AND c.conversation_id = ? AND c.resource_kind IS NULL")
                    .bind(&run.run_id).bind(&run.owner_entity_id).bind(&run.owner_user_id).bind(source_conversation)
                    .fetch_optional(&mut *connection).await.db()?;
                conversation = valid.ok_or_else(|| ClientStorageError::InvalidState("team plan source Run does not match its internal conversation turn".into()))?;
            }
            _ => return Err(ClientStorageError::InvalidState("plan requires a resource-bound Main Chat, Task, or team Todo source Run".into())),
        }
        if !matches!(run.status, LocalAgentRunStatus::ModelRunning | LocalAgentRunStatus::WaitingToolResult | LocalAgentRunStatus::Succeeded) {
            return Err(ClientStorageError::InvalidState("only active generation or its successful final reply can publish a plan".into()));
        }
        if run.status == LocalAgentRunStatus::Succeeded {
            let reply = run.terminal_outcome.as_ref().and_then(|outcome| ["content", "answer", "text", "output"].iter()
                .find_map(|key| outcome.get(key).and_then(Value::as_str).filter(|text| !text.trim().is_empty())));
            if reply.map(str::trim) != Some(save.markdown.trim()) {
                return Err(ClientStorageError::InvalidState("a completed Run can only publish its exact final reply; use a new generation Run to revise a plan".into()));
            }
        }
        let current = match get(&mut connection, &save.owner_user_id, &save.survey_id, None).await? {
            Some(plan) => Some(plan),
            None => canonical_for_source_run(
                &mut connection,
                &save.owner_user_id,
                &survey_source_run,
            )
            .await?,
        };
        if current.as_ref().map_or(0, |plan| plan.revision) != save.expected_revision {
            return Err(ClientStorageError::Conflict("plan changed; load the latest revision before saving".into()));
        }
        let plan = LocalRequirementPlan {
            plan_id: current.as_ref().map(|plan| plan.plan_id.clone())
                .unwrap_or_else(|| format!("requirement-plan:{}", save.survey_id)),
            revision: save.expected_revision + 1,
            owner_user_id: save.owner_user_id.clone(), project_resource_id: project,
            source_conversation_id: conversation, source_survey_id: save.survey_id.clone(),
            source_run_id: run.run_id, title: survey.try_get("title").db()?,
            markdown: save.markdown.trim().to_owned(), created_at_unix_ms: now, confirmed_at_unix_ms: None,
        };
        if let Some(previous) = current.as_ref() {
            sqlx::query("UPDATE local_requirement_plans SET lifecycle_status = 'superseded' \
                WHERE owner_user_id = ? AND plan_id = ? AND revision <= ?")
                .bind(&plan.owner_user_id)
                .bind(&previous.plan_id)
                .bind(previous.revision as i64)
                .execute(&mut *connection)
                .await
                .db()?;
        }
        insert(&mut connection, &plan).await?;
        attach_evidence(&mut connection, &plan.owner_user_id, &plan.source_survey_id,
            &plan.plan_id, &plan.plan_id, now).await?;
        SqliteClientStorage::insert_event(&mut connection, &uuid::Uuid::new_v4().to_string(), &plan.source_run_id,
            "requirement_plan_saved", &json!({"survey_id": plan.source_survey_id, "revision": plan.revision}), now).await?;
        SqliteClientStorage::record_receipt(&mut connection, command, &plan, now).await?;
        Ok(plan)
    }.await;
    SqliteClientStorage::finish_write(&mut connection, result).await
}

async fn ensure_direct_plan_review_survey(
    connection: &mut SqliteConnection,
    save: &SaveRequirementPlanCommand,
    run: &LocalAgentRunRecord,
    now: i64,
) -> Result<(), ClientStorageError> {
    if save.survey_id != format!("plan-review:{}", run.run_id) {
        return Ok(());
    }
    let exists: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM local_requirement_surveys \
         WHERE owner_user_id = ? AND survey_id = ?)",
    )
    .bind(&save.owner_user_id)
    .bind(&save.survey_id)
    .fetch_one(&mut *connection)
    .await
    .db()?;
    if exists {
        return Ok(());
    }
    if run.profile_key != "task_execution"
        || run.owner_entity_type != "task"
        || run.input.get("task_kind").and_then(Value::as_str) != Some("planning")
        || active_plugin_task_policies(connection, &save.owner_user_id)
            .await?
            .is_empty()
    {
        return Err(ClientStorageError::InvalidState(
            "direct plan publishing requires a planning Task authorized by an active Plugin task policy".into(),
        ));
    }
    let source = sqlx::query(
        "SELECT task.title, turn.conversation_id, \
                CASE WHEN conversation.resource_kind = 'project' THEN conversation.resource_id \
                     ELSE 'conversation:' || conversation.conversation_id END AS plan_scope_id \
         FROM local_tasks task \
         JOIN local_task_graphs graph ON graph.graph_id = task.graph_id \
         JOIN local_conversation_turns turn \
           ON graph.source_entity_type = 'conversation_turn' \
          AND turn.turn_id = graph.source_entity_id \
         JOIN local_conversations conversation \
           ON conversation.conversation_id = turn.conversation_id \
         WHERE task.task_id = ? AND graph.owner_user_id = ? \
           AND conversation.owner_user_id = ?",
    )
    .bind(&run.owner_entity_id)
    .bind(&save.owner_user_id)
    .bind(&save.owner_user_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?
    .ok_or_else(|| {
        ClientStorageError::InvalidState(
            "direct plan publishing requires a conversation-bound coordinator".into(),
        )
    })?;
    let title: String = source.try_get("title").db()?;
    let conversation_id: String = source.try_get("conversation_id").db()?;
    let project_resource_id: String = source.try_get("plan_scope_id").db()?;
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
         owner_user_id, survey_id, project_resource_id, source_conversation_id, \
         source_run_id, source_task_id, title, description, questions_json, answers_json, \
         status, version, created_at_unix_ms, updated_at_unix_ms, resolved_at_unix_ms) \
         VALUES(?, ?, ?, ?, ?, ?, ?, ?, '[]', '{}', 'resolved', 1, ?, ?, ?)",
    )
    .bind(&save.owner_user_id)
    .bind(&save.survey_id)
    .bind(project_resource_id)
    .bind(conversation_id)
    .bind(&run.run_id)
    .bind(&run.owner_entity_id)
    .bind(format!("方案评审：{title}"))
    .bind("Planning Task 已从现有需求与项目证据生成方案，无需补充问卷。")
    .bind(now)
    .bind(now)
    .bind(now)
    .execute(&mut *connection)
    .await
    .db()?;
    Ok(())
}

pub(super) async fn confirm(
    store: &SqliteClientStorage,
    command: &IdempotentCommand,
    confirm: &ConfirmRequirementPlanCommand,
    now: i64,
) -> Result<LocalRequirementPlan, ClientStorageError> {
    confirm
        .validate()
        .map_err(ClientStorageError::InvalidState)?;
    let mut connection = store.acquire_write().await.db()?;
    SqliteClientStorage::begin_immediate(&mut connection).await?;
    let result = async {
        if let Some(replay) = SqliteClientStorage::replay(&mut connection, command).await? { return Ok(replay); }
        let mut plan = get(&mut connection, &confirm.owner_user_id, &confirm.survey_id, None).await?
            .ok_or_else(|| ClientStorageError::NotFound(confirm.survey_id.clone()))?;
        if plan.revision != confirm.expected_revision {
            return Err(ClientStorageError::Conflict("plan changed; review the latest revision before confirming".into()));
        }
        let source = SqliteClientStorage::fetch_run_on(&mut connection, &plan.source_run_id).await?
            .ok_or_else(|| ClientStorageError::NotFound(plan.source_run_id.clone()))?;
        if plan.confirmed_at_unix_ms.is_none() {
            let (mut coordinator, coordinator_turn_id, coordinator_conversation_id) =
                coordinator_for_plan(&mut connection, &plan, &source).await?;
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
                 WHERE conversation_id = ? AND turn_id <> ? AND status = 'running')",
            )
            .bind(&coordinator_conversation_id)
            .bind(&coordinator_turn_id)
            .fetch_one(&mut *connection)
            .await
            .db()?;
            sqlx::query("UPDATE local_requirement_plans SET confirmed_at_unix_ms = ?, \
                lifecycle_status = 'confirmed' \
                WHERE owner_user_id = ? AND plan_id = ? AND revision = ? AND confirmed_at_unix_ms IS NULL")
                .bind(now).bind(&plan.owner_user_id).bind(&plan.plan_id).bind(plan.revision as i64)
                .execute(&mut *connection).await.db()?;
            let transitioned = sqlx::query(
                "UPDATE local_requirement_workflow_heads \
                 SET state = 'confirmed_ready', version = version + 1, updated_at_unix_ms = ? \
                 WHERE owner_user_id = ? AND project_resource_id = ? \
                   AND source_conversation_id = ? AND plan_id = ? AND plan_revision = ? \
                   AND state = 'pending_draft' \
                   AND (? IS NULL OR (markdown_sha256 = ? AND version = ?))",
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
            SqliteClientStorage::insert_event(&mut connection, &uuid::Uuid::new_v4().to_string(), &plan.source_run_id,
                "requirement_plan_confirmed", &json!({"survey_id": plan.source_survey_id, "revision": plan.revision}), now).await?;
            super::requirement_survey_store::write_back_main_chat_survey_status(
                &mut connection,
                &plan.source_survey_id,
                "plan_confirmed",
                now,
            )
            .await?;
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
                let continuation = super::run_continuation::for_resume(
                &mut connection,
                &coordinator,
                &requested,
            )
                .await?;
                let resumed = sqlx::query(
                "UPDATE local_agent_runs SET input_json = ?, status = 'continuation_ready', \
                 version = version + 1, continuation_input_json = ?, \
                 terminal_outcome_json = NULL, claim_token = NULL, claim_until_unix_ms = NULL, \
                 updated_at_unix_ms = ? \
                 WHERE run_id = ? AND version = ? \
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
                "UPDATE local_conversation_turns SET status = 'running', updated_at_unix_ms = ? \
                 WHERE turn_id = ? AND run_id = ? AND status IN ('running','succeeded','failed')",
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
                "UPDATE local_conversations SET version = version + 1, updated_at_unix_ms = ? \
                 WHERE conversation_id = ?",
            )
            .bind(now)
            .bind(&coordinator_conversation_id)
            .execute(&mut *connection)
            .await
                .db()?;
                SqliteClientStorage::insert_event(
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
        SqliteClientStorage::record_receipt(&mut connection, command, &plan, now).await?;
        Ok(plan)
    }.await;
    SqliteClientStorage::finish_write(&mut connection, result).await
}

async fn retire_replans_resolved_by_confirmation(
    connection: &mut SqliteConnection,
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
    let Some(graph) = super::task_graph_store::fetch_graph(connection, graph_id).await? else {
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

pub(super) async fn transition_workflow(
    store: &SqliteClientStorage,
    command: &IdempotentCommand,
    transition: &TransitionRequirementWorkflowCommand,
    now: i64,
) -> Result<Value, ClientStorageError> {
    transition
        .validate()
        .map_err(ClientStorageError::InvalidState)?;
    let mut connection = store.acquire_write().await.db()?;
    SqliteClientStorage::begin_immediate(&mut connection).await?;
    let result = async {
        if let Some(replay) = SqliteClientStorage::replay(&mut connection, command).await? {
            return Ok(replay);
        }
        let (target, allowed_source) = match transition.transition {
            RequirementWorkflowTransition::Planning => ("planning", "pending_draft"),
            RequirementWorkflowTransition::Abandoned => ("abandoned", "pending_draft"),
            RequirementWorkflowTransition::Superseded => ("superseded", "pending_draft"),
        };
        let head = sqlx::query(
            "SELECT source_task_id, source_survey_id FROM local_requirement_workflow_heads \
             WHERE owner_user_id = ? AND project_resource_id = ? AND source_conversation_id = ? \
               AND plan_id = ? AND plan_revision = ? AND markdown_sha256 = ? \
               AND version = ? AND state = ?",
        )
        .bind(&transition.owner_user_id)
        .bind(&transition.project_resource_id)
        .bind(&transition.source_conversation_id)
        .bind(&transition.plan_id)
        .bind(transition.expected_revision as i64)
        .bind(&transition.expected_markdown_sha256)
        .bind(transition.expected_binding_version as i64)
        .bind(allowed_source)
        .fetch_optional(&mut *connection)
        .await
        .db()?
        .ok_or_else(|| {
            ClientStorageError::Conflict(
                "requirement workflow changed before the requested transition".into(),
            )
        })?;
        let source_task_id: Option<String> = head.try_get("source_task_id").db()?;
        let source_survey_id: Option<String> = head.try_get("source_survey_id").db()?;
        let updated = sqlx::query(
            "UPDATE local_requirement_workflow_heads SET state = ?, version = version + 1, \
             updated_at_unix_ms = ? WHERE owner_user_id = ? AND project_resource_id = ? \
             AND source_conversation_id = ? AND plan_id = ? AND plan_revision = ? \
             AND markdown_sha256 = ? AND version = ? AND state = ?",
        )
        .bind(target)
        .bind(now)
        .bind(&transition.owner_user_id)
        .bind(&transition.project_resource_id)
        .bind(&transition.source_conversation_id)
        .bind(&transition.plan_id)
        .bind(transition.expected_revision as i64)
        .bind(&transition.expected_markdown_sha256)
        .bind(transition.expected_binding_version as i64)
        .bind(allowed_source)
        .execute(&mut *connection)
        .await
        .db()?;
        if updated.rows_affected() != 1 {
            return Err(ClientStorageError::Conflict(
                "requirement workflow changed before the requested transition".into(),
            ));
        }
        if matches!(
            transition.transition,
            RequirementWorkflowTransition::Planning
        ) {
            let source_task_id = source_task_id.ok_or_else(|| {
                ClientStorageError::InvalidState(
                    "pending draft revision requires its original Planning Task".into(),
                )
            })?;
            let source_survey_id = source_survey_id.ok_or_else(|| {
                ClientStorageError::InvalidState(
                    "pending draft revision requires its original Requirement Survey".into(),
                )
            })?;
            let task = sqlx::query(
                "SELECT task.input_json, task.graph_id, task.status, task.active_run_id, \
                        task.version \
                 FROM local_tasks task \
                 JOIN local_task_graphs graph ON graph.graph_id = task.graph_id \
                 WHERE task.task_id = ? AND graph.owner_user_id = ?",
            )
            .bind(&source_task_id)
            .bind(&transition.owner_user_id)
            .fetch_optional(&mut *connection)
            .await
            .db()?
            .ok_or_else(|| ClientStorageError::NotFound(source_task_id.clone()))?;
            let task_status: String = task.try_get("status").db()?;
            let active_run_id: Option<String> = task.try_get("active_run_id").db()?;
            if !matches!(task_status.as_str(), "succeeded" | "failed" | "cancelled")
                || active_run_id.is_some()
            {
                return Err(ClientStorageError::Conflict(
                    "the original Planning Task must be terminal before revision".into(),
                ));
            }
            let task_version: i64 = task.try_get("version").db()?;
            let input_json: String = task.try_get("input_json").db()?;
            let mut input: Value = serde_json::from_str(&input_json)?;
            let object = input.as_object_mut().ok_or_else(|| {
                ClientStorageError::InvalidState("Planning Task input must be an object".into())
            })?;
            object.insert(
                "requirement_plan_binding".into(),
                json!({
                    "binding_version": transition.expected_binding_version + 1,
                    "project_resource_id": transition.project_resource_id,
                    "source_conversation_id": transition.source_conversation_id,
                    "plan_id": transition.plan_id,
                    "revision": transition.expected_revision,
                    "markdown_sha256": transition.expected_markdown_sha256,
                    "source_task_id": source_task_id,
                    "source_survey_id": source_survey_id,
                    "state": "planning",
                    "revision_instruction": transition.revision_instruction,
                    "context_authority": "host_workflow_state_revision"
                }),
            );
            let task_updated = sqlx::query(
                "UPDATE local_tasks SET input_json = ?, status = 'ready', active_run_id = NULL, \
                 version = version + 1, updated_at_unix_ms = ? \
                 WHERE task_id = ? AND version = ? AND active_run_id IS NULL \
                   AND status IN ('succeeded','failed','cancelled')",
            )
            .bind(serde_json::to_string(&input)?)
            .bind(now)
            .bind(&source_task_id)
            .bind(task_version)
            .execute(&mut *connection)
            .await
            .db()?;
            if task_updated.rows_affected() != 1 {
                return Err(ClientStorageError::Conflict(
                    "Planning Task changed before workflow revision".into(),
                ));
            }
        }
        if !matches!(
            transition.transition,
            RequirementWorkflowTransition::Planning
        ) {
            sqlx::query(
                "UPDATE local_requirement_plans SET lifecycle_status = ? \
                 WHERE owner_user_id = ? AND plan_id = ? AND revision = ? \
                   AND confirmed_at_unix_ms IS NULL",
            )
            .bind(target)
            .bind(&transition.owner_user_id)
            .bind(&transition.plan_id)
            .bind(transition.expected_revision as i64)
            .execute(&mut *connection)
            .await
            .db()?;
        }
        let value = json!({
            "transitioned": true,
            "state": target,
            "plan_id": transition.plan_id,
            "revision": transition.expected_revision,
            "binding_version": transition.expected_binding_version + 1,
        });
        SqliteClientStorage::record_receipt(&mut connection, command, &value, now).await?;
        Ok(value)
    }
    .await;
    SqliteClientStorage::finish_write(&mut connection, result).await
}

async fn is_exact_workflow_revision_run(
    connection: &mut SqliteConnection,
    run: &LocalAgentRunRecord,
    survey_id: &str,
    project_resource_id: &str,
    source_conversation_id: &str,
) -> Result<bool, ClientStorageError> {
    let Some(binding) = run
        .input
        .get("requirement_plan_binding")
        .and_then(Value::as_object)
    else {
        return Ok(false);
    };
    if binding.get("state").and_then(Value::as_str) != Some("planning")
        || binding.get("source_task_id").and_then(Value::as_str)
            != Some(run.owner_entity_id.as_str())
        || binding.get("source_survey_id").and_then(Value::as_str) != Some(survey_id)
        || binding.get("project_resource_id").and_then(Value::as_str) != Some(project_resource_id)
        || binding
            .get("source_conversation_id")
            .and_then(Value::as_str)
            != Some(source_conversation_id)
    {
        return Ok(false);
    }
    let Some(plan_id) = binding.get("plan_id").and_then(Value::as_str) else {
        return Ok(false);
    };
    let Some(revision) = binding.get("revision").and_then(Value::as_u64) else {
        return Ok(false);
    };
    let Some(markdown_sha256) = binding.get("markdown_sha256").and_then(Value::as_str) else {
        return Ok(false);
    };
    let Some(binding_version) = binding.get("binding_version").and_then(Value::as_u64) else {
        return Ok(false);
    };
    let revision = i64::try_from(revision)
        .map_err(|_| ClientStorageError::InvalidState("plan revision overflow".into()))?;
    let binding_version = i64::try_from(binding_version)
        .map_err(|_| ClientStorageError::InvalidState("workflow version overflow".into()))?;
    sqlx::query_scalar(
        "SELECT EXISTS(\
           SELECT 1 FROM local_requirement_workflow_heads head \
           JOIN local_requirement_plans plan \
             ON plan.owner_user_id = head.owner_user_id \
            AND plan.plan_id = head.plan_id AND plan.revision = head.plan_revision \
           WHERE head.owner_user_id = ? AND head.project_resource_id = ? \
             AND head.source_conversation_id = ? AND head.source_task_id = ? \
             AND head.source_survey_id = ? AND head.state = 'planning' \
             AND head.plan_id = ? AND head.plan_revision = ? \
             AND head.markdown_sha256 = ? AND head.version = ? \
             AND plan.source_survey_id = ? AND plan.confirmed_at_unix_ms IS NULL\
         )",
    )
    .bind(&run.owner_user_id)
    .bind(project_resource_id)
    .bind(source_conversation_id)
    .bind(&run.owner_entity_id)
    .bind(survey_id)
    .bind(plan_id)
    .bind(revision)
    .bind(markdown_sha256)
    .bind(binding_version)
    .bind(survey_id)
    .fetch_one(&mut *connection)
    .await
    .db()
}

async fn plan_confirmation_resumes(
    connection: &mut SqliteConnection,
    source: &LocalAgentRunRecord,
) -> Result<bool, ClientStorageError> {
    if source.owner_entity_type != "task" {
        return Ok(true);
    }
    let action: Option<String> = sqlx::query_scalar(
        "SELECT json_extract(input_json, '$.after_plan_confirmation') \
         FROM local_tasks WHERE task_id = ?",
    )
    .bind(&source.owner_entity_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    Ok(action.as_deref() != Some("deliver_plan"))
}

async fn coordinator_for_plan(
    connection: &mut SqliteConnection,
    plan: &LocalRequirementPlan,
    source: &LocalAgentRunRecord,
) -> Result<(LocalAgentRunRecord, String, String), ClientStorageError> {
    let row = match source.owner_entity_type.as_str() {
        "conversation_turn" => sqlx::query(
            "SELECT turn.run_id, turn.turn_id, turn.conversation_id \
             FROM local_conversation_turns turn \
             JOIN local_conversations conversation \
               ON conversation.conversation_id = turn.conversation_id \
             WHERE turn.turn_id = ? AND turn.run_id = ? \
               AND conversation.owner_user_id = ?",
        )
        .bind(&source.owner_entity_id)
        .bind(&source.run_id)
        .bind(&plan.owner_user_id)
        .fetch_optional(&mut *connection)
        .await
        .db()?,
        "task" => sqlx::query(
            "SELECT turn.run_id, turn.turn_id, turn.conversation_id \
             FROM local_tasks task \
             JOIN local_task_graphs graph ON graph.graph_id = task.graph_id \
             JOIN local_conversation_turns turn \
               ON graph.source_entity_type = 'conversation_turn' \
              AND turn.turn_id = graph.source_entity_id \
             WHERE task.task_id = ? AND graph.owner_user_id = ?",
        )
        .bind(&source.owner_entity_id)
        .bind(&plan.owner_user_id)
        .fetch_optional(&mut *connection)
        .await
        .db()?,
        _ => None,
    }
    .ok_or_else(|| {
        ClientStorageError::InvalidState(
            "requirement plan has no resumable coordinator conversation turn".into(),
        )
    })?;
    let run_id: String = row.try_get("run_id").db()?;
    let turn_id: String = row.try_get("turn_id").db()?;
    let conversation_id: String = row.try_get("conversation_id").db()?;
    if conversation_id != plan.source_conversation_id {
        return Err(ClientStorageError::InvalidState(
            "requirement plan coordinator belongs to another conversation".into(),
        ));
    }
    let run = SqliteClientStorage::fetch_run_on(connection, &run_id)
        .await?
        .ok_or_else(|| ClientStorageError::NotFound(run_id.clone()))?;
    if run.owner_user_id != plan.owner_user_id {
        return Err(ClientStorageError::InvalidState(
            "requirement plan coordinator belongs to another owner".into(),
        ));
    }
    Ok((run, turn_id, conversation_id))
}

/// Legacy/ordinary final replies remain in conversation history. Only a resolved
/// survey's exact successful source Run produces the initial unconfirmed draft.
pub(super) async fn capture_source_reply(
    connection: &mut SqliteConnection,
    run: &LocalAgentRunRecord,
    now: i64,
) -> Result<(), ClientStorageError> {
    if run.status != LocalAgentRunStatus::Succeeded {
        return Ok(());
    }
    let Some(markdown) = run.terminal_outcome.as_ref().and_then(|outcome| {
        ["content", "answer", "text", "output"]
            .iter()
            .find_map(|key| {
                outcome
                    .get(key)
                    .and_then(Value::as_str)
                    .filter(|text| !text.trim().is_empty())
            })
    }) else {
        return Ok(());
    };
    if markdown.len() > LOCAL_REQUIREMENT_PLAN_MAX_BYTES || markdown.contains('\0') {
        return Ok(());
    }
    let surveys = sqlx::query("SELECT survey_id, project_resource_id, source_conversation_id, title \
        FROM local_requirement_surveys WHERE owner_user_id = ? AND source_run_id = ? AND status = 'resolved'")
        .bind(&run.owner_user_id).bind(&run.run_id).fetch_all(&mut *connection).await.db()?;
    let mut canonical: Option<LocalRequirementPlan> = None;
    for survey in &surveys {
        let survey_id: String = survey.try_get("survey_id").db()?;
        if let Some(plan) = get(connection, &run.owner_user_id, &survey_id, None).await? {
            canonical = Some(plan);
            break;
        }
    }
    for survey in surveys {
        let survey_id: String = survey.try_get("survey_id").db()?;
        if let Some(plan) = &canonical {
            attach_evidence(
                connection,
                &run.owner_user_id,
                &survey_id,
                &plan.plan_id,
                &plan.plan_id,
                now,
            )
            .await?;
            continue;
        }
        let plan = LocalRequirementPlan {
            plan_id: format!("requirement-plan:{survey_id}"),
            revision: 1,
            owner_user_id: run.owner_user_id.clone(),
            project_resource_id: survey.try_get("project_resource_id").db()?,
            source_conversation_id: survey.try_get("source_conversation_id").db()?,
            source_survey_id: survey_id,
            source_run_id: run.run_id.clone(),
            title: survey.try_get("title").db()?,
            markdown: markdown.trim().into(),
            created_at_unix_ms: now,
            confirmed_at_unix_ms: None,
        };
        insert(connection, &plan).await?;
        attach_evidence(
            connection,
            &plan.owner_user_id,
            &plan.source_survey_id,
            &plan.plan_id,
            &plan.plan_id,
            now,
        )
        .await?;
        canonical = Some(plan);
    }
    Ok(())
}

/// Read and freeze in the graph-creation transaction. Model input cannot supply
/// or change confirmation, body, provenance or the selected revision.
pub(super) async fn freeze_for_graph(
    connection: &mut SqliteConnection,
    graph: &mut CreateTaskGraphCommand,
    now: i64,
) -> Result<(), ClientStorageError> {
    if graph.source_entity_type != "conversation_turn" {
        return reject_unbound_snapshot(graph);
    }
    let row = sqlx::query(
        "SELECT CASE WHEN c.resource_kind = 'project' THEN c.resource_id \
                     ELSE 'conversation:' || c.conversation_id END AS plan_scope_id, \
                t.run_id \
         FROM local_conversation_turns t \
         JOIN local_conversations c ON c.conversation_id = t.conversation_id \
         WHERE t.turn_id = ? AND c.owner_user_id = ?",
    )
    .bind(&graph.source_entity_id)
    .bind(&graph.owner_user_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    let Some(row) = row else {
        return reject_unbound_snapshot(graph);
    };
    let plan_scope_id: String = row.try_get("plan_scope_id").db()?;
    let source_conversation_id: String = sqlx::query_scalar(
        "SELECT conversation_id FROM local_conversation_turns WHERE turn_id = ?",
    )
    .bind(&graph.source_entity_id)
    .fetch_one(&mut *connection)
    .await
    .db()?;
    let source_run_id: String = row.try_get("run_id").db()?;
    let plugin_task_policies =
        active_plugin_task_policies(connection, &graph.owner_user_id).await?;
    let route_record: Option<(String, Option<String>)> = sqlx::query_as(
        "SELECT arguments_json, json_extract(result_json, '$.workflow_relation') \
         FROM local_agent_tool_invocations \
         WHERE run_id = ? AND tool_name = ? AND status = 'succeeded' \
           AND COALESCE(json_extract(result_json, '$.is_error'), 0) = 0 \
           AND COALESCE(json_extract(result_json, '$.isError'), 0) = 0 \
         ORDER BY updated_at_unix_ms, created_at_unix_ms, invocation_id LIMIT 1",
    )
    .bind(&source_run_id)
    .bind(LOCAL_AGENT_DECIDE_TASK_ROUTE_TOOL_NAME)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    let route_arguments = route_record
        .as_ref()
        .map(|(arguments, _)| serde_json::from_str::<Value>(arguments))
        .transpose()?;
    let route = route_arguments
        .as_ref()
        .and_then(|arguments| arguments.get("route"))
        .and_then(Value::as_str);
    if route == Some("direct_response") {
        return Err(ClientStorageError::InvalidState(
            "direct_response cannot create a Task Graph".into(),
        ));
    }
    if route == Some("durable_investigation") {
        validate_read_only_investigation_graph(graph)?;
        return reject_unbound_snapshot(graph);
    }
    if route == Some("durable_execution") {
        // The model selected an independent execution. The conversation's draft
        // is not its execution contract and must not be consumed here.
        return reject_unbound_snapshot(graph);
    }
    let planning_tasks = graph
        .tasks
        .iter()
        .filter(|task| task.input.get("task_kind").and_then(Value::as_str) == Some("planning"))
        .count();
    if planning_tasks > 0 {
        if plugin_task_policies.is_empty() {
            return reject_unbound_snapshot(graph);
        }
        validate_planning_graph(graph, &plugin_task_policies)?;
        repair_cancelled_planning_head_for_scope(
            connection,
            &graph.owner_user_id,
            &plan_scope_id,
            &source_conversation_id,
            now,
        )
        .await?;
        let task_id = graph.tasks[0].task_id.clone();
        let inserted = sqlx::query(
            "INSERT INTO local_requirement_workflow_heads(\
               owner_user_id,project_resource_id,source_conversation_id,workflow_id,\
               plan_id,plan_revision,markdown_sha256,source_task_id,source_run_id,\
               source_survey_id,state,version,updated_at_unix_ms) \
             VALUES(?,?,?,'planning:' || ?,NULL,NULL,NULL,?,?,NULL,'planning',1,?) \
             ON CONFLICT(owner_user_id,project_resource_id,source_conversation_id) DO UPDATE SET \
               workflow_id=excluded.workflow_id,plan_id=NULL,plan_revision=NULL,\
               markdown_sha256=NULL,source_task_id=excluded.source_task_id,\
               source_run_id=excluded.source_run_id,source_survey_id=NULL,state='planning',\
               version=local_requirement_workflow_heads.version+1,updated_at_unix_ms=excluded.updated_at_unix_ms \
             WHERE local_requirement_workflow_heads.state IN ('consumed','abandoned','superseded')",
        )
        .bind(&graph.owner_user_id)
        .bind(&plan_scope_id)
        .bind(&source_conversation_id)
        .bind(&task_id)
        .bind(&task_id)
        .bind(&source_run_id)
        .bind(now)
        .execute(&mut *connection)
        .await
        .db()?;
        if inserted.rows_affected() != 1 {
            return Err(ClientStorageError::Conflict(
                "an active requirement workflow already owns planning for this conversation".into(),
            ));
        }
        return reject_unbound_snapshot(graph);
    }
    let source = SqliteClientStorage::fetch_run_on(connection, &source_run_id)
        .await?
        .ok_or_else(|| ClientStorageError::NotFound(source_run_id.clone()))?;
    let bound = source.input.get("requirement_plan");
    // A new execution request can coexist with a completed workflow in the same conversation.
    let direct_execution = route == Some("durable_task")
        && route_arguments
            .as_ref()
            .and_then(|arguments| arguments.get("task_kind"))
            .and_then(Value::as_str)
            == Some("execution");
    let binding = source.input.get("requirement_plan_binding");
    let bound_survey_id = binding
        .filter(|binding| {
            !direct_execution
                || !matches!(
                    binding.get("state").and_then(Value::as_str),
                    Some("consumed" | "abandoned" | "superseded")
                )
        })
        .and_then(|binding| binding.get("source_survey_id"))
        .and_then(Value::as_str)
        .filter(|value| !value.trim().is_empty());
    let bound_plan_id = bound
        .and_then(|value| value.get("plan_id"))
        .and_then(Value::as_str);
    let bound_revision = bound
        .and_then(|value| value.get("revision"))
        .and_then(Value::as_u64);
    let plan = match bound_survey_id {
        Some(survey_id) => get(connection, &graph.owner_user_id, survey_id, None).await?,
        None => match (bound_plan_id, bound_revision) {
            (Some(plan_id), Some(revision)) => {
                get_by_identity(connection, &graph.owner_user_id, plan_id, revision).await?
            }
            _ => None,
        },
    };
    if let Some(plan) = plan {
        if bound_survey_id.is_some_and(|survey_id| survey_id != plan.source_survey_id) {
            return Err(ClientStorageError::Conflict(
                "the current Requirement Survey no longer matches its plan; reload the workflow before creating Tasks".into(),
            ));
        }
        if plan.confirmed_at_unix_ms.is_none() {
            return Err(ClientStorageError::Conflict("requirement plan is not confirmed; ask the user to review and confirm its current revision in Requirement Survey before creating Tasks".into()));
        }
        let hash = format!("{:x}", Sha256::digest(plan.markdown.as_bytes()));
        let binding = source
            .input
            .get("requirement_plan_binding")
            .and_then(Value::as_object);
        let workflow = route_arguments
            .as_ref()
            .and_then(|arguments| arguments.get("workflow"));
        let current_user_message = source
            .input
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or_default();
        let current_user_quote = workflow
            .and_then(|value| value.get("current_user_quote"))
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or_default();
        let bound_binding_version = binding
            .and_then(|value| value.get("binding_version"))
            .and_then(Value::as_u64);
        let exact_route_confirmation = matches!(route, Some("resume_plan" | "durable_task"))
            && route_record
                .as_ref()
                .and_then(|(_, relation)| relation.as_deref())
                == Some("confirm_exact")
            && workflow
                .and_then(|value| value.get("relation"))
                .and_then(Value::as_str)
                == Some("confirm_exact")
            && !current_user_quote.is_empty()
            && current_user_message.contains(current_user_quote)
            && binding
                .and_then(|value| value.get("state"))
                .and_then(Value::as_str)
                == Some("pending_draft")
            && binding
                .and_then(|value| value.get("project_resource_id"))
                .and_then(Value::as_str)
                == Some(plan.project_resource_id.as_str())
            && binding
                .and_then(|value| value.get("source_conversation_id"))
                .and_then(Value::as_str)
                == Some(plan.source_conversation_id.as_str())
            && binding
                .and_then(|value| value.get("source_survey_id"))
                .and_then(Value::as_str)
                == Some(plan.source_survey_id.as_str())
            && binding
                .and_then(|value| value.get("plan_id"))
                .and_then(Value::as_str)
                == Some(plan.plan_id.as_str())
            && binding
                .and_then(|value| value.get("revision"))
                .and_then(Value::as_u64)
                == Some(plan.revision)
            && binding
                .and_then(|value| value.get("markdown_sha256"))
                .and_then(Value::as_str)
                == Some(hash.as_str())
            && workflow
                .and_then(|value| value.get("plan_id"))
                .and_then(Value::as_str)
                == Some(plan.plan_id.as_str())
            && workflow
                .and_then(|value| value.get("revision"))
                .and_then(Value::as_u64)
                == Some(plan.revision)
            && workflow
                .and_then(|value| value.get("markdown_sha256"))
                .and_then(Value::as_str)
                == Some(hash.as_str())
            && bound_binding_version.is_some()
            && workflow
                .and_then(|value| value.get("binding_version"))
                .and_then(Value::as_u64)
                == bound_binding_version;
        let latest_revision: Option<i64> = sqlx::query_scalar(
            "SELECT MAX(revision) FROM local_requirement_plans \
             WHERE owner_user_id = ? AND plan_id = ?",
        )
        .bind(&plan.owner_user_id)
        .bind(&plan.plan_id)
        .fetch_one(&mut *connection)
        .await
        .db()?;
        let lifecycle = sqlx::query(
            "SELECT lifecycle_status, consumed_at_unix_ms FROM local_requirement_plans \
             WHERE owner_user_id = ? AND plan_id = ? AND revision = ?",
        )
        .bind(&plan.owner_user_id)
        .bind(&plan.plan_id)
        .bind(plan.revision as i64)
        .fetch_optional(&mut *connection)
        .await
        .db()?;
        let lifecycle_status = lifecycle
            .as_ref()
            .map(|row| row.try_get::<String, _>("lifecycle_status"))
            .transpose()
            .db()?;
        let consumed_at_unix_ms = lifecycle
            .as_ref()
            .map(|row| row.try_get::<Option<i64>, _>("consumed_at_unix_ms"))
            .transpose()
            .db()?
            .flatten();
        if latest_revision != Some(plan.revision as i64)
            || lifecycle_status.as_deref() != Some("confirmed")
            || consumed_at_unix_ms.is_some()
        {
            return Err(ClientStorageError::Conflict(
                "requirement plan changed or was already consumed since this Main Chat started; review the current workflow in a new turn before creating Tasks".into(),
            ));
        }
        if !exact_route_confirmation
            && (bound
                .and_then(|value| value.get("plan_id"))
                .and_then(Value::as_str)
                != Some(plan.plan_id.as_str())
                || bound
                    .and_then(|value| value.get("revision"))
                    .and_then(Value::as_u64)
                    != Some(plan.revision)
                || bound
                    .and_then(|value| value.get("confirmed_at_unix_ms"))
                    .and_then(Value::as_i64)
                    != plan.confirmed_at_unix_ms)
        {
            return Err(ClientStorageError::Conflict("requirement plan changed since this Main Chat started; review the current plan in a new turn before creating Tasks".into()));
        }
        let workflow_source_task_id = sqlx::query_scalar::<_, Option<String>>(
            "SELECT source_task_id FROM local_requirement_workflow_heads \
             WHERE owner_user_id = ? AND project_resource_id = ? \
               AND source_conversation_id = ? AND plan_id = ? AND plan_revision = ? \
               AND state = 'confirmed_ready'",
        )
        .bind(&plan.owner_user_id)
        .bind(&plan.project_resource_id)
        .bind(&plan.source_conversation_id)
        .bind(&plan.plan_id)
        .bind(plan.revision as i64)
        .fetch_optional(&mut *connection)
        .await
        .db()?
        .flatten();
        let workflow_evidence = if let Some(task_id) = workflow_source_task_id {
            verified_workflow_task_evidence(connection, &task_id).await?
        } else {
            None
        };
        let snapshot = serde_json::to_value(&plan)?;
        for task in &mut graph.tasks {
            let object = task.input.as_object_mut().ok_or_else(|| {
                ClientStorageError::InvalidState(
                    "Task input must be an object when binding a plan".into(),
                )
            })?;
            let scope = json!({"title": task.title, "prompt": object.get("prompt"),
                "expected_outputs": object.get("expected_outputs"), "acceptance_criteria": object.get("acceptance_criteria")});
            object.insert(
                "requirement_plan".into(),
                json!({"snapshot": snapshot, "markdown_sha256": hash, "task_scope": scope}),
            );
            if let Some(evidence) = workflow_evidence.as_ref() {
                append_workflow_task_evidence(object, evidence)?;
            }
            if serde_json::to_vec(&task.input)?.len() > LOCAL_AGENT_MAX_INPUT_BYTES {
                return Err(ClientStorageError::InvalidState(
                    "Task input with frozen plan exceeds its byte limit".into(),
                ));
            }
        }
        sqlx::query(
            "UPDATE local_requirement_plans SET consumed_at_unix_ms = COALESCE(consumed_at_unix_ms, ?) \
             WHERE owner_user_id = ? AND plan_id = ? AND revision = ?",
        )
        .bind(now)
        .bind(&plan.owner_user_id)
        .bind(&plan.plan_id)
        .bind(
            i64::try_from(plan.revision)
                .map_err(|_| ClientStorageError::InvalidState("plan revision overflow".into()))?,
        )
        .execute(&mut *connection)
        .await
        .db()?;
        let consumed = sqlx::query(
            "UPDATE local_requirement_workflow_heads \
             SET state = 'consumed', version = version + 1, updated_at_unix_ms = ? \
             WHERE owner_user_id = ? AND project_resource_id = ? \
               AND source_conversation_id = ? AND plan_id = ? AND plan_revision = ? \
               AND state = 'confirmed_ready'",
        )
        .bind(now)
        .bind(&plan.owner_user_id)
        .bind(&plan.project_resource_id)
        .bind(&plan.source_conversation_id)
        .bind(&plan.plan_id)
        .bind(plan.revision as i64)
        .execute(&mut *connection)
        .await
        .db()?;
        if consumed.rows_affected() != 1 {
            return Err(ClientStorageError::Conflict(
                "requirement workflow head changed before Task Graph creation".into(),
            ));
        }
        sqlx::query(
            "INSERT INTO local_plan_execution_bindings(\
            graph_id, owner_user_id, source_run_id, plan_id, revision, confirmed_at_unix_ms, \
            markdown_sha256, created_at_unix_ms) VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
        )
        .bind(&graph.graph_id)
        .bind(&graph.owner_user_id)
        .bind(&source_run_id)
        .bind(&plan.plan_id)
        .bind(plan.revision as i64)
        .bind(plan.confirmed_at_unix_ms.expect("confirmed plan"))
        .bind(&hash)
        .bind(now)
        .execute(&mut *connection)
        .await
        .db()?;
    } else {
        if bound_survey_id.is_some() {
            return Err(ClientStorageError::Conflict(
                "publish the plan bound to the current Requirement Survey and wait for its confirmation before creating Tasks".into(),
            ));
        }
        let count: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM local_requirement_surveys \
            WHERE owner_user_id = ? AND source_run_id = ? AND status = 'resolved'",
        )
        .bind(&graph.owner_user_id)
        .bind(source_run_id)
        .fetch_one(&mut *connection)
        .await
        .db()?;
        if count > 0 {
            return Err(ClientStorageError::Conflict("publish a requirement plan with requirement_plan_save and wait for the user's confirmation before creating Tasks".into()));
        }
        reject_unbound_snapshot(graph)?;
    }
    Ok(())
}

struct VerifiedWorkflowTaskEvidence {
    value: Value,
    text: String,
}

async fn verified_workflow_task_evidence(
    connection: &mut SqliteConnection,
    task_id: &str,
) -> Result<Option<VerifiedWorkflowTaskEvidence>, ClientStorageError> {
    let row = sqlx::query(
        "SELECT task.task_id, task.title, task.input_json, run.run_id, \
                run.terminal_outcome_json \
         FROM local_tasks task \
         LEFT JOIN local_agent_runs run ON run.rowid = (\
           SELECT candidate.rowid FROM local_agent_runs candidate \
           WHERE candidate.owner_entity_type = 'task' \
             AND candidate.owner_entity_id = task.task_id \
             AND candidate.status = 'succeeded' \
           ORDER BY candidate.updated_at_unix_ms DESC, candidate.created_at_unix_ms DESC, \
                    candidate.rowid DESC LIMIT 1) \
         WHERE task.task_id = ? AND task.status = 'succeeded'",
    )
    .bind(task_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    let Some(row) = row else {
        return Ok(None);
    };
    let input: Value = serde_json::from_str(&row.try_get::<String, _>("input_json").db()?)?;
    let objective = input
        .get("objective")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or("Prior workflow Task")
        .to_string();
    let outcome = row
        .try_get::<Option<String>, _>("terminal_outcome_json")
        .db()?
        .as_deref()
        .map(serde_json::from_str::<Value>)
        .transpose()?
        .unwrap_or(Value::Null);
    let result_summary = super::task_callback_display::user_visible_callback_detail(
        &objective,
        "task.completed",
        Some(&outcome),
        false,
    )
    .map(|(_, detail)| detail)
    .unwrap_or_else(|| "任务已成功完成，但没有可复用的文本结果。".to_string());
    let acceptance_status = outcome
        .pointer("/task_acceptance/result_status")
        .or_else(|| outcome.pointer("/task_acceptance/status"))
        .and_then(Value::as_str)
        .unwrap_or("succeeded")
        .to_string();
    let task_id: String = row.try_get("task_id").db()?;
    let run_id: Option<String> = row.try_get("run_id").db()?;
    let title: String = row.try_get("title").db()?;
    let digest = format!("{:x}", Sha256::digest(result_summary.as_bytes()));
    let text = format!(
        "[Host 已核实的前序工作流证据]\nTask：{title}\n目标：{objective}\n结果：{result_summary}\n验收状态：{acceptance_status}"
    );
    Ok(Some(VerifiedWorkflowTaskEvidence {
        value: json!({
            "evidence_type": "verified_workflow_task_result",
            "source_task_id": task_id,
            "source_run_id": run_id,
            "title": title,
            "objective": objective,
            "status": "succeeded",
            "result_summary": result_summary,
            "acceptance_status": acceptance_status,
            "result_sha256": digest,
            "context_authority": "host_verified_task_evidence"
        }),
        text,
    }))
}

fn append_workflow_task_evidence(
    input: &mut serde_json::Map<String, Value>,
    evidence: &VerifiedWorkflowTaskEvidence,
) -> Result<(), ClientStorageError> {
    const MAX_CONTEXT_CHARS: usize = 16_000;
    let context = input
        .get("context_summary")
        .and_then(Value::as_str)
        .ok_or_else(|| {
            ClientStorageError::InvalidState(
                "Task input requires context_summary before workflow evidence is compiled".into(),
            )
        })?;
    let combined = format!("{}\n\n{}", context.trim(), evidence.text);
    if combined.chars().count() > MAX_CONTEXT_CHARS {
        return Err(ClientStorageError::InvalidState(
            "Host-verified workflow evidence does not fit the Task context_summary limit; shorten the model-authored context instead of dropping verified evidence".into(),
        ));
    }
    input.insert("context_summary".into(), Value::String(combined));
    let prompt = input
        .get("prompt")
        .and_then(Value::as_str)
        .unwrap_or_default();
    input.insert(
        "prompt".into(),
        Value::String(format!("{}\n\n{}", prompt.trim(), evidence.text)),
    );
    input.insert(
        "workflow_evidence".into(),
        Value::Array(vec![evidence.value.clone()]),
    );
    input.insert(
        "context_provenance".into(),
        json!([{
            "evidence_type": "verified_workflow_task_result",
            "source_task_id": evidence.value.get("source_task_id"),
            "source_run_id": evidence.value.get("source_run_id"),
            "result_sha256": evidence.value.get("result_sha256")
        }]),
    );
    Ok(())
}

async fn active_plugin_task_policies(
    connection: &mut SqliteConnection,
    owner_user_id: &str,
) -> Result<Vec<LocalPluginTaskPolicy>, ClientStorageError> {
    let specs: Vec<String> = sqlx::query_scalar(
        "SELECT bundle.spec_json FROM local_plugin_hook_bundles bundle \
         JOIN local_plugin_hook_activations active \
           ON active.owner_user_id = bundle.owner_user_id \
          AND active.bundle_id = bundle.bundle_id \
         WHERE bundle.owner_user_id = ? \
           AND coalesce(json_extract(bundle.spec_json, '$.enabled'), 1) = 1 \
           AND json_type(bundle.spec_json, '$.task_policy') = 'object' \
         ORDER BY bundle.bundle_id",
    )
    .bind(owner_user_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    specs
        .into_iter()
        .map(|spec| {
            let value: Value = serde_json::from_str(&spec)?;
            let policy = serde_json::from_value::<LocalPluginTaskPolicy>(
                value.get("task_policy").cloned().ok_or_else(|| {
                    ClientStorageError::InvalidState(
                        "active Plugin task policy is missing task_policy".into(),
                    )
                })?,
            )?;
            policy
                .validate()
                .map_err(ClientStorageError::InvalidState)?;
            Ok(policy)
        })
        .collect()
}

fn validate_planning_graph(
    graph: &CreateTaskGraphCommand,
    policies: &[LocalPluginTaskPolicy],
) -> Result<(), ClientStorageError> {
    if graph.tasks.len() != 1 {
        return Err(ClientStorageError::InvalidState(
            "a Plugin-authorized planning graph must contain exactly one Task".into(),
        ));
    }
    let task = &graph.tasks[0];
    let options = task
        .input
        .get("tool_options")
        .and_then(Value::as_object)
        .ok_or_else(|| {
            ClientStorageError::InvalidState(
                "a Plugin-authorized planning Task requires tool_options".into(),
            )
        })?;
    if policies
        .iter()
        .any(|policy| policy.planning_task.requires_execution)
        && options.get("requires_execution").and_then(Value::as_bool) != Some(true)
    {
        return Err(ClientStorageError::InvalidState(
            "the active Plugin planning template requires execution".into(),
        ));
    }
    let enabled = options
        .get("enabled_builtin_kinds")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            ClientStorageError::InvalidState(
                "a Plugin-authorized planning Task requires enabled_builtin_kinds".into(),
            )
        })?;
    for required in policies
        .iter()
        .flat_map(|policy| &policy.planning_task.required_builtin_kinds)
    {
        if !enabled
            .iter()
            .any(|value| value.as_str() == Some(required.as_str()))
        {
            return Err(ClientStorageError::InvalidState(format!(
                "the active Plugin planning template requires {required}"
            )));
        }
    }
    Ok(())
}

fn validate_read_only_investigation_graph(
    graph: &CreateTaskGraphCommand,
) -> Result<(), ClientStorageError> {
    if graph.tasks.len() != 1 {
        return Err(ClientStorageError::InvalidState(
            "durable_investigation must contain exactly one Task".into(),
        ));
    }
    let task = &graph.tasks[0];
    if task.input.get("task_kind").and_then(Value::as_str) != Some("execution")
        || task
            .input
            .get("owned_paths")
            .and_then(Value::as_array)
            .is_some_and(|values| !values.is_empty())
    {
        return Err(ClientStorageError::InvalidState(
            "durable_investigation cannot plan or own writable paths".into(),
        ));
    }
    let options = task
        .input
        .get("tool_options")
        .and_then(Value::as_object)
        .ok_or_else(|| {
            ClientStorageError::InvalidState(
                "durable_investigation requires frozen tool_options".into(),
            )
        })?;
    let enabled = options
        .get("enabled_builtin_kinds")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            ClientStorageError::InvalidState(
                "durable_investigation requires enabled_builtin_kinds".into(),
            )
        })?;
    let unsafe_option = options.get("requires_execution").and_then(Value::as_bool) != Some(false)
        || !enabled
            .iter()
            .any(|kind| kind.as_str() == Some("CodeMaintainerRead"))
        || enabled
            .iter()
            .any(|kind| !matches!(kind.as_str(), Some("CodeMaintainerRead" | "AskUser")))
        || [
            "external_mcp_config_ids",
            "plugin_hints",
            "plugin_release_snapshots",
        ]
        .iter()
        .any(|key| {
            options
                .get(*key)
                .and_then(Value::as_array)
                .is_some_and(|values| !values.is_empty())
        });
    if unsafe_option {
        return Err(ClientStorageError::InvalidState(
            "durable_investigation is project-read only; commands, writes, Plugins and external MCP require an execution route"
                .into(),
        ));
    }
    Ok(())
}

fn reject_unbound_snapshot(graph: &CreateTaskGraphCommand) -> Result<(), ClientStorageError> {
    if graph
        .tasks
        .iter()
        .any(|task| task.input.get("requirement_plan").is_some())
    {
        return Err(ClientStorageError::InvalidState(
            "model-supplied requirement plan is not authoritative".into(),
        ));
    }
    Ok(())
}

async fn insert(
    connection: &mut SqliteConnection,
    plan: &LocalRequirementPlan,
) -> Result<(), ClientStorageError> {
    let hash = format!("{:x}", Sha256::digest(plan.markdown.as_bytes()));
    sqlx::query("INSERT INTO local_requirement_plans(owner_user_id, plan_id, revision, project_resource_id, \
        source_conversation_id, source_survey_id, source_run_id, title, markdown, created_at_unix_ms, confirmed_at_unix_ms, \
        workflow_id, lifecycle_status, markdown_sha256) \
        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, 'draft', ?)")
        .bind(&plan.owner_user_id).bind(&plan.plan_id).bind(plan.revision as i64).bind(&plan.project_resource_id)
        .bind(&plan.source_conversation_id).bind(&plan.source_survey_id).bind(&plan.source_run_id).bind(&plan.title)
        .bind(&plan.markdown).bind(plan.created_at_unix_ms).bind(&plan.plan_id).bind(&hash)
        .execute(&mut *connection).await.db()?;
    sqlx::query(
        "INSERT INTO local_requirement_workflow_heads(\
           owner_user_id, project_resource_id, source_conversation_id, workflow_id, \
           plan_id, plan_revision, markdown_sha256, source_task_id, source_run_id, \
           source_survey_id, state, version, updated_at_unix_ms) \
         VALUES(?, ?, ?, ?, ?, ?, ?, (\
           SELECT source_task_id FROM local_requirement_surveys \
           WHERE owner_user_id = ? AND survey_id = ? \
         ), ?, ?, 'pending_draft', 1, ?) \
         ON CONFLICT(owner_user_id, project_resource_id, source_conversation_id) DO UPDATE SET \
           workflow_id = excluded.workflow_id, plan_id = excluded.plan_id, \
           plan_revision = excluded.plan_revision, markdown_sha256 = excluded.markdown_sha256, \
           source_task_id = excluded.source_task_id, source_run_id = excluded.source_run_id, \
           source_survey_id = excluded.source_survey_id, state = 'pending_draft', \
           version = local_requirement_workflow_heads.version + 1, \
           updated_at_unix_ms = excluded.updated_at_unix_ms",
    )
    .bind(&plan.owner_user_id)
    .bind(&plan.project_resource_id)
    .bind(&plan.source_conversation_id)
    .bind(&plan.plan_id)
    .bind(&plan.plan_id)
    .bind(plan.revision as i64)
    .bind(&hash)
    .bind(&plan.owner_user_id)
    .bind(&plan.source_survey_id)
    .bind(&plan.source_run_id)
    .bind(&plan.source_survey_id)
    .bind(plan.created_at_unix_ms)
    .execute(&mut *connection)
    .await
    .db()?;
    Ok(())
}

pub(super) async fn backfill_workflow_head_hashes(
    connection: &mut SqliteConnection,
) -> Result<(), ClientStorageError> {
    let rows = sqlx::query(
        "SELECT head.owner_user_id, head.project_resource_id, head.source_conversation_id, \
                plan.markdown \
         FROM local_requirement_workflow_heads head \
         JOIN local_requirement_plans plan \
           ON plan.owner_user_id = head.owner_user_id \
          AND plan.plan_id = head.plan_id AND plan.revision = head.plan_revision \
         WHERE head.markdown_sha256 IS NULL OR length(head.markdown_sha256) <> 64",
    )
    .fetch_all(&mut *connection)
    .await
    .db()?;
    for row in rows {
        let markdown: String = row.try_get("markdown").db()?;
        let hash = format!("{:x}", Sha256::digest(markdown.as_bytes()));
        sqlx::query(
            "UPDATE local_requirement_workflow_heads SET markdown_sha256 = ? \
             WHERE owner_user_id = ? AND project_resource_id = ? \
               AND source_conversation_id = ?",
        )
        .bind(hash)
        .bind(row.try_get::<String, _>("owner_user_id").db()?)
        .bind(row.try_get::<String, _>("project_resource_id").db()?)
        .bind(row.try_get::<String, _>("source_conversation_id").db()?)
        .execute(&mut *connection)
        .await
        .db()?;
    }
    Ok(())
}

async fn attach_evidence(
    connection: &mut SqliteConnection,
    owner: &str,
    survey_id: &str,
    plan_id: &str,
    workflow_id: &str,
    now: i64,
) -> Result<(), ClientStorageError> {
    sqlx::query(
        "INSERT INTO local_plan_evidence(\
        owner_user_id, survey_id, plan_id, workflow_id, created_at_unix_ms) \
        VALUES(?, ?, ?, ?, ?) ON CONFLICT(owner_user_id, survey_id) DO UPDATE SET \
        plan_id = excluded.plan_id, workflow_id = excluded.workflow_id",
    )
    .bind(owner)
    .bind(survey_id)
    .bind(plan_id)
    .bind(workflow_id)
    .bind(now)
    .execute(&mut *connection)
    .await
    .db()?;
    Ok(())
}

async fn get_by_identity(
    connection: &mut SqliteConnection,
    owner: &str,
    plan_id: &str,
    revision: u64,
) -> Result<Option<LocalRequirementPlan>, ClientStorageError> {
    let revision = i64::try_from(revision)
        .map_err(|_| ClientStorageError::InvalidState("plan revision overflow".into()))?;
    let query = format!("{SELECT} WHERE owner_user_id = ? AND plan_id = ? AND revision = ?");
    sqlx::query(sqlx::AssertSqlSafe(query))
        .bind(owner)
        .bind(plan_id)
        .bind(revision)
        .fetch_optional(&mut *connection)
        .await
        .db()?
        .as_ref()
        .map(decode)
        .transpose()
}

async fn canonical_for_source_run(
    connection: &mut SqliteConnection,
    owner: &str,
    source_run_id: &str,
) -> Result<Option<LocalRequirementPlan>, ClientStorageError> {
    let query = format!(
        "{SELECT} WHERE owner_user_id = ? AND plan_id = (\
           SELECT evidence.plan_id FROM local_plan_evidence evidence \
           JOIN local_requirement_surveys survey \
             ON survey.owner_user_id = evidence.owner_user_id \
            AND survey.survey_id = evidence.survey_id \
           WHERE evidence.owner_user_id = ? AND survey.source_run_id = ? \
           ORDER BY evidence.created_at_unix_ms, evidence.plan_id LIMIT 1\
         ) ORDER BY revision DESC LIMIT 1"
    );
    sqlx::query(sqlx::AssertSqlSafe(query))
        .bind(owner)
        .bind(owner)
        .bind(source_run_id)
        .fetch_optional(&mut *connection)
        .await
        .db()?
        .as_ref()
        .map(decode)
        .transpose()
}

fn decode(row: &SqliteRow) -> Result<LocalRequirementPlan, ClientStorageError> {
    let revision: i64 = row.try_get("revision").db()?;
    Ok(LocalRequirementPlan {
        owner_user_id: row.try_get("owner_user_id").db()?,
        plan_id: row.try_get("plan_id").db()?,
        revision: u64::try_from(revision)
            .map_err(|_| ClientStorageError::InvalidState("invalid plan revision".into()))?,
        project_resource_id: row.try_get("project_resource_id").db()?,
        source_conversation_id: row.try_get("source_conversation_id").db()?,
        source_survey_id: row.try_get("source_survey_id").db()?,
        source_run_id: row.try_get("source_run_id").db()?,
        title: row.try_get("title").db()?,
        markdown: row.try_get("markdown").db()?,
        created_at_unix_ms: row.try_get("created_at_unix_ms").db()?,
        confirmed_at_unix_ms: row.try_get("confirmed_at_unix_ms").db()?,
    })
}
