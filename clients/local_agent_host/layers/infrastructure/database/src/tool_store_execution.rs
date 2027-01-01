// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{
    conversation_lifecycle, task_conversation_writeback, task_lifecycle,
    tool_store_record::decode_invocation, ClientStorageError, PgResultExt, PostgresClientStorage,
};
use chatos_local_agent_protocol::{
    completed_task_acceptance_report, task_report_output, LocalAgentToolStatus,
};
use serde_json::{json, Value};
use sqlx::{PgConnection, Row};
use std::io;

pub(super) fn json_encoded_size(value: &Value) -> Result<usize, serde_json::Error> {
    #[derive(Default)]
    struct CountingWriter(usize);

    impl io::Write for CountingWriter {
        fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
            self.0 = self
                .0
                .checked_add(buffer.len())
                .ok_or_else(|| io::Error::other("serialized JSON size overflow"))?;
            Ok(buffer.len())
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    let mut writer = CountingWriter::default();
    serde_json::to_writer(&mut writer, value)?;
    Ok(writer.0)
}

pub(super) async fn recover_expired_on(
    connection: &mut PgConnection,
    owner_user_id: &str,
    now_unix_ms: i64,
) -> Result<u64, ClientStorageError> {
    let rows = sqlx::query(
        "SELECT invocation_id, run_id, batch_id, call_id, side_effecting, version, \
           EXISTS (SELECT 1 FROM local_agent_tool_results saved \
             WHERE saved.invocation_id = local_agent_tool_invocations.invocation_id \
             AND saved.invocation_version = local_agent_tool_invocations.version) AS has_result \
         FROM local_agent_tool_invocations WHERE status = 'running' \
         AND claim_until_unix_ms IS NOT NULL AND claim_until_unix_ms <= $1 \
         AND run_id IN (SELECT run_id FROM local_agent_runs WHERE owner_user_id = $2) \
         ORDER BY invocation_id",
    )
    .bind(now_unix_ms)
    .bind(owner_user_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    for row in &rows {
        let invocation_id: String = row.try_get("invocation_id").db()?;
        let run_id: String = row.try_get("run_id").db()?;
        let batch_id: String = row.try_get("batch_id").db()?;
        let call_id: String = row.try_get("call_id").db()?;
        let side_effecting: bool = row.try_get("side_effecting").db()?;
        let version: i64 = row.try_get("version").db()?;
        let has_result: bool = row.try_get("has_result").db()?;
        let unconfirmed = side_effecting && !has_result;
        if has_result {
            advance_saved_tool_outcome(connection, &invocation_id, version).await?;
        }
        let next_status = if unconfirmed {
            LocalAgentToolStatus::NeedsReview
        } else {
            LocalAgentToolStatus::Pending
        };
        sqlx::query(
            "UPDATE local_agent_tool_invocations SET status = $1, version = version + 1, \
             claim_token = NULL, claim_until_unix_ms = NULL, error_text = $2, \
             updated_at_unix_ms = $3 WHERE invocation_id = $4 AND version = $5 \
             AND status = 'running' AND run_id IN (\
               SELECT run_id FROM local_agent_runs WHERE owner_user_id = $6\
             )",
        )
        .bind(next_status.as_str())
        .bind(unconfirmed.then_some("tool result was unknown when its claim expired"))
        .bind(now_unix_ms)
        .bind(&invocation_id)
        .bind(version)
        .bind(owner_user_id)
        .execute(&mut *connection)
        .await
        .db()?;
        let event_type = if unconfirmed {
            let continuation = tool_batch_continuation(connection, &run_id, &batch_id).await?;
            let outcome = json!({
                "status": "needs_review",
                "reason_code": "tool_execution_interrupted",
                "error": "A side-effecting tool stopped before its result could be confirmed. Review the execution record before retrying."
            });
            let updated = sqlx::query(
                "UPDATE local_agent_runs SET status = 'needs_review', version = version + 1, \
                 continuation_input_json = $1, terminal_outcome_json = COALESCE(terminal_outcome_json, $2), \
                 updated_at_unix_ms = $3 \
                 WHERE run_id = $4 AND status = 'waiting_tool_result'",
            )
            .bind(serde_json::to_string(&continuation)?)
            .bind(serde_json::to_string(&outcome)?)
            .bind(now_unix_ms)
            .bind(&run_id)
            .execute(&mut *connection)
            .await
            .db()?;
            if updated.rows_affected() == 1 {
                reconcile_terminal_run(connection, &run_id, now_unix_ms).await?;
            }
            "tool_claim_expired_needs_review"
        } else {
            "tool_claim_expired_requeued"
        };
        let event_id = format!("tool-recovery:{invocation_id}:{}", version + 1);
        PostgresClientStorage::insert_event(
            connection,
            &event_id,
            &run_id,
            event_type,
            &json!({
                "invocation_id": invocation_id,
                "call_id": call_id,
                "side_effecting": side_effecting,
                "resume_saved_result": has_result
            }),
            now_unix_ms,
        )
        .await
        .db()?;
    }
    Ok(rows.len() as u64)
}

pub(super) async fn advance_saved_tool_outcome(
    connection: &mut PgConnection,
    invocation_id: &str,
    version: i64,
) -> Result<(), ClientStorageError> {
    sqlx::query(
        "UPDATE local_agent_tool_results SET invocation_version = invocation_version + 1 \
         WHERE invocation_id = $1 AND invocation_version = $2",
    )
    .bind(invocation_id)
    .bind(version)
    .execute(connection)
    .await
    .db()?;
    Ok(())
}

async fn reconcile_terminal_run(
    connection: &mut PgConnection,
    run_id: &str,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    let run = PostgresClientStorage::fetch_run_on(connection, run_id)
        .await?
        .ok_or_else(|| ClientStorageError::NotFound(run_id.to_string()))?;
    task_lifecycle::reconcile_task_after_run(connection, &run, now_unix_ms).await?;
    task_conversation_writeback::write_back_terminal_task_run(connection, &run, now_unix_ms)
        .await?;
    conversation_lifecycle::reconcile_conversation_after_run(connection, &run, now_unix_ms).await
}

pub(super) async fn advance_run_after_tool(
    connection: &mut PgConnection,
    run_id: &str,
    batch_id: &str,
    completed_status: LocalAgentToolStatus,
    event_id: &str,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    if completed_status == LocalAgentToolStatus::NeedsReview {
        let continuation = tool_batch_continuation(connection, run_id, batch_id).await?;
        let uncertain = continuation["invocations"]
            .as_array()
            .and_then(|items| items.iter().find(|item| item["status"] == "needs_review"));
        let evidence = uncertain
            .map(|item| chatos_local_agent_protocol::tool_failure_evidence(&item["result"]))
            .unwrap_or_default();
        let error = match evidence["error_code"].as_str() {
            Some("remote_command_result_timeout") => {
                "远程命令到达等待时限，SSH 客户端仍未返回结果。需核实远端执行状态，未自动重放。"
            }
            Some("result_unknown") => {
                "远程操作已中断，无法确认是否生效。需核实目标状态，未自动重放。"
            }
            _ => "工具执行结果未确认，需核实操作是否生效，未自动重放。",
        };
        let outcome = json!({
            "status": "needs_review",
            "reason_code": "tool_result_requires_review",
            "classification": "needs_side_effect_review",
            "error": error,
            "detail": evidence
        });
        let updated = sqlx::query(
            "UPDATE local_agent_runs SET status = 'needs_review', version = version + 1, \
             continuation_input_json = $1, terminal_outcome_json = COALESCE(terminal_outcome_json, $2), \
             updated_at_unix_ms = $3 \
             WHERE run_id = $4 AND status = 'waiting_tool_result'",
        )
        .bind(serde_json::to_string(&continuation)?)
        .bind(serde_json::to_string(&outcome)?)
        .bind(now_unix_ms)
        .bind(run_id)
        .execute(&mut *connection)
        .await
        .db()?;
        if updated.rows_affected() == 1 {
            reconcile_terminal_run(connection, run_id, now_unix_ms).await?;
        }
        return Ok(());
    }
    let remaining: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_agent_tool_invocations WHERE run_id = $1 AND batch_id = $2 \
         AND status IN ('pending','running')",
    )
    .bind(run_id)
    .bind(batch_id)
    .fetch_one(&mut *connection)
    .await
    .db()?;
    if remaining > 0 {
        return Ok(());
    }
    let waiting_prompt = sqlx::query(
        "SELECT invocation_id, call_id, result_json FROM local_agent_tool_invocations \
         WHERE run_id = $1 AND batch_id = $2 AND status = 'succeeded' \
         AND tool_name IN ('ask_user_prompt_key_values','ask_user_prompt_choices',\
                           'ask_user_prompt_mixed_form') \
         ORDER BY invocation_id LIMIT 1",
    )
    .bind(run_id)
    .bind(batch_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    if let Some(prompt_row) = waiting_prompt {
        let invocation_id: String = prompt_row.try_get("invocation_id").db()?;
        let call_id: String = prompt_row.try_get("call_id").db()?;
        let result_json: String = prompt_row.try_get("result_json").db()?;
        let input_json: String =
            sqlx::query_scalar("SELECT input_json FROM local_agent_runs WHERE run_id = $1")
                .bind(run_id)
                .fetch_one(&mut *connection)
                .await
                .db()?;
        let run_input: Value = serde_json::from_str(&input_json)?;
        let result: Value = serde_json::from_str(&result_json)?;
        let mut prompt = result
            .get("prompt")
            .and_then(Value::as_object)
            .cloned()
            .ok_or_else(|| {
                ClientStorageError::InvalidState(
                    "Ask User tool result is missing prompt".to_string(),
                )
            })?;
        prompt.insert("tool_call_id".to_string(), Value::String(call_id));
        let mut payload = json!({
            "prompt": Value::Object(prompt),
            "invocation_id": invocation_id,
            "batch_id": batch_id
        });
        if let Some(object) = payload.as_object_mut() {
            if let Some(conversation_id) = run_input
                .get("conversation_id")
                .or_else(|| run_input.get("source_conversation_id"))
                .and_then(Value::as_str)
            {
                object.insert(
                    "conversation_id".to_string(),
                    Value::String(conversation_id.to_string()),
                );
            }
            if let Some(turn_id) = run_input
                .get("turn_id")
                .or_else(|| run_input.get("source_turn_id"))
                .and_then(Value::as_str)
            {
                object.insert("turn_id".to_string(), Value::String(turn_id.to_string()));
            }
        }
        let updated = sqlx::query(
            "UPDATE local_agent_runs SET status = 'waiting_user', version = version + 1, \
             pending_tool_batch_json = NULL, continuation_input_json = NULL, \
             claim_token = NULL, claim_until_unix_ms = NULL, updated_at_unix_ms = $1 \
             WHERE run_id = $2 AND status = 'waiting_tool_result'",
        )
        .bind(now_unix_ms)
        .bind(run_id)
        .execute(&mut *connection)
        .await
        .db()?;
        if updated.rows_affected() == 1 {
            PostgresClientStorage::insert_event(
                connection,
                event_id,
                run_id,
                "user_input_requested",
                &payload,
                now_unix_ms,
            )
            .await
            .db()?;
        }
        return Ok(());
    }
    let waiting_survey = sqlx::query(
        "SELECT survey.survey_id, survey.project_resource_id \
         FROM local_requirement_surveys survey \
         INNER JOIN local_agent_tool_invocations invocation \
           ON invocation.run_id = survey.source_run_id \
          AND survey.survey_id = ('local-survey-' || invocation.invocation_id) \
         WHERE survey.source_run_id = $1 AND survey.status = 'open' \
           AND invocation.batch_id = $2 \
           AND invocation.tool_name = 'requirement_survey_create' \
           AND invocation.status = 'succeeded' \
           AND payload_field(invocation.result_json, '$.run_state') IS DISTINCT FROM 'continuation_ready' \
         ORDER BY survey.created_at_unix_ms, survey.survey_id LIMIT 1",
    )
    .bind(run_id)
    .bind(batch_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    if let Some(survey) = waiting_survey {
        let survey_id: String = survey.try_get("survey_id").db()?;
        let project_resource_id: String = survey.try_get("project_resource_id").db()?;
        let payload = json!({
            "survey_id": survey_id,
            "project_resource_id": project_resource_id,
            "batch_id": batch_id
        });
        let updated = sqlx::query(
            "UPDATE local_agent_runs SET status = 'waiting_user', version = version + 1, \
             pending_tool_batch_json = NULL, continuation_input_json = NULL, \
             claim_token = NULL, claim_until_unix_ms = NULL, updated_at_unix_ms = $1 \
             WHERE run_id = $2 AND status = 'waiting_tool_result'",
        )
        .bind(now_unix_ms)
        .bind(run_id)
        .execute(&mut *connection)
        .await
        .db()?;
        if updated.rows_affected() == 1 {
            PostgresClientStorage::insert_event(
                connection,
                event_id,
                run_id,
                "requirement_survey_waiting",
                &payload,
                now_unix_ms,
            )
            .await
            .db()?;
            super::requirement_survey_store::write_back_main_chat_survey_status(
                connection,
                &survey_id,
                "open",
                now_unix_ms,
            )
            .await?;
        }
        return Ok(());
    }
    let waiting_plan = sqlx::query(
        "SELECT payload_field(invocation.result_json, '$.plan.source_survey_id') AS survey_id, \
                payload_field(invocation.result_json, '$.plan.revision')::bigint AS revision \
         FROM local_agent_tool_invocations invocation \
         JOIN local_agent_runs run ON run.run_id = invocation.run_id \
         WHERE invocation.run_id = $1 AND invocation.batch_id = $2 \
           AND invocation.tool_name = 'requirement_plan_save' \
           AND invocation.status = 'succeeded' \
           AND run.profile_key = 'main_chat' AND run.owner_entity_type = 'conversation_turn' \
         ORDER BY invocation.created_at_unix_ms, invocation.invocation_id LIMIT 1",
    )
    .bind(run_id)
    .bind(batch_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    if let Some(plan) = waiting_plan {
        let survey_id: String = plan.try_get("survey_id").db()?;
        let revision: i64 = plan.try_get("revision").db()?;
        let updated = sqlx::query(
            "UPDATE local_agent_runs SET status = 'waiting_user', version = version + 1, \
             pending_tool_batch_json = NULL, continuation_input_json = NULL, \
             claim_token = NULL, claim_until_unix_ms = NULL, updated_at_unix_ms = $1 \
             WHERE run_id = $2 AND status = 'waiting_tool_result'",
        )
        .bind(now_unix_ms)
        .bind(run_id)
        .execute(&mut *connection)
        .await
        .db()?;
        if updated.rows_affected() == 1 {
            PostgresClientStorage::insert_event(
                connection,
                event_id,
                run_id,
                "requirement_plan_waiting",
                &json!({
                    "survey_id": survey_id,
                    "revision": revision,
                    "batch_id": batch_id
                }),
                now_unix_ms,
            )
            .await
            .db()?;
            super::requirement_survey_store::write_back_main_chat_survey_status(
                connection,
                &survey_id,
                "plan_waiting",
                now_unix_ms,
            )
            .await?;
        }
        return Ok(());
    }
    let continuation = tool_batch_continuation(connection, run_id, batch_id).await?;
    let reported = if completed_task_acceptance_report(Some(&continuation)).is_some() {
        task_lifecycle::reported_task_outcome(connection, run_id).await?
    } else {
        None
    };
    if let Some(report) = reported {
        let output = task_report_output(&report.report);
        let updated = sqlx::query(
            "UPDATE local_agent_runs SET status = 'succeeded', version = version + 1,
             pending_tool_batch_json = NULL, continuation_input_json = NULL,
             terminal_outcome_json = $1, updated_at_unix_ms = $2
             WHERE run_id = $3 AND status = 'waiting_tool_result'
               AND owner_entity_type = 'task' AND profile_key = 'task_execution'",
        )
        .bind(serde_json::to_string(&output)?)
        .bind(now_unix_ms)
        .bind(run_id)
        .execute(&mut *connection)
        .await
        .db()?;
        if updated.rows_affected() == 1 {
            PostgresClientStorage::insert_event(
                connection, event_id, run_id, "run_succeeded",
                &json!({"status": "succeeded", "batch_id": batch_id, "source": "task_outcome_report"}),
                now_unix_ms,
            )
            .await?;
            reconcile_terminal_run(connection, run_id, now_unix_ms).await?;
            return Ok(());
        }
    }
    let updated = sqlx::query(
        "UPDATE local_agent_runs SET status = 'continuation_ready', version = version + 1, \
         pending_tool_batch_json = NULL, continuation_input_json = $1, updated_at_unix_ms = $2 \
         WHERE run_id = $3 AND status = 'waiting_tool_result'",
    )
    .bind(serde_json::to_string(&continuation)?)
    .bind(now_unix_ms)
    .bind(run_id)
    .execute(&mut *connection)
    .await
    .db()?;
    if updated.rows_affected() == 1 {
        let event_payload = tool_batch_event_payload(&continuation);
        PostgresClientStorage::insert_event(
            connection,
            event_id,
            run_id,
            "tool_batch_completed",
            &event_payload,
            now_unix_ms,
        )
        .await
        .db()?;
    }
    Ok(())
}

pub(super) fn tool_batch_event_payload(continuation: &Value) -> Value {
    let invocations = continuation
        .get("invocations")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|invocation| {
            let record = invocation.as_object()?;
            let tool_name = record.get("tool_name")?.as_str()?;
            let mut summary = serde_json::Map::new();
            for key in [
                "invocation_id",
                "call_id",
                "tool_name",
                "execution_route",
                "status",
                "error",
            ] {
                if let Some(value) = record.get(key) {
                    summary.insert(key.to_string(), value.clone());
                }
            }
            if tool_name == "task_run_process_record_process" {
                if let Some(arguments) = record.get("arguments") {
                    summary.insert("arguments".to_string(), arguments.clone());
                }
            }
            if let Some(result) = record.get("result").filter(|value| !value.is_null()) {
                if let Ok(size) = json_encoded_size(result) {
                    summary.insert("result_size_bytes".to_string(), json!(size));
                }
                if tool_name == "process_wait"
                    && record.get("execution_route").and_then(Value::as_str) == Some("platform")
                    && record.get("status").and_then(Value::as_str) == Some("succeeded")
                    && result.get("busy").and_then(Value::as_bool) == Some(true)
                {
                    if let Some(reason @ ("checkpoint" | "inspection_requested")) =
                        result.get("wait_status").and_then(Value::as_str)
                    {
                        summary.insert("terminal_inspection".to_string(), json!(reason));
                    }
                }
            }
            Some(Value::Object(summary))
        })
        .collect::<Vec<_>>();
    json!({
        "type": "tool_results_summary",
        "batch_id": continuation.get("batch_id"),
        "invocations": invocations,
    })
}

pub(super) async fn tool_batch_continuation(
    connection: &mut PgConnection,
    run_id: &str,
    batch_id: &str,
) -> Result<Value, ClientStorageError> {
    let rows = sqlx::query(
        "SELECT invocation_id, run_id, batch_id, call_id, tool_name, execution_route, arguments_json, \
         side_effecting, requires_approval, approval_status, approval_decided_by, \
         approval_reason, approval_decided_at_unix_ms, status, result_json, error_text, version, claim_token, \
         claim_until_unix_ms, created_at_unix_ms, updated_at_unix_ms \
         FROM local_agent_tool_invocations WHERE run_id = $1 AND batch_id = $2 \
         ORDER BY invocation_id",
    )
    .bind(run_id)
    .bind(batch_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    let invocations = rows
        .into_iter()
        .map(decode_invocation)
        .collect::<Result<Vec<_>, _>>()?;
    Ok(json!({
        "type": "tool_results",
        "batch_id": batch_id,
        "invocations": invocations
    }))
}

#[cfg(test)]
mod event_payload_tests {
    use super::*;

    #[test]
    fn batch_events_exclude_results_and_unrelated_arguments() {
        let payload = tool_batch_event_payload(&json!({
            "type": "tool_results",
            "batch_id": "batch-1",
            "invocations": [
                {
                    "invocation_id": "invocation-1",
                    "call_id": "call-1",
                    "tool_name": "browser_login",
                    "execution_route": "platform",
                    "arguments": {"password": "must-not-enter-events"},
                    "status": "succeeded",
                    "result": {"content": "large result"}
                },
                {
                    "invocation_id": "invocation-2",
                    "call_id": "call-2",
                    "tool_name": "task_run_process_record_process",
                    "execution_route": "platform",
                    "arguments": {"operation": "append", "content": "checked tests"},
                    "status": "succeeded",
                    "result": {"ok": true}
                },
                {
                    "invocation_id": "invocation-3",
                    "call_id": "call-3",
                    "tool_name": "process_wait",
                    "execution_route": "platform",
                    "status": "succeeded",
                    "arguments": {"terminal_id": "terminal-1"},
                    "result": {"wait_status":"checkpoint", "busy":true, "output":"keep out of events"}
                }
            ]
        }));
        let invocations = payload["invocations"].as_array().expect("summaries");
        assert!(invocations[0].get("result").is_none());
        assert!(invocations[0].get("arguments").is_none());
        assert_eq!(invocations[0]["result_size_bytes"], 26);
        assert_eq!(invocations[1]["arguments"]["operation"], "append");
        assert_eq!(invocations[2]["terminal_inspection"], "checkpoint");
        assert!(invocations[2].get("result").is_none());
        assert!(invocations[2].get("arguments").is_none());
    }
}
