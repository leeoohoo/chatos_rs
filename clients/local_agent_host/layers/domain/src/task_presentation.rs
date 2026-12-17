// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Task presentation and user-initiated actions follow macOS MessageTask.
//! Automatic recovery and scheduling have separate safety checks.
use chatos_local_agent_protocol::{
    LocalAgentRunStatus, LocalMessageTaskGraphEdge, LocalMessageTaskGraphNode, LocalTaskRecord,
    LocalTaskStatus,
};
use serde_json::Value;
use std::collections::{HashMap, HashSet};

/// Index prerequisite edges once. A failed delivery has a distinct label
/// from a dependency that has not finished yet.
pub struct TaskDependencies<'a> {
    blocked_delivery_by_target: HashMap<&'a str, bool>,
}

impl<'a> TaskDependencies<'a> {
    pub fn new(
        nodes: &[LocalMessageTaskGraphNode],
        edges: &'a [LocalMessageTaskGraphEdge],
    ) -> Self {
        let blocked: HashSet<_> = nodes
            .iter()
            .filter(|node| {
                node.task
                    .result_status
                    .as_deref()
                    .is_some_and(|value| value.trim().eq_ignore_ascii_case("blocked"))
            })
            .map(|node| node.task.task_id.as_str())
            .collect();
        let mut blocked_delivery_by_target = HashMap::new();
        for edge in edges.iter().filter(|edge| edge.kind == "prerequisite") {
            let delivery = blocked_delivery_by_target
                .entry(edge.target_task_id.as_str())
                .or_insert(false);
            *delivery |= blocked.contains(edge.source_task_id.as_str());
        }
        Self {
            blocked_delivery_by_target,
        }
    }

    pub fn has_prerequisite(&self, task: &LocalTaskRecord) -> bool {
        self.blocked_delivery_by_target
            .contains_key(task.task_id.as_str())
    }

    pub fn status(
        &self,
        node: &LocalMessageTaskGraphNode,
        run_status: Option<LocalAgentRunStatus>,
        outcome: Option<&Value>,
    ) -> String {
        if node.write_lock_blocker.is_some() {
            return "waiting_project_lock".into();
        }
        let task = &node.task;
        let delivery = self.blocked_delivery_by_target.get(task.task_id.as_str());
        if delivery == Some(&true) && dependency_blocked(task, true) {
            return "dependency_delivery_blocked".into();
        }
        presentation_status(task, delivery.is_some(), run_status, outcome)
    }
}

pub fn is_active(task: &LocalTaskRecord) -> bool {
    matches!(
        task.status,
        LocalTaskStatus::Pending | LocalTaskStatus::Ready | LocalTaskStatus::Running
    )
}

fn dependency_blocked(task: &LocalTaskRecord, has_prerequisite: bool) -> bool {
    task.status == LocalTaskStatus::Blocked
        && has_prerequisite
        && task.active_run_id.is_none()
        && task.terminal_run_id.is_none()
}

pub struct ManualActions {
    pub can_retry: bool,
    pub can_cancel: bool,
    pub can_force_restart: bool,
}

pub fn manual_actions(
    task: &LocalTaskRecord,
    has_prerequisite: bool,
    run_error: Option<&str>,
) -> ManualActions {
    use LocalTaskStatus::*;
    let can_retry =
        matches!(task.status, Failed | Blocked) && !dependency_blocked(task, has_prerequisite);
    ManualActions {
        can_retry,
        can_cancel: is_active(task),
        can_force_restart: can_retry && run_error.is_some_and(explicit_interruption),
    }
}

fn explicit_interruption(error: &str) -> bool {
    let error = error.to_ascii_lowercase();
    [
        "execution_interrupted",
        "execution interrupted",
        "process unavailable",
        "process exited",
        "lease expired",
        "heartbeat lost",
        "任务执行意外中断",
        "进程不可用",
        "进程已退出",
        "租约已过期",
        "心跳丢失",
    ]
    .iter()
    .any(|marker| error.contains(marker))
}

fn presentation_status(
    task: &LocalTaskRecord,
    has_prerequisite: bool,
    run_status: Option<LocalAgentRunStatus>,
    outcome: Option<&Value>,
) -> String {
    use LocalTaskStatus::*;
    if dependency_blocked(task, has_prerequisite) {
        return "dependency_blocked".into();
    }
    if matches!(task.status, Succeeded | Failed | Blocked) {
        match run_status {
            Some(LocalAgentRunStatus::Failed) => return "execution_failed".into(),
            Some(LocalAgentRunStatus::Succeeded) => {
                if let Some(status) = outcome
                    .and_then(|v| v.get("task_acceptance"))
                    .and_then(acceptance_status)
                {
                    return status.into();
                }
            }
            _ => {}
        }
        if task.status == Failed {
            return "execution_failed".into();
        }
    }
    display_status(task)
}

pub(crate) fn acceptance_status(report: &Value) -> Option<&'static str> {
    let result = match &report["result_status"] {
        Value::Null => report["status"].as_str()?,
        value => value.as_str()?,
    };
    if !matches!(
        report["acceptance_without_criteria"],
        Value::Null | Value::Bool(_)
    ) {
        return None;
    }
    if !matches!(result, "succeeded" | "failed" | "blocked")
        || report["reason"].as_str()?.trim().is_empty()
    {
        return None;
    }
    let checks = match &report["acceptance_checks"] {
        Value::Array(checks) => checks.as_slice(),
        Value::Null => &[],
        _ => return None,
    };
    let mut seen = vec![false; checks.len()];
    for check in checks {
        let index = usize::try_from(check["criterion_index"].as_u64()?).ok()?;
        if *seen.get(index)?
            || check["evidence"].as_str()?.trim().is_empty()
            || !matches!(
                check["status"].as_str()?,
                "blocked" | "failed" | "passed" | "not_verified" | "not_applicable"
            )
        {
            return None;
        }
        seen[index] = true;
    }
    if !checks.is_empty()
        && checks
            .iter()
            .all(|check| check["status"] == "not_applicable")
    {
        return None;
    }
    let has = |status: &str| checks.iter().any(|check| check["status"] == status);
    match result {
        "blocked" => Some("result_blocked"),
        _ if has("blocked") => Some("result_blocked"),
        _ if has("failed") => Some("acceptance_failed"),
        _ if has("not_verified") => Some("evidence_incomplete"),
        "failed" => Some("acceptance_failed"),
        _ if !checks.is_empty() => Some("acceptance_passed"),
        _ => None,
    }
}

pub fn display_status(task: &LocalTaskRecord) -> String {
    if matches!(task.status.as_str(), "pending" | "ready" | "running") {
        match task
            .input
            .get("followup_review_state")
            .and_then(Value::as_str)
            .map(str::trim)
        {
            Some("pending") => return "reviewing_followup".to_owned(),
            Some("held") => return "waiting_confirmation".to_owned(),
            _ => {}
        }
    }
    if task.status.as_str() == "ready" && task.active_run_id.is_some() {
        return "queued".to_owned();
    }
    task.status.as_str().to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn acceptance_priority_matches_macos() {
        for (result, checks, expected) in [
            ("failed", vec!["not_verified"], "evidence_incomplete"),
            (
                "failed",
                vec!["not_verified", "failed"],
                "acceptance_failed",
            ),
            ("failed", vec!["failed", "blocked"], "result_blocked"),
            ("succeeded", vec!["passed"], "acceptance_passed"),
        ] {
            let checks: Vec<_> = checks.into_iter().enumerate().map(|(index, status)| {
                json!({"criterion_index":index, "status":status, "evidence":"checked"})
            }).collect();
            assert_eq!(
                acceptance_status(&json!({"result_status":result, "reason":"reviewed",
                "acceptance_checks":checks})),
                Some(expected)
            );
        }
        assert_eq!(
            acceptance_status(&json!({"result_status":"succeeded", "reason":"done"})),
            None
        );
    }

    fn task(status: LocalTaskStatus, followup_review_state: &str) -> LocalTaskRecord {
        LocalTaskRecord {
            graph_id: "graph-1".to_owned(),
            owner_user_id: "owner-1".to_owned(),
            source_entity_type: "conversation_turn".to_owned(),
            source_entity_id: "turn-1".to_owned(),
            task_id: "task-1".to_owned(),
            title: "Task".to_owned(),
            profile_key: "main_chat".to_owned(),
            model_config_ref: "model-1".to_owned(),
            model_config_revision: "revision-1".to_owned(),
            capability_policy_revision: "policy-1".to_owned(),
            input: json!({"followup_review_state": followup_review_state}),
            max_iterations: 8,
            status,
            active_run_id: Some("run-1".to_owned()),
            terminal_run_id: None,
            terminal_run_status: None,
            cancel_reason: None,
            replacement_task_ids: Vec::new(),
            cancelled_because_task_id: None,
            result_summary: None,
            result_status: None,
            result_reason: None,
            version: 1,
            created_at_unix_ms: 1,
            updated_at_unix_ms: 2,
        }
    }

    #[test]
    fn followup_gates_override_stale_execution_status() {
        assert_eq!(
            display_status(&task(LocalTaskStatus::Running, "pending")),
            "reviewing_followup"
        );
        assert_eq!(
            display_status(&task(LocalTaskStatus::Pending, "held")),
            "waiting_confirmation"
        );
        assert_eq!(
            display_status(&task(LocalTaskStatus::Succeeded, "pending")),
            "succeeded"
        );
    }

    #[test]
    fn blocked_delivery_is_scoped_to_unstarted_prerequisite_targets() {
        let mut source = task(LocalTaskStatus::Succeeded, "");
        source.result_status = Some("blocked".into());
        let mut node = LocalMessageTaskGraphNode {
            task: source,
            latest_run: None,
            write_lock_blocker: None,
            is_root: true,
            depth: 0,
            is_current_message: true,
        };
        let edges = [
            ("prerequisite", "task-1"),
            ("prerequisite", "task-2"),
            ("related", "task-1"),
        ]
        .map(|(kind, source)| LocalMessageTaskGraphEdge {
            kind: kind.into(),
            source_task_id: source.into(),
            target_task_id: "target".into(),
        });
        let deps = TaskDependencies::new(std::slice::from_ref(&node), &edges);
        let related = TaskDependencies::new(std::slice::from_ref(&node), &edges[2..]);
        node.task = task(LocalTaskStatus::Blocked, "");
        node.task.task_id = "target".into();
        node.task.active_run_id = None;
        assert_eq!(
            deps.status(&node, None, None),
            "dependency_delivery_blocked"
        );
        assert_eq!(related.status(&node, None, None), "blocked");
        node.task.terminal_run_id = Some("run".into());
        assert_eq!(deps.status(&node, None, None), "blocked");
    }

    #[test]
    fn unstarted_dependency_cannot_be_retried() {
        let mut record = task(LocalTaskStatus::Blocked, "");
        record.active_run_id = None;
        assert_eq!(
            presentation_status(&record, true, None, None),
            "dependency_blocked"
        );
        assert!(!manual_actions(&record, true, None).can_retry);
        assert!(manual_actions(&record, false, None).can_retry);
        record.terminal_run_id = Some("run-1".into());
        assert!(manual_actions(&record, true, None).can_retry);
    }

    #[test]
    fn only_interrupted_failed_or_blocked_tasks_offer_restart() {
        use LocalTaskStatus::*;
        for status in [
            Failed, Blocked, Cancelled, Succeeded, Pending, Ready, Running,
        ] {
            let task = task(status, "");
            let retry = matches!(status, Failed | Blocked);
            for error in [
                "Heartbeat Lost",
                "插件进程已退出",
                "execution_interrupted",
                "租约已过期",
            ] {
                let actions = manual_actions(&task, false, Some(error));
                assert_eq!(actions.can_force_restart, retry);
                assert_eq!(actions.can_retry, retry);
                assert_eq!(
                    actions.can_cancel,
                    matches!(status, Pending | Ready | Running)
                );
            }
            assert!(!manual_actions(&task, false, Some("验收未通过")).can_force_restart);
            assert!(!manual_actions(&task, false, None).can_force_restart);
        }
    }

    #[test]
    fn invalid_evidence_cannot_override_execution_status() {
        let record = task(LocalTaskStatus::Failed, "");
        let mut report = json!({"result_status":"failed", "reason":"reviewed",
            "acceptance_checks":[{"status":"failed","evidence":"checked","criterion_index":0}]});
        for (key, invalid) in [
            ("criterion_index", json!(1)),
            ("evidence", json!(" ")),
            ("status", json!("not_applicable")),
        ] {
            let mut bad = report.clone();
            bad["acceptance_checks"][0][key] = invalid;
            assert_eq!(acceptance_status(&bad), None);
        }
        report["acceptance_checks"][0]["status"] = json!("not_verified");
        let outcome = json!({"task_acceptance":report});
        assert_eq!(
            presentation_status(
                &record,
                false,
                Some(LocalAgentRunStatus::Failed),
                Some(&outcome)
            ),
            "execution_failed"
        );
        assert_eq!(
            presentation_status(
                &record,
                false,
                Some(LocalAgentRunStatus::Succeeded),
                Some(&outcome)
            ),
            "evidence_incomplete"
        );
    }
}
