// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::{validate_identifier, validate_text};
use serde::{Deserialize, Serialize};

pub const LOCAL_REQUIREMENT_PLAN_MAX_BYTES: usize = 64 * 1024;
pub const LOCAL_REQUIREMENT_PLAN_SAVE_TOOL_NAME: &str = "requirement_plan_save";

/// Body and provenance are immutable per revision. Confirmation is a separate
/// human action on the exact current revision, never a model-supplied boolean.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LocalRequirementPlan {
    pub plan_id: String,
    pub revision: u64,
    pub owner_user_id: String,
    /// Project id for project chats; otherwise a conversation-scoped opaque id.
    /// The serialized field name is retained for protocol and database compatibility.
    pub project_resource_id: String,
    pub source_conversation_id: String,
    pub source_survey_id: String,
    pub source_run_id: String,
    pub title: String,
    pub markdown: String,
    pub created_at_unix_ms: i64,
    pub confirmed_at_unix_ms: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GetRequirementPlanCommand {
    pub owner_user_id: String,
    pub survey_id: String,
    #[serde(default)]
    pub revision: Option<u64>,
}

impl GetRequirementPlanCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("survey_id", &self.survey_id)?;
        if self.revision == Some(0) {
            return Err("plan revision must be positive".into());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SaveRequirementPlanCommand {
    pub owner_user_id: String,
    pub survey_id: String,
    pub source_run_id: String,
    pub expected_revision: u64,
    pub markdown: String,
}

impl SaveRequirementPlanCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("survey_id", &self.survey_id)?;
        validate_identifier("source_run_id", &self.source_run_id)?;
        validate_text(
            "plan markdown",
            &self.markdown,
            LOCAL_REQUIREMENT_PLAN_MAX_BYTES,
        )?;
        if self.expected_revision >= i64::MAX as u64 {
            return Err("plan revision overflow".into());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ConfirmRequirementPlanCommand {
    pub owner_user_id: String,
    pub survey_id: String,
    pub expected_revision: u64,
    #[serde(default)]
    pub expected_markdown_sha256: Option<String>,
    #[serde(default)]
    pub expected_binding_version: Option<u64>,
}

impl ConfirmRequirementPlanCommand {
    pub fn validate(&self) -> Result<(), String> {
        GetRequirementPlanCommand {
            owner_user_id: self.owner_user_id.clone(),
            survey_id: self.survey_id.clone(),
            revision: Some(self.expected_revision),
        }
        .validate()?;
        if self.expected_markdown_sha256.is_some() != self.expected_binding_version.is_some() {
            return Err(
                "workflow markdown hash and binding version must be provided together".into(),
            );
        }
        if let Some(hash) = self.expected_markdown_sha256.as_deref() {
            if hash.len() != 64
                || !hash
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
            {
                return Err("workflow markdown_sha256 must be a lowercase SHA-256 digest".into());
            }
        }
        if self
            .expected_binding_version
            .is_some_and(|version| version == 0 || version > i64::MAX as u64)
        {
            return Err("workflow binding version must be a positive signed 64-bit value".into());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum RequirementWorkflowTransition {
    Planning,
    Abandoned,
    Superseded,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TransitionRequirementWorkflowCommand {
    pub owner_user_id: String,
    pub project_resource_id: String,
    pub source_conversation_id: String,
    pub plan_id: String,
    pub expected_revision: u64,
    pub expected_markdown_sha256: String,
    pub expected_binding_version: u64,
    pub transition: RequirementWorkflowTransition,
    #[serde(default)]
    pub revision_instruction: Option<String>,
}

impl TransitionRequirementWorkflowCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("project_resource_id", &self.project_resource_id)?;
        validate_identifier("source_conversation_id", &self.source_conversation_id)?;
        validate_identifier("plan_id", &self.plan_id)?;
        if self.expected_revision == 0
            || self.expected_revision > i64::MAX as u64
            || self.expected_binding_version == 0
            || self.expected_binding_version > i64::MAX as u64
        {
            return Err(
                "workflow revision and binding version must be positive signed 64-bit values"
                    .into(),
            );
        }
        if self.expected_markdown_sha256.len() != 64
            || !self
                .expected_markdown_sha256
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        {
            return Err("workflow markdown_sha256 must be a lowercase SHA-256 digest".into());
        }
        if let Some(instruction) = self.revision_instruction.as_deref() {
            validate_text("revision_instruction", instruction, 1_000)?;
        }
        if matches!(self.transition, RequirementWorkflowTransition::Planning)
            != self.revision_instruction.is_some()
        {
            return Err("only a planning transition requires revision_instruction".into());
        }
        Ok(())
    }
}
