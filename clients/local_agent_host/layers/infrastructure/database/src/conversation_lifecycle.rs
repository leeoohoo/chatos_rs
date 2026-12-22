// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{conversation_store::next_message_ordinal, ClientStorageError, PgResultExt};
use chatos_local_agent_protocol::{LocalAgentRunRecord, LocalAgentRunStatus};
use serde_json::json;
use sqlx::{PgConnection, Row};

pub(super) async fn reconcile_conversation_after_run(
    connection: &mut PgConnection,
    run: &LocalAgentRunRecord,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    if run.owner_entity_type != "conversation_turn"
        || (!run.status.is_terminal() && run.status != LocalAgentRunStatus::NeedsReview)
    {
        return Ok(());
    }
    let row = sqlx::query(
        "SELECT turn_id, conversation_id FROM local_conversation_turns WHERE run_id = $1",
    )
    .bind(&run.run_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    let Some(row) = row else { return Ok(()) };
    let turn_id: String = row.try_get("turn_id").db()?;
    let conversation_id: String = row.try_get("conversation_id").db()?;
    let status = match run.status {
        LocalAgentRunStatus::Succeeded => "succeeded",
        LocalAgentRunStatus::Failed => "failed",
        LocalAgentRunStatus::Cancelled => "cancelled",
        // A lost Host claim cannot be replayed safely. Close the visible Turn as failed so
        // Main Chat becomes writable again while preserving the Run's more precise
        // needs_review state and diagnostic payload.
        LocalAgentRunStatus::NeedsReview => "failed",
        _ => return Ok(()),
    };
    let updated = sqlx::query(
        "UPDATE local_conversation_turns SET status = $1, updated_at_unix_ms = $2 \
         WHERE turn_id = $3 AND run_id = $4 AND status = 'running'",
    )
    .bind(status)
    .bind(now_unix_ms)
    .bind(&turn_id)
    .bind(&run.run_id)
    .execute(&mut *connection)
    .await
    .db()?;
    if updated.rows_affected() != 1 {
        return Err(ClientStorageError::Conflict(format!(
            "conversation Turn changed while reconciling: {turn_id}"
        )));
    }
    if matches!(
        run.status,
        LocalAgentRunStatus::Succeeded
            | LocalAgentRunStatus::Failed
            | LocalAgentRunStatus::NeedsReview
    ) {
        let ordinal = next_message_ordinal(connection, &conversation_id).await?;
        let content = run
            .terminal_outcome
            .clone()
            .unwrap_or_else(|| match run.status {
                LocalAgentRunStatus::Failed => {
                    json!({"error": "Local model execution failed before producing a response."})
                }
                LocalAgentRunStatus::NeedsReview => json!({
                    "status": "needs_review",
                    "reason_code": "execution_interrupted",
                    "error": "Execution stopped before the current step result could be confirmed."
                }),
                _ => serde_json::Value::Null,
            });
        let message_id = format!("assistant:{}", run.run_id);
        let metadata = json!({
            "run_id": run.run_id,
            "terminal_status": run.status.as_str(),
        });
        sqlx::query(
            "INSERT INTO local_conversation_messages(\
             message_id, conversation_id, turn_id, ordinal, role, content_json, metadata_json, \
             created_at_unix_ms) VALUES($1, $2, $3, $4, 'assistant', $5, $6, $7) \
             ON CONFLICT(message_id) DO UPDATE SET ordinal=excluded.ordinal, \
             content_json=excluded.content_json, metadata_json=excluded.metadata_json, \
             created_at_unix_ms=excluded.created_at_unix_ms",
        )
        .bind(&message_id)
        .bind(&conversation_id)
        .bind(&turn_id)
        .bind(ordinal)
        .bind(serde_json::to_string(&content)?)
        .bind(serde_json::to_string(&metadata)?)
        .bind(now_unix_ms)
        .execute(&mut *connection)
        .await
        .db()?;
        if matches!(
            run.status,
            LocalAgentRunStatus::Failed | LocalAgentRunStatus::NeedsReview
        ) {
            // Each interrupted attempt is an immutable historical fact in Memory. The
            // visible terminal message above remains the current result for this Run.
            let diagnostic_record_id = format!("{message_id}:diagnostic:{}", run.version);
            super::conversation_commands::project_conversation_message_to_memory(
                connection,
                run,
                &conversation_id,
                &turn_id,
                &diagnostic_record_id,
                "assistant",
                &content,
                &metadata,
                &[],
                "conversation_terminal_projection",
                true,
                false,
                now_unix_ms,
            )
            .await?;
        }
    }
    sqlx::query(
        "UPDATE local_conversations SET version = version + 1, updated_at_unix_ms = $1 \
         WHERE conversation_id = $2",
    )
    .bind(now_unix_ms)
    .bind(&conversation_id)
    .execute(&mut *connection)
    .await
    .db()?;
    if matches!(
        run.status,
        LocalAgentRunStatus::Succeeded | LocalAgentRunStatus::Failed
    ) {
        super::task_conversation_writeback::recover_failed_graphs_for_finished_turn(
            connection,
            &turn_id,
            now_unix_ms,
        )
        .await?;
    }
    Ok(())
}
