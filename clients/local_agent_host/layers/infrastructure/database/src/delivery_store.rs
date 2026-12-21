// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, IdempotentCommand, SqliteClientStorage, SqliteResultExt};
use chatos_local_agent_ports::LocalDeliveryStore;
use chatos_local_agent_protocol::{
    ListTaskReviewsCommand, LocateTaskMessageCommand, ReviewTaskDeliveryCommand,
    TaskMessageLocation, TaskReview, TaskReviewPage,
};
use sqlx::{Row, SqliteConnection};

pub(super) const SCHEMA_V62: &[&str] = &[
    "CREATE TABLE IF NOT EXISTS local_task_reviews (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        owner_user_id TEXT NOT NULL,
        project_id TEXT NOT NULL,
        task_id TEXT NOT NULL REFERENCES local_tasks(task_id) ON DELETE CASCADE,
        task_version INTEGER NOT NULL,
        approved INTEGER NOT NULL CHECK(approved IN (0,1)),
        note TEXT NOT NULL,
        message_id TEXT UNIQUE,
        created_at_unix_ms INTEGER NOT NULL
    )",
    "CREATE INDEX IF NOT EXISTS local_task_review_history
        ON local_task_reviews(owner_user_id,project_id,task_id,id)",
    // Recover the old two-store crash window. Clients with a historical review
    // for the same message retain its original position in their local history.
    "INSERT INTO local_task_reviews
        (owner_user_id,project_id,task_id,task_version,approved,note,message_id,created_at_unix_ms)
     SELECT c.owner_user_id,c.resource_id,t.task_id,t.version,0,json_extract(m.content_json,'$.text'),
            m.message_id,m.created_at_unix_ms
     FROM local_conversation_messages m
     JOIN local_conversations c ON c.conversation_id=m.conversation_id
     JOIN local_tasks t ON t.task_id=CASE WHEN json_valid(m.metadata_json)
         THEN json_extract(m.metadata_json,'$.companion_review_task_id') END
     JOIN local_task_graphs g ON g.graph_id=t.graph_id AND g.owner_user_id=c.owner_user_id
     WHERE m.role='user' AND m.message_id GLOB 'message_companion_*'
       AND c.resource_kind='project'
       AND CASE WHEN json_valid(t.input_json) THEN
           json_extract(t.input_json,'$.project_id')=c.resource_id AND
           json_extract(t.input_json,'$.source_conversation_id')=c.conversation_id END
       AND CASE WHEN json_valid(m.content_json) THEN json_type(m.content_json,'$.text')='text' END
     ORDER BY m.created_at_unix_ms,m.ordinal
     ON CONFLICT(message_id) DO NOTHING",
];

pub(super) async fn record_companion_change(
    connection: &mut SqliteConnection,
    conversation: &str,
    message_id: &str,
    task_id: &str,
    note: &str,
    now: i64,
) -> Result<(), ClientStorageError> {
    if !message_id.starts_with("message_companion_") || note.trim().is_empty() {
        return Err(ClientStorageError::InvalidState(
            "invalid companion change".into(),
        ));
    }
    let result = sqlx::query(
        "INSERT INTO local_task_reviews
           (owner_user_id,project_id,task_id,task_version,approved,note,message_id,created_at_unix_ms)
         SELECT c.owner_user_id,c.resource_id,t.task_id,t.version,0,?,?,?
         FROM local_tasks t JOIN local_task_graphs g ON g.graph_id=t.graph_id
         JOIN local_conversations c ON c.owner_user_id=g.owner_user_id AND c.conversation_id=?
         WHERE t.task_id=? AND t.status<>'cancelled' AND c.resource_kind='project'
           AND json_extract(t.input_json,'$.project_id')=c.resource_id
           AND json_extract(t.input_json,'$.source_conversation_id')=c.conversation_id",
    )
    .bind(note)
    .bind(message_id)
    .bind(now)
    .bind(conversation)
    .bind(task_id)
    .execute(connection)
    .await
    .db()?;
    if result.rows_affected() != 1 {
        return Err(ClientStorageError::Conflict(
            "delivery target unavailable".into(),
        ));
    }
    Ok(())
}

#[async_trait::async_trait]
impl LocalDeliveryStore for SqliteClientStorage {
    async fn locate_task_message(
        &self,
        q: &LocateTaskMessageCommand,
    ) -> Result<TaskMessageLocation, ClientStorageError> {
        q.validate().map_err(ClientStorageError::InvalidState)?;
        let row = sqlx::query(
            "SELECT m.turn_id,t.user_message_id,c.resource_kind
            FROM local_conversation_messages m
            JOIN local_conversation_turns t ON t.turn_id=m.turn_id AND t.conversation_id=m.conversation_id
            JOIN local_conversations c ON c.conversation_id=m.conversation_id
            WHERE m.message_id=? AND c.conversation_id=? AND c.owner_user_id=?",
        )
        .bind(&q.message_id)
        .bind(&q.conversation_id)
        .bind(&q.owner_user_id)
        .fetch_optional(&self.pool)
        .await
        .db()?
        .ok_or_else(|| ClientStorageError::NotFound(q.message_id.clone()))?;
        Ok(TaskMessageLocation {
            turn_id: row.try_get("turn_id").db()?,
            user_message_id: row.try_get("user_message_id").db()?,
            is_project: row
                .try_get::<Option<String>, _>("resource_kind")
                .db()?
                .as_deref()
                == Some("project"),
        })
    }

    async fn list_task_reviews(
        &self,
        q: &ListTaskReviewsCommand,
    ) -> Result<TaskReviewPage, ClientStorageError> {
        q.validate().map_err(ClientStorageError::InvalidState)?;
        let rows = sqlx::query(
            "SELECT id,task_id,task_version,approved,note,message_id,created_at_unix_ms
            FROM local_task_reviews INDEXED BY local_task_review_history
            WHERE owner_user_id=? AND project_id=? AND task_id IN (SELECT value FROM json_each(?))
              AND id>? ORDER BY id LIMIT 33",
        )
        .bind(&q.owner_user_id)
        .bind(&q.project_id)
        .bind(serde_json::to_string(&q.task_ids)?)
        .bind(q.after_id)
        .fetch_all(&self.pool)
        .await
        .db()?;
        let has_more = rows.len() > 32;
        let mut reviews = Vec::new();
        for row in rows.into_iter().take(32) {
            reviews.push(TaskReview {
                id: row.try_get("id").db()?,
                task_id: row.try_get("task_id").db()?,
                task_version: row.try_get("task_version").db()?,
                approved: row.try_get("approved").db()?,
                note: row.try_get("note").db()?,
                message_id: row.try_get("message_id").db()?,
                created_at_unix_ms: row.try_get("created_at_unix_ms").db()?,
            });
        }
        let next_after_id = reviews.last().filter(|_| has_more).map(|r| r.id);
        Ok(TaskReviewPage {
            reviews,
            next_after_id,
        })
    }

    async fn review_task_delivery(
        &self,
        command: &IdempotentCommand,
        q: &ReviewTaskDeliveryCommand,
        now: i64,
    ) -> Result<TaskReview, ClientStorageError> {
        q.validate().map_err(ClientStorageError::InvalidState)?;
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_immediate(&mut connection).await.db()?;
        let result = async {
            if let Some(previous) = Self::replay(&mut connection, command).await.db()? {
                return Ok(previous);
            }
            // Both versions are checked and the decision appended under one
            // writer lock. A phone change does not bump the execution version.
            check_review(&mut connection, q).await?;
            let id = sqlx::query_scalar(
                "INSERT INTO local_task_reviews
                   (owner_user_id,project_id,task_id,task_version,approved,note,created_at_unix_ms)
                 VALUES(?,?,?,?,?,?,?) RETURNING id",
            )
            .bind(&q.owner_user_id)
            .bind(&q.project_id)
            .bind(&q.task_id)
            .bind(q.expected_version)
            .bind(q.approved)
            .bind(q.note.trim())
            .bind(now)
            .fetch_one(&mut *connection)
            .await
            .db()?;
            let review = TaskReview {
                id,
                task_id: q.task_id.clone(),
                task_version: q.expected_version,
                approved: q.approved,
                note: q.note.trim().into(),
                message_id: None,
                created_at_unix_ms: now,
            };
            Self::record_receipt(&mut connection, command, &review, now)
                .await
                .db()?;
            Ok(review)
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }
}

async fn check_review(
    connection: &mut SqliteConnection,
    q: &ReviewTaskDeliveryCommand,
) -> Result<(), ClientStorageError> {
    let conflict = || ClientStorageError::Conflict("task or review changed".into());
    let row = sqlx::query(
        "SELECT t.status, run.terminal_outcome_json,
                COALESCE(r.approved=1 AND r.task_version=t.version,0) AS approved
         FROM local_tasks t JOIN local_task_graphs g ON g.graph_id=t.graph_id
         LEFT JOIN local_agent_runs run ON run.run_id=t.terminal_run_id
              AND run.owner_user_id=g.owner_user_id
         LEFT JOIN local_task_reviews r ON r.id=(
             SELECT MAX(id) FROM local_task_reviews
             WHERE owner_user_id=g.owner_user_id AND project_id=? AND task_id=t.task_id)
         WHERE g.owner_user_id=? AND t.task_id=? AND t.version=?
           AND json_extract(t.input_json,'$.project_id')=? AND COALESCE(r.id,0)=?",
    )
    .bind(&q.project_id)
    .bind(&q.owner_user_id)
    .bind(&q.task_id)
    .bind(q.expected_version)
    .bind(&q.project_id)
    .bind(q.expected_review_id)
    .fetch_optional(connection)
    .await
    .db()?
    .ok_or_else(conflict)?;
    let status = row
        .try_get::<&str, _>("status")
        .db()?
        .parse()
        .map_err(ClientStorageError::InvalidState)?;
    let outcome = row
        .try_get::<Option<&str>, _>("terminal_outcome_json")
        .db()?
        .map(serde_json::from_str)
        .transpose()?;
    if !chatos_local_agent_domain::task_presentation::allows_delivery_review(
        status,
        outcome.as_ref(),
        row.try_get("approved").db()?,
        q.approved,
    ) {
        return Err(conflict());
    }
    Ok(())
}
