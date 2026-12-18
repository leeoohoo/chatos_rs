// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Pure Task decisions shared by scheduling, storage projections and recovery.
use chatos_local_agent_protocol::{
    LocalAgentRunStatus, LocalTaskGraphNotificationPolicy, LocalTaskStatus,
};
use serde_json::Value;

pub mod conversation_events;
pub mod conversation_presentation;
pub mod memory;
pub mod recovery;
pub mod summary;
pub mod task_callback_display;
pub mod task_evidence;
pub mod task_presentation;

/// A completed model step may report a failed or blocked delivery. An uncertain
/// tool result must always block automatic downstream work.
pub fn terminal_task_status(
    run: LocalAgentRunStatus,
    report: Option<&str>,
) -> Option<LocalTaskStatus> {
    use LocalAgentRunStatus as Run;
    use LocalTaskStatus as Task;
    Some(match (run, report) {
        (Run::Succeeded, Some("blocked")) | (Run::NeedsReview, _) => Task::Blocked,
        (Run::Succeeded, Some("failed")) | (Run::Failed, _) => Task::Failed,
        (Run::Succeeded, _) => Task::Succeeded,
        (Run::Cancelled, _) => Task::Cancelled,
        _ => return None,
    })
}

pub fn recovery_retry_allowed(status: LocalTaskStatus, classification: Option<&str>) -> bool {
    matches!(status, LocalTaskStatus::Failed | LocalTaskStatus::Blocked)
        && !matches!(
            classification,
            Some("user_action_required" | "unknown_side_effects_needs_review")
        )
}

/// Only the graph-summary policy needs a live graph lookup for blocked tasks.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Notification {
    Publish,
    Suppress,
    WhileGraphActive,
}

pub fn notification(
    policy: LocalTaskGraphNotificationPolicy,
    milestone: bool,
    event: &str,
) -> Notification {
    use LocalTaskGraphNotificationPolicy::*;
    match policy {
        AllTasks | ProgressSummary => Notification::Publish,
        Milestones if milestone || matches!(event, "task.failed" | "task.blocked") => {
            Notification::Publish
        }
        GraphSummary if event == "task.blocked" => Notification::WhileGraphActive,
        _ => Notification::Suppress,
    }
}

/// Read the stable delivery fields without rewriting plugin-owned data in
/// persisted or legacy Task inputs.
#[derive(Debug, PartialEq, Eq)]
pub struct TaskDeliveryInput<'a> {
    pub objective: &'a str,
    pub schedule_mode: &'a str,
    pub policy: LocalTaskGraphNotificationPolicy,
    pub milestone: bool,
    pub final_delivery: bool,
}

impl<'a> TaskDeliveryInput<'a> {
    pub fn read(input: &'a Value, task_count: usize) -> Result<Self, String> {
        let policy = chatos_local_agent_protocol::resolve_local_task_graph_notification_policy(
            [input],
            task_count,
        )?;
        Ok(Self {
            objective: input
                .get("objective")
                .and_then(Value::as_str)
                .unwrap_or_default(),
            schedule_mode: input
                .pointer("/schedule/mode")
                .and_then(Value::as_str)
                .unwrap_or("contact_async")
                .trim(),
            policy,
            milestone: input
                .get("notification_milestone")
                .and_then(Value::as_bool)
                .unwrap_or(false),
            final_delivery: input
                .get("final_delivery")
                .and_then(Value::as_bool)
                .unwrap_or(false),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn uncertain_runs_do_not_unlock_or_auto_retry() {
        assert_eq!(
            terminal_task_status(LocalAgentRunStatus::NeedsReview, Some("succeeded")),
            Some(LocalTaskStatus::Blocked)
        );
        assert!(!recovery_retry_allowed(
            LocalTaskStatus::Blocked,
            Some("unknown_side_effects_needs_review")
        ));
        assert_eq!(
            terminal_task_status(LocalAgentRunStatus::Succeeded, Some("failed")),
            Some(LocalTaskStatus::Failed)
        );
        assert_eq!(
            terminal_task_status(LocalAgentRunStatus::Queued, None),
            None
        );
    }

    #[test]
    fn legacy_delivery_defaults_and_milestones() {
        use LocalTaskGraphNotificationPolicy::*;
        let legacy = json!({"plugin_extra": {"arbitrary": true}});
        assert_eq!(
            TaskDeliveryInput::read(&legacy, 1).unwrap().policy,
            AllTasks
        );
        assert_eq!(
            TaskDeliveryInput::read(&legacy, 2).unwrap().policy,
            GraphSummary
        );
        assert_eq!(
            notification(GraphSummary, false, "task.blocked"),
            Notification::WhileGraphActive
        );
        assert_eq!(
            notification(Milestones, false, "task.completed"),
            Notification::Suppress
        );
        assert_eq!(
            notification(Milestones, true, "task.completed"),
            Notification::Publish
        );
        assert!(TaskDeliveryInput::read(&json!({"notification_milestone":"true"}), 2).is_err());
    }
}
