// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::validate_identifier;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RequirementCursor {
    pub pending: bool,
    pub updated_at_unix_ms: i64,
    pub survey_id: String,
}

/// A point query always returns the requested survey, even when a sibling is the
/// representative of its plan in a list. No answers or plan bodies on this wire.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct ListRequirementItemsCommand {
    pub owner_user_id: String,
    pub project_resource_id: Option<String>,
    pub source_conversation_id: Option<String>,
    pub source_task_id: Option<String>,
    pub source_run_id: Option<String>,
    pub survey_id: Option<String>,
    #[serde(default)]
    pub pending_only: bool,
    #[serde(default)]
    pub include_removed: bool,
    pub cursor: Option<RequirementCursor>,
    pub limit: u32,
}

impl ListRequirementItemsCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        for (name, field) in [
            ("project_resource_id", &self.project_resource_id),
            ("source_conversation_id", &self.source_conversation_id),
            ("source_task_id", &self.source_task_id),
            ("source_run_id", &self.source_run_id),
            ("survey_id", &self.survey_id),
        ] {
            if let Some(value) = field {
                validate_identifier(name, value)?
            }
        }
        if let Some(cursor) = &self.cursor {
            validate_identifier("cursor.survey_id", &cursor.survey_id)?;
        }
        if !(1..=100).contains(&self.limit) {
            return Err("requirement page size must be between 1 and 100".into());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RequirementTaskLink {
    pub task_id: String,
    pub title: String,
    pub revision: u64,
    pub status: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RequirementItem {
    pub survey_id: String,
    pub project_resource_id: String,
    pub source_conversation_id: String,
    pub source_task_id: Option<String>,
    pub team_id: Option<String>,
    pub title: String,
    pub phase: String,
    pub pending: bool,
    pub updated_at_unix_ms: i64,
    pub plan_id: Option<String>,
    pub plan_survey_id: Option<String>,
    pub revision: Option<u64>,
    pub binding_version: Option<u64>,
    pub markdown_sha256: Option<String>,
    pub confirmation_effect: Option<String>,
    pub can_revise: bool,
    pub resumed: bool,
    #[serde(default)]
    pub evidence_ids: Vec<String>,
    #[serde(default)]
    pub tasks: Vec<RequirementTaskLink>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RequirementItemPage {
    pub items: Vec<RequirementItem>,
    pub pending_count: u64,
    pub next_cursor: Option<RequirementCursor>,
}
