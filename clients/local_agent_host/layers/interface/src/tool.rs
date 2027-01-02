// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::{validate_identifier, validate_text, LocalAgentRunRecord, LOCAL_AGENT_MAX_INPUT_BYTES};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashSet;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum LocalAgentToolExecutionRoute {
    Shared,
    Platform,
}

impl LocalAgentToolExecutionRoute {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Shared => "shared",
            Self::Platform => "platform",
        }
    }
}

pub const LOCAL_AGENT_LIST_TASKS_TOOL_NAME: &str = "list_tasks";
pub const LOCAL_AGENT_GET_TASK_TOOL_NAME: &str = "get_task";
pub const LOCAL_AGENT_DECIDE_TASK_ROUTE_TOOL_NAME: &str = "decide_task_route";
pub const LOCAL_AGENT_CREATE_TASK_TOOL_NAME: &str = "create_task";
pub const LOCAL_AGENT_CREATE_TASKS_TOOL_NAME: &str = "create_tasks_with_prerequisites";
pub const LOCAL_AGENT_CANCEL_TASK_TOOL_NAME: &str = "cancel_task";
pub const LOCAL_AGENT_RETRY_TASK_TOOL_NAME: &str = "retry_task";
pub const LOCAL_AGENT_WAIT_FOR_TASK_COMPLETION_TOOL_NAME: &str = "wait_for_task_completion";
pub const LOCAL_AGENT_GET_TASK_DEPENDENCY_GRAPH_TOOL_NAME: &str = "get_task_dependency_graph";
pub const LOCAL_AGENT_RESOLVE_TASK_FOLLOWUP_TOOL_NAME: &str = "resolve_task_followup";
pub const SEARCH_TASK_PLUGINS_TOOL_NAME: &str = "search_task_plugins";

/// Host-owned Task tools share one cross-layer identity so persistence, the in-process
/// scheduler, and external clients cannot silently disagree about who executes them.
pub const LOCAL_AGENT_TASK_TOOL_NAMES: [&str; 10] = [
    LOCAL_AGENT_LIST_TASKS_TOOL_NAME,
    LOCAL_AGENT_GET_TASK_TOOL_NAME,
    LOCAL_AGENT_CREATE_TASK_TOOL_NAME,
    LOCAL_AGENT_CREATE_TASKS_TOOL_NAME,
    LOCAL_AGENT_CANCEL_TASK_TOOL_NAME,
    LOCAL_AGENT_RETRY_TASK_TOOL_NAME,
    LOCAL_AGENT_WAIT_FOR_TASK_COMPLETION_TOOL_NAME,
    LOCAL_AGENT_GET_TASK_DEPENDENCY_GRAPH_TOOL_NAME,
    LOCAL_AGENT_RESOLVE_TASK_FOLLOWUP_TOOL_NAME,
    SEARCH_TASK_PLUGINS_TOOL_NAME,
];

pub const SEARCH_PROJECT_HISTORY_TOOL_NAME: &str = "search_project_history";

pub fn bound_history_project(input: &Value) -> Option<&str> {
    // Project history is partitioned by project alone. It cannot be exposed in a group.
    if crate::group_memory_identity(input).is_some() {
        return None;
    }
    input
        .get("project_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|project| !project.is_empty() && !project.chars().any(char::is_control))
}

pub const LOCAL_AGENT_SHARED_TOOL_NAMES: [&str; 29] = [
    LOCAL_AGENT_LIST_TASKS_TOOL_NAME,
    LOCAL_AGENT_GET_TASK_TOOL_NAME,
    LOCAL_AGENT_DECIDE_TASK_ROUTE_TOOL_NAME,
    LOCAL_AGENT_CREATE_TASK_TOOL_NAME,
    LOCAL_AGENT_CREATE_TASKS_TOOL_NAME,
    LOCAL_AGENT_CANCEL_TASK_TOOL_NAME,
    LOCAL_AGENT_RETRY_TASK_TOOL_NAME,
    LOCAL_AGENT_WAIT_FOR_TASK_COMPLETION_TOOL_NAME,
    LOCAL_AGENT_GET_TASK_DEPENDENCY_GRAPH_TOOL_NAME,
    LOCAL_AGENT_RESOLVE_TASK_FOLLOWUP_TOOL_NAME,
    SEARCH_TASK_PLUGINS_TOOL_NAME,
    "ask_user_prompt_key_values",
    "ask_user_prompt_choices",
    "ask_user_prompt_mixed_form",
    "notepad_list_folders",
    "notepad_list_notes",
    "notepad_read_note",
    "notepad_create_note",
    "notepad_update_note",
    "requirement_survey_create",
    "requirement_plan_save",
    "task_run_process_record_process",
    "task_run_process_allocate_service",
    "task_run_process_report_outcome",
    "tool_result_read",
    "tool_result_query",
    SEARCH_PROJECT_HISTORY_TOOL_NAME,
    "agent_skill_activate",
    "agent_skill_read_resource",
];

pub fn local_agent_tool_execution_route(
    profile_key: &str,
    tool_name: &str,
) -> LocalAgentToolExecutionRoute {
    let shared = LOCAL_AGENT_SHARED_TOOL_NAMES.contains(&tool_name)
        && (profile_key != "task_execution"
            || !matches!(
                tool_name,
                "agent_skill_activate" | "agent_skill_read_resource"
            ));
    if shared {
        LocalAgentToolExecutionRoute::Shared
    } else {
        LocalAgentToolExecutionRoute::Platform
    }
}

impl std::str::FromStr for LocalAgentToolExecutionRoute {
    type Err = String;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "shared" => Ok(Self::Shared),
            "platform" => Ok(Self::Platform),
            _ => Err(format!("unknown Local Agent tool execution route: {value}")),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalAgentToolCall {
    pub call_id: String,
    pub tool_name: String,
    #[serde(default)]
    pub arguments: Value,
    #[serde(default)]
    pub side_effecting: bool,
    #[serde(default)]
    pub requires_approval: bool,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum LocalAgentToolApprovalDecision {
    Approve,
    Reject,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum LocalAgentToolApprovalStatus {
    NotRequired,
    Pending,
    Approved,
    Rejected,
}

impl LocalAgentToolApprovalStatus {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::NotRequired => "not_required",
            Self::Pending => "pending",
            Self::Approved => "approved",
            Self::Rejected => "rejected",
        }
    }
}

impl std::str::FromStr for LocalAgentToolApprovalStatus {
    type Err = String;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "not_required" => Ok(Self::NotRequired),
            "pending" => Ok(Self::Pending),
            "approved" => Ok(Self::Approved),
            "rejected" => Ok(Self::Rejected),
            _ => Err(format!("unknown Local Agent tool approval status: {value}")),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ListPendingToolApprovalsCommand {
    pub owner_user_id: String,
    pub limit: u32,
}

impl ListPendingToolApprovalsCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        if !(1..=100).contains(&self.limit) {
            return Err("limit must be between 1 and 100".to_string());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DecideToolApprovalCommand {
    pub owner_user_id: String,
    pub invocation_id: String,
    pub expected_version: u64,
    pub decision: LocalAgentToolApprovalDecision,
    pub decided_by: String,
    pub reason: String,
}

impl DecideToolApprovalCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("invocation_id", &self.invocation_id)?;
        if self.expected_version == 0 {
            return Err("expected_version must be greater than zero".to_string());
        }
        validate_identifier("decided_by", &self.decided_by)?;
        validate_text("reason", &self.reason, 4_000)
    }
}

impl LocalAgentToolCall {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("call_id", &self.call_id)?;
        validate_identifier("tool_name", &self.tool_name)?;
        let size = serde_json::to_vec(&self.arguments)
            .map_err(|error| format!("tool arguments are not serializable: {error}"))?
            .len();
        if size > LOCAL_AGENT_MAX_INPUT_BYTES {
            return Err(format!(
                "tool arguments exceed the {LOCAL_AGENT_MAX_INPUT_BYTES} byte limit"
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalAgentToolBatch {
    pub batch_id: String,
    pub calls: Vec<LocalAgentToolCall>,
}

impl LocalAgentToolBatch {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("batch_id", &self.batch_id)?;
        if self.calls.is_empty() || self.calls.len() > 128 {
            return Err("tool batch must contain 1..=128 calls".to_string());
        }
        let mut call_ids = HashSet::with_capacity(self.calls.len());
        for call in &self.calls {
            call.validate()?;
            if !call_ids.insert(call.call_id.as_str()) {
                return Err(format!(
                    "tool batch contains duplicate call_id: {}",
                    call.call_id
                ));
            }
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ClaimNextToolCommand {
    pub owner_user_id: String,
    pub worker_id: String,
    pub lease_duration_ms: u64,
    #[serde(default)]
    pub include_tool_names: Option<Vec<String>>,
    #[serde(default)]
    pub exclude_tool_names: Vec<String>,
    /// Worker-owned routing boundary. External callers cannot use this field to claim
    /// Host-owned work; the coordinator overwrites it with `platform`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution_route: Option<LocalAgentToolExecutionRoute>,
}

impl ClaimNextToolCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("worker_id", &self.worker_id)?;
        if !(1_000..=300_000).contains(&self.lease_duration_ms) {
            return Err("lease_duration_ms must be between 1000 and 300000".to_string());
        }
        if self
            .include_tool_names
            .as_ref()
            .is_some_and(|names| names.is_empty())
        {
            return Err("include_tool_names cannot be an empty list".to_string());
        }
        let included =
            validate_tool_names("include_tool_names", self.include_tool_names.as_deref())?;
        let excluded = validate_tool_names("exclude_tool_names", Some(&self.exclude_tool_names))?;
        if included.iter().any(|name| excluded.contains(name)) {
            return Err("a tool cannot be both included and excluded".to_string());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RenewToolClaimCommand {
    pub owner_user_id: String,
    pub invocation_id: String,
    pub claim_token: String,
    pub expected_version: u64,
    pub lease_duration_ms: u64,
}

impl RenewToolClaimCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("invocation_id", &self.invocation_id)?;
        validate_identifier("claim_token", &self.claim_token)?;
        if self.expected_version == 0 {
            return Err("expected_version must be greater than zero".to_string());
        }
        if !(1_000..=300_000).contains(&self.lease_duration_ms) {
            return Err("lease_duration_ms must be between 1000 and 300000".to_string());
        }
        Ok(())
    }
}

fn validate_tool_names<'a>(
    field: &str,
    names: Option<&'a [String]>,
) -> Result<HashSet<&'a str>, String> {
    let names = names.unwrap_or_default();
    if names.len() > 128 {
        return Err(format!("{field} must contain at most 128 items"));
    }
    let mut unique = HashSet::with_capacity(names.len());
    for name in names {
        validate_identifier(field, name)?;
        if !unique.insert(name.as_str()) {
            return Err(format!("{field} contains a duplicate tool name: {name}"));
        }
    }
    Ok(unique)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CommitToolCommand {
    pub owner_user_id: String,
    pub invocation_id: String,
    pub claim_token: String,
    pub expected_version: u64,
    pub outcome: LocalAgentToolOutcome,
}

pub const READ_IMAGE_TOOL_NAME: &str = "read_image";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ResolveToolAttachmentCommand {
    pub owner_user_id: String,
    pub invocation_id: String,
    pub claim_token: String,
    pub expected_version: u64,
}

impl ResolveToolAttachmentCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("invocation_id", &self.invocation_id)?;
        validate_identifier("claim_token", &self.claim_token)?;
        if self.expected_version == 0 {
            return Err("expected_version must be greater than zero".into());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct InterpretAttachmentImageCommand {
    pub owner_user_id: String,
    pub invocation_id: String,
    pub claim_token: String,
    pub expected_version: u64,
    pub image_url: String,
}

impl InterpretAttachmentImageCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("invocation_id", &self.invocation_id)?;
        validate_identifier("claim_token", &self.claim_token)?;
        if self.expected_version == 0 {
            return Err("expected_version must be greater than zero".into());
        }
        let Some((format, encoded)) = self.image_url.split_once(',') else {
            return Err("image_url must contain an inline verified image".into());
        };
        if !matches!(
            format,
            "data:image/png;base64" | "data:image/jpeg;base64" | "data:image/webp;base64"
        ) || encoded.is_empty()
            || encoded.len() > (2 * 1024 * 1024usize).div_ceil(3) * 4
            || !encoded
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'+' | b'/' | b'='))
        {
            return Err("image_url must contain a bounded inline PNG, JPEG or WebP".into());
        }
        Ok(())
    }
}

impl CommitToolCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("invocation_id", &self.invocation_id)?;
        validate_identifier("claim_token", &self.claim_token)?;
        if self.expected_version == 0 {
            return Err("expected_version must be greater than zero".to_string());
        }
        self.outcome.validate()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum LocalAgentToolOutcome {
    Succeeded {
        #[serde(default)]
        output: Value,
    },
    Failed {
        error: String,
        #[serde(default)]
        detail: Value,
    },
    NeedsReview {
        reason: String,
        #[serde(default)]
        detail: Value,
    },
}

/// Safe, bounded evidence for terminal receipts and paged model results.
/// Raw streams, error text, arguments and credentials stay in the tool ledger.
pub fn tool_failure_evidence(detail: &Value) -> Value {
    let mut fields = serde_json::Map::new();
    for key in [
        "timed_out",
        "truncated",
        "side_effects_started",
        "automatic_retry_safe",
    ] {
        if detail[key].is_boolean() {
            fields.insert(key.to_string(), detail[key].clone());
        }
    }
    for key in ["exit_code", "timeout_seconds", "deadline_seconds"] {
        if detail[key].is_number() {
            fields.insert(key.to_string(), detail[key].clone());
        }
    }
    if detail["remote_completion"] == "unknown" {
        fields.insert(
            "remote_completion".into(),
            detail["remote_completion"].clone(),
        );
    }
    if matches!(
        detail["error_code"].as_str(),
        Some(
            "remote_timeout"
                | "connection_failed"
                | "result_unknown"
                | "ssh_not_started"
                | "remote_command_result_timeout"
                | "executor_unavailable"
        )
    ) {
        fields.insert("error_code".into(), detail["error_code"].clone());
    }
    if ["stdout", "stderr"]
        .iter()
        .any(|key| detail[*key].as_str().is_some_and(|text| !text.is_empty()))
    {
        fields.insert("has_output".into(), Value::Bool(true));
    }
    Value::Object(fields)
}

impl LocalAgentToolOutcome {
    pub fn validate(&self) -> Result<(), String> {
        match self {
            Self::Succeeded { .. } => Ok(()),
            Self::Failed { error, .. } => validate_text("error", error, 8_000),
            Self::NeedsReview { reason, .. } => validate_text("reason", reason, 4_000),
        }
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum LocalAgentToolStatus {
    Pending,
    Running,
    Succeeded,
    Failed,
    NeedsReview,
}

impl LocalAgentToolStatus {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Running => "running",
            Self::Succeeded => "succeeded",
            Self::Failed => "failed",
            Self::NeedsReview => "needs_review",
        }
    }
}

impl std::str::FromStr for LocalAgentToolStatus {
    type Err = String;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "pending" => Ok(Self::Pending),
            "running" => Ok(Self::Running),
            "succeeded" => Ok(Self::Succeeded),
            "failed" => Ok(Self::Failed),
            "needs_review" => Ok(Self::NeedsReview),
            _ => Err(format!("unknown Local Agent tool status: {value}")),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalAgentToolInvocationRecord {
    pub invocation_id: String,
    pub run_id: String,
    pub batch_id: String,
    pub call_id: String,
    pub tool_name: String,
    pub execution_route: LocalAgentToolExecutionRoute,
    pub arguments: Value,
    pub side_effecting: bool,
    pub requires_approval: bool,
    pub approval_status: LocalAgentToolApprovalStatus,
    pub approval_decided_by: Option<String>,
    pub approval_reason: Option<String>,
    pub approval_decided_at_unix_ms: Option<i64>,
    pub status: LocalAgentToolStatus,
    pub result: Option<Value>,
    pub error: Option<String>,
    pub version: u64,
    pub claim_token: Option<String>,
    pub claim_until_unix_ms: Option<i64>,
    pub created_at_unix_ms: i64,
    pub updated_at_unix_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalAgentToolClaim {
    pub worker_id: String,
    pub claim_token: String,
    pub invocation: LocalAgentToolInvocationRecord,
    /// Shared-runtime preflight decision. Native workers must commit this outcome without
    /// executing the platform tool, so Skill gates cannot be bypassed by leaving Rust's
    /// in-process tool scheduler.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preflight_outcome: Option<LocalAgentToolOutcome>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalAgentToolCommitResult {
    pub invocation: LocalAgentToolInvocationRecord,
    pub run: LocalAgentRunRecord,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalAgentToolApprovalResult {
    pub invocation: LocalAgentToolInvocationRecord,
    pub run: LocalAgentRunRecord,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn claim_filter_rejects_overlap_and_duplicates() {
        let overlap = ClaimNextToolCommand {
            owner_user_id: "user-1".to_string(),
            worker_id: "worker-1".to_string(),
            lease_duration_ms: 10_000,
            include_tool_names: Some(vec!["create_task".to_string()]),
            exclude_tool_names: vec!["create_task".to_string()],
            execution_route: None,
        };
        assert!(overlap.validate().is_err());

        let duplicates = ClaimNextToolCommand {
            owner_user_id: "user-1".to_string(),
            worker_id: "worker-1".to_string(),
            lease_duration_ms: 10_000,
            include_tool_names: None,
            exclude_tool_names: vec!["read_file".to_string(), "read_file".to_string()],
            execution_route: None,
        };
        assert!(duplicates.validate().is_err());
    }

    #[test]
    fn tool_claim_renewal_validates_version_and_lease_bounds() {
        let valid = RenewToolClaimCommand {
            owner_user_id: "user-1".to_string(),
            invocation_id: "invocation-1".to_string(),
            claim_token: "claim-1".to_string(),
            expected_version: 2,
            lease_duration_ms: 30_000,
        };
        assert!(valid.validate().is_ok());

        let mut invalid = valid.clone();
        invalid.expected_version = 0;
        assert!(invalid.validate().is_err());
        invalid.expected_version = 2;
        invalid.lease_duration_ms = 999;
        assert!(invalid.validate().is_err());
        invalid.lease_duration_ms = 300_001;
        assert!(invalid.validate().is_err());
    }

    #[test]
    fn every_task_tool_is_owned_by_the_shared_runtime() {
        for name in LOCAL_AGENT_TASK_TOOL_NAMES {
            assert_eq!(
                local_agent_tool_execution_route("main_chat", name),
                LocalAgentToolExecutionRoute::Shared,
                "Task tool {name} lost its shared-runtime owner"
            );
        }
        assert_eq!(
            local_agent_tool_execution_route("task_execution", "agent_skill_activate"),
            LocalAgentToolExecutionRoute::Platform
        );
        assert_eq!(
            local_agent_tool_execution_route("main_chat", "agent_skill_activate"),
            LocalAgentToolExecutionRoute::Shared
        );
    }
}
