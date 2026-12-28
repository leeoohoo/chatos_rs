// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, PgResultExt};
use chatos_local_agent_protocol::{
    ListRequirementItemsCommand, RequirementCursor, RequirementItem, RequirementItemPage,
    RequirementTaskLink,
};
use sqlx::PgConnection;

pub(super) async fn list(
    connection: &mut PgConnection,
    query: &ListRequirementItemsCommand,
) -> Result<RequirementItemPage, ClientStorageError> {
    query.validate().map_err(ClientStorageError::InvalidState)?;
    let cursor = query.cursor.as_ref();
    let (count, raw): (i64, String) = sqlx::query_as(include_str!("requirement_inbox.sql"))
        .bind(&query.owner_user_id)
        .bind(&query.project_resource_id)
        .bind(&query.source_conversation_id)
        .bind(&query.source_task_id)
        .bind(&query.survey_id)
        .bind(query.pending_only)
        .bind(cursor.map(|c| c.pending))
        .bind(cursor.map(|c| c.updated_at_unix_ms))
        .bind(cursor.map(|c| &c.survey_id))
        .bind(i64::from(query.limit) + 1)
        .bind(&query.source_run_id)
        .bind(query.include_removed)
        .fetch_one(&mut *connection)
        .await
        .db()?;
    let mut items: Vec<RequirementItem> = serde_json::from_str(&raw)?;
    let next_cursor = if items.len() > query.limit as usize {
        items.truncate(query.limit as usize);
        items.last().map(|item| RequirementCursor {
            pending: item.pending,
            updated_at_unix_ms: item.updated_at_unix_ms,
            survey_id: item.survey_id.clone(),
        })
    } else {
        None
    };
    if query.survey_id.is_some() {
        if let Some(item) = items.first_mut() {
            if let Some(id) = &item.plan_id {
                item.evidence_ids = sqlx::query_scalar(
                    "SELECT e.survey_id FROM local_plan_evidence e JOIN local_requirement_surveys s
                     ON s.owner_user_id=e.owner_user_id AND s.survey_id=e.survey_id
                     WHERE e.owner_user_id=$1 AND e.plan_id=$2 AND s.project_resource_id=$3
                     ORDER BY s.created_at_unix_ms, e.survey_id",
                )
                .bind(&query.owner_user_id)
                .bind(id)
                .bind(&item.project_resource_id)
                .fetch_all(&mut *connection)
                .await
                .db()?;
                let rows: Vec<(String,String,String,String)> = sqlx::query_as(
                    "SELECT t.task_id,t.title,t.status,payload_field(t.input_json,'$.requirement_plan.snapshot.revision')
                     FROM local_tasks t JOIN local_task_graphs g ON t.graph_id=g.graph_id
                     WHERE g.owner_user_id=$1 AND payload_field(t.input_json,'$.requirement_plan.snapshot.plan_id')=$2
                     ORDER BY t.updated_at_unix_ms DESC, t.task_id"
                ).bind(&query.owner_user_id).bind(id).fetch_all(connection).await.db()?;
                for (task_id, title, status, revision) in rows {
                    if let Ok(revision) = revision.parse() {
                        item.tasks.push(RequirementTaskLink {
                            task_id,
                            title,
                            status,
                            revision,
                        });
                    }
                }
            }
        }
    }
    Ok(RequirementItemPage {
        items,
        pending_count: count as u64,
        next_cursor,
    })
}
