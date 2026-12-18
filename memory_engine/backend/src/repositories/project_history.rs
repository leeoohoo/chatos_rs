// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chrono::{DateTime, Utc};
use memory_engine_sdk::{
    EngineRecord, ProjectHistoryMessage, ProjectHistoryPage, ProjectHistoryQuery,
    PROJECT_HISTORY_EXCERPT_CHARS, PROJECT_HISTORY_MESSAGE_CHARS, PROJECT_HISTORY_PAGE_SIZE,
};
use serde::{Deserialize, Serialize};
use sqlx::types::Json;

use crate::db::Db;

const PROJECT_HISTORY_ROWS: &str = "SELECT id, thread_id, created_at, data,
    COALESCE(NULLIF(data #>> '{metadata,run_id}', ''), NULLIF(data #>> '{metadata,conversation_turn_id}', ''), id) AS turn_key,
    NULLIF(data #>> '{metadata,conversation_id}', '') AS conversation_key
    FROM engine_records WHERE tenant_id = $1 AND source_id = $2 AND project_partition_key = $3
      AND project_partition_key LIKE 'project:%'
      AND recall_eligible AND record_type = 'message' AND role IN ('user', 'assistant')
      AND data #>> '{metadata,thread_kind}' IN ('main_chat', 'agent_conversation', 'agent_task', 'todo_execution')
      AND data #>> '{metadata,hidden}' IS DISTINCT FROM 'true'
      AND data #>> '{metadata,type}' IS DISTINCT FROM 'session_summary'
      AND (BTRIM(COALESCE(data->>'content', '')) <> ''
           OR (role = 'user' AND jsonb_typeof(data #> '{metadata,ui_attachments}') = 'array'))";

#[derive(Deserialize, Serialize)]
pub(crate) struct Cursor {
    query: String,
    rank: i32,
    created_at: DateTime<Utc>,
    id: String,
}

pub(crate) enum Lookup<'a> {
    Search {
        query: &'a str,
        cursor: Option<Cursor>,
    },
    Message {
        id: &'a str,
        offset: usize,
    },
}

impl<'a> Lookup<'a> {
    pub(crate) fn parse(request: &'a ProjectHistoryQuery) -> Result<Self, &'static str> {
        request.validate()?;
        if let Some(query) = request.query.as_deref().map(str::trim) {
            let cursor = request
                .cursor
                .as_deref()
                .map(|value| {
                    serde_json::from_str::<Cursor>(value).map_err(|_| "invalid history cursor")
                })
                .transpose()?;
            if cursor
                .as_ref()
                .is_some_and(|value| value.query != query || !matches!(value.rank, 0 | 1))
            {
                return Err("history cursor does not match the query");
            }
            return Ok(Self::Search { query, cursor });
        }
        let id = request
            .message_id
            .as_deref()
            .ok_or("missing message id")?
            .trim();
        Ok(Self::Message {
            id,
            offset: request.offset.unwrap_or(0),
        })
    }
}

pub(crate) async fn read(
    db: &Db,
    tenant_id: &str,
    source_id: &str,
    partition: &str,
    lookup: Lookup<'_>,
) -> Result<ProjectHistoryPage, String> {
    match lookup {
        Lookup::Search { query, cursor } => {
            let sql = format!(
                "WITH matches AS (
                SELECT id, created_at, data, CASE WHEN engine_project_history_text(data) ILIKE $4
                 THEN 0 ELSE 1 END AS rank FROM ({PROJECT_HISTORY_ROWS}) AS scoped
                 WHERE engine_project_history_text(data) ILIKE ALL($5::text[])
            ) SELECT id, created_at, data, rank FROM matches
              WHERE $6::int IS NULL OR rank > $6 OR (rank = $6 AND (created_at, id) < ($7, $8))
              ORDER BY rank, created_at DESC, id DESC LIMIT $9"
            );
            let terms = query
                .split_whitespace()
                .map(literal_pattern)
                .collect::<Vec<_>>();
            let rows: Vec<(String, DateTime<Utc>, Json<EngineRecord>, i32)> =
                sqlx::query_as(sqlx::AssertSqlSafe(sql))
                    .bind(tenant_id)
                    .bind(source_id)
                    .bind(partition)
                    .bind(literal_pattern(query))
                    .bind(terms)
                    .bind(cursor.as_ref().map(|cursor| cursor.rank))
                    .bind(cursor.as_ref().map(|cursor| cursor.created_at))
                    .bind(cursor.as_ref().map(|cursor| cursor.id.as_str()))
                    .bind((PROJECT_HISTORY_PAGE_SIZE + 1) as i64)
                    .fetch_all(db)
                    .await
                    .map_err(|error| error.to_string())?;
            let next_cursor = if rows.len() > PROJECT_HISTORY_PAGE_SIZE {
                let (id, created_at, _, rank) = &rows[PROJECT_HISTORY_PAGE_SIZE - 1];
                Some(
                    serde_json::to_string(&Cursor {
                        query: query.into(),
                        id: id.clone(),
                        rank: *rank,
                        created_at: *created_at,
                    })
                    .map_err(|error| error.to_string())?,
                )
            } else {
                None
            };
            let messages = rows
                .into_iter()
                .take(PROJECT_HISTORY_PAGE_SIZE)
                .filter_map(|(_, _, Json(record), _)| ProjectHistoryMessage::from_record(record))
                .map(|mut message| {
                    message.excerpt(query);
                    message
                })
                .collect();
            Ok(ProjectHistoryPage {
                messages,
                next_cursor,
            })
        }
        Lookup::Message { id, offset } => {
            let sql = format!("WITH scoped AS NOT MATERIALIZED ({PROJECT_HISTORY_ROWS}),
                anchor AS (SELECT * FROM scoped WHERE id = $4)
                SELECT id, data FROM (
                    (SELECT previous.id, previous.data, previous.created_at FROM scoped previous, anchor
                      WHERE previous.thread_id = anchor.thread_id
                        AND CASE WHEN anchor.data #>> '{{metadata,thread_kind}}' IN ('agent_task', 'todo_execution') OR anchor.conversation_key IS NULL
                            THEN previous.turn_key = anchor.turn_key ELSE previous.conversation_key = anchor.conversation_key END
                        AND (previous.created_at, previous.id) < (anchor.created_at, anchor.id)
                      ORDER BY previous.created_at DESC, previous.id DESC LIMIT 2)
                    UNION ALL SELECT id, data, created_at FROM anchor
                    UNION ALL
                    (SELECT following.id, following.data, following.created_at FROM scoped following, anchor
                      WHERE following.thread_id = anchor.thread_id
                        AND CASE WHEN anchor.data #>> '{{metadata,thread_kind}}' IN ('agent_task', 'todo_execution') OR anchor.conversation_key IS NULL
                            THEN following.turn_key = anchor.turn_key ELSE following.conversation_key = anchor.conversation_key END
                        AND (following.created_at, following.id) > (anchor.created_at, anchor.id)
                      ORDER BY following.created_at, following.id LIMIT 2)
                ) AS history_window ORDER BY created_at, id");
            let rows: Vec<(String, Json<EngineRecord>)> = sqlx::query_as(sqlx::AssertSqlSafe(sql))
                .bind(tenant_id)
                .bind(source_id)
                .bind(partition)
                .bind(id)
                .fetch_all(db)
                .await
                .map_err(|error| error.to_string())?;
            let messages = rows
                .into_iter()
                .filter_map(|(record_id, Json(record))| {
                    let mut message = ProjectHistoryMessage::from_record(record)?;
                    if record_id == id {
                        message.page_text(offset, PROJECT_HISTORY_MESSAGE_CHARS);
                    } else {
                        message.page_text(0, PROJECT_HISTORY_EXCERPT_CHARS);
                    }
                    Some(message)
                })
                .collect();
            Ok(ProjectHistoryPage {
                messages,
                next_cursor: None,
            })
        }
    }
}

fn literal_pattern(text: &str) -> String {
    let mut pattern = String::from("%");
    for character in text.chars() {
        if matches!(character, '\\' | '%' | '_') {
            pattern.push('\\');
        }
        pattern.push(character);
    }
    pattern.push('%');
    pattern
}
