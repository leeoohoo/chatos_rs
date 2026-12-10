// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::super::{CreateTaskArgs, CreateTasksArgs};
use crate::application::{
    task_contract::freeze_task_acceptance,
    task_tool_source_context::{source_conversation_context, source_user_message},
    task_tool_support::*,
};
use chatos_local_agent_protocol::{
    CreateTaskGraphCommand, LocalAgentRunRecord, LocalAgentToolInvocationRecord,
    LocalTaskDependency, LocalTaskSpec,
};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::HashMap;

pub(in crate::application::task_tools) fn source_task_request_sha256(
    invocation: &LocalAgentToolInvocationRecord,
) -> String {
    let mut arguments = invocation.arguments.clone();
    arguments.sort_all_objects();
    format!("{:x}", Sha256::digest(arguments.to_string().as_bytes()))
}

pub(in crate::application::task_tools) fn create_single_graph(
    invocation: &LocalAgentToolInvocationRecord,
    parent: &LocalAgentRunRecord,
    args: CreateTaskArgs,
    max_iterations: u32,
) -> Result<CreateTaskGraphCommand, String> {
    let requirement_refs = args
        .requirements
        .iter()
        .map(|requirement| requirement.requirement_id.clone())
        .collect::<Vec<_>>();
    let requires_execution = args.requires_execution();
    let enabled_builtin_kinds = validated_builtin_kinds(
        requires_execution,
        args.enabled_builtin_kinds,
        args.git_evidence.is_some(),
    )?;
    let external_mcp_config_ids = validate_external_mcp_ids(&args.external_mcp_config_ids)?;
    validate_plugin_hints(&args.plugin_hints)?;
    let acceptance_criteria =
        freeze_task_acceptance(parent, &args.requirements, &args.acceptance_criteria);
    let prompt = task_prompt(
        &args.objective,
        &args.description,
        args.context_summary.as_deref(),
        &args.expected_outputs,
        &acceptance_criteria,
        &args.input_payload,
    )?;
    let schedule = contact_async_schedule(args.schedule)?;
    let runtime_settings = task_runtime_settings(args.thinking_level.as_deref())?;
    let graph_id = format!("local-task-graph-{}", invocation.invocation_id);
    let request_sha256 = source_task_request_sha256(invocation);
    let source_context = source_conversation_context(parent);
    let source_user_message = source_user_message(parent);
    let (source_agent_id, source_agent_name, source_project_id) = source_memory_identity(parent)?;
    let title = args.title.unwrap_or_else(|| {
        args.objective
            .trim()
            .lines()
            .next()
            .unwrap_or_default()
            .chars()
            .take(80)
            .collect()
    });
    Ok(CreateTaskGraphCommand {
        graph_id,
        owner_user_id: parent.owner_user_id.clone(),
        source_entity_type: parent.owner_entity_type.clone(),
        source_entity_id: parent.owner_entity_id.clone(),
        tasks: vec![LocalTaskSpec {
            task_id: format!("local-task-{}-1", invocation.invocation_id),
            title,
            profile_key: "task_execution".to_string(),
            model_config_ref: parent.model_config_ref.clone(),
            model_config_revision: parent.model_config_revision.clone(),
            capability_policy_revision: parent.capability_policy_revision.clone(),
            input: json!({
                "task_kind": args.task_kind,
                "after_plan_confirmation": args.after_plan_confirmation,
                "prompt": prompt,
                "objective": args.objective,
                "expected_outputs": args.expected_outputs,
                "acceptance_criteria": acceptance_criteria,
                "acceptance_criteria_grounded": true,
                "requirements": args.requirements,
                "requirement_refs": requirement_refs,
                "unassigned_requirement_refs": [],
                "acceptance_report_version": 1,
                "final_response_max_chars": args.final_response_max_chars,
                "description": args.description,
                "context_summary": args.context_summary.unwrap_or_default(),
                "input_payload": args.input_payload,
                "priority": args.priority,
                "tags": args.tags,
                "owned_paths": args.owned_paths,
                "tool_options": {
                    "requires_execution": requires_execution,
                    "enabled_builtin_kinds": enabled_builtin_kinds,
                    "external_mcp_config_ids": external_mcp_config_ids,
                    "plugin_hints": args.plugin_hints,
                    "plugin_release_snapshots": args.plugin_release_snapshots,
                },
                "verification_contract": args.verification_contract,
                "git_evidence": args.git_evidence,
                "source_conversation_id": source_context.conversation_id.clone(),
                "source_turn_id": source_context.turn_id.clone(),
                "source_user_message": source_user_message,
                "remote_connection_id": source_context.remote_connection_id.clone(),
                "source_run_id": parent.run_id,
                "agent_id": source_agent_id,
                "agent_name": source_agent_name,
                "project_id": source_project_id,
                "runtime_settings": runtime_settings,
                "attachments": args.selected_attachments,
                "prerequisite_task_ids": args.prerequisite_task_ids,
                "supersedes_task_ids": args.supersedes_task_ids,
                "confirmed_plan_ref": args.confirmed_plan_ref,
                "followup_message_id": parent.input.pointer("/task_followup_review/review_message_id"),
                "source_task_request_sha256": request_sha256,
                "schedule": schedule
            }),
            max_iterations,
        }],
        dependencies: Vec::new(),
    })
}

pub(in crate::application::task_tools) fn create_batch_graph(
    invocation: &LocalAgentToolInvocationRecord,
    parent: &LocalAgentRunRecord,
    args: CreateTasksArgs,
    max_iterations: u32,
) -> Result<CreateBatchPlan, String> {
    if args.tasks.len() < 2 || args.tasks.len() > 50 {
        return Err("tasks must contain 2..=50 items".to_string());
    }
    validate_nonempty_text(&args.graph_goal, "graph_goal")?;
    validate_nonempty_text(&args.decomposition_rationale, "decomposition_rationale")?;
    let requirements = args.requirements;
    let all_requirement_refs = requirements
        .iter()
        .map(|requirement| requirement.requirement_id.clone())
        .collect::<Vec<_>>();
    let mut items = args.tasks;
    let mut ref_to_id = HashMap::new();
    for (index, item) in items.iter().enumerate() {
        let client_ref = item.client_ref.trim();
        if client_ref.is_empty() {
            return Err("client_ref cannot be empty".to_string());
        }
        let task_id = format!("local-task-{}-{}", invocation.invocation_id, index + 1);
        if ref_to_id.insert(client_ref.to_string(), task_id).is_some() {
            return Err(format!("client_ref is duplicated: {client_ref}"));
        }
    }
    for item in &items {
        let client_ref = item.client_ref.trim();
        for context_ref in &item.context_refs {
            let context_ref = context_ref.trim();
            if !ref_to_id.contains_key(context_ref) {
                return Err(format!("unknown context_ref: {context_ref}"));
            }
            if context_ref == client_ref {
                return Err(format!("task cannot use itself as context: {context_ref}"));
            }
        }
    }
    if let Some(final_ref) = args.final_delivery_ref.as_deref() {
        if !ref_to_id.contains_key(final_ref.trim()) {
            return Err(format!("unknown final_delivery_ref: {final_ref}"));
        }
    }
    let diagnostics = reduce_client_ref_dependencies(&mut items)?;
    let bindings = items
        .iter()
        .map(|item| CreatedTaskBinding {
            client_ref: item.client_ref.trim().to_string(),
            task_id: ref_to_id
                .get(item.client_ref.trim())
                .cloned()
                .unwrap_or_default(),
        })
        .collect();
    let request_sha256 = source_task_request_sha256(invocation);
    let source_context = source_conversation_context(parent);
    let source_user_message = source_user_message(parent);
    let (source_agent_id, source_agent_name, source_project_id) = source_memory_identity(parent)?;
    let mut tasks = Vec::with_capacity(items.len());
    let mut dependencies = Vec::new();
    for item in items {
        let task_requirements = requirements
            .iter()
            .filter(|requirement| item.requirement_refs.contains(&requirement.requirement_id))
            .cloned()
            .collect::<Vec<_>>();
        let unassigned_requirement_refs = all_requirement_refs
            .iter()
            .filter(|reference| !item.requirement_refs.contains(reference))
            .cloned()
            .collect::<Vec<_>>();
        let enabled_builtin_kinds = validated_builtin_kinds(
            item.requires_execution,
            item.enabled_builtin_kinds,
            item.git_evidence.is_some(),
        )?;
        let external_mcp_config_ids = validate_external_mcp_ids(&item.external_mcp_config_ids)?;
        validate_plugin_hints(&item.plugin_hints)?;
        let input_payload = attach_dependency_context_payload(
            item.input_payload,
            item.client_ref.trim(),
            &item.context_refs,
        );
        let acceptance_criteria =
            freeze_task_acceptance(parent, &task_requirements, &item.acceptance_criteria);
        let prompt = task_prompt(
            &item.objective,
            &item.description,
            Some(&item.context_summary),
            &item.expected_outputs,
            &acceptance_criteria,
            &input_payload,
        )?;
        let schedule = contact_async_schedule(item.schedule)?;
        let runtime_settings = task_runtime_settings(item.thinking_level.as_deref())?;
        let task_id = ref_to_id
            .get(item.client_ref.trim())
            .cloned()
            .ok_or_else(|| format!("unknown client_ref: {}", item.client_ref))?;
        for prerequisite_ref in &item.prerequisite_refs {
            let prerequisite_task_id = ref_to_id
                .get(prerequisite_ref.trim())
                .cloned()
                .ok_or_else(|| format!("unknown prerequisite_ref: {prerequisite_ref}"))?;
            dependencies.push(LocalTaskDependency {
                task_id: task_id.clone(),
                prerequisite_task_id,
            });
        }
        tasks.push(LocalTaskSpec {
            task_id,
            title: item.title,
            profile_key: "task_execution".to_string(),
            model_config_ref: parent.model_config_ref.clone(),
            model_config_revision: parent.model_config_revision.clone(),
            capability_policy_revision: parent.capability_policy_revision.clone(),
            input: json!({
                "prompt": prompt,
                "objective": item.objective,
                "expected_outputs": item.expected_outputs,
                "acceptance_criteria": acceptance_criteria,
                "acceptance_criteria_grounded": true,
                "requirements": task_requirements,
                "requirement_refs": item.requirement_refs,
                "unassigned_requirement_refs": unassigned_requirement_refs,
                "acceptance_report_version": 1,
                "final_response_max_chars": item.final_response_max_chars,
                "graph_goal": args.graph_goal,
                "decomposition_rationale": args.decomposition_rationale,
                "graph_notification_policy": args.notification_policy.as_str(),
                "notification_milestone": item.notification_milestone,
                "final_delivery": args.final_delivery_ref.as_deref().is_some_and(|value| value.trim() == item.client_ref.trim()),
                "description": item.description,
                "context_summary": item.context_summary,
                "input_payload": input_payload,
                "client_ref": item.client_ref,
                "priority": item.priority,
                "tags": item.tags,
                "owned_paths": item.owned_paths,
                "tool_options": {
                    "requires_execution": item.requires_execution,
                    "enabled_builtin_kinds": enabled_builtin_kinds,
                    "external_mcp_config_ids": external_mcp_config_ids,
                    "plugin_hints": item.plugin_hints,
                    "plugin_release_snapshots": item.plugin_release_snapshots,
                },
                "verification_contract": item.verification_contract,
                "git_evidence": item.git_evidence,
                "source_conversation_id": source_context.conversation_id.clone(),
                "source_turn_id": source_context.turn_id.clone(),
                "source_user_message": source_user_message.clone(),
                "remote_connection_id": source_context.remote_connection_id.clone(),
                "source_run_id": parent.run_id,
                "agent_id": source_agent_id.clone(),
                "agent_name": source_agent_name.clone(),
                "project_id": source_project_id.clone(),
                "runtime_settings": runtime_settings,
                "attachments": item.selected_attachments,
                "prerequisite_task_ids": item.prerequisite_task_ids,
                "supersedes_task_ids": args.supersedes_task_ids,
                "confirmed_plan_ref": args.confirmed_plan_ref,
                "followup_message_id": parent.input.pointer("/task_followup_review/review_message_id"),
                "source_task_request_sha256": request_sha256,
                "schedule": schedule
            }),
            max_iterations,
        });
    }
    Ok(CreateBatchPlan {
        command: CreateTaskGraphCommand {
            graph_id: format!("local-task-graph-{}", invocation.invocation_id),
            owner_user_id: parent.owner_user_id.clone(),
            source_entity_type: parent.owner_entity_type.clone(),
            source_entity_id: parent.owner_entity_id.clone(),
            tasks,
            dependencies,
        },
        bindings,
        diagnostics,
    })
}

fn source_memory_identity(
    parent: &LocalAgentRunRecord,
) -> Result<(String, Option<String>, Option<String>), String> {
    let input = &parent.input;
    let agent_id = consistent_input_string(input, "agent_id")?
        .ok_or_else(|| "Task source requires an explicit agent_id".to_string())?;
    let agent_name = consistent_input_string(input, "agent_name")?;
    let project_id = consistent_input_string(input, "project_id")?;
    Ok((agent_id, agent_name, project_id))
}

fn consistent_input_string(input: &serde_json::Value, key: &str) -> Result<Option<String>, String> {
    let values = [
        nested_input_string(input, "agent_execution_context", key),
        input_string(input, key),
        nested_input_string(input, "agent_team_execution", key),
        nested_input_string(input, "team_executor_context", key),
    ]
    .into_iter()
    .flatten()
    .collect::<Vec<_>>();
    let Some(value) = values.first() else {
        return Ok(None);
    };
    if values.iter().any(|candidate| candidate != value) {
        return Err(format!("Task source has conflicting {key} values"));
    }
    Ok(Some(value.clone()))
}

fn nested_input_string(input: &serde_json::Value, container: &str, key: &str) -> Option<String> {
    input
        .get(container)
        .and_then(|value| input_string(value, key))
}

fn input_string(input: &serde_json::Value, key: &str) -> Option<String> {
    input
        .get(key)
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(ToOwned::to_owned)
}

pub(in crate::application::task_tools) struct CreateBatchPlan {
    pub(in crate::application::task_tools) command: CreateTaskGraphCommand,
    pub(in crate::application::task_tools) bindings: Vec<CreatedTaskBinding>,
    pub(in crate::application::task_tools) diagnostics: DependencyReduction,
}
