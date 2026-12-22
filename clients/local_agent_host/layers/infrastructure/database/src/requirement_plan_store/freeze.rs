// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

/// Read and freeze in the graph-creation transaction. Model input cannot supply
/// or change confirmation, body, provenance or the selected revision.
pub(crate) async fn freeze_for_graph(
    connection: &mut PgConnection,
    graph: &mut CreateTaskGraphCommand,
    now: i64,
) -> Result<(), ClientStorageError> {
    reject_unbound_snapshot(graph)?;
    let mut tasks_by_plan = BTreeMap::<_, Vec<_>>::new();
    for task in &mut graph.tasks {
        let Some(reference) = task
            .input
            .get("confirmed_plan_ref")
            .filter(|value| !value.is_null())
        else {
            continue;
        };
        let (Some(plan_id), Some(revision)) = (
            reference["plan_id"].as_str(),
            reference["revision"].as_u64(),
        ) else {
            return Err(ClientStorageError::InvalidState(
                "a confirmed plan reference requires a plan ID and revision".into(),
            ));
        };
        tasks_by_plan
            .entry((plan_id.to_owned(), revision))
            .or_default()
            .push(task);
    }
    if tasks_by_plan.is_empty() {
        return Ok(());
    }
    if graph.source_entity_type != "conversation_turn" {
        return Err(ClientStorageError::InvalidState(
            "a confirmed plan reference requires its source conversation".into(),
        ));
    }
    let row = sqlx::query(
        "SELECT c.conversation_id, t.run_id,
                CASE WHEN c.resource_kind = 'project' THEN c.resource_id
                     ELSE 'conversation:' || c.conversation_id END AS plan_scope_id
         FROM local_conversation_turns t
         JOIN local_conversations c ON c.conversation_id = t.conversation_id
         WHERE t.turn_id = $1 AND c.owner_user_id = $2",
    )
    .bind(&graph.source_entity_id)
    .bind(&graph.owner_user_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    let row = row.ok_or_else(|| {
        ClientStorageError::InvalidState(
            "a confirmed plan reference requires its source conversation".into(),
        )
    })?;
    let source_run_id: String = row.try_get("run_id").db()?;
    let plan_scope_id: String = row.try_get("plan_scope_id").db()?;
    let source_conversation_id: String = row.try_get("conversation_id").db()?;
    for ((plan_id, revision), tasks) in tasks_by_plan {
        let plan = get_by_identity(connection, &graph.owner_user_id, &plan_id, revision)
            .await?
            .filter(|plan| plan.source_conversation_id == source_conversation_id
                && plan.project_resource_id == plan_scope_id)
            .ok_or_else(|| ClientStorageError::Conflict(
                "the requested plan revision is unavailable in the source conversation or project".into(),
            ))?;
        let confirmed_at = plan.confirmed_at_unix_ms.ok_or_else(|| {
            ClientStorageError::Conflict(
                "the requested plan revision has not been confirmed".into(),
            )
        })?;
        freeze_plan_for_tasks(
            connection,
            &graph.graph_id,
            &source_run_id,
            &plan,
            confirmed_at,
            tasks,
            now,
        )
        .await?;
    }
    Ok(())
}

async fn freeze_plan_for_tasks(
    connection: &mut PgConnection,
    graph_id: &str,
    source_run_id: &str,
    plan: &LocalRequirementPlan,
    confirmed_at: i64,
    tasks: Vec<&mut LocalTaskSpec>,
    now: i64,
) -> Result<(), ClientStorageError> {
    let hash = format!("{:x}", Sha256::digest(plan.markdown.as_bytes()));
    let workflow_source_task_id = sqlx::query_scalar::<_, Option<String>>(
        "SELECT source_task_id FROM local_requirement_workflow_heads \
         WHERE owner_user_id = $1 AND project_resource_id = $2 \
           AND source_conversation_id = $3 AND plan_id = $4 AND plan_revision = $5 \
           AND state IN ('confirmed_ready', 'consumed')",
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
    let snapshot = serde_json::to_value(plan)?;
    for task in tasks {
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
        "UPDATE local_requirement_plans SET consumed_at_unix_ms = COALESCE(consumed_at_unix_ms, $1) \
         WHERE owner_user_id = $2 AND plan_id = $3 AND revision = $4",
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
    sqlx::query(
        "UPDATE local_requirement_workflow_heads \
         SET state = 'consumed', version = version + 1, updated_at_unix_ms = $1 \
         WHERE owner_user_id = $2 AND project_resource_id = $3 \
           AND source_conversation_id = $4 AND plan_id = $5 AND plan_revision = $6 \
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
    sqlx::query(
        "INSERT INTO local_plan_execution_bindings(\
        graph_id, owner_user_id, source_run_id, plan_id, revision, confirmed_at_unix_ms, \
        markdown_sha256, created_at_unix_ms) VALUES($1, $2, $3, $4, $5, $6, $7, $8)",
    )
    .bind(graph_id)
    .bind(&plan.owner_user_id)
    .bind(source_run_id)
    .bind(&plan.plan_id)
    .bind(plan.revision as i64)
    .bind(confirmed_at)
    .bind(&hash)
    .bind(now)
    .execute(&mut *connection)
    .await
    .db()?;
    Ok(())
}

pub(super) struct VerifiedWorkflowTaskEvidence {
    pub(super) value: Value,
    text: String,
}

pub(super) async fn verified_workflow_task_evidence(
    connection: &mut PgConnection,
    task_id: &str,
) -> Result<Option<VerifiedWorkflowTaskEvidence>, ClientStorageError> {
    let row = sqlx::query(
        "SELECT task.task_id, task.title, task.input_json, run.run_id, \
                run.terminal_outcome_json \
         FROM local_tasks task \
         LEFT JOIN local_agent_runs run ON run.run_id = task.terminal_run_id \
           AND run.status = 'succeeded' \
         WHERE task.task_id = $1 AND task.status = 'succeeded'",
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
    let result_summary = super::super::task_callback_display::full_delivery_detail(&outcome, false)
        .map(|detail| super::super::task_callback_display::truncate_chars(&detail, 420))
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
