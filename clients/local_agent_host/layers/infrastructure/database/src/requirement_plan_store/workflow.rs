// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

pub(crate) async fn transition_workflow(
    store: &PostgresClientStorage,
    command: &IdempotentCommand,
    transition: &TransitionRequirementWorkflowCommand,
    now: i64,
) -> Result<Value, ClientStorageError> {
    transition
        .validate()
        .map_err(ClientStorageError::InvalidState)?;
    let mut connection = store.acquire_write().await.db()?;
    PostgresClientStorage::begin_write(&mut connection).await?;
    let result = async {
        if let Some(replay) = PostgresClientStorage::replay(&mut connection, command).await? {
            return Ok(replay);
        }
        let (target, allowed_source) = match transition.transition {
            RequirementWorkflowTransition::Planning => ("planning", "pending_draft"),
            RequirementWorkflowTransition::Abandoned => ("abandoned", "pending_draft"),
            RequirementWorkflowTransition::Superseded => ("superseded", "pending_draft"),
        };
        let head = sqlx::query(
            "SELECT source_task_id, source_survey_id, source_run_id FROM local_requirement_workflow_heads \
             WHERE owner_user_id = $1 AND project_resource_id = $2 AND source_conversation_id = $3 \
               AND plan_id = $4 AND plan_revision = $5 AND markdown_sha256 = $6 \
               AND version = $7 AND state = $8",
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
        let source_run_id: String = head.try_get("source_run_id").db()?;
        let updated = sqlx::query(
            "UPDATE local_requirement_workflow_heads SET state = $1, version = version + 1, \
             updated_at_unix_ms = $2 WHERE owner_user_id = $3 AND project_resource_id = $4 \
             AND source_conversation_id = $5 AND plan_id = $6 AND plan_revision = $7 \
             AND markdown_sha256 = $8 AND version = $9 AND state = $10",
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
        if target == "planning" && source_task_id.is_none() {
            resume_main_revision(&mut connection, transition, &source_run_id, now).await?;
        } else if target == "planning" {
            let source_task_id = source_task_id.ok_or_else(|| ClientStorageError::InvalidState(
                "revision has no source task".into()))?;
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
                 WHERE task.task_id = $1 AND graph.owner_user_id = $2",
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
            if input["task_kind"] != "planning" {
                return Err(ClientStorageError::InvalidState("revision requires a planning task".into()));
            }
            let original = get_by_identity(&mut connection, &transition.owner_user_id, &transition.plan_id, transition.expected_revision)
                .await?.ok_or_else(|| ClientStorageError::NotFound(transition.plan_id.clone()))?;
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
                    "markdown": original.markdown,
                    "context_authority": "host_workflow_state_revision"
                }),
            );
            if serde_json::to_vec(&input)?.len() > LOCAL_AGENT_MAX_INPUT_BYTES {
                return Err(ClientStorageError::InvalidState("revision exceeds task context limit".into()));
            }
            let task_updated = sqlx::query(
                "UPDATE local_tasks SET input_json = $1, status = 'ready', terminal_run_id = NULL, active_run_id = NULL, \
                 version = version + 1, updated_at_unix_ms = $2 \
                 WHERE task_id = $3 AND version = $4 AND active_run_id IS NULL \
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
                "UPDATE local_requirement_plans SET lifecycle_status = $1 \
                 WHERE owner_user_id = $2 AND plan_id = $3 AND revision = $4 \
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
        if target == "planning" {
            PostgresClientStorage::insert_event(&mut connection, &uuid::Uuid::new_v4().to_string(),
                &source_run_id, "requirement_plan_revising",
                &json!({"plan_id":transition.plan_id,"revision":transition.expected_revision}), now).await?;
        }
        let value = json!({
            "transitioned": true,
            "state": target,
            "plan_id": transition.plan_id,
            "revision": transition.expected_revision,
            "binding_version": transition.expected_binding_version + 1,
        });
        PostgresClientStorage::record_receipt(&mut connection, command, &value, now).await?;
        Ok(value)
    }
    .await;
    PostgresClientStorage::finish_write(&mut connection, result).await
}

pub(super) async fn is_exact_workflow_revision_run(
    connection: &mut PgConnection,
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
           WHERE head.owner_user_id = $1 AND head.project_resource_id = $2 \
             AND head.source_conversation_id = $3 AND head.source_task_id = $4 \
             AND head.source_survey_id = $5 AND head.state = 'planning' \
             AND head.plan_id = $6 AND head.plan_revision = $7 \
             AND head.markdown_sha256 = $8 AND head.version = $9 \
             AND plan.source_survey_id = $10 AND plan.confirmed_at_unix_ms IS NULL\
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

async fn resume_main_revision(
    connection: &mut PgConnection,
    transition: &TransitionRequirementWorkflowCommand,
    run_id: &str,
    now: i64,
) -> Result<(), ClientStorageError> {
    let plan = get_by_identity(
        connection,
        &transition.owner_user_id,
        &transition.plan_id,
        transition.expected_revision,
    )
    .await?
    .ok_or_else(|| ClientStorageError::NotFound(transition.plan_id.clone()))?;
    let run = PostgresClientStorage::fetch_run_on(connection, run_id)
        .await?
        .ok_or_else(|| ClientStorageError::NotFound(run_id.to_owned()))?;
    if run.profile_key != "main_chat"
        || run.owner_entity_type != "conversation_turn"
        || run.owner_user_id != transition.owner_user_id
        || run.status != LocalAgentRunStatus::WaitingUser
        || plan.source_run_id != run_id
        || !waiting_for_revision(connection, &plan).await?
    {
        return Err(ClientStorageError::Conflict(
            "this turn is not awaiting proposal review".into(),
        ));
    }
    let mut input = run.input.clone();
    input["requirement_plan_binding"] = json!({
        "source_survey_id":plan.source_survey_id,"state":"planning",
        "revision":plan.revision,"plan_id":plan.plan_id,"markdown":plan.markdown,
        "revision_instruction":transition.revision_instruction,
        "context_authority":"host_workflow_state_revision",
    });
    if serde_json::to_vec(&input)?.len() > LOCAL_AGENT_MAX_INPUT_BYTES {
        return Err(ClientStorageError::InvalidState(
            "revision exceeds conversation context limit".into(),
        ));
    }
    let continuation = super::super::run_continuation::for_resume(connection,&run,
        &json!({"type":"resume","reason":"requirement_plan_revision",
            "input":{"revision_instruction":transition.revision_instruction,"expected_revision":plan.revision}})
    ).await?;
    let changed = sqlx::query(
        "UPDATE local_agent_runs SET input_json=$1, continuation_input_json=$2,
        status='continuation_ready',version=version+1,updated_at_unix_ms=$3
        WHERE run_id=$4 AND version=$5 AND status='waiting_user'
          AND EXISTS (SELECT 1 FROM local_conversation_turns WHERE run_id=$4
            AND conversation_id=$6 AND status='running')",
    )
    .bind(input.to_string())
    .bind(continuation.to_string())
    .bind(now)
    .bind(run_id)
    .bind(run.version as i64)
    .bind(&transition.source_conversation_id)
    .execute(connection)
    .await
    .db()?;
    if changed.rows_affected() != 1 {
        return Err(ClientStorageError::Conflict(
            "the original conversation is no longer active".into(),
        ));
    }
    Ok(())
}
