// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::{validate_identifier, validate_text};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LocateTaskMessageCommand {
    pub owner_user_id: String,
    pub conversation_id: String,
    pub message_id: String,
}
impl LocateTaskMessageCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("conversation_id", &self.conversation_id)?;
        validate_identifier("message_id", &self.message_id)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TaskMessageLocation {
    pub turn_id: String,
    pub user_message_id: String,
    pub is_project: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ListTaskReviewsCommand {
    pub owner_user_id: String,
    pub project_id: String,
    pub task_ids: Vec<String>,
    #[serde(default)]
    pub after_id: i64,
}
impl ListTaskReviewsCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("project_id", &self.project_id)?;
        if self.after_id < 0 || !(1..=256).contains(&self.task_ids.len()) {
            return Err("invalid review page".into());
        }
        for id in &self.task_ids {
            validate_identifier("task_id", id)?;
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReviewTaskDeliveryCommand {
    pub owner_user_id: String,
    pub project_id: String,
    pub task_id: String,
    pub expected_version: i64,
    pub expected_review_id: i64,
    pub approved: bool,
    pub note: String,
}
impl ReviewTaskDeliveryCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("project_id", &self.project_id)?;
        validate_identifier("task_id", &self.task_id)?;
        if self.expected_version < 1
            || self.expected_review_id < 0
            || self.note.chars().count() > 4000
        {
            return Err("invalid review version or note".into());
        }
        validate_text("note", &self.note, 16000)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TaskReview {
    pub id: i64,
    pub task_id: String,
    pub task_version: i64,
    pub approved: bool,
    pub note: String,
    pub message_id: Option<String>,
    pub created_at_unix_ms: i64,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TaskReviewPage {
    pub reviews: Vec<TaskReview>,
    pub next_after_id: Option<i64>,
}

/// Only the actual original message is a valid anchor. Room targets and
/// project conversation targets are disjoint, even for the same project.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeliveryTarget {
    pub owner_user_id: String,
    pub task_id: String,
    pub source_message_id: String,
    pub conversation_id: Option<String>,
    pub room_id: Option<String>,
    pub operation_id: Option<String>,
}
impl DeliveryTarget {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("task_id", &self.task_id)?;
        validate_identifier("source_message_id", &self.source_message_id)?;
        match (&self.conversation_id, &self.room_id) {
            (Some(id), None) | (None, Some(id)) => validate_identifier("scope", id)?,
            _ => return Err("one target scope required".into()),
        }
        if let Some(id) = &self.operation_id {
            validate_identifier("operation_id", id)?;
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ChangeMode {
    Record,
    Dispatch,
    Cancel,
    Apply,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RequestTaskChangeCommand {
    #[serde(flatten)]
    pub target: DeliveryTarget,
    pub expected_task_version: i64,
    pub expected_requirement_version: i64,
    pub expected_review_id: i64,
    pub pause_generation: Option<i64>,
    pub mode: ChangeMode,
    pub content: String,
}
impl RequestTaskChangeCommand {
    pub fn validate(&self) -> Result<(), String> {
        self.target.validate()?;
        if self.target.operation_id.is_none()
            || self.expected_task_version < 1
            || self.expected_requirement_version < 1
            || self.expected_review_id < 0
            || self.pause_generation.is_some() != self.target.room_id.is_some()
            || (self.mode == ChangeMode::Cancel && self.target.room_id.is_none())
            || self.content.chars().count() > 4000
        {
            return Err("invalid task change".into());
        }
        validate_text("content", &self.content, 16000)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeliverySnapshot {
    pub task_id: String,
    pub project_id: Option<String>,
    pub request_id: String,
    pub task_version: i64,
    pub requirement_version: i64,
    pub review_id: i64,
    pub pause_generation: Option<i64>,
    pub state: String,
    pub operation_id: Option<String>,
    pub can_dispatch: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DirectActivityTarget {
    pub room_id: String,
    pub message_id: String,
    pub graph_id: String,
    pub task_id: String,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct BatchDirectActivityCommand {
    pub owner_user_id: String,
    pub agent_id: String,
    pub targets: Vec<DirectActivityTarget>,
}
impl BatchDirectActivityCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("agent_id", &self.agent_id)?;
        if !(1..=64).contains(&self.targets.len()) {
            return Err("invalid activity batch".into());
        }
        for t in &self.targets {
            validate_identifier("graph_id", &t.graph_id)?;
            validate_identifier("room_id", &t.room_id)?;
            validate_identifier("message_id", &t.message_id)?;
            validate_identifier("task_id", &t.task_id)?;
        }
        Ok(())
    }
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DirectActivity {
    pub graph_id: String,
    pub task_id: String,
    pub title: String,
    pub status: String,
    pub run_id: Option<String>,
    pub run_status: Option<String>,
    pub updated_at_unix_ms: i64,
    pub version: i64,
    pub held: bool,
    /// A hold prevents new claims without interrupting the current operation.
    #[serde(default)]
    pub operation_in_flight: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ListProjectDeliveriesCommand {
    pub owner_user_id: String,
    pub project_id: String,
    pub after_task_id: Option<String>,
    pub snapshot: Option<i64>,
}
impl ListProjectDeliveriesCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("project_id", &self.project_id)?;
        if self.after_task_id.is_some() != self.snapshot.is_some() {
            return Err("invalid delivery cursor".into());
        }
        if let Some(id) = &self.after_task_id {
            validate_identifier("after_task_id", id)?
        }
        Ok(())
    }
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ProjectDeliveryPage {
    pub items: Vec<crate::LocalDeliveryTask>,
    pub snapshot: i64,
    pub next_after_task_id: Option<String>,
}
