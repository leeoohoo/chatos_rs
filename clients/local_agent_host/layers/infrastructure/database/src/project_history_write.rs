// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chatos_local_agent_protocol::{bound_history_project, LocalAgentRunRecord};
use serde_json::{json, Value};
use sqlx::{PgConnection, Row};

use super::{
    conversation_commands::project_conversation_message_to_memory, ClientStorageError, PgResultExt,
    PostgresClientStorage,
};

pub(super) fn is_ask_user_tool(tool: &str) -> bool {
    matches!(
        tool,
        "ask_user_prompt_key_values" | "ask_user_prompt_choices" | "ask_user_prompt_mixed_form"
    )
}

pub(super) async fn write_question(
    connection: &mut PgConnection,
    run: &LocalAgentRunRecord,
    invocation_id: &str,
    result: &Value,
    created_at: i64,
) -> Result<(), ClientStorageError> {
    if let Some(prompt) = result
        .get("prompt")
        .filter(|_| result["waiting_for_user"] == true)
    {
        write_message(
            connection,
            run,
            invocation_id,
            "assistant",
            question_text(prompt),
            created_at,
        )
        .await?;
    }
    Ok(())
}

pub(super) async fn write_reply_on_resume(
    connection: &mut PgConnection,
    run: &LocalAgentRunRecord,
    requested: &Value,
    created_at: i64,
) -> Result<(), ClientStorageError> {
    if !is_project_task(run)
        || requested["reason"] != "ask_user_submitted"
        || requested["input"]["source"] != "ask_user"
    {
        return Ok(());
    }
    let Some(call_id) = requested["input"]["tool_call_id"].as_str() else {
        return Ok(());
    };
    let row: Option<(String, String)> = sqlx::query_as("SELECT invocation_id, result_json FROM local_agent_tool_invocations
        WHERE run_id = $1 AND call_id = $2 AND tool_name IN ('ask_user_prompt_key_values','ask_user_prompt_choices','ask_user_prompt_mixed_form')
          AND status = 'succeeded' AND payload_field(result_json, '$.waiting_for_user') IN ('true','1')")
        .bind(&run.run_id).bind(call_id).fetch_optional(&mut *connection).await.db()?;
    if let Some((invocation_id, result)) = row {
        let result: Value = serde_json::from_str(&result)?;
        write_message(
            connection,
            run,
            &invocation_id,
            "user",
            reply_text(&result["prompt"], &requested["input"]),
            created_at,
        )
        .await?;
    }
    Ok(())
}

/// Legacy Tasks already persisted the forms and completed replies in PostgreSQL. Publish them using
/// the same stable message IDs as live execution, without indexing arbitrary tool data.
pub(super) async fn backfill_ask_user(
    connection: &mut PgConnection,
    owner_user_id: &str,
    source_id: &str,
) -> Result<(), ClientStorageError> {
    let completed: bool = sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM local_project_history_backfill WHERE owner_user_id = $1 AND source_id = $2)")
        .bind(owner_user_id).bind(source_id).fetch_one(&mut *connection).await.db()?;
    if completed {
        return Ok(());
    }
    let rows = sqlx::query("SELECT i.invocation_id, i.run_id, i.call_id, i.result_json, i.updated_at_unix_ms
         FROM local_agent_tool_invocations i JOIN local_agent_runs r ON r.run_id = i.run_id
         WHERE r.owner_user_id = $1 AND r.profile_key = 'task_execution'
           AND payload_kind(r.input_json, '$.project_id') = 'string'
           AND i.tool_name IN ('ask_user_prompt_key_values','ask_user_prompt_choices','ask_user_prompt_mixed_form')
           AND i.status = 'succeeded' AND payload_field(i.result_json, '$.waiting_for_user') IN ('true','1')")
        .bind(owner_user_id).fetch_all(&mut *connection).await.db()?;
    for row in rows {
        let run_id: String = row.try_get("run_id").db()?;
        let Some(run) = PostgresClientStorage::fetch_run_on(connection, &run_id).await? else {
            continue;
        };
        let invocation_id: String = row.try_get("invocation_id").db()?;
        let call_id: String = row.try_get("call_id").db()?;
        let result: Value = serde_json::from_str(row.try_get("result_json").db()?)?;
        write_question(
            connection,
            &run,
            &invocation_id,
            &result,
            row.try_get("updated_at_unix_ms").db()?,
        )
        .await?;
        let answer: Option<(i64, String)> = sqlx::query_as("SELECT e.created_at_unix_ms, payload_field(item.value, '$.result')
             FROM local_agent_events e CROSS JOIN payload_items(e.payload_json, '$.invocations') item
             WHERE e.run_id = $1 AND e.event_type = 'run_resumed' AND payload_field(item.value, '$.call_id') = $2
               AND payload_field(item.value, '$.result.status') = 'ok'
             ORDER BY e.cursor LIMIT 1")
            .bind(run_id).bind(call_id).fetch_optional(&mut *connection).await.db()?;
        if let Some((created_at, answer)) = answer {
            let answer: Value = serde_json::from_str(&answer)?;
            write_message(
                connection,
                &run,
                &invocation_id,
                "user",
                reply_text(&result["prompt"], &answer),
                created_at,
            )
            .await?;
        }
    }
    sqlx::query(
        "INSERT INTO local_project_history_backfill(owner_user_id, source_id) VALUES ($1, $2)",
    )
    .bind(owner_user_id)
    .bind(source_id)
    .execute(connection)
    .await
    .db()?;
    Ok(())
}

fn is_project_task(run: &LocalAgentRunRecord) -> bool {
    run.profile_key == "task_execution" && bound_history_project(&run.input).is_some()
}

async fn write_message(
    connection: &mut PgConnection,
    run: &LocalAgentRunRecord,
    invocation_id: &str,
    role: &str,
    content: String,
    created_at: i64,
) -> Result<(), ClientStorageError> {
    if !is_project_task(run) || content.is_empty() {
        return Ok(());
    }
    let conversation_id = run.input["source_conversation_id"]
        .as_str()
        .or_else(|| run.input["conversation_id"].as_str())
        .unwrap_or_default();
    project_conversation_message_to_memory(
        connection,
        run,
        conversation_id,
        &run.run_id,
        &format!("project-history-ask:{invocation_id}:{role}"),
        role,
        &Value::String(content),
        &json!({"project_history_kind":"ask_user"}),
        &[],
        "project_history_ask_user",
        false,
        false,
        created_at,
    )
    .await
}

fn question_text(prompt: &Value) -> String {
    let payload = &prompt["payload"];
    let mut lines: Vec<_> = [text(&prompt["title"]), text(&prompt["message"])]
        .into_iter()
        .flatten()
        .collect();
    for field in entries(&payload["fields"]).filter(|field| safe_field(field)) {
        lines.extend(
            [text(&field["label"]), text(&field["description"])]
                .into_iter()
                .flatten(),
        );
    }
    lines
        .extend(entries(&payload["choice"]["options"]).filter_map(|option| text(&option["label"])));
    lines.join("\n")
}

fn reply_text(prompt: &Value, answer: &Value) -> String {
    let payload = &prompt["payload"];
    let mut lines = Vec::new();
    for field in entries(&payload["fields"]).filter(|field| safe_field(field)) {
        let Some(key) = text(&field["key"]) else {
            continue;
        };
        if let Some(value) = text(&answer["values"][key]) {
            lines.push(format!("{}: {value}", text(&field["label"]).unwrap_or(key)));
        }
    }
    let selected = &answer["selection"];
    for option in entries(&payload["choice"]["options"]) {
        let Some(value) = text(&option["value"]) else {
            continue;
        };
        if text(selected) == Some(value)
            || entries(selected).any(|entry| text(entry) == Some(value))
        {
            let label = text(&option["label"]).unwrap_or(value);
            if label == value {
                lines.push(label.to_owned());
            } else {
                lines.push(format!("{label} ({value})"));
            }
        }
    }
    lines.join("\n")
}

fn entries(value: &Value) -> impl Iterator<Item = &Value> {
    value.as_array().into_iter().flatten()
}

fn text(value: &Value) -> Option<&str> {
    value
        .as_str()
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

fn safe_field(field: &Value) -> bool {
    field["secret"].as_bool() == Some(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replies_index_only_known_non_secret_fields_and_choices() {
        let prompt = json!({"payload": {"fields": [
            {"key":"directory","label":"导出目录","secret":false},
            {"key":"password","label":"密码","secret":true}
        ],"choice":{"options":[{"label":"报告","value":"report"}]}}});
        let answer = json!({"values":{"directory":"reports/weekly/","password":"hidden","other":"ignored"},"selection":"report"});
        assert_eq!(
            reply_text(&prompt, &answer),
            "导出目录: reports/weekly/\n报告 (report)"
        );
    }
}
