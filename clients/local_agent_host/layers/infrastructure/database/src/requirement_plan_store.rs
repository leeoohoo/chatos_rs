// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, IdempotentCommand, PgResultExt, PostgresClientStorage};
use chatos_local_agent_protocol::{
    ConfirmRequirementPlanCommand, CreateTaskGraphCommand, LocalAgentRunRecord,
    LocalAgentRunStatus, LocalRequirementPlan, LocalTaskSpec, RequirementWorkflowTransition,
    SaveRequirementPlanCommand, TransitionRequirementWorkflowCommand, LOCAL_AGENT_MAX_INPUT_BYTES,
};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use sqlx::{postgres::PgRow, PgConnection, Row};
use std::collections::BTreeMap;

mod confirmation;
mod freeze;
mod workflow;

pub(super) use confirmation::confirm;
use confirmation::write_back_task_plan_review;
pub(super) use freeze::freeze_for_graph;
use freeze::verified_workflow_task_evidence;
use workflow::is_exact_workflow_revision_run;
pub(super) use workflow::transition_workflow;

const SELECT: &str = "SELECT owner_user_id, plan_id, revision, project_resource_id, \
    source_conversation_id, source_survey_id, source_run_id, title, markdown, \
    created_at_unix_ms, confirmed_at_unix_ms, consumed_at_unix_ms \
    FROM local_requirement_plans";

pub(super) async fn get(
    connection: &mut PgConnection,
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
        "{SELECT} WHERE owner_user_id = $1 AND plan_id = (\
           SELECT plan_id FROM local_plan_evidence \
           WHERE owner_user_id = $2 AND survey_id = $3\
         ) AND ($4 IS NULL OR revision = $5) ORDER BY revision DESC LIMIT 1"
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
    connection: &mut PgConnection,
    owner: &str,
    scope_id: &str,
    conversation_id: &str,
) -> Result<Option<LocalRequirementPlan>, ClientStorageError> {
    let query = format!(
        "{SELECT} WHERE owner_user_id = $1 \
          AND project_resource_id = $2 AND source_conversation_id = $3 \
          AND confirmed_at_unix_ms IS NOT NULL \
          AND EXISTS (SELECT 1 FROM local_requirement_workflow_heads head \
            WHERE head.owner_user_id = local_requirement_plans.owner_user_id \
              AND head.project_resource_id = local_requirement_plans.project_resource_id \
              AND head.source_conversation_id = local_requirement_plans.source_conversation_id \
              AND head.plan_id = local_requirement_plans.plan_id \
              AND head.plan_revision = local_requirement_plans.revision \
              AND head.state IN ('confirmed_ready', 'consumed')) LIMIT 1"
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

pub(super) async fn recent_confirmed_plan_refs(
    connection: &mut PgConnection,
    owner: &str,
    scope_id: &str,
    conversation_id: &str,
    message: &str,
) -> Result<Vec<Value>, ClientStorageError> {
    // Citations are user input. Resolve them against this conversation's confirmed
    // revisions only. A citation supplies context, never authority to run a task.
    let mut references = Vec::new();
    for citation in message.split("[Plan v").skip(1).take(8) {
        let Some((label, _)) = citation.split_once(']') else {
            continue;
        };
        let Some((version, id)) = label.split_once(" · ") else {
            continue;
        };
        let Ok(revision) = version.parse::<i64>() else {
            continue;
        };
        if revision < 1 || id.is_empty() || id.len() > 1024 || id.contains(['\n', '\r', '\0']) {
            continue;
        }
        if references
            .iter()
            .any(|r: &Value| r["plan_id"] == id && r["revision"] == revision)
        {
            continue;
        }
        let title = sqlx::query_scalar::<_,String>(
            "SELECT title FROM local_requirement_plans WHERE owner_user_id=$1 AND project_resource_id=$2
             AND source_conversation_id=$3 AND plan_id=$4 AND revision=$5 AND confirmed_at_unix_ms IS NOT NULL"
        ).bind(owner).bind(scope_id).bind(conversation_id).bind(id).bind(revision)
            .fetch_optional(&mut *connection).await.db()?;
        if let Some(title) = title {
            references.push(
                json!({"plan_id":id,"revision":revision,"title":title,"cited_in_message":true}),
            );
        }
    }
    let plans = sqlx::query_as::<_, (String, i64, String)>(
        "SELECT plan_id, revision, title FROM local_requirement_plans \
         WHERE owner_user_id = $1 AND project_resource_id = $2 AND source_conversation_id = $3 \
           AND confirmed_at_unix_ms IS NOT NULL \
         ORDER BY confirmed_at_unix_ms DESC, plan_id, revision DESC LIMIT 20",
    )
    .bind(owner)
    .bind(scope_id)
    .bind(conversation_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    for (plan_id, revision, title) in plans {
        if references
            .iter()
            .all(|r| r["plan_id"] != plan_id || r["revision"] != revision)
        {
            references.push(json!({"plan_id":plan_id,"revision":revision,"title":title}));
        }
    }
    references.truncate(20);
    Ok(references)
}

/// Returns the current workflow state for planning and review. A reference to
/// a confirmed plan is validated independently against its stored revision.
pub(super) async fn latest_workflow_binding_for_scope(
    connection: &mut PgConnection,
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
         WHERE head.owner_user_id = $1 AND head.project_resource_id = $2 \
           AND head.source_conversation_id = $3 LIMIT 1",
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
    connection: &mut PgConnection,
    task_id: &str,
    now: i64,
) -> Result<(), ClientStorageError> {
    sqlx::query(
        "UPDATE local_requirement_workflow_heads AS head
         SET state = 'abandoned', version = version + 1, updated_at_unix_ms = $1
         WHERE head.state = 'planning' AND head.source_task_id = $2
           AND EXISTS (
               SELECT 1::bigint FROM local_tasks task JOIN local_task_graphs graph USING (graph_id)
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
    connection: &mut PgConnection,
    owner: &str,
    scope: &str,
    conversation: &str,
    now: i64,
) -> Result<(), ClientStorageError> {
    let task_id: Option<String> = sqlx::query_scalar(
        "SELECT source_task_id FROM local_requirement_workflow_heads
         WHERE owner_user_id = $1 AND project_resource_id = $2 AND source_conversation_id = $3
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
    store: &PostgresClientStorage,
    command: &IdempotentCommand,
    save: &SaveRequirementPlanCommand,
    now: i64,
) -> Result<LocalRequirementPlan, ClientStorageError> {
    save.validate().map_err(ClientStorageError::InvalidState)?;
    let mut connection = store.acquire_write().await.db()?;
    PostgresClientStorage::begin_write(&mut connection).await?;
    let result = async {
        if let Some(replay) = PostgresClientStorage::replay(&mut connection, command).await? { return Ok(replay); }
        let run = PostgresClientStorage::fetch_run_on(&mut connection, &save.source_run_id).await?
            .ok_or_else(|| ClientStorageError::NotFound(save.source_run_id.clone()))?;
        if run.owner_user_id != save.owner_user_id { return Err(ClientStorageError::NotFound(save.source_run_id.clone())); }
        ensure_direct_plan_review_survey(&mut connection, save, &run, now).await?;
        let survey = sqlx::query("SELECT project_resource_id, source_conversation_id, source_run_id, source_task_id, title \
            FROM local_requirement_surveys WHERE owner_user_id = $1 AND survey_id = $2 AND status = 'resolved'")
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
                    ON c.conversation_id = t.conversation_id WHERE t.run_id = $1 AND t.turn_id = $2 AND c.owner_user_id = $3 \
                    AND CASE WHEN c.resource_kind = 'project' THEN c.resource_id \
                             ELSE 'conversation:' || c.conversation_id END = $4")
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
                    ON c.conversation_id = t.conversation_id WHERE t.run_id = $1 AND t.turn_id = $2 AND c.owner_user_id = $3 \
                    AND c.conversation_id = $4 AND c.resource_kind IS NULL")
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
            source_run_id: run.run_id.clone(), title: survey.try_get("title").db()?,
            markdown: save.markdown.trim().to_owned(), created_at_unix_ms: now, confirmed_at_unix_ms: None,
        };
        if let Some(previous) = current.as_ref() {
            sqlx::query("UPDATE local_requirement_plans SET lifecycle_status = 'superseded' \
                WHERE owner_user_id = $1 AND plan_id = $2 AND revision <= $3")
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
        PostgresClientStorage::insert_event(&mut connection, &uuid::Uuid::new_v4().to_string(), &plan.source_run_id,
            "requirement_plan_saved", &json!({"survey_id": plan.source_survey_id, "revision": plan.revision}), now).await?;
        if run.owner_entity_type == "task" {
            if let Some((_, turn_id, _)) = find_plan_coordinator(&mut connection, &plan, &run).await? {
                write_back_task_plan_review(&mut connection, &plan, &turn_id, now).await?;
            }
        }
        PostgresClientStorage::record_receipt(&mut connection, command, &plan, now).await?;
        Ok(plan)
    }.await;
    PostgresClientStorage::finish_write(&mut connection, result).await
}

async fn waiting_for_revision(
    connection: &mut PgConnection,
    plan: &LocalRequirementPlan,
) -> Result<bool, ClientStorageError> {
    sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM local_agent_events
        WHERE run_id = $1 AND event_type = 'requirement_plan_waiting'
          AND payload_field(payload_json, '$.survey_id') = $2
          AND payload_field(payload_json, '$.revision') = $3)",
    )
    .bind(&plan.source_run_id)
    .bind(&plan.source_survey_id)
    .bind(plan.revision.to_string())
    .fetch_one(connection)
    .await
    .db()
}

async fn ensure_direct_plan_review_survey(
    connection: &mut PgConnection,
    save: &SaveRequirementPlanCommand,
    run: &LocalAgentRunRecord,
    now: i64,
) -> Result<(), ClientStorageError> {
    if save.survey_id != format!("plan-review:{}", run.run_id) {
        return Ok(());
    }
    let exists: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM local_requirement_surveys \
         WHERE owner_user_id = $1 AND survey_id = $2)",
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
    {
        return Err(ClientStorageError::InvalidState(
            "direct plan publishing requires a planning Task".into(),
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
         WHERE task.task_id = $1 AND graph.owner_user_id = $2 \
           AND conversation.owner_user_id = $3",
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
         VALUES($1, $2, $3, $4, $5, $6, $7, $8, '[]', '{}', 'resolved', 1, $9, $10, $11)",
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

async fn find_plan_coordinator(
    connection: &mut PgConnection,
    plan: &LocalRequirementPlan,
    source: &LocalAgentRunRecord,
) -> Result<Option<(LocalAgentRunRecord, String, String)>, ClientStorageError> {
    let row = match source.owner_entity_type.as_str() {
        "conversation_turn" => sqlx::query(
            "SELECT turn.run_id, turn.turn_id, turn.conversation_id \
             FROM local_conversation_turns turn \
             JOIN local_conversations conversation \
               ON conversation.conversation_id = turn.conversation_id \
             WHERE turn.turn_id = $1 AND turn.run_id = $2 \
               AND conversation.owner_user_id = $3",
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
             WHERE task.task_id = $1 AND graph.owner_user_id = $2",
        )
        .bind(&source.owner_entity_id)
        .bind(&plan.owner_user_id)
        .fetch_optional(&mut *connection)
        .await
        .db()?,
        _ => None,
    };
    let Some(row) = row else { return Ok(None) };
    let run_id: String = row.try_get("run_id").db()?;
    let turn_id: String = row.try_get("turn_id").db()?;
    let conversation_id: String = row.try_get("conversation_id").db()?;
    if conversation_id != plan.source_conversation_id {
        return Err(ClientStorageError::InvalidState(
            "requirement plan coordinator belongs to another conversation".into(),
        ));
    }
    let run = PostgresClientStorage::fetch_run_on(connection, &run_id)
        .await?
        .ok_or_else(|| ClientStorageError::NotFound(run_id.clone()))?;
    if run.owner_user_id != plan.owner_user_id {
        return Err(ClientStorageError::InvalidState(
            "requirement plan coordinator belongs to another owner".into(),
        ));
    }
    Ok(Some((run, turn_id, conversation_id)))
}

/// Associate additional survey answers with a plan that the Run explicitly saved.
pub(super) async fn link_survey_evidence_for_saved_plan(
    connection: &mut PgConnection,
    run: &LocalAgentRunRecord,
    now: i64,
) -> Result<(), ClientStorageError> {
    if run.status != LocalAgentRunStatus::Succeeded {
        return Ok(());
    }
    let Some(plan) = canonical_for_source_run(connection, &run.owner_user_id, &run.run_id).await?
    else {
        return Ok(());
    };
    let survey_ids: Vec<String> = sqlx::query_scalar(
        "SELECT survey_id FROM local_requirement_surveys
         WHERE owner_user_id = $1 AND source_run_id = $2 AND status = 'resolved'",
    )
    .bind(&run.owner_user_id)
    .bind(&run.run_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    for survey_id in survey_ids {
        attach_evidence(
            connection,
            &run.owner_user_id,
            &survey_id,
            &plan.plan_id,
            &plan.plan_id,
            now,
        )
        .await?;
    }
    Ok(())
}

async fn insert(
    connection: &mut PgConnection,
    plan: &LocalRequirementPlan,
) -> Result<(), ClientStorageError> {
    let hash = format!("{:x}", Sha256::digest(plan.markdown.as_bytes()));
    sqlx::query("INSERT INTO local_requirement_plans(owner_user_id, plan_id, revision, project_resource_id, \
        source_conversation_id, source_survey_id, source_run_id, title, markdown, created_at_unix_ms, confirmed_at_unix_ms, \
        workflow_id, lifecycle_status, markdown_sha256) \
        VALUES($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, NULL, $11, 'draft', $12)")
        .bind(&plan.owner_user_id).bind(&plan.plan_id).bind(plan.revision as i64).bind(&plan.project_resource_id)
        .bind(&plan.source_conversation_id).bind(&plan.source_survey_id).bind(&plan.source_run_id).bind(&plan.title)
        .bind(&plan.markdown).bind(plan.created_at_unix_ms).bind(&plan.plan_id).bind(&hash)
        .execute(&mut *connection).await.db()?;
    sqlx::query(
        "INSERT INTO local_requirement_workflow_heads(\
           owner_user_id, project_resource_id, source_conversation_id, workflow_id, \
           plan_id, plan_revision, markdown_sha256, source_task_id, source_run_id, \
           source_survey_id, state, version, updated_at_unix_ms) \
         VALUES($1, $2, $3, $4, $5, $6, $7, (\
           SELECT source_task_id FROM local_requirement_surveys \
           WHERE owner_user_id = $8 AND survey_id = $9 \
         ), $10, $11, 'pending_draft', 1, $12) \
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

async fn attach_evidence(
    connection: &mut PgConnection,
    owner: &str,
    survey_id: &str,
    plan_id: &str,
    workflow_id: &str,
    now: i64,
) -> Result<(), ClientStorageError> {
    sqlx::query(
        "INSERT INTO local_plan_evidence(\
        owner_user_id, survey_id, plan_id, workflow_id, created_at_unix_ms) \
        VALUES($1, $2, $3, $4, $5) ON CONFLICT(owner_user_id, survey_id) DO UPDATE SET \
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
    connection: &mut PgConnection,
    owner: &str,
    plan_id: &str,
    revision: u64,
) -> Result<Option<LocalRequirementPlan>, ClientStorageError> {
    let revision = i64::try_from(revision)
        .map_err(|_| ClientStorageError::InvalidState("plan revision overflow".into()))?;
    let query = format!("{SELECT} WHERE owner_user_id = $1 AND plan_id = $2 AND revision = $3");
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
    connection: &mut PgConnection,
    owner: &str,
    source_run_id: &str,
) -> Result<Option<LocalRequirementPlan>, ClientStorageError> {
    let query = format!(
        "{SELECT} WHERE owner_user_id = $1 AND plan_id = (\
           SELECT evidence.plan_id FROM local_plan_evidence evidence \
           JOIN local_requirement_surveys survey \
             ON survey.owner_user_id = evidence.owner_user_id \
            AND survey.survey_id = evidence.survey_id \
           WHERE evidence.owner_user_id = $2 AND survey.source_run_id = $3 \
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

fn decode(row: &PgRow) -> Result<LocalRequirementPlan, ClientStorageError> {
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
