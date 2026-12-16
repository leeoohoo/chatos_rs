// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

#[path = "task_creation.rs"]
mod task_creation;

use self::task_creation::{
    normalize_task_owned_paths,
    task_graph_builder::{create_batch_graph, create_single_graph, source_task_request_sha256},
    validate_task_context_package, GitEvidenceRequirement,
    TaskPluginReleaseSnapshot,
};
pub(super) use self::task_creation::{
    CreateTaskItem, RequiredTaskPolicy, TaskPluginHint, TaskRequirement, TaskScheduleArgs,
    TaskVerificationContract,
};
use super::{
    task_contract::bind_task_requirements,
    task_tool_definitions::*,
    task_tool_source_context::source_conversation_context,
    task_tool_support::*,
};
use crate::LocalToolExecutor;
use async_trait::async_trait;
use chatos_local_agent_ports::LocalTaskListFilter;
use chatos_local_agent_protocol::{
    HostCommand, HostRequestEnvelope,
    LocalAgentRunRecord, LocalAgentToolInvocationRecord, LocalAgentToolOutcome,
    LocalConversationAttachmentSpec, LocalTaskGraphNotificationPolicy, LocalTaskRecord,
    LocalTaskStatus,
    LOCAL_AGENT_PROTOCOL_VERSION,
};
use chatos_local_agent_runtime::LocalAgentRuntime;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{HashSet, VecDeque},
    sync::Arc,
};

#[derive(Clone)]
pub struct LocalTaskToolExecutor {
    pub(super) runtime: Arc<LocalAgentRuntime>,
    pub(super) owner_user_id: String,
}

impl LocalTaskToolExecutor {
    pub fn new(
        runtime: Arc<LocalAgentRuntime>,
        owner_user_id: impl Into<String>,
    ) -> Result<Self, String> {
        let owner_user_id = owner_user_id.into().trim().to_string();
        if owner_user_id.is_empty() || owner_user_id.len() > 256 {
            return Err("Task tool owner must be 1..=256 characters".to_string());
        }
        Ok(Self {
            runtime,
            owner_user_id,
        })
    }

    async fn resolve_context_attachments(
        &self,
        parent: &LocalAgentRunRecord,
        conversation_id: &str,
        attachment_refs: &[String],
    ) -> Result<Vec<LocalConversationAttachmentSpec>, String> {
        let current = parent
            .input
            .get("attachments")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .map(|value| {
                serde_json::from_value::<LocalConversationAttachmentSpec>(value.clone())
                    .map_err(|error| format!("decode current attachment failed: {error}"))
            })
            .collect::<Result<Vec<_>, _>>()?;
        let mut selected = Vec::with_capacity(attachment_refs.len());
        for reference in attachment_refs {
            let attachment = if let Some(attachment) = current
                .iter()
                .find(|attachment| attachment.authorized_local_ref == *reference)
                .cloned()
            {
                attachment
            } else {
                let record = self
                    .runtime
                    .conversation_attachment_by_ref(
                        &parent.owner_user_id,
                        conversation_id,
                        reference,
                    )
                    .await
                    .map_err(|error| error.to_string())?
                    .ok_or_else(|| {
                        format!(
                            "attachment reference is unavailable in the source conversation: {reference}"
                        )
                    })?;
                LocalConversationAttachmentSpec {
                    attachment_id: record.attachment_id,
                    display_name: record.display_name,
                    media_type: record.media_type,
                    byte_size: record.byte_size,
                    sha256: record.sha256,
                    authorized_local_ref: record.authorized_local_ref,
                    metadata: record.metadata,
                }
            };
            attachment.validate()?;
            selected.push(attachment);
        }
        Ok(selected)
    }

    async fn replacement_chain(
        &self,
        owner_user_id: &str,
        conversation_id: &str,
        requested: &LocalTaskRecord,
    ) -> Result<Vec<LocalTaskRecord>, String> {
        const MAX_REPLACEMENT_TASKS: usize = 64;
        let mut pending = VecDeque::from(requested.replacement_task_ids.clone());
        let mut visited = HashSet::from([requested.task_id.clone()]);
        let mut chain = Vec::new();
        while let Some(task_id) = pending.pop_front() {
            if !visited.insert(task_id.clone()) {
                continue;
            }
            if visited.len() > MAX_REPLACEMENT_TASKS {
                return Err("Task replacement chain exceeds the 64 Task safety limit".to_string());
            }
            let task = self
                .runtime
                .get_task_for_conversation(owner_user_id, conversation_id, &task_id)
                .await
                .map_err(|error| error.to_string())?
                .ok_or_else(|| format!("replacement Task not found: {task_id}"))?;
            pending.extend(task.replacement_task_ids.iter().cloned());
            chain.push(task);
        }
        Ok(chain)
    }

}

#[async_trait]
impl LocalToolExecutor for LocalTaskToolExecutor {
    async fn execute_tool(
        &self,
        invocation: &LocalAgentToolInvocationRecord,
    ) -> Result<LocalAgentToolOutcome, String> {
        let parent = self.parent_run(&invocation.run_id).await?;
        if parent.owner_user_id != self.owner_user_id || parent.profile_key != "main_chat" {
            return Err("Task tools are available only to the active local Main Chat".to_string());
        }
        let source_context = source_conversation_context(&parent);
        let conversation_id = source_context
            .conversation_id
            .as_deref()
            .ok_or_else(|| "Task tools require an active conversation context".to_string())?;
        // Only errors before the first mutation are known to have no effects. Never infer
        // this from error text: dispatch can fail after graph creation has committed.
        let mut side_effects_started = false;
        let mut phase = "task_preparation";
        let output = self
            .execute_plan(
                invocation,
                parent,
                conversation_id,
                &mut side_effects_started,
                &mut phase,
            )
            .await;
        match output {
            Ok(output) => Ok(LocalAgentToolOutcome::Succeeded { output }),
            Err(error) if !side_effects_started => Ok(LocalAgentToolOutcome::Failed {
                error,
                detail: json!({"phase": phase, "side_effects_started": false}),
            }),
            Err(error) => Err(error),
        }
    }
}

impl LocalTaskToolExecutor {
    async fn execute_plan(
        &self,
        invocation: &LocalAgentToolInvocationRecord,
        parent: LocalAgentRunRecord,
        conversation_id: &str,
        side_effects_started: &mut bool,
        phase: &mut &'static str,
    ) -> Result<Value, String> {
        let output = match invocation.tool_name.as_str() {
            RESOLVE_TASK_FOLLOWUP_TOOL => {
                *phase = "task_followup_review";
                super::task_followup_tool::resolve(self, invocation, &parent, side_effects_started)
                    .await?
            }
            // A tool already queued by a previous Host can finish and resume the turn.
            DECIDE_TASK_ROUTE_TOOL => json!({"retired": true}),
            LIST_TASKS_TOOL => {
                let args: ListTasksArgs = serde_json::from_value(invocation.arguments.clone())
                    .map_err(|error| format!("invalid list_tasks input: {error}"))?;
                let limit = args.limit.unwrap_or(50);
                let offset = args.offset.unwrap_or(0);
                let storage_status = args.status.map(TaskListStatus::storage_filter);
                let tasks = self
                    .runtime
                    .list_tasks_for_conversation(
                        &parent.owner_user_id,
                        conversation_id,
                        storage_status,
                        args.keyword.as_deref(),
                        args.tag.as_deref(),
                        args.scheduled_only,
                        args.parent_task_id.as_deref(),
                        args.source_run_id.as_deref(),
                        limit,
                        offset,
                    )
                    .await
                    .map_err(|error| error.to_string())?;
                tasks_for_agent_tool(&tasks)
            }
            GET_TASK_TOOL => {
                let args: TaskIdArgs = serde_json::from_value(invocation.arguments.clone())
                    .map_err(|error| format!("invalid get_task input: {error}"))?;
                let task = self
                    .runtime
                    .get_task_for_conversation(
                        &parent.owner_user_id,
                        conversation_id,
                        &args.task_id,
                    )
                    .await
                    .map_err(|error| error.to_string())?
                    .ok_or_else(|| format!("task not found: {}", args.task_id))?;
                let graph = self
                    .runtime
                    .task_graph_by_id(&parent.owner_user_id, &task.graph_id)
                    .await
                    .map_err(|error| error.to_string())?
                    .ok_or_else(|| format!("Task Graph not found: {}", task.graph_id))?;
                let replacement_chain = self
                    .replacement_chain(&parent.owner_user_id, conversation_id, &task)
                    .await?;
                let blockers = self
                    .runtime
                    .task_write_lock_blockers(
                        &parent.owner_user_id,
                        std::iter::once(&task).chain(&replacement_chain),
                    )
                    .await
                    .map_err(|error| error.to_string())?;
                let with_blocker = |candidate: &LocalTaskRecord, mut output: Value| {
                    if let Some(blocker) = blockers.get(&candidate.task_id) {
                        output["write_lock_blocker"] = json!(blocker);
                    }
                    output
                };
                let requested_task =
                    with_blocker(&task, task_for_agent_tool(&task, &graph.dependencies));
                let current_tasks = if replacement_chain.is_empty() {
                    vec![requested_task.clone()]
                } else {
                    replacement_chain
                        .iter()
                        .filter(|candidate| candidate.replacement_task_ids.is_empty())
                        .map(|candidate| with_blocker(candidate, task_for_agent_tool(candidate, &[])))
                        .collect::<Vec<_>>()
                };
                let chain_values = replacement_chain
                    .iter()
                    .map(|candidate| with_blocker(candidate, task_for_agent_tool(candidate, &[])))
                    .collect::<Vec<_>>();
                let mut output = requested_task.clone();
                if let Some(object) = output.as_object_mut() {
                    object.insert("requested_task".to_string(), requested_task);
                    object.insert(
                        "is_superseded".to_string(),
                        Value::Bool(!task.replacement_task_ids.is_empty()),
                    );
                    object.insert("replacement_chain".to_string(), Value::Array(chain_values));
                    object.insert("current_tasks".to_string(), Value::Array(current_tasks));
                    object.insert(
                        "current_status_guidance".to_string(),
                        Value::String(
                            "Use current_tasks, not the requested historical Task, as the current status."
                                .to_string(),
                        ),
                    );
                }
                output
            }
            CREATE_TASK_TOOL => {
                let mut args: CreateTaskArgs = serde_json::from_value(invocation.arguments.clone())
                    .map_err(|error| format!("invalid create_task input: {error}"))?;
                if args.task_kind == TaskKind::Execution {
                    args.confirmed_plan_ref = confirmed_plan_reference(
                        &parent,
                        args.use_confirmed_plan,
                        args.confirmed_plan_ref,
                    )?;
                } else if args.use_confirmed_plan || args.confirmed_plan_ref.is_some() {
                    return Err("A confirmed execution plan belongs to execution tasks".into());
                }
                validate_task_context_package(
                    args.context_summary.as_deref(),
                    &args.attachment_refs,
                )?;
                args.selected_attachments = self
                    .resolve_context_attachments(&parent, conversation_id, &args.attachment_refs)
                    .await?;
                let existing = self
                    .reusable_source_graph(
                        &parent, conversation_id, &args.supersedes_task_ids,
                        &source_task_request_sha256(invocation),
                        |graph| matches!(graph.tasks.as_slice(), [task]
                            if matches_task_plan(task, args.confirmed_plan_ref.as_ref())),
                    )
                    .await?;
                let task_policy = self.required_task_policy(&parent).await?;
                task_policy.apply_single(&mut args)?;
                normalize_task_owned_paths(&mut args.owned_paths);
                bind_task_requirements(&parent, &mut args.requirements)?;
                self.validate_existing_prerequisites(
                    &parent,
                    conversation_id,
                    &args.prerequisite_task_ids,
                )
                .await?;
                let command = create_single_graph(
                    invocation,
                    &parent,
                    args,
                    task_policy.max_iterations(parent.max_iterations),
                )?;
                *phase = "task_graph_validation";
                command.validate()?;
                let graph = if let Some(existing) = existing {
                    if existing.graph_id == command.graph_id {
                        self.create_graph(&invocation.invocation_id, command, side_effects_started)
                            .await?
                    } else {
                        existing
                    }
                } else {
                    self.create_graph(&invocation.invocation_id, command, side_effects_started)
                        .await?
                };
                *side_effects_started = true;
                self.runtime
                    .start_ready_task_runs_for_graph(&parent.owner_user_id, &graph.graph_id)
                    .await
                    .map_err(|error| error.to_string())?;
                let graph = self
                    .runtime
                    .task_graph_by_id(&parent.owner_user_id, &graph.graph_id)
                    .await
                    .map_err(|error| error.to_string())?
                    .ok_or_else(|| {
                        format!("Task Graph not found after dispatch: {}", graph.graph_id)
                    })?;
                let task = graph
                    .tasks
                    .first()
                    .ok_or_else(|| "created Task Graph contains no Tasks".to_string())?;
                let mut output = task_for_agent_tool(task, &graph.dependencies);
                let blockers = self
                    .runtime
                    .task_write_lock_blockers(&parent.owner_user_id, [task])
                    .await
                    .map_err(|error| error.to_string())?;
                if let Some(blocker) = blockers.get(&task.task_id) {
                    output["write_lock_blocker"] = json!(blocker);
                }
                if task.status == LocalTaskStatus::Blocked {
                    let dependency = self
                        .dependency_graph_for_task(conversation_id, task.clone())
                        .await?;
                    if let (Some(output), Some(dependency)) =
                        (output.as_object_mut(), dependency.as_object())
                    {
                        for key in ["ready", "dependencies_satisfied", "blocked_by"] {
                            if let Some(value) = dependency.get(key) {
                                output.insert(key.to_string(), value.clone());
                            }
                        }
                    }
                }
                output
            }
            CREATE_TASKS_TOOL => {
                let mut args: CreateTasksArgs =
                    serde_json::from_value(invocation.arguments.clone()).map_err(|error| {
                        format!("invalid create_tasks_with_prerequisites input: {error}")
                    })?;
                args.confirmed_plan_ref = confirmed_plan_reference(
                    &parent,
                    args.use_confirmed_plan,
                    args.confirmed_plan_ref,
                )?;
                for task in &mut args.tasks {
                    validate_task_context_package(
                        Some(&task.context_summary),
                        &task.attachment_refs,
                    )?;
                    task.selected_attachments = self
                        .resolve_context_attachments(
                            &parent,
                            conversation_id,
                            &task.attachment_refs,
                        )
                        .await?;
                }
                let existing = self
                    .reusable_source_graph(
                        &parent, conversation_id, &args.supersedes_task_ids,
                        &source_task_request_sha256(invocation),
                        |graph| {
                            graph.tasks.len() == args.tasks.len()
                                && graph.tasks.iter().all(|task| {
                                    let item = args.tasks.iter().find(|item| {
                                        task.input["client_ref"].as_str()
                                            == Some(item.client_ref.as_str())
                                    });
                                    item.is_some_and(|item| {
                                        let reference = item.confirmed_plan_ref.as_ref()
                                            .or(args.confirmed_plan_ref.as_ref());
                                        matches_task_plan(task, reference)
                                    })
                                })
                        },
                    )
                    .await?;
                let task_policy = self.required_task_policy(&parent).await?;
                task_policy.apply_batch(&mut args)?;
                for task in &mut args.tasks {
                    task.validate_requirement_refs(&args.requirements)?;
                    normalize_task_owned_paths(&mut task.owned_paths);
                }
                bind_task_requirements(&parent, &mut args.requirements)?;
                for task in &args.tasks {
                    self.validate_existing_prerequisites(
                        &parent,
                        conversation_id,
                        &task.prerequisite_task_ids,
                    )
                    .await?;
                }
                let plan = create_batch_graph(
                    invocation,
                    &parent,
                    args,
                    task_policy.max_iterations(parent.max_iterations),
                )?;
                *phase = "task_graph_validation";
                plan.command.validate()?;
                let (graph, reused) = if let Some(existing) = existing {
                    if existing.graph_id == plan.command.graph_id {
                        (
                            self.create_graph(
                                &invocation.invocation_id,
                                plan.command.clone(),
                                side_effects_started,
                            )
                            .await?,
                            false,
                        )
                    } else {
                        (existing, true)
                    }
                } else {
                    (
                        self.create_graph(
                            &invocation.invocation_id,
                            plan.command.clone(),
                            side_effects_started,
                        )
                        .await?,
                        false,
                    )
                };
                *side_effects_started = true;
                let auto_started_runs = self
                    .runtime
                    .start_ready_task_runs_for_graph(&parent.owner_user_id, &graph.graph_id)
                    .await
                    .map_err(|error| error.to_string())?;
                let graph = self
                    .runtime
                    .task_graph_by_id(&parent.owner_user_id, &graph.graph_id)
                    .await
                    .map_err(|error| error.to_string())?
                    .ok_or_else(|| {
                        format!("Task Graph not found after dispatch: {}", graph.graph_id)
                    })?;
                let blockers = self
                    .runtime
                    .task_write_lock_blockers(&parent.owner_user_id, &graph.tasks)
                    .await
                    .map_err(|error| error.to_string())?;
                batch_creation_value(
                    &graph,
                    &plan.bindings,
                    (!reused).then_some(&plan.diagnostics),
                    reused,
                    &auto_started_runs,
                    &blockers,
                )
            }
            RETRY_TASK_TOOL => {
                let args: RetryTaskArgs = serde_json::from_value(invocation.arguments.clone())
                    .map_err(|error| format!("invalid retry_task input: {error}"))?;
                let correction = args.correction.trim();
                if correction.is_empty() {
                    return Err("retry_task correction cannot be empty".to_string());
                }
                if let Some(recovery) = parent.input.get("task_graph_recovery") {
                    let candidate = recovery
                        .get("tasks")
                        .and_then(Value::as_array)
                        .into_iter()
                        .flatten()
                        .find(|task| task["task_id"].as_str() == Some(args.task_id.as_str()))
                        .ok_or("retry_task target is outside the current task_graph_recovery")?;
                    if candidate["retry_allowed"].as_bool() != Some(true)
                        || candidate["version"].as_u64() != Some(args.expected_version)
                    {
                        return Err("retry_task requires a current, retryable recovery Task".into());
                    }
                }
                let task = self
                    .runtime
                    .get_task_for_conversation(
                        &parent.owner_user_id,
                        conversation_id,
                        &args.task_id,
                    )
                    .await
                    .map_err(|error| error.to_string())?
                    .ok_or_else(|| format!("task not found: {}", args.task_id))?;
                if task.version != args.expected_version {
                    return Err(format!("task version changed: {}", args.task_id));
                }
                if !matches!(task.status, LocalTaskStatus::Failed | LocalTaskStatus::Blocked) {
                    return Err("retry_task requires a failed or blocked task".to_string());
                }
                if task.terminal_run_status.as_deref() == Some("needs_review") {
                    return Err("The previous execution needs review before it can be retried".to_string());
                }
                let command = chatos_local_agent_protocol::RetryTaskCommand {
                    owner_user_id: parent.owner_user_id.clone(),
                    task_id: args.task_id.clone(),
                    expected_version: args.expected_version,
                    retry_instruction: Some(correction.to_string()),
                    coordinator_run_id: Some(parent.run_id.clone()),
                };
                command.validate()?;
                *side_effects_started = true;
                let graph = match self
                    .runtime
                    .try_handle(envelope(
                        format!("task-tool-retry-{}", invocation.invocation_id),
                        HostCommand::RetryTask(command),
                    ))
                    .await
                    .map_err(|error| error.to_string())?
                {
                    chatos_local_agent_protocol::HostResult::TaskGraph { graph } => graph,
                    result => return Err(format!("unexpected Task Graph response: {result:?}")),
                };
                let started_runs = self
                    .runtime
                    .start_ready_task_runs_for_graph(&parent.owner_user_id, &graph.graph_id)
                    .await
                    .map_err(|error| error.to_string())?;
                json!({
                    "retried": true,
                    "task_id": args.task_id,
                    "graph_id": graph.graph_id,
                    "started_run_ids": started_runs.iter().map(|run| &run.run_id).collect::<Vec<_>>(),
                })
            }
            CANCEL_TASK_TOOL => {
                let args: CancelTaskArgs = serde_json::from_value(invocation.arguments.clone())
                    .map_err(|error| format!("invalid cancel_task input: {error}"))?;
                chatos_local_agent_protocol::CancelTaskCommand {
                    owner_user_id: parent.owner_user_id.clone(),
                    task_id: args.task_id.clone(),
                    expected_version: args.expected_version,
                    reason: args.reason.clone(),
                    replacement_task_ids: args.replacement_task_ids.clone(),
                }
                .validate()?;
                let task = self
                    .runtime
                    .get_task_for_conversation(
                        &parent.owner_user_id,
                        conversation_id,
                        &args.task_id,
                    )
                    .await
                    .map_err(|error| error.to_string())?
                    .ok_or_else(|| format!("task not found: {}", args.task_id))?;
                for replacement_task_id in &args.replacement_task_ids {
                    if replacement_task_id == &args.task_id {
                        return Err("a cancelled task cannot replace itself".to_string());
                    }
                    let replacement = self
                        .runtime
                        .get_task_for_conversation(
                            &parent.owner_user_id,
                            conversation_id,
                            replacement_task_id,
                        )
                        .await
                        .map_err(|error| error.to_string())?;
                    if replacement.is_none() {
                        return Err(format!("replacement task not found: {replacement_task_id}"));
                    }
                }
                let task_id = args.task_id.clone();
                let reason = args.reason.clone();
                *side_effects_started = true;
                let graph = self.cancel_task(invocation, args).await?;
                cancellation_value(&graph, &task_id, &reason, task.active_run_id.as_deref())?
            }
            WAIT_FOR_TASK_COMPLETION_TOOL => {
                let _: EmptyArgs = serde_json::from_value(invocation.arguments.clone())
                    .map_err(|error| format!("invalid wait_for_task_completion input: {error}"))?;
                json!({
                    "accepted": true,
                    "mode": "background",
                    "message": "The task system accepted the arranged tasks for background execution.",
                    "message_zh": "任务系统已接收安排好的任务，并会在完成后回写当前会话。"
                })
            }
            GET_TASK_DEPENDENCY_GRAPH_TOOL => {
                let args: TaskIdArgs = serde_json::from_value(invocation.arguments.clone())
                    .map_err(|error| format!("invalid get_task_dependency_graph input: {error}"))?;
                let task = self
                    .runtime
                    .get_task_for_conversation(
                        &parent.owner_user_id,
                        conversation_id,
                        &args.task_id,
                    )
                    .await
                    .map_err(|error| error.to_string())?
                    .ok_or_else(|| format!("task not found: {}", args.task_id))?;
                self.dependency_graph_for_task(conversation_id, task)
                    .await?
            }
            tool_name => return Err(format!("unsupported Task tool: {tool_name}")),
        };
        Ok(output)
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct ListTasksArgs {
    #[serde(default)]
    status: Option<TaskListStatus>,
    #[serde(default)]
    keyword: Option<String>,
    #[serde(default)]
    tag: Option<String>,
    #[serde(default)]
    scheduled_only: Option<bool>,
    #[serde(default)]
    parent_task_id: Option<String>,
    #[serde(default)]
    source_run_id: Option<String>,
    #[serde(default)]
    limit: Option<u32>,
    #[serde(default)]
    offset: Option<u32>,
}

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
enum TaskListStatus {
    Draft,
    Ready,
    Queued,
    Running,
    Succeeded,
    Failed,
    Blocked,
    Cancelled,
    Archived,
}

impl TaskListStatus {
    fn storage_filter(self) -> LocalTaskListFilter {
        match self {
            Self::Ready => LocalTaskListFilter::Ready,
            Self::Queued => LocalTaskListFilter::Queued,
            Self::Running => LocalTaskListFilter::Status(LocalTaskStatus::Running),
            Self::Succeeded => LocalTaskListFilter::Status(LocalTaskStatus::Succeeded),
            Self::Failed => LocalTaskListFilter::Status(LocalTaskStatus::Failed),
            Self::Blocked => LocalTaskListFilter::Status(LocalTaskStatus::Blocked),
            Self::Cancelled => LocalTaskListFilter::Status(LocalTaskStatus::Cancelled),
            Self::Draft | Self::Archived => LocalTaskListFilter::Never,
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct TaskIdArgs {
    task_id: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct RetryTaskArgs {
    task_id: String,
    expected_version: u64,
    correction: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct CancelTaskArgs {
    pub(super) task_id: String,
    pub(super) reason: String,
    #[serde(default)]
    pub(super) expected_version: Option<u64>,
    #[serde(default)]
    pub(super) replacement_task_ids: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct EmptyArgs {}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct CreateTaskArgs {
    #[serde(default)]
    task_kind: TaskKind,
    #[serde(default)]
    use_confirmed_plan: bool,
    #[serde(default)]
    confirmed_plan_ref: Option<ConfirmedPlanRef>,
    #[serde(default)]
    after_plan_confirmation: AfterPlanConfirmation,
    requirements: Vec<TaskRequirement>,
    #[serde(default)]
    title: Option<String>,
    objective: String,
    expected_outputs: Vec<String>,
    #[serde(default)]
    acceptance_criteria: Vec<String>,
    #[serde(default)]
    final_response_max_chars: Option<u64>,
    #[serde(default)]
    description: String,
    #[serde(default)]
    context_summary: Option<String>,
    #[serde(default)]
    attachment_refs: Vec<String>,
    #[serde(skip)]
    selected_attachments: Vec<LocalConversationAttachmentSpec>,
    #[serde(default)]
    input_payload: Value,
    // Older tool calls can still include the retired model override.
    #[serde(default, rename = "default_model_config_id", skip_serializing)]
    _legacy_model_override: Option<String>,
    #[serde(default)]
    thinking_level: Option<String>,
    #[serde(default)]
    requires_execution: Option<bool>,
    #[serde(default)]
    verification_contract: Option<TaskVerificationContract>,
    #[serde(default)]
    git_evidence: Option<GitEvidenceRequirement>,
    #[serde(default)]
    enabled_builtin_kinds: Vec<String>,
    #[serde(default, rename = "notepad_user_request_quote", skip_serializing)]
    _legacy_notepad_user_request_quote: Option<String>,
    #[serde(default)]
    external_mcp_config_ids: Vec<String>,
    #[serde(default)]
    plugin_hints: Vec<TaskPluginHint>,
    #[serde(skip)]
    plugin_release_snapshots: Option<Vec<TaskPluginReleaseSnapshot>>,
    #[serde(default)]
    priority: Option<i64>,
    #[serde(default)]
    tags: Vec<String>,
    #[serde(default)]
    owned_paths: Vec<String>,
    #[serde(default)]
    prerequisite_task_ids: Vec<String>,
    #[serde(default)]
    schedule: Option<TaskScheduleArgs>,
    #[serde(default)]
    supersedes_task_ids: Vec<String>,
}

impl CreateTaskArgs {
    fn requires_execution(&self) -> bool {
        self.requires_execution.unwrap_or_else(|| {
            let needs_execution_capability = self
                .enabled_builtin_kinds
                .iter()
                .any(|kind| builtin_requires_execution(kind));
            needs_execution_capability
        })
    }
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum TaskKind {
    Planning,
    #[default]
    Execution,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum AfterPlanConfirmation {
    #[default]
    DeliverPlan,
    ExecutePlan,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct CreateTasksArgs {
    #[serde(default)]
    use_confirmed_plan: bool,
    #[serde(default)]
    confirmed_plan_ref: Option<ConfirmedPlanRef>,
    requirements: Vec<TaskRequirement>,
    graph_goal: String,
    decomposition_rationale: String,
    #[serde(default)]
    notification_policy: LocalTaskGraphNotificationPolicy,
    #[serde(default, rename = "final_delivery_ref", skip_serializing)]
    _legacy_final_delivery_ref: Option<String>,
    tasks: Vec<CreateTaskItem>,
    #[serde(default)]
    supersedes_task_ids: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(in crate::application) struct ConfirmedPlanRef {
    plan_id: String,
    revision: u64,
}

fn confirmed_plan_reference(
    parent: &LocalAgentRunRecord,
    use_confirmed_plan: bool,
    requested: Option<ConfirmedPlanRef>,
) -> Result<Option<ConfirmedPlanRef>, String> {
    if let Some(requested) = requested {
        return Ok(Some(requested));
    }
    let resumed = parent.input.pointer("/requirement_plan_binding/confirmed_for_this_run")
        == Some(&Value::Bool(true));
    if !use_confirmed_plan && !resumed {
        return Ok(None);
    }
    let plan = &parent.input["requirement_plan"];
    let (Some(plan_id), Some(revision), Some(_)) = (
        plan["plan_id"].as_str(),
        plan["revision"].as_u64(),
        plan["confirmed_at_unix_ms"].as_i64(),
    ) else {
        return Err("No confirmed plan is bound to this turn".into());
    };
    Ok(Some(ConfirmedPlanRef {
        plan_id: plan_id.to_owned(),
        revision,
    }))
}

fn matches_task_plan(task: &LocalTaskRecord, reference: Option<&ConfirmedPlanRef>) -> bool {
    let bound = task.input.pointer("/requirement_plan/snapshot");
    match reference {
        Some(reference) => bound.is_some_and(|bound| {
            bound["plan_id"].as_str() == Some(reference.plan_id.as_str())
                && bound["revision"].as_u64() == Some(reference.revision)
        }),
        None => bound.is_none(),
    }
}

pub(super) fn envelope(command_id: String, command: HostCommand) -> HostRequestEnvelope {
    HostRequestEnvelope {
        protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
        command_id,
        command,
    }
}

#[cfg(test)]
pub(super) fn preparation_error(outcome: LocalAgentToolOutcome) -> String {
    let LocalAgentToolOutcome::Failed { error, detail } = outcome else {
        panic!("expected known failure before mutation, got {outcome:?}");
    };
    assert_eq!(detail["side_effects_started"], false);
    error
}

#[cfg(test)]
#[path = "task_tools_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "task_contract_tests.rs"]
mod contract_tests;
