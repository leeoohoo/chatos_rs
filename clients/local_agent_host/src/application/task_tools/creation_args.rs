// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct CreateTaskArgs {
    #[serde(default)]
    pub(super) task_kind: TaskKind,
    #[serde(default)]
    pub(super) use_confirmed_plan: bool,
    #[serde(default)]
    pub(super) confirmed_plan_ref: Option<ConfirmedPlanRef>,
    #[serde(default)]
    pub(super) after_plan_confirmation: AfterPlanConfirmation,
    pub(super) requirements: Vec<TaskRequirement>,
    #[serde(default)]
    pub(super) title: Option<String>,
    pub(super) objective: String,
    pub(super) expected_outputs: Vec<String>,
    #[serde(default)]
    pub(super) acceptance_criteria: Vec<String>,
    #[serde(default)]
    pub(super) final_response_max_chars: Option<u64>,
    #[serde(default)]
    pub(super) description: String,
    #[serde(default)]
    pub(super) context_summary: Option<String>,
    #[serde(default)]
    pub(super) attachment_refs: Vec<String>,
    #[serde(skip)]
    pub(super) selected_attachments: Vec<LocalConversationAttachmentSpec>,
    #[serde(default)]
    pub(super) input_payload: Value,
    // Older tool calls can still include the retired model override.
    #[serde(default, rename = "default_model_config_id", skip_serializing)]
    pub(super) _legacy_model_override: Option<String>,
    #[serde(default)]
    pub(super) thinking_level: Option<String>,
    #[serde(default)]
    pub(super) requires_execution: Option<bool>,
    #[serde(default)]
    pub(super) verification_contract: Option<TaskVerificationContract>,
    #[serde(default)]
    pub(super) git_evidence: Option<GitEvidenceRequirement>,
    #[serde(default)]
    pub(super) enabled_builtin_kinds: Vec<String>,
    #[serde(default, rename = "notepad_user_request_quote", skip_serializing)]
    pub(super) _legacy_notepad_user_request_quote: Option<String>,
    #[serde(default)]
    pub(super) external_mcp_config_ids: Vec<String>,
    #[serde(default)]
    pub(super) plugin_hints: Vec<TaskPluginHint>,
    #[serde(skip)]
    pub(super) plugin_release_snapshots: Option<Vec<TaskPluginReleaseSnapshot>>,
    #[serde(default)]
    pub(super) priority: Option<i64>,
    #[serde(default)]
    pub(super) tags: Vec<String>,
    #[serde(default)]
    pub(super) owned_paths: Vec<String>,
    #[serde(default)]
    pub(super) prerequisite_task_ids: Vec<String>,
    #[serde(default)]
    pub(super) schedule: Option<TaskScheduleArgs>,
    #[serde(default)]
    pub(super) supersedes_task_ids: Vec<String>,
}

impl CreateTaskArgs {
    pub(super) fn requires_execution(&self) -> bool {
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
pub(super) enum TaskKind {
    Planning,
    #[default]
    Execution,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(super) enum AfterPlanConfirmation {
    #[default]
    DeliverPlan,
    ExecutePlan,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct CreateTasksArgs {
    #[serde(default)]
    pub(super) use_confirmed_plan: bool,
    #[serde(default)]
    pub(super) confirmed_plan_ref: Option<ConfirmedPlanRef>,
    pub(super) requirements: Vec<TaskRequirement>,
    pub(super) graph_goal: String,
    pub(super) decomposition_rationale: String,
    #[serde(default)]
    pub(super) notification_policy: LocalTaskGraphNotificationPolicy,
    #[serde(default, rename = "final_delivery_ref", skip_serializing)]
    pub(super) _legacy_final_delivery_ref: Option<String>,
    pub(super) tasks: Vec<CreateTaskItem>,
    #[serde(default)]
    pub(super) supersedes_task_ids: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(in crate::application) struct ConfirmedPlanRef {
    pub(super) plan_id: String,
    pub(super) revision: u64,
}

pub(super) fn confirmed_plan_reference(
    parent: &LocalAgentRunRecord,
    use_confirmed_plan: bool,
    requested: Option<ConfirmedPlanRef>,
) -> Result<Option<ConfirmedPlanRef>, String> {
    if let Some(requested) = requested {
        return Ok(Some(requested));
    }
    let resumed = parent
        .input
        .pointer("/requirement_plan_binding/confirmed_for_this_run")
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

pub(super) fn matches_task_plan(
    task: &LocalTaskRecord,
    reference: Option<&ConfirmedPlanRef>,
) -> bool {
    let bound = task.input.pointer("/requirement_plan/snapshot");
    match reference {
        Some(reference) => bound.is_some_and(|bound| {
            bound["plan_id"].as_str() == Some(reference.plan_id.as_str())
                && bound["revision"].as_u64() == Some(reference.revision)
        }),
        None => bound.is_none(),
    }
}
