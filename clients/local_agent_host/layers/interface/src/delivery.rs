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
