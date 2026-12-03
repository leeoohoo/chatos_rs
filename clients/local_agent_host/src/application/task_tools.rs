// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

#[path = "task_creation.rs"]
mod task_creation;

use self::task_creation::{
    task_graph_builder::{create_batch_graph, create_single_graph},
    validate_optional_notepad_selection, validate_task_context_package, GitEvidenceRequirement,
    TaskPluginReleaseSnapshot,
};
pub(super) use self::task_creation::{
    CreateTaskItem, RequiredTaskPolicy, TaskPluginHint, TaskRequirement, TaskScheduleArgs,
    TaskVerificationContract,
};
use super::{
    task_contract::{validate_task_contracts, TaskContractView},
    task_model_policy::resolve_task_model,
    task_tool_definitions::*,
    task_tool_source_context::{source_conversation_context, source_user_message},
    task_tool_support::*,
};
use crate::LocalToolExecutor;
use async_trait::async_trait;
use chatos_local_agent_ports::{IdempotentCommand, LocalTaskListFilter};
use chatos_local_agent_protocol::{
    ConfirmRequirementPlanCommand, HostCommand, HostRequestEnvelope, HostResult,
    LocalAgentRunRecord, LocalAgentToolInvocationRecord, LocalAgentToolOutcome,
    LocalConversationAttachmentSpec, LocalTaskGraphNotificationPolicy, LocalTaskRecord,
    LocalTaskStatus, RequirementWorkflowTransition, TransitionRequirementWorkflowCommand,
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

    async fn apply_workflow_decision(
        &self,
        invocation: &LocalAgentToolInvocationRecord,
        parent: &LocalAgentRunRecord,
        args: &DecideTaskRouteArgs,
    ) -> Result<Option<Value>, String> {
        let Some(workflow) = args.workflow.as_ref() else {
            return Ok(None);
        };
        let binding = parent
            .input
            .get("requirement_plan_binding")
            .and_then(Value::as_object)
            .ok_or_else(|| "workflow relation requires a Host-bound draft".to_string())?;
        match workflow.relation {
            WorkflowRelation::Clarify => Ok(Some(json!({"state":"pending_draft"}))),
            WorkflowRelation::ConfirmExact => {
                let survey_id = binding
                    .get("source_survey_id")
                    .and_then(Value::as_str)
                    .ok_or_else(|| "pending draft is missing source_survey_id".to_string())?;
                let result = self
                    .runtime
                    .try_handle(HostRequestEnvelope {
                        protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
                        command_id: format!("route-confirm-plan:{}", invocation.invocation_id),
                        command: HostCommand::ConfirmRequirementPlan(
                            ConfirmRequirementPlanCommand {
                                owner_user_id: parent.owner_user_id.clone(),
                                survey_id: survey_id.to_string(),
                                expected_revision: workflow.revision,
                                expected_markdown_sha256: Some(workflow.markdown_sha256.clone()),
                                expected_binding_version: Some(workflow.binding_version),
                            },
                        ),
                    })
                    .await
                    .map_err(|error| error.to_string())?;
                let HostResult::RequirementPlan { plan: Some(plan) } = result else {
                    return Err("exact plan confirmation returned an invalid Host result".into());
                };
                Ok(Some(json!({
                    "state":"confirmed_ready",
                    "plan_id": plan.plan_id,
                    "revision": plan.revision
                })))
            }
            relation @ (WorkflowRelation::ReviseExact
            | WorkflowRelation::AbandonExact
            | WorkflowRelation::Unrelated) => {
                let transition = TransitionRequirementWorkflowCommand {
                    owner_user_id: parent.owner_user_id.clone(),
                    project_resource_id: binding
                        .get("project_resource_id")
                        .and_then(Value::as_str)
                        .ok_or_else(|| {
                            "workflow binding is missing project_resource_id".to_string()
                        })?
                        .to_string(),
                    source_conversation_id: binding
                        .get("source_conversation_id")
                        .and_then(Value::as_str)
                        .ok_or_else(|| {
                            "workflow binding is missing source_conversation_id".to_string()
                        })?
                        .to_string(),
                    plan_id: workflow.plan_id.clone(),
                    expected_revision: workflow.revision,
                    expected_markdown_sha256: workflow.markdown_sha256.clone(),
                    expected_binding_version: workflow.binding_version,
                    transition: match relation {
                        WorkflowRelation::ReviseExact => RequirementWorkflowTransition::Planning,
                        WorkflowRelation::AbandonExact => RequirementWorkflowTransition::Abandoned,
                        WorkflowRelation::Unrelated => RequirementWorkflowTransition::Superseded,
                        _ => unreachable!(),
                    },
                    revision_instruction: (relation == WorkflowRelation::ReviseExact)
                        .then(|| {
                            workflow
                                .revision_instruction
                                .as_deref()
                                .unwrap_or(&workflow.current_user_quote)
                                .trim()
                                .to_string()
                        }),
                };
                let fingerprint =
                    serde_json::to_string(&transition).map_err(|error| error.to_string())?;
                let result = self
                    .runtime
                    .transition_requirement_workflow_for_host_worker(
                        &IdempotentCommand {
                            command_id: format!(
                                "route-workflow-transition:{}",
                                invocation.invocation_id
                            ),
                            request_fingerprint: fingerprint,
                            persist_receipt: true,
                        },
                        &transition,
                    )
                    .await
                    .map_err(|error| error.to_string())?;
                if relation == WorkflowRelation::ReviseExact {
                    let task_id = binding
                        .get("source_task_id")
                        .and_then(Value::as_str)
                        .ok_or_else(|| "pending draft is missing its Planning Task".to_string())?;
                    let conversation_id = binding
                        .get("source_conversation_id")
                        .and_then(Value::as_str)
                        .ok_or_else(|| "pending draft is missing its conversation".to_string())?;
                    let task = self
                        .runtime
                        .get_task_for_conversation(&parent.owner_user_id, conversation_id, task_id)
                        .await
                        .map_err(|error| error.to_string())?
                        .ok_or_else(|| {
                            "Planning Task for pending draft was not found".to_string()
                        })?;
                    self.runtime
                        .start_ready_task_runs_for_graph(&parent.owner_user_id, &task.graph_id)
                        .await
                        .map_err(|error| error.to_string())?;
                }
                Ok(Some(result))
            }
        }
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

    async fn recorded_task_route(
        &self,
        parent: &LocalAgentRunRecord,
    ) -> Result<Option<RecordedTaskRoute>, String> {
        let records = self
            .runtime
            .successful_tool_invocations_for_run_for_host_worker(
                &parent.owner_user_id,
                &parent.run_id,
                DECIDE_TASK_ROUTE_TOOL,
            )
            .await
            .map_err(|error| error.to_string())?;
        let mut route: Option<RecordedTaskRoute> = None;
        for record in records {
            let current = RecordedTaskRoute::from_invocation(&record)?;
            if route.is_some_and(|existing| existing != current) {
                return Err("recorded Task route changed within the same Run".to_string());
            }
            route = Some(current);
        }
        Ok(route)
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
            DECIDE_TASK_ROUTE_TOOL => {
                let args: DecideTaskRouteArgs =
                    serde_json::from_value(invocation.arguments.clone())
                        .map_err(|error| format!("invalid decide_task_route input: {error}"))?;
                let reason = args.reason.trim();
                if reason.is_empty() || reason.chars().count() > 2_000 {
                    return Err("decide_task_route reason must contain 1..=2000 characters".into());
                }
                if !self
                    .active_plugin_task_policies(&parent)
                    .await?
                    .iter()
                    .any(|policy| policy.require_main_chat_task_route)
                {
                    return Err(
                        "decide_task_route requires an active Plugin main-chat routing policy"
                            .into(),
                    );
                }
                let previous = self
                    .runtime
                    .successful_tool_invocations_for_run_for_host_worker(
                        &parent.owner_user_id,
                        &parent.run_id,
                        DECIDE_TASK_ROUTE_TOOL,
                    )
                    .await
                    .map_err(|error| error.to_string())?;
                if let Some(record) = previous.first() {
                    if record.arguments.get("route") != invocation.arguments.get("route")
                        || record.arguments.get("workflow") != invocation.arguments.get("workflow")
                        || record.arguments.get("task_kind") != invocation.arguments.get("task_kind")
                    {
                        return Err(
                            "decide_task_route cannot change route, task kind, or workflow relation after the Run recorded its decision".into(),
                        );
                    }
                    return record
                        .result
                        .clone()
                        .ok_or_else(|| "recorded route has no result".into());
                }
                let relation = validate_workflow_decision(&parent, &args)?;
                let workflow_ignored = args.workflow.is_some() && relation.is_none();
                let workflow_result = if relation.is_some() {
                    self.apply_workflow_decision(invocation, &parent, &args)
                        .await?
                } else {
                    None
                };
                let directive =
                    TaskCreationDirective::for_run(&parent, args.route, relation, args.task_kind);
                json!({
                    "route": args.route,
                    "reason": reason,
                    "workflow_relation": relation,
                    "workflow_result": workflow_result,
                    "workflow_ignored": workflow_ignored,
                    "creation_mode": directive.as_str(),
                    "task_kind": directive.task_kind(),
                    "next_action": directive.next_action(),
                    "planning_task_id": parent.input.pointer("/requirement_plan_binding/source_task_id")
                        .filter(|_| directive == TaskCreationDirective::AwaitingPlanning),
                })
            }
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
                let requested_task = task_for_agent_tool(&task, &graph.dependencies);
                let replacement_chain = self
                    .replacement_chain(&parent.owner_user_id, conversation_id, &task)
                    .await?;
                let current_tasks = if replacement_chain.is_empty() {
                    vec![requested_task.clone()]
                } else {
                    replacement_chain
                        .iter()
                        .filter(|candidate| candidate.replacement_task_ids.is_empty())
                        .map(|candidate| task_for_agent_tool(candidate, &[]))
                        .collect::<Vec<_>>()
                };
                let chain_values = replacement_chain
                    .iter()
                    .map(|candidate| task_for_agent_tool(candidate, &[]))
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
                let plugin_task_policies = self.active_plugin_task_policies(&parent).await?;
                let requires_route = plugin_task_policies
                    .iter()
                    .any(|policy| policy.require_main_chat_task_route);
                let decision = self.recorded_task_route(&parent).await?;
                let route = decision.map(|decision| decision.route);
                if requires_route {
                    let directive = decision
                        .ok_or_else(|| {
                            "Call decide_task_route before creating a Task under the active workflow policy"
                                .to_string()
                        })?
                        .directive(&parent);
                    match directive {
                        TaskCreationDirective::DirectResponse => {
                            return Err(
                                "direct_response cannot create a durable Task; record the correct route before continuing"
                                    .to_string(),
                            )
                        }
                        TaskCreationDirective::AwaitingConfirmation => {
                            return Err(
                                "The current Requirement Survey owns a newer plan that is not confirmed. Wait for the user to confirm that exact plan before creating Tasks."
                                    .to_string(),
                            )
                        }
                        TaskCreationDirective::AwaitingPlanSelection => {
                            return Err("No active plan is available to resume".into());
                        }
                        TaskCreationDirective::AwaitingPlanning => {
                            return Err("This conversation already has a Planning Task. Use the Host-bound planning task id to check its status.".into());
                        }
                        directive => args.apply_creation_directive(directive)?,
                    }
                } else {
                    args.task_kind = args.requested_task_kind.unwrap_or_default();
                }
                if args.task_kind == TaskKind::Planning {
                    args.apply_planning_templates(&plugin_task_policies);
                }
                validate_task_context_package(&args.context_summary, &args.attachment_refs)?;
                args.selected_attachments = self
                    .resolve_context_attachments(&parent, conversation_id, &args.attachment_refs)
                    .await?;
                validate_optional_notepad_selection(
                    &args.enabled_builtin_kinds,
                    args.notepad_user_request_quote.as_deref(),
                    source_user_message(&parent).as_deref(),
                )?;
                let existing = self
                    .reusable_source_graph(&parent, conversation_id, &args.supersedes_task_ids)
                    .await?;
                let task_policy = self.required_task_policy(&parent).await?;
                task_policy.apply_single(&mut args)?;
                if route == Some(TaskRoute::DurableInvestigation) {
                    args.validate_read_only_investigation()?;
                }
                let requirement_refs = args
                    .requirements
                    .iter()
                    .map(|requirement| requirement.requirement_id.clone())
                    .collect::<Vec<_>>();
                validate_task_contracts(
                    self,
                    &parent,
                    conversation_id,
                    decision.is_none_or(|decision| decision.route != TaskRoute::DurableExecution),
                    &mut args.requirements,
                    &[TaskContractView {
                        requirement_refs: requirement_refs.iter().map(String::as_str).collect(),
                        expected_outputs: &args.expected_outputs,
                        acceptance_criteria: &args.acceptance_criteria,
                        requires_execution: args.requires_execution,
                        enabled_builtin_kinds: &args.enabled_builtin_kinds,
                        plugin_hints: &args.plugin_hints,
                        owned_paths: &args.owned_paths,
                        verification_contract: args.verification_contract.as_ref(),
                    }],
                )
                .await?;
                self.validate_existing_prerequisites(
                    &parent,
                    conversation_id,
                    &args.prerequisite_task_ids,
                )
                .await?;
                let model = resolve_task_model(
                    self.runtime.as_ref(),
                    &parent,
                    args.default_model_config_id.as_deref(),
                    task_policy.allowed_model_config_ids.as_deref(),
                )
                .await?;
                let command = create_single_graph(
                    invocation,
                    &parent,
                    args,
                    model,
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
                let plugin_task_policies = self.active_plugin_task_policies(&parent).await?;
                let decision = self.recorded_task_route(&parent).await?;
                let requires_route = plugin_task_policies
                    .iter()
                    .any(|policy| policy.require_main_chat_task_route);
                if requires_route {
                    let directive = decision.map(|decision| decision.directive(&parent));
                    if directive != Some(TaskCreationDirective::Execution) {
                        return Err(match directive {
                            Some(TaskCreationDirective::Planning) => "The recorded route selected planning. Call create_task for the Planning Task.".to_string(),
                            Some(TaskCreationDirective::AwaitingConfirmation) => "The current Requirement Survey owns a newer plan that is not confirmed. Wait for the user to confirm that exact plan before creating a multi-Task graph.".to_string(),
                            Some(TaskCreationDirective::AwaitingPlanning) => "The current Planning Task must finish before creating an execution graph.".to_string(),
                            _ => "A multi-Task graph requires an execution route; read-only investigations are exactly one Task".to_string(),
                        });
                    }
                }
                let source_message = source_user_message(&parent);
                for task in &mut args.tasks {
                    validate_task_context_package(&task.context_summary, &task.attachment_refs)?;
                    task.selected_attachments = self
                        .resolve_context_attachments(
                            &parent,
                            conversation_id,
                            &task.attachment_refs,
                        )
                        .await?;
                    validate_optional_notepad_selection(
                        &task.enabled_builtin_kinds,
                        task.notepad_user_request_quote.as_deref(),
                        source_message.as_deref(),
                    )?;
                }
                let existing = self
                    .reusable_source_graph(&parent, conversation_id, &args.supersedes_task_ids)
                    .await?;
                let task_policy = self.required_task_policy(&parent).await?;
                task_policy.apply_batch(&mut args)?;
                let contract_views = args
                    .tasks
                    .iter()
                    .map(|task| TaskContractView {
                        requirement_refs: task
                            .requirement_refs
                            .iter()
                            .map(String::as_str)
                            .collect(),
                        expected_outputs: &task.expected_outputs,
                        acceptance_criteria: &task.acceptance_criteria,
                        requires_execution: task.requires_execution,
                        enabled_builtin_kinds: &task.enabled_builtin_kinds,
                        plugin_hints: &task.plugin_hints,
                        owned_paths: &task.owned_paths,
                        verification_contract: task.verification_contract.as_ref(),
                    })
                    .collect::<Vec<_>>();
                validate_task_contracts(
                    self,
                    &parent,
                    conversation_id,
                    decision.is_none_or(|decision| decision.route != TaskRoute::DurableExecution),
                    &mut args.requirements,
                    &contract_views,
                )
                .await?;
                for task in &args.tasks {
                    self.validate_existing_prerequisites(
                        &parent,
                        conversation_id,
                        &task.prerequisite_task_ids,
                    )
                    .await?;
                }
                let plan = create_batch_graph(
                    self.runtime.as_ref(),
                    invocation,
                    &parent,
                    args,
                    task_policy.max_iterations(parent.max_iterations),
                    task_policy.allowed_model_config_ids.as_deref(),
                )
                .await?;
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
                batch_creation_value(
                    &graph,
                    &plan.bindings,
                    (!reused).then_some(&plan.diagnostics),
                    reused,
                    &auto_started_runs,
                )
            }
            RETRY_TASK_TOOL => {
                let args: RetryTaskArgs = serde_json::from_value(invocation.arguments.clone())
                    .map_err(|error| format!("invalid retry_task input: {error}"))?;
                let correction = args.correction.trim();
                if correction.is_empty() {
                    return Err("retry_task correction cannot be empty".to_string());
                }
                let recovery = parent.input.get("task_graph_recovery").ok_or(
                    "retry_task is available only in the current program-owned task_graph_recovery",
                )?;
                let candidate = recovery
                    .get("tasks")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                    .find(|task| task.get("task_id").and_then(Value::as_str) == Some(&args.task_id))
                    .ok_or("retry_task target is outside the current task_graph_recovery")?;
                if candidate.get("retry_allowed").and_then(Value::as_bool) != Some(true) {
                    return Err("retry_task target is not safe to retry automatically".to_string());
                }
                if candidate.get("version").and_then(Value::as_u64) != Some(args.expected_version) {
                    return Err(
                        "retry_task expected_version does not match the current recovery context"
                            .to_string(),
                    );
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
                if task
                    .input
                    .get("retry_instructions")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                    .any(|instruction| instruction.as_str().map(str::trim) == Some(correction))
                {
                    return Err("retry_task correction was already attempted".to_string());
                }
                let command = chatos_local_agent_protocol::RetryTaskCommand {
                    owner_user_id: parent.owner_user_id.clone(),
                    task_id: args.task_id.clone(),
                    expected_version: args.expected_version,
                    retry_instruction: Some(correction.to_string()),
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

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct DecideTaskRouteArgs {
    route: TaskRoute,
    reason: String,
    #[serde(default)]
    task_kind: Option<TaskKind>,
    #[serde(default)]
    workflow: Option<WorkflowDecision>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct WorkflowDecision {
    relation: WorkflowRelation,
    plan_id: String,
    revision: u64,
    markdown_sha256: String,
    binding_version: u64,
    current_user_quote: String,
    #[serde(default)]
    revision_instruction: Option<String>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum WorkflowRelation {
    ConfirmExact,
    ReviseExact,
    AbandonExact,
    Unrelated,
    Clarify,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct RecordedTaskRoute {
    route: TaskRoute,
    task_kind: Option<TaskKind>,
    relation: Option<WorkflowRelation>,
}

impl RecordedTaskRoute {
    pub(super) fn from_invocation(record: &LocalAgentToolInvocationRecord) -> Result<Self, String> {
        let route = record
            .result
            .as_ref()
            .and_then(|result| result.get("route"))
            .or_else(|| record.arguments.get("route"))
            .cloned()
            .ok_or_else(|| "recorded Task route is missing route".to_string())?;
        let route = serde_json::from_value(route)
            .map_err(|error| format!("invalid recorded Task route: {error}"))?;
        // The executor may have ignored a stale relation. Only its result can
        // authorize a workflow transition or influence the creation directive.
        let relation = record
            .result
            .as_ref()
            .and_then(|result| result.get("workflow_relation"))
            .filter(|value| !value.is_null())
            .cloned()
            .map(serde_json::from_value)
            .transpose()
            .map_err(|error| format!("invalid recorded workflow relation: {error}"))?;
        let task_kind = record
            .arguments
            .get("task_kind")
            .filter(|value| !value.is_null())
            .cloned()
            .map(serde_json::from_value)
            .transpose()
            .map_err(|error| format!("invalid recorded Task kind: {error}"))?;
        Ok(Self {
            route,
            task_kind,
            relation,
        })
    }

    pub(super) fn directive(self, parent: &LocalAgentRunRecord) -> TaskCreationDirective {
        TaskCreationDirective::for_run(parent, self.route, self.relation, self.task_kind)
    }
}

fn validate_workflow_decision(
    parent: &LocalAgentRunRecord,
    args: &DecideTaskRouteArgs,
) -> Result<Option<WorkflowRelation>, String> {
    let Some(workflow) = args.workflow.as_ref() else {
        if args.route == TaskRoute::DurableTask && parent
            .input
            .pointer("/requirement_plan_binding/state")
            .and_then(Value::as_str)
            == Some("pending_draft")
        {
            return Err(
                "a pending draft requires an explicit exact workflow relation for this current message"
                    .into(),
            );
        }
        return Ok(None);
    };
    let Some(binding) = parent
        .input
        .get("requirement_plan_binding")
        .and_then(Value::as_object)
        .filter(|binding| binding.get("state").and_then(Value::as_str) == Some("pending_draft"))
    else {
        // Removing a relation can never grant workflow authority. This also gives
        // older or non-conforming model clients a deterministic recovery path.
        return Ok(None);
    };
    let exact = binding.get("plan_id").and_then(Value::as_str) == Some(workflow.plan_id.as_str())
        && binding.get("revision").and_then(Value::as_u64) == Some(workflow.revision)
        && binding.get("markdown_sha256").and_then(Value::as_str)
            == Some(workflow.markdown_sha256.as_str())
        && binding.get("binding_version").and_then(Value::as_u64) == Some(workflow.binding_version);
    if !exact {
        return Err(
            "workflow relation identity does not match the current Host-bound draft".into(),
        );
    }
    let quote = workflow.current_user_quote.trim();
    let current = source_user_message(parent).unwrap_or_default();
    if quote.is_empty() || quote.chars().count() > 1_000 || !current.contains(quote) {
        return Err(
            "workflow current_user_quote must be copied exactly from the current user message"
                .into(),
        );
    }
    let route_matches = match workflow.relation {
        WorkflowRelation::ConfirmExact => {
            matches!(args.route, TaskRoute::ResumePlan | TaskRoute::DurableTask)
        }
        WorkflowRelation::ReviseExact => {
            matches!(args.route, TaskRoute::DurablePlanning | TaskRoute::DurableTask)
        }
        WorkflowRelation::Unrelated => args.route == TaskRoute::DurableTask,
        WorkflowRelation::AbandonExact | WorkflowRelation::Clarify => {
            args.route != TaskRoute::DurableExecution
        }
    };
    if !route_matches {
        return Err("workflow relation does not match the chosen Task route".into());
    }
    if args.route == TaskRoute::DurablePlanning
        && workflow.relation == WorkflowRelation::ReviseExact
        && workflow.revision_instruction.as_deref().is_none_or(|change| {
            change.trim().is_empty() || change.chars().count() > 2_000
        })
    {
        return Err("revision_instruction must describe the specific change the user requested".into());
    }
    Ok(Some(workflow.relation))
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum TaskRoute {
    DirectResponse,
    DurableInvestigation,
    DurablePlanning,
    DurableExecution,
    ResumePlan,
    // Previously recorded routes keep their original continuation semantics.
    DurableTask,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum TaskCreationDirective {
    DirectResponse,
    ReadOnlyExecution,
    Planning,
    AwaitingPlanSelection,
    AwaitingPlanning,
    AwaitingConfirmation,
    Execution,
}

impl TaskCreationDirective {
    fn for_run(
        parent: &LocalAgentRunRecord,
        route: TaskRoute,
        relation: Option<WorkflowRelation>,
        task_kind: Option<TaskKind>,
    ) -> Self {
        let confirmed_dispatch = Self::has_confirmed_dispatch(parent);
        // A human confirmation resumes the original planning decision as execution.
        let relation = if confirmed_dispatch { None } else { relation };
        match route {
            TaskRoute::DirectResponse => Self::DirectResponse,
            TaskRoute::DurableInvestigation => Self::ReadOnlyExecution,
            TaskRoute::DurableExecution => Self::Execution,
            TaskRoute::DurablePlanning if confirmed_dispatch && !Self::replan_required(parent) => {
                Self::Execution
            }
            TaskRoute::DurablePlanning
                if Self::is_planning(parent) || relation == Some(WorkflowRelation::ReviseExact) =>
            {
                Self::AwaitingPlanning
            }
            TaskRoute::DurablePlanning if Self::has_pending_plan_binding(parent) => {
                Self::AwaitingConfirmation
            }
            TaskRoute::DurablePlanning => Self::Planning,
            TaskRoute::ResumePlan
                if relation == Some(WorkflowRelation::ConfirmExact)
                    || Self::has_authoritative_confirmed_plan(parent) =>
            {
                Self::Execution
            }
            TaskRoute::ResumePlan if Self::is_planning(parent) => Self::AwaitingPlanning,
            TaskRoute::ResumePlan if Self::has_pending_plan_binding(parent) => {
                Self::AwaitingConfirmation
            }
            TaskRoute::ResumePlan => Self::AwaitingPlanSelection,
            TaskRoute::DurableTask if relation == Some(WorkflowRelation::ConfirmExact) => {
                Self::Execution
            }
            TaskRoute::DurableTask if relation == Some(WorkflowRelation::Unrelated) => {
                Self::Planning
            }
            TaskRoute::DurableTask
                if matches!(
                    relation,
                    Some(
                        WorkflowRelation::ReviseExact
                            | WorkflowRelation::AbandonExact
                            | WorkflowRelation::Clarify
                    )
                ) =>
            {
                Self::AwaitingConfirmation
            }
            TaskRoute::DurableTask if Self::is_planning(parent) => Self::AwaitingPlanning,
            TaskRoute::DurableTask if Self::replan_required(parent) => Self::Planning,
            TaskRoute::DurableTask if Self::has_authoritative_confirmed_plan(parent) => {
                Self::Execution
            }
            TaskRoute::DurableTask if Self::has_pending_plan_binding(parent) => {
                Self::AwaitingConfirmation
            }
            TaskRoute::DurableTask => match task_kind {
                Some(TaskKind::Execution) => Self::Execution,
                Some(TaskKind::Planning) | None => Self::Planning,
            },
        }
    }

    fn is_planning(parent: &LocalAgentRunRecord) -> bool {
        parent
            .input
            .pointer("/requirement_plan_binding/state")
            .and_then(Value::as_str)
            == Some("planning")
    }

    fn replan_required(parent: &LocalAgentRunRecord) -> bool {
        parent
            .input
            .pointer("/task_graph_recovery/tasks")
            .and_then(Value::as_array)
            .is_some_and(|tasks| {
                tasks.iter().any(|task| {
                    task.pointer("/blocker/classification")
                        .and_then(Value::as_str)
                        == Some("replan_required")
                })
            })
    }

    fn has_authoritative_confirmed_plan(parent: &LocalAgentRunRecord) -> bool {
        let plan = parent.input.get("requirement_plan");
        let confirmed = plan
            .and_then(|plan| plan.get("confirmed_at_unix_ms"))
            .is_some_and(|value| !value.is_null());
        if !confirmed {
            return false;
        }
        let current_survey = parent
            .input
            .pointer("/requirement_plan_binding/source_survey_id")
            .and_then(Value::as_str);
        current_survey.is_none()
            || current_survey
                == plan
                    .and_then(|plan| plan.get("source_survey_id"))
                    .and_then(Value::as_str)
    }

    fn has_confirmed_dispatch(parent: &LocalAgentRunRecord) -> bool {
        let binding = &parent.input["requirement_plan_binding"];
        let plan = &parent.input["requirement_plan"];
        let confirmed_at = plan["confirmed_at_unix_ms"].as_i64();
        binding["confirmed_for_this_run"] == Value::Bool(true)
            && binding["state"] == "confirmed_ready"
            && binding["plan_id"].as_str().is_some()
            && binding["plan_id"] == plan["plan_id"]
            && binding["revision"].as_u64().is_some()
            && binding["revision"] == plan["revision"]
            && binding["source_survey_id"].as_str().is_some()
            && binding["source_survey_id"] == plan["source_survey_id"]
            && confirmed_at.is_some()
            && binding["confirmed_at_unix_ms"].as_i64() == confirmed_at
    }

    fn has_pending_plan_binding(parent: &LocalAgentRunRecord) -> bool {
        let Some(binding) = parent
            .input
            .get("requirement_plan_binding")
            .and_then(Value::as_object)
        else {
            return false;
        };
        if binding
            .get("source_survey_id")
            .and_then(Value::as_str)
            .is_none()
        {
            return false;
        }
        match binding.get("state").and_then(Value::as_str) {
            // Legacy survey continuations did not carry a state. Preserve their
            // existing AwaitingConfirmation behavior.
            None => true,
            Some("planning" | "pending_draft" | "draft") => true,
            Some(_) => false,
        }
    }

    const fn as_str(self) -> &'static str {
        match self {
            Self::DirectResponse => "direct_response",
            Self::ReadOnlyExecution => "read_only_execution",
            Self::Planning => "planning",
            Self::AwaitingPlanSelection => "awaiting_plan_selection",
            Self::AwaitingPlanning => "awaiting_planning",
            Self::AwaitingConfirmation => "awaiting_confirmation",
            Self::Execution => "execution",
        }
    }

    const fn task_kind(self) -> Option<TaskKind> {
        match self {
            Self::DirectResponse | Self::AwaitingConfirmation | Self::AwaitingPlanning
            | Self::AwaitingPlanSelection => None,
            Self::ReadOnlyExecution | Self::Execution => Some(TaskKind::Execution),
            Self::Planning => Some(TaskKind::Planning),
        }
    }

    const fn next_action(self) -> &'static str {
        match self {
            Self::DirectResponse => "answer_in_main_chat",
            Self::ReadOnlyExecution => "create_one_read_only_investigation_task",
            Self::Planning => "create_exactly_one_planning_task",
            Self::AwaitingPlanSelection => "explain_no_active_plan_to_resume",
            Self::AwaitingPlanning => "check_existing_planning_task",
            Self::AwaitingConfirmation => "wait_for_current_plan_confirmation",
            Self::Execution => "create_execution_task",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct CreateTaskArgs {
    #[serde(default, rename = "task_kind")]
    requested_task_kind: Option<TaskKind>,
    #[serde(skip)]
    task_kind: TaskKind,
    #[serde(default)]
    after_plan_confirmation: AfterPlanConfirmation,
    requirements: Vec<TaskRequirement>,
    title: String,
    objective: String,
    expected_outputs: Vec<String>,
    acceptance_criteria: Vec<String>,
    #[serde(default)]
    final_response_max_chars: Option<u64>,
    #[serde(default)]
    description: String,
    #[serde(default)]
    context_summary: String,
    #[serde(default)]
    attachment_refs: Vec<String>,
    #[serde(skip)]
    selected_attachments: Vec<LocalConversationAttachmentSpec>,
    #[serde(default)]
    input_payload: Value,
    #[serde(default)]
    default_model_config_id: Option<String>,
    #[serde(default)]
    thinking_level: Option<String>,
    requires_execution: bool,
    #[serde(default)]
    verification_contract: Option<TaskVerificationContract>,
    #[serde(default)]
    git_evidence: Option<GitEvidenceRequirement>,
    enabled_builtin_kinds: Vec<String>,
    #[serde(default)]
    notepad_user_request_quote: Option<String>,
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
    DeliverPlan,
    #[default]
    ExecutePlan,
}

impl CreateTaskArgs {
    fn apply_creation_directive(&mut self, directive: TaskCreationDirective) -> Result<(), String> {
        let expected = directive
            .task_kind()
            .ok_or_else(|| "direct_response cannot create a durable Task".to_string())?;
        if self
            .requested_task_kind
            .is_some_and(|requested| requested != expected)
        {
            return Err(format!(
                "task_kind conflicts with decide_task_route: expected {} for {}; retry create_task without task_kind and describe the actual {} work",
                expected.as_str(),
                directive.as_str(),
                directive.as_str()
            ));
        }
        self.task_kind = expected;
        Ok(())
    }

    fn apply_planning_templates(
        &mut self,
        policies: &[chatos_local_agent_protocol::LocalPluginTaskPolicy],
    ) {
        for policy in policies {
            self.requires_execution |= policy.planning_task.requires_execution;
            for required in &policy.planning_task.required_builtin_kinds {
                if !self.enabled_builtin_kinds.contains(required) {
                    self.enabled_builtin_kinds.push(required.clone());
                }
            }
        }
    }

    fn validate_read_only_investigation(&self) -> Result<(), String> {
        if self.task_kind != TaskKind::Execution
            || self.requires_execution
            || !self.external_mcp_config_ids.is_empty()
            || !self.plugin_hints.is_empty()
            || !self.owned_paths.is_empty()
            || !self
                .enabled_builtin_kinds
                .iter()
                .any(|kind| kind == "CodeMaintainerRead")
            || self
                .enabled_builtin_kinds
                .iter()
                .any(|kind| !matches!(kind.as_str(), "CodeMaintainerRead" | "AskUser"))
        {
            return Err(
                "durable_investigation permits exactly one execution Task with project-read capability only; commands, writes, owned paths, Plugins and external MCP require an execution route"
                    .to_string(),
            );
        }
        Ok(())
    }
}

impl TaskKind {
    const fn as_str(self) -> &'static str {
        match self {
            Self::Planning => "planning",
            Self::Execution => "execution",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct CreateTasksArgs {
    requirements: Vec<TaskRequirement>,
    graph_goal: String,
    decomposition_rationale: String,
    #[serde(default)]
    notification_policy: LocalTaskGraphNotificationPolicy,
    #[serde(default)]
    final_delivery_ref: Option<String>,
    tasks: Vec<CreateTaskItem>,
    #[serde(default)]
    supersedes_task_ids: Vec<String>,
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
