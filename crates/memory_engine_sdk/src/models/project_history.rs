// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::EngineRecord;

pub const PROJECT_HISTORY_OPERATION: &str = "project_history_read";
pub const PROJECT_HISTORY_PAGE_SIZE: usize = 10;
pub const PROJECT_HISTORY_MESSAGE_CHARS: usize = 8_000;
pub const PROJECT_HISTORY_EXCERPT_CHARS: usize = 480;

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ProjectHistoryQuery {
    pub query: Option<String>,
    pub message_id: Option<String>,
    pub cursor: Option<String>,
    pub offset: Option<usize>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ProjectHistoryRequest {
    pub tenant_id: String,
    pub source_id: String,
    pub project_id: String,
    pub requesting_thread_id: String,
    pub runtime_context_assertion: String,
    pub lookup: ProjectHistoryQuery,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
pub struct ProjectHistoryPage {
    pub messages: Vec<ProjectHistoryMessage>,
    pub next_cursor: Option<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct ProjectHistoryMessage {
    pub message_id: String,
    pub source: ProjectHistorySource,
    pub conversation_id: Option<String>,
    pub turn_id: Option<String>,
    pub task_id: Option<String>,
    pub run_id: Option<String>,
    pub role: String,
    pub created_at: String,
    pub text: String,
    pub next_offset: Option<usize>,
    pub attachments: Vec<ProjectHistoryAttachment>,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ProjectHistorySource {
    Conversation,
    Task,
    TaskAssignment,
    AskUser,
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub struct ProjectHistoryAttachment {
    pub attachment_id: String,
    pub display_name: String,
    pub media_type: String,
}

impl ProjectHistoryQuery {
    pub fn validate(&self) -> Result<(), &'static str> {
        match (&self.query, &self.message_id) {
            (Some(query), None) if self.offset.is_none() => {
                if query.trim().is_empty() || query.chars().count() > 240 || query.chars().any(char::is_control) {
                    return Err("query must contain 1 to 240 printable characters");
                }
                if query.split_whitespace().count() > 12 {
                    return Err("query may contain at most 12 terms");
                }
                if self.cursor.as_ref().is_some_and(|cursor| cursor.len() > 8_192) {
                    return Err("invalid history cursor");
                }
            }
            (None, Some(id)) if self.cursor.is_none() => {
                if id.trim().is_empty() || id.len() > 1_024 || id.chars().any(char::is_control) {
                    return Err("invalid history message_id");
                }
            }
            _ => return Err("provide either query with an optional cursor or message_id with an optional offset"),
        }
        Ok(())
    }
}

impl ProjectHistoryMessage {
    pub fn from_record(record: EngineRecord) -> Option<Self> {
        let metadata = record.metadata.as_ref()?;
        let kind = metadata_text(metadata, "thread_kind")?;
        if record.record_type != "message"
            || !matches!(
                kind,
                "main_chat" | "agent_conversation" | "agent_task" | "todo_execution"
            )
            || !matches!(record.role.as_str(), "user" | "assistant")
            || metadata.get("hidden").and_then(Value::as_bool) == Some(true)
            || metadata_text(metadata, "type") == Some("session_summary")
        {
            return None;
        }
        let task = matches!(kind, "agent_task" | "todo_execution");
        let source = match metadata_text(metadata, "project_history_kind") {
            Some("ask_user") => ProjectHistorySource::AskUser,
            _ if task
                && record.role == "user"
                && metadata_text(metadata, "message_source")
                    != Some("conversation_continuation") =>
            {
                ProjectHistorySource::TaskAssignment
            }
            _ if task => ProjectHistorySource::Task,
            _ => ProjectHistorySource::Conversation,
        };
        let attachments = (record.role == "user")
            .then(|| metadata["ui_attachments"].as_array())
            .flatten()
            .into_iter()
            .flatten()
            .filter_map(|item| {
                Some(ProjectHistoryAttachment {
                    attachment_id: metadata_text(item, "attachment_id")?.to_string(),
                    display_name: metadata_text(item, "display_name")?.to_string(),
                    media_type: metadata_text(item, "media_type")?.to_string(),
                })
            })
            .collect::<Vec<_>>();
        if record.content.trim().is_empty() && attachments.is_empty() {
            return None;
        }
        Some(Self {
            message_id: record.id,
            source,
            conversation_id: metadata_text(metadata, "source_conversation_id")
                .or_else(|| metadata_text(metadata, "conversation_id"))
                .map(str::to_owned),
            turn_id: metadata_text(metadata, "conversation_turn_id").map(str::to_owned),
            task_id: (task && metadata_text(metadata, "owner_entity_type") == Some("task"))
                .then(|| metadata_text(metadata, "owner_entity_id").map(str::to_owned))
                .flatten(),
            run_id: metadata_text(metadata, "run_id").map(str::to_owned),
            role: if source == ProjectHistorySource::TaskAssignment {
                "system".into()
            } else {
                record.role
            },
            created_at: record.created_at,
            text: record.content,
            next_offset: None,
            attachments,
        })
    }

    pub fn page_text(&mut self, offset: usize, limit: usize) {
        let total = self.text.chars().count();
        self.text = self.text.chars().skip(offset).take(limit).collect();
        let end = offset.saturating_add(limit);
        self.next_offset = (end < total).then_some(end);
    }

    pub fn excerpt(&mut self, query: &str) {
        let lower = self.text.to_lowercase();
        let index = lower.find(&query.trim().to_lowercase()).or_else(|| {
            query
                .split_whitespace()
                .filter_map(|term| lower.find(&term.to_lowercase()))
                .min()
        });
        let start = index.map_or(0, |index| lower[..index].chars().count().saturating_sub(80));
        self.page_text(start, PROJECT_HISTORY_EXCERPT_CHARS);
        self.next_offset = None;
    }
}

fn metadata_text<'a>(metadata: &'a Value, key: &str) -> Option<&'a str> {
    metadata
        .get(key)?
        .as_str()
        .map(str::trim)
        .filter(|value| !value.is_empty())
}
