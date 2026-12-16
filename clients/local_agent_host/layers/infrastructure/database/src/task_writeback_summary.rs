// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{
    task_conversation_writeback::needs_review_tool_detail, ClientStorageError, SqliteClientStorage,
    SqliteResultExt,
};
use chatos_local_agent_domain::summary::TaskSummary;
use chatos_local_agent_protocol::{LocalAgentRunStatus, LocalTaskStatus};
use serde_json::{json, Value};
use sqlx::{Row, SqliteConnection};

pub(super) async fn graph_task_summaries(
    connection: &mut SqliteConnection,
    graph_id: &str,
    english: bool,
) -> Result<Vec<Value>, ClientStorageError> {
    let rows = sqlx::query(
        "SELECT t.task_id, t.title, t.status, t.input_json, \
         EXISTS(SELECT 1 FROM local_task_dependencies d \
                WHERE d.graph_id = t.graph_id AND d.task_id = t.task_id) \
         OR EXISTS(SELECT 1 FROM local_task_external_dependencies d \
                   WHERE d.task_id = t.task_id) AS has_prerequisites, \
         t.terminal_run_id \
         FROM local_tasks t WHERE t.graph_id = ? ORDER BY t.created_at_unix_ms, t.task_id",
    )
    .bind(graph_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    let task_count = rows.len();
    let mut tasks = Vec::with_capacity(task_count);
    for row in rows {
        let task_id: String = row.try_get("task_id").db()?;
        let title: String = row.try_get("title").db()?;
        let status = row
            .try_get::<String, _>("status")
            .db()?
            .parse::<LocalTaskStatus>()
            .map_err(ClientStorageError::InvalidState)?;
        let input_json: String = row.try_get("input_json").db()?;
        let input: Value = serde_json::from_str(&input_json)?;
        let has_prerequisites: bool = row.try_get("has_prerequisites").db()?;
        let delivery = chatos_local_agent_domain::TaskDeliveryInput::read(&input, task_count)
            .map_err(ClientStorageError::InvalidState)?;
        let run_id: Option<String> = row.try_get("terminal_run_id").db()?;
        let run = if let Some(run_id) = run_id.as_deref() {
            SqliteClientStorage::fetch_run_on(connection, run_id).await?
        } else {
            None
        };
        let reported_outcome = if let Some(run) = run.as_ref() {
            super::task_lifecycle::reported_task_outcome(connection, &run.run_id).await?
        } else {
            None
        };
        let reported_detail = reported_outcome.as_ref().map(|outcome| {
            json!({
                "result_status": outcome.result_status,
                "status": outcome.result_status,
                "reason": outcome.reason,
                "blocker": outcome.blocker,
            })
        });
        let review_detail = if let Some(run) = run
            .as_ref()
            .filter(|run| run.status == LocalAgentRunStatus::NeedsReview)
        {
            needs_review_tool_detail(connection, &run.run_id).await?
        } else {
            None
        };
        let summary = TaskSummary {
            task_id: &task_id,
            title: &title,
            status,
            has_prerequisites,
            delivery,
            run_id: run_id.as_deref(),
            run: run.as_ref(),
            reported_detail: reported_detail.as_ref(),
            review_detail: review_detail.as_ref(),
        }
        .render(english)
        .map_err(ClientStorageError::InvalidState)?;
        tasks.push(summary);
    }
    Ok(tasks)
}
