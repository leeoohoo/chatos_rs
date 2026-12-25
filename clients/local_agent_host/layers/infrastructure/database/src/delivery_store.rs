// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, IdempotentCommand, PgResultExt, PostgresClientStorage};
use chatos_local_agent_ports::LocalDeliveryStore;
use chatos_local_agent_protocol::{
    ListTaskReviewsCommand, LocateTaskMessageCommand, ReviewTaskDeliveryCommand,
    TaskMessageLocation, TaskReview, TaskReviewPage,
};
use sqlx::{PgConnection, Row};

pub(super) async fn record_companion_change(
    connection: &mut PgConnection,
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
         SELECT c.owner_user_id,c.resource_id,t.task_id,t.version,false,$1,$2,$3
         FROM local_tasks t JOIN local_task_graphs g ON g.graph_id=t.graph_id
         JOIN local_conversations c ON c.owner_user_id=g.owner_user_id AND c.conversation_id=$4
         WHERE t.task_id=$5 AND t.status<>'cancelled' AND c.resource_kind='project'
           AND payload_field(t.input_json,'$.project_id')=c.resource_id
           AND payload_field(t.input_json,'$.source_conversation_id')=c.conversation_id",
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
impl LocalDeliveryStore for PostgresClientStorage {
    async fn batch_direct_activity(
        &self,
        query: &chatos_local_agent_protocol::BatchDirectActivityCommand,
    ) -> Result<Vec<chatos_local_agent_protocol::DirectActivity>, ClientStorageError> {
        super::delivery_changes::batch_direct_activity(self, query).await
    }
    async fn get_delivery_target(
        &self,
        query: &chatos_local_agent_protocol::DeliveryTarget,
    ) -> Result<chatos_local_agent_protocol::DeliverySnapshot, ClientStorageError> {
        super::delivery_changes::get_delivery_target(self, query).await
    }
    async fn request_task_change(
        &self,
        query: &chatos_local_agent_protocol::RequestTaskChangeCommand,
        command: &IdempotentCommand,
        now: i64,
    ) -> Result<chatos_local_agent_protocol::DeliverySnapshot, ClientStorageError> {
        super::delivery_changes::request_task_change(self, query, command, now).await
    }
    async fn list_project_deliveries(
        &self,
        query: &chatos_local_agent_protocol::ListProjectDeliveriesCommand,
    ) -> Result<chatos_local_agent_protocol::ProjectDeliveryPage, ClientStorageError> {
        super::task_query_store::project_deliveries(self, query).await
    }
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
            WHERE m.message_id=$1 AND c.conversation_id=$2 AND c.owner_user_id=$3",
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
            FROM local_task_reviews
            WHERE owner_user_id=$1 AND project_id=$2 AND task_id IN (SELECT value FROM payload_items($3))
              AND id>$4 ORDER BY id LIMIT 33",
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
        Self::begin_write(&mut connection).await.db()?;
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
                 VALUES($1,$2,$3,$4,$5,$6,$7) RETURNING id",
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
    connection: &mut PgConnection,
    q: &ReviewTaskDeliveryCommand,
) -> Result<(), ClientStorageError> {
    let conflict = || ClientStorageError::Conflict("task or review changed".into());
    let row = sqlx::query(
        "SELECT t.status, run.terminal_outcome_json,
                COALESCE(r.approved = TRUE AND r.task_version=t.version,false) AS approved
         FROM local_tasks t JOIN local_task_graphs g ON g.graph_id=t.graph_id
         LEFT JOIN local_agent_runs run ON run.run_id=t.terminal_run_id
              AND run.owner_user_id=g.owner_user_id
         LEFT JOIN local_task_reviews r ON r.id=(
             SELECT MAX(id) FROM local_task_reviews
             WHERE owner_user_id=g.owner_user_id AND project_id=$1 AND task_id=t.task_id)
         WHERE g.owner_user_id=$2 AND t.task_id=$3 AND t.version=$4
           AND payload_field(t.input_json,'$.project_id')=$5 AND COALESCE(r.id,0)=$6
           AND NOT EXISTS(SELECT FROM local_task_change_holds WHERE task_id=t.task_id AND reason='revision')",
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
