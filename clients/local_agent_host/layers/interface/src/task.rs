// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::task_write_scope::{local_task_write_scope, local_task_write_scope_overlap};
use crate::{validate_identifier, validate_text, LocalAgentRunStatus, LOCAL_AGENT_MAX_INPUT_BYTES};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{HashMap, HashSet, VecDeque};
use std::str::FromStr;

mod dependencies;
mod direct_project;
use dependencies::{validate_dependencies, validate_parallel_write_ownership};

pub const LOCAL_TASK_GRAPH_MAX_TASKS: usize = 128;
pub const LOCAL_TASK_GRAPH_MAX_DEPENDENCIES: usize = 512;
pub const LOCAL_TASK_MAX_OWNED_PATHS: usize = 200;
pub const LOCAL_TASK_MAX_OWNED_PATH_BYTES: usize = 4_096;

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum LocalTaskGraphNotificationPolicy {
    #[default]
    ProgressSummary,
    AllTasks,
    Milestones,
    GraphSummary,
}

impl LocalTaskGraphNotificationPolicy {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ProgressSummary => "progress_summary",
            Self::AllTasks => "all_tasks",
            Self::Milestones => "milestones",
            Self::GraphSummary => "graph_summary",
        }
    }

    pub const fn default_for_task_count(task_count: usize) -> Self {
        // Legacy graphs without a persisted policy retain their original behavior.
        // New batch creation explicitly freezes Default (progress_summary).
        if task_count > 1 {
            Self::GraphSummary
        } else {
            Self::AllTasks
        }
    }
}

impl FromStr for LocalTaskGraphNotificationPolicy {
    type Err = String;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "progress_summary" => Ok(Self::ProgressSummary),
            "all_tasks" => Ok(Self::AllTasks),
            "milestones" => Ok(Self::Milestones),
            "graph_summary" => Ok(Self::GraphSummary),
            _ => Err(format!("unknown Task graph notification policy: {value}")),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalTaskSpec {
    pub task_id: String,
    pub title: String,
    pub profile_key: String,
    pub model_config_ref: String,
    pub model_config_revision: String,
    pub capability_policy_revision: String,
    #[serde(default)]
    pub input: Value,
    pub max_iterations: u32,
}

impl LocalTaskSpec {
    fn validate(&self) -> Result<(), String> {
        validate_identifier("task_id", &self.task_id)?;
        let title = self.title.trim();
        if title.is_empty() || title.len() > 1_000 || title.contains('\0') {
            return Err("title must be 1..=1000 characters without NUL".to_string());
        }
        validate_identifier("profile_key", &self.profile_key)?;
        validate_identifier("model_config_ref", &self.model_config_ref)?;
        validate_identifier("model_config_revision", &self.model_config_revision)?;
        validate_identifier(
            "capability_policy_revision",
            &self.capability_policy_revision,
        )?;
        if self.max_iterations == 0 {
            return Err("max_iterations must be greater than zero".to_string());
        }
        let input_size = serde_json::to_vec(&self.input)
            .map_err(|error| format!("task input is not serializable: {error}"))?
            .len();
        if input_size > LOCAL_AGENT_MAX_INPUT_BYTES {
            return Err(format!(
                "task input exceeds the {LOCAL_AGENT_MAX_INPUT_BYTES} byte limit"
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Hash)]
pub struct LocalTaskDependency {
    pub task_id: String,
    pub prerequisite_task_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CreateTaskGraphCommand {
    pub graph_id: String,
    pub owner_user_id: String,
    pub source_entity_type: String,
    pub source_entity_id: String,
    pub tasks: Vec<LocalTaskSpec>,
    #[serde(default)]
    pub dependencies: Vec<LocalTaskDependency>,
}

impl CreateTaskGraphCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("graph_id", &self.graph_id)?;
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("source_entity_type", &self.source_entity_type)?;
        validate_identifier("source_entity_id", &self.source_entity_id)?;
        if self.tasks.is_empty() || self.tasks.len() > LOCAL_TASK_GRAPH_MAX_TASKS {
            return Err(format!(
                "tasks must contain 1..={LOCAL_TASK_GRAPH_MAX_TASKS} items"
            ));
        }
        if self.dependencies.len() > LOCAL_TASK_GRAPH_MAX_DEPENDENCIES {
            return Err(format!(
                "dependencies must contain at most {LOCAL_TASK_GRAPH_MAX_DEPENDENCIES} items"
            ));
        }
        let mut task_ids = HashSet::new();
        for task in &self.tasks {
            task.validate()?;
            if !task_ids.insert(task.task_id.as_str()) {
                return Err(format!("task_id is duplicated: {}", task.task_id));
            }
        }
        resolve_local_task_graph_notification_policy(
            self.tasks.iter().map(|task| &task.input),
            self.tasks.len(),
        )?;
        validate_dependencies(&task_ids, &self.dependencies)?;
        validate_parallel_write_ownership(&self.tasks, &self.dependencies)
    }
}

pub fn resolve_local_task_graph_notification_policy<'a>(
    inputs: impl IntoIterator<Item = &'a Value>,
    task_count: usize,
) -> Result<LocalTaskGraphNotificationPolicy, String> {
    let mut declared = None;
    let mut mixed = false;
    for input in inputs {
        if let Some(value) = input.get("notification_milestone") {
            if !value.is_boolean() {
                return Err("notification_milestone must be a boolean".to_string());
            }
        }
        let Some(value) = input.get("graph_notification_policy") else {
            continue;
        };
        let value = value
            .as_str()
            .ok_or_else(|| "graph_notification_policy must be a string".to_string())?;
        let policy = LocalTaskGraphNotificationPolicy::from_str(value)?;
        mixed |= declared.is_some_and(|previous| previous != policy);
        declared = Some(policy);
    }
    Ok(declared
        .filter(|_| !mixed)
        .unwrap_or_else(|| LocalTaskGraphNotificationPolicy::default_for_task_count(task_count)))
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GetTaskGraphCommand {
    pub owner_user_id: String,
    pub graph_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GetTaskGraphForTaskCommand {
    pub owner_user_id: String,
    pub task_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GetMessageTaskGraphCommand {
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub summary_only: bool,
    pub owner_user_id: String,
    pub source_conversation_id: String,
    pub source_turn_id: String,
    #[serde(default)]
    pub source_user_message_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GetTaskRunsCommand {
    pub owner_user_id: String,
    pub task_id: String,
    pub limit: u32,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum LocalTaskGraphListScope {
    Active,
    Terminal,
    #[default]
    All,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ListTaskGraphsCommand {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    pub owner_user_id: String,
    #[serde(default)]
    pub scope: LocalTaskGraphListScope,
    #[serde(default)]
    pub source_entity_type: Option<String>,
    #[serde(default)]
    pub source_entity_id: Option<String>,
    pub before_updated_at_unix_ms: Option<i64>,
    pub before_graph_id: Option<String>,
    pub limit: u32,
}

impl ListTaskGraphsCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        if let Some(project) = self.project_id.as_deref() {
            validate_identifier("project_id", project)?;
        }
        match (
            self.source_entity_type.as_deref(),
            self.source_entity_id.as_deref(),
        ) {
            (None, None) => {}
            (Some(entity_type), Some(entity_id)) => {
                validate_identifier("source_entity_type", entity_type)?;
                validate_identifier("source_entity_id", entity_id)?;
            }
            _ => {
                return Err(
                    "source_entity_type and source_entity_id must be supplied together".to_string(),
                );
            }
        }
        if !(1..=100).contains(&self.limit) {
            return Err("limit must be between 1 and 100".to_string());
        }
        match (
            self.before_updated_at_unix_ms,
            self.before_graph_id.as_deref(),
        ) {
            (None, None) => Ok(()),
            (Some(timestamp), Some(graph_id)) if timestamp >= 0 => {
                validate_identifier("before_graph_id", graph_id)
            }
            _ => Err(
                "before_updated_at_unix_ms and before_graph_id must be supplied together"
                    .to_string(),
            ),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CancelTaskCommand {
    pub owner_user_id: String,
    pub task_id: String,
    pub expected_version: Option<u64>,
    pub reason: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub replacement_task_ids: Vec<String>,
}

impl CancelTaskCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("task_id", &self.task_id)?;
        if self.expected_version == Some(0) {
            return Err("expected_version must be greater than zero".to_string());
        }
        validate_text("reason", &self.reason, 4_000)?;
        if self.replacement_task_ids.len() > LOCAL_TASK_GRAPH_MAX_TASKS {
            return Err(format!(
                "replacement_task_ids must contain at most {LOCAL_TASK_GRAPH_MAX_TASKS} items"
            ));
        }
        let mut unique = HashSet::new();
        for replacement_task_id in &self.replacement_task_ids {
            validate_identifier("replacement_task_id", replacement_task_id)?;
            if replacement_task_id == &self.task_id {
                return Err("a cancelled task cannot replace itself".to_string());
            }
            if !unique.insert(replacement_task_id) {
                return Err("replacement_task_ids contains a duplicate".to_string());
            }
        }
        Ok(())
    }
}

/// The app resolves the actual conversation message. Never derive it from a tool argument.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct TaskGuidanceSource {
    pub sender_kind: String,
    pub content: String,
}

/// Additional steps explicitly selected by the same Agent in a single work item.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct TaskGuidanceTarget {
    pub graph_id: String,
    pub task_id: String,
    pub run_id: String,
    pub source_message_id: String,
    pub expected_version: u64,
}

/// Supplement an attempt or a queued task without changing grants or identity.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct GuideTaskCommand {
    pub owner_user_id: String,
    pub task_id: String,
    pub graph_id: String,
    pub run_id: String,
    pub room_id: String,
    pub agent_id: String,
    pub source_message_id: String,
    pub message_id: String,
    pub expected_version: u64,
    pub instruction: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<TaskGuidanceSource>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_order: Option<i64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub also: Vec<TaskGuidanceTarget>,
}

impl GuideTaskCommand {
    pub fn validate(&self) -> Result<(), String> {
        for (key, value) in [
            ("owner_user_id", &self.owner_user_id),
            ("task_id", &self.task_id),
            ("graph_id", &self.graph_id),
            ("room_id", &self.room_id),
            ("agent_id", &self.agent_id),
            ("source_message_id", &self.source_message_id),
            ("message_id", &self.message_id),
        ] {
            validate_identifier(key, value)?;
        }
        if self.expected_version == 0 || self.expected_version > i64::MAX as u64 {
            return Err("invalid task version".into());
        }
        if self
            .source_order
            .is_some_and(|n| n <= 0 || self.source.is_none())
        {
            return Err("invalid task update order".into());
        }
        // Empty run_id denotes a versioned queue entry with no active attempt.
        if !self.run_id.is_empty() {
            validate_identifier("run_id", &self.run_id)?;
        }
        let mut targets = HashSet::from([&self.graph_id]);
        for target in &self.also {
            if !targets.insert(&target.graph_id) {
                return Err("duplicate task guidance target".into());
            }
            self.for_target(target).validate()?;
        }
        if let Some(source) = &self.source {
            if self.source_message_id == self.message_id
                || !matches!(source.sender_kind.as_str(), "human" | "agent")
            {
                return Err("invalid task update source".into());
            }
            validate_text("source.content", &source.content, 8_000)?;
        }
        validate_text("instruction", &self.instruction, 8_000)
    }

    pub fn for_target(&self, target: &TaskGuidanceTarget) -> Self {
        Self {
            graph_id: target.graph_id.clone(),
            task_id: target.task_id.clone(),
            run_id: target.run_id.clone(),
            source_message_id: target.source_message_id.clone(),
            expected_version: target.expected_version,
            owner_user_id: self.owner_user_id.clone(),
            room_id: self.room_id.clone(),
            agent_id: self.agent_id.clone(),
            message_id: self.message_id.clone(),
            instruction: self.instruction.clone(),
            source: self.source.clone(),
            source_order: self.source_order,
            also: vec![],
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct TaskResumeMessage {
    pub room_id: String,
    pub agent_id: String,
    pub message_id: String,
    pub source_order: i64,
    pub source: TaskGuidanceSource,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RetryTaskCommand {
    pub owner_user_id: String,
    pub task_id: String,
    pub expected_version: u64,
    #[serde(default)]
    pub retry_instruction: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub coordinator_run_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume_message: Option<TaskResumeMessage>,
}

impl RetryTaskCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("task_id", &self.task_id)?;
        if self.expected_version == 0 {
            return Err("expected_version must be greater than zero".to_string());
        }
        if let Some(instruction) = self.retry_instruction.as_deref() {
            validate_text("retry_instruction", instruction, 8_000)?;
        }
        if let Some(run_id) = self.coordinator_run_id.as_deref() {
            validate_identifier("coordinator_run_id", run_id)?;
        }
        if let Some(message) = &self.resume_message {
            if self.coordinator_run_id.is_some()
                || message.source_order <= 0
                || !matches!(message.source.sender_kind.as_str(), "human" | "agent")
            {
                return Err("invalid task resume source".into());
            }
            validate_identifier("room_id", &message.room_id)?;
            validate_identifier("agent_id", &message.agent_id)?;
            validate_identifier("message_id", &message.message_id)?;
            validate_text("source.content", &message.source.content, 8_000)?;
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RestartTaskCommand {
    pub owner_user_id: String,
    pub task_id: String,
    pub expected_version: u64,
    pub reason: String,
}

impl RestartTaskCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("task_id", &self.task_id)?;
        if self.expected_version == 0 {
            return Err("expected_version must be greater than zero".to_string());
        }
        validate_text("reason", &self.reason, 4_000)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct StartTaskWithoutTerminalCommand {
    pub owner_user_id: String,
    pub task_id: String,
    pub expected_version: u64,
}

impl StartTaskWithoutTerminalCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("task_id", &self.task_id)?;
        if self.expected_version == 0 {
            return Err("expected_version must be greater than zero".to_string());
        }
        Ok(())
    }
}

impl GetTaskGraphCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("graph_id", &self.graph_id)
    }
}

impl GetTaskGraphForTaskCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("task_id", &self.task_id)
    }
}

impl GetMessageTaskGraphCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("source_conversation_id", &self.source_conversation_id)?;
        validate_identifier("source_turn_id", &self.source_turn_id)?;
        if let Some(message_id) = self.source_user_message_id.as_deref() {
            validate_identifier("source_user_message_id", message_id)?;
        }
        Ok(())
    }
}

impl GetTaskRunsCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("owner_user_id", &self.owner_user_id)?;
        validate_identifier("task_id", &self.task_id)?;
        if !(1..=100).contains(&self.limit) {
            return Err("limit must be between 1 and 100".to_string());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum LocalTaskStatus {
    Pending,
    Ready,
    Running,
    Succeeded,
    Failed,
    Cancelled,
    Blocked,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum LocalTaskGraphStatus {
    Pending,
    Running,
    Succeeded,
    Failed,
    Cancelled,
}

impl LocalTaskGraphStatus {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Running => "running",
            Self::Succeeded => "succeeded",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
        }
    }

    pub fn derive(tasks: &[LocalTaskRecord]) -> Self {
        let mut facts = TaskGraphProgress::default();
        for task in tasks {
            facts.observe(task.status, task.active_run_id.is_some());
        }
        facts.status()
    }
}

/// Compact facts shared by the paged index and full graph. A queued Run already
/// represents progress, even before a worker changes its Task from ready to running.
#[derive(Default, Debug, Clone, Copy)]
pub struct TaskGraphProgress {
    pub has_waiting: bool,
    pub has_run: bool,
    pub has_running: bool,
    pub has_succeeded: bool,
    pub has_failed: bool,
    pub has_cancelled: bool,
    pub has_blocked: bool,
}

impl TaskGraphProgress {
    pub fn observe(&mut self, status: LocalTaskStatus, has_run: bool) {
        use LocalTaskStatus::*;
        self.has_run |= has_run;
        match status {
            Pending | Ready => self.has_waiting = true,
            Running => self.has_running = true,
            Succeeded => self.has_succeeded = true,
            Failed => self.has_failed = true,
            Cancelled => self.has_cancelled = true,
            Blocked => self.has_blocked = true,
        }
    }

    pub const fn status(self) -> LocalTaskGraphStatus {
        use LocalTaskGraphStatus::*;
        if self.has_running {
            Running
        } else if self.has_waiting {
            if self.has_run
                || self.has_succeeded
                || self.has_failed
                || self.has_cancelled
                || self.has_blocked
            {
                Running
            } else {
                Pending
            }
        } else if self.has_failed {
            Failed
        } else if self.has_cancelled {
            Cancelled
        } else if self.has_blocked {
            Failed
        } else {
            Succeeded
        }
    }
}

impl FromStr for LocalTaskGraphStatus {
    type Err = String;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "pending" => Ok(Self::Pending),
            "running" => Ok(Self::Running),
            "succeeded" => Ok(Self::Succeeded),
            "failed" => Ok(Self::Failed),
            "cancelled" => Ok(Self::Cancelled),
            _ => Err(format!("unknown task graph status: {value}")),
        }
    }
}

impl LocalTaskStatus {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Ready => "ready",
            Self::Running => "running",
            Self::Succeeded => "succeeded",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
            Self::Blocked => "blocked",
        }
    }
}

impl FromStr for LocalTaskStatus {
    type Err = String;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "pending" => Ok(Self::Pending),
            "ready" => Ok(Self::Ready),
            "running" => Ok(Self::Running),
            "succeeded" => Ok(Self::Succeeded),
            "failed" => Ok(Self::Failed),
            "cancelled" => Ok(Self::Cancelled),
            "blocked" => Ok(Self::Blocked),
            _ => Err(format!("unknown task status: {value}")),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalTaskRecord {
    pub graph_id: String,
    pub owner_user_id: String,
    pub source_entity_type: String,
    pub source_entity_id: String,
    pub task_id: String,
    pub title: String,
    pub profile_key: String,
    pub model_config_ref: String,
    pub model_config_revision: String,
    pub capability_policy_revision: String,
    pub input: Value,
    pub max_iterations: u32,
    pub status: LocalTaskStatus,
    /// Host presentation only. Scheduling and mutation checks always use status.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_status: Option<String>,
    /// The serving Host supports a scoped, read-only evidence query for this Task.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run_evidence_version: Option<u8>,
    pub active_run_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal_run_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal_run_status: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cancel_reason: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub replacement_task_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cancelled_because_task_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_summary: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_status: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_reason: Option<String>,
    pub version: u64,
    pub created_at_unix_ms: i64,
    pub updated_at_unix_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalTaskGraph {
    pub graph_id: String,
    pub owner_user_id: String,
    pub source_entity_type: String,
    pub source_entity_id: String,
    pub status: LocalTaskGraphStatus,
    pub tasks: Vec<LocalTaskRecord>,
    pub dependencies: Vec<LocalTaskDependency>,
    pub created_at_unix_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalTaskGraphSummary {
    pub graph_id: String,
    pub owner_user_id: String,
    pub source_entity_type: String,
    pub source_entity_id: String,
    pub status: LocalTaskGraphStatus,
    pub task_count: u32,
    pub succeeded_task_count: u32,
    pub created_at_unix_ms: i64,
    pub updated_at_unix_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalTaskGraphPage {
    pub graphs: Vec<LocalTaskGraphSummary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delivery_tasks: Option<Vec<crate::LocalDeliveryTask>>,
    pub next_before_updated_at_unix_ms: Option<i64>,
    pub next_before_graph_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalMessageTaskGraphRunSummary {
    pub run_id: String,
    pub owner_entity_id: String,
    pub status: LocalAgentRunStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal_outcome: Option<Value>,
    pub next_attempt_at_unix_ms: Option<i64>,
    pub created_at_unix_ms: i64,
    pub updated_at_unix_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalTaskWriteLockBlocker {
    pub task_id: String,
    pub title: String,
    pub paused: bool,
    #[serde(default)]
    pub can_start_without_terminal: bool,
}

/// Display and manual actions for this graph snapshot only.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LocalMessageTaskPresentation {
    pub status: String,
    pub can_retry: bool,
    pub can_cancel: bool,
    pub can_force_restart: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalMessageTaskGraphNode {
    pub task: LocalTaskRecord,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub presentation: Option<LocalMessageTaskPresentation>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub write_lock_blocker: Option<LocalTaskWriteLockBlocker>,
    #[serde(default)]
    pub latest_run: Option<LocalMessageTaskGraphRunSummary>,
    pub depth: u32,
    pub is_root: bool,
    pub is_current_message: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LocalMessageTaskGraphEdge {
    pub source_task_id: String,
    pub target_task_id: String,
    pub kind: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalMessageTaskGraph {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub refresh_policy: Option<crate::LocalTaskGraphRefreshPolicy>,
    pub root_task_ids: Vec<String>,
    pub nodes: Vec<LocalMessageTaskGraphNode>,
    pub edges: Vec<LocalMessageTaskGraphEdge>,
    pub source_conversation_id: String,
    pub source_turn_id: String,
    pub source_user_message_id: Option<String>,
}

#[cfg(test)]
#[path = "task_tests.rs"]
mod tests;
