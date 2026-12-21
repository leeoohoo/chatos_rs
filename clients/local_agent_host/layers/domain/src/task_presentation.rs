// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Task presentation and user-initiated actions follow macOS MessageTask.
//! Automatic recovery and scheduling have separate safety checks.
use chatos_local_agent_protocol::{
    LocalAgentEventRecord, LocalAgentRunRecord, LocalAgentRunStatus, LocalMessageTaskGraph,
    LocalMessageTaskGraphEdge, LocalMessageTaskGraphNode, LocalMessageTaskGraphRunSummary,
    LocalMessageTaskPresentation, LocalTaskGraphRefreshPolicy, LocalTaskRecord, LocalTaskStatus,
};
use serde_json::Value;
use std::collections::{BTreeSet, HashMap, HashSet};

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
                // macOS uses the linked Run's validated report for the delivery label.
                linked_summary(node)
                    .and_then(|run| run.terminal_outcome.as_ref())
                    .and_then(|outcome| outcome.get("task_acceptance"))
                    .is_some_and(|report| {
                        report["result_status"]
                            .as_str()
                            .or_else(|| report["status"].as_str())
                            == Some("blocked")
                            && acceptance_status(report).is_some()
                    })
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

    pub fn presentation(&self, node: &LocalMessageTaskGraphNode) -> LocalMessageTaskPresentation {
        let run = linked_summary(node);
        let outcome = run.and_then(|r| r.terminal_outcome.as_ref());
        self.resolve(
            node,
            run.map(|r| r.status),
            outcome,
            outcome.and_then(execution_error),
        )
    }

    /// Detail reads can race a graph refresh or add evidence omitted from its bounded summary.
    pub fn detail_presentation(
        &self,
        node: &LocalMessageTaskGraphNode,
        run: Option<&LocalAgentRunRecord>,
        error: Option<&str>,
    ) -> LocalMessageTaskPresentation {
        if run.is_some_and(|r| {
            r.owner_user_id != node.task.owner_user_id
                || r.owner_entity_type != "task"
                || r.owner_entity_id != node.task.task_id
                || linked_run_id(&node.task) != Some(r.run_id.as_str())
        }) {
            return self.presentation(node);
        }
        let summary = linked_summary(node);
        let previous = summary.and_then(|r| r.terminal_outcome.as_ref());
        let outcome = run.and_then(|r| r.terminal_outcome.as_ref());
        let status = run.map(|r| r.status);
        if let Some(projection) = &node.presentation {
            if summary.map(|r| &r.run_id) == run.map(|r| &r.run_id)
                && summary.map(|r| r.status) == status
                && previous.and_then(execution_error) == error
                && previous.and_then(|v| v.get("task_acceptance"))
                    == outcome.and_then(|v| v.get("task_acceptance"))
            {
                return projection.clone();
            }
        }
        self.resolve(node, status, outcome, error)
    }

    fn resolve(
        &self,
        node: &LocalMessageTaskGraphNode,
        status: Option<LocalAgentRunStatus>,
        outcome: Option<&Value>,
        error: Option<&str>,
    ) -> LocalMessageTaskPresentation {
        let has_prerequisite = self
            .blocked_delivery_by_target
            .contains_key(node.task.task_id.as_str());
        let actions = manual_actions(&node.task, has_prerequisite, error);
        LocalMessageTaskPresentation {
            status: self.status(node, status, outcome),
            can_retry: actions.can_retry,
            can_cancel: actions.can_cancel,
            can_force_restart: actions.can_force_restart,
        }
    }

    fn status(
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

pub fn linked_run_id(task: &LocalTaskRecord) -> Option<&str> {
    task.active_run_id
        .as_deref()
        .or(task.terminal_run_id.as_deref())
}

fn linked_summary(node: &LocalMessageTaskGraphNode) -> Option<&LocalMessageTaskGraphRunSummary> {
    node.latest_run.as_ref().filter(|run| {
        run.owner_entity_id == node.task.task_id
            && linked_run_id(&node.task) == Some(run.run_id.as_str())
    })
}

pub fn execution_error(outcome: &Value) -> Option<&str> {
    if outcome["reason_code"] == "execution_interrupted" {
        return Some("任务执行意外中断，无法确认当前步骤的结果。请先检查执行记录，再决定是否重试，避免重复操作。");
    }
    outcome["error"]
        .as_str()
        .or_else(|| outcome["reason"].as_str())
}

/// A generic review reason must not mask a concrete tool failure.
pub fn needs_review_error<'a>(
    run_id: &str,
    events: &'a [LocalAgentEventRecord],
) -> Option<&'a str> {
    fn text(value: &Value) -> Option<&str> {
        value.as_str().map(str::trim).filter(|v| !v.is_empty())
    }
    let mut latest_error = None;
    let mut latest_reason = None;
    for event in events.iter().filter(|event| event.run_id == run_id) {
        let payload = &event.payload;
        let error = match event.event_type.as_str() {
            "run_needs_review" => {
                if let Some(reason) = text(&payload["reason"]) {
                    if latest_reason.is_none_or(|(cursor, _)| event.cursor > cursor) {
                        latest_reason = Some((event.cursor, reason));
                    }
                }
                text(&payload["detail"]["error"]).or_else(|| text(&payload["error"]))
            }
            "tool_invocation_completed" if payload["status"] == "needs_review" => {
                text(&payload["error"])
            }
            _ => None,
        };
        if let Some(error) = error {
            if latest_error.is_none_or(|(cursor, _)| event.cursor > cursor) {
                latest_error = Some((event.cursor, error));
            }
        }
    }
    latest_error.or(latest_reason).map(|(_, message)| message)
}

pub fn project_message_graph(graph: &mut LocalMessageTaskGraph) {
    graph.refresh_policy = Some(graph_refresh_policy(graph));
    let dependencies = TaskDependencies::new(&graph.nodes, &graph.edges);
    for node in &mut graph.nodes {
        project_task(&mut node.task);
        node.presentation = Some(dependencies.presentation(node));
    }
}

/// Keep the launcher's attention status and refresh scope without transferring
/// node input, execution evidence, or graph edges across the IPC boundary.
pub fn message_graph_summary(
    owner_user_id: String,
    graph: &LocalMessageTaskGraph,
) -> chatos_local_agent_protocol::LocalMessageTaskGraphSummary {
    let dependencies = TaskDependencies::new(&graph.nodes, &graph.edges);
    let mut statuses = BTreeSet::new();
    let mut runs = BTreeSet::new();
    let mut turns = BTreeSet::new();
    for node in &graph.nodes {
        let task = &node.task;
        statuses.insert(
            node.presentation
                .as_ref()
                .map(|p| p.status.clone())
                .unwrap_or_else(|| dependencies.presentation(node).status),
        );
        runs.extend(
            task.active_run_id
                .iter()
                .chain(&task.terminal_run_id)
                .cloned(),
        );
        if task.source_entity_type == "conversation_turn" {
            turns.insert(task.source_entity_id.clone());
        }
    }
    chatos_local_agent_protocol::LocalMessageTaskGraphSummary {
        owner_user_id,
        source_conversation_id: graph.source_conversation_id.clone(),
        source_turn_id: graph.source_turn_id.clone(),
        source_user_message_id: graph.source_user_message_id.clone(),
        preferred_task_id: preferred_node(graph).map(|node| node.task.task_id.clone()),
        display_statuses: statuses.into_iter().collect(),
        run_ids: runs.into_iter().collect(),
        task_turn_ids: turns.into_iter().collect(),
        refresh_policy: graph
            .refresh_policy
            .unwrap_or_else(|| graph_refresh_policy(graph)),
    }
}

/// Match the macOS workspace. A populated graph ends initial recovery, even
/// when a subsequent read transiently returns no nodes.
pub fn graph_refresh_policy(graph: &LocalMessageTaskGraph) -> LocalTaskGraphRefreshPolicy {
    LocalTaskGraphRefreshPolicy {
        has_active_tasks: graph.nodes.iter().any(|node| is_active(&node.task)),
        realtime_interval_ms: 60_000,
        fallback_interval_ms: 2_000,
        empty_retry_interval_ms: 600,
        empty_retry_limit: if graph.nodes.is_empty() { 3 } else { 0 },
    }
}

pub fn is_active(task: &LocalTaskRecord) -> bool {
    matches!(
        task.status,
        LocalTaskStatus::Pending | LocalTaskStatus::Ready | LocalTaskStatus::Running
    )
}

/// Default full-graph selection follows MessageTaskWorkspaceViewModel.applyGraph.
/// An explicit selection takes precedence while it still belongs to the graph.
pub fn preferred_node(graph: &LocalMessageTaskGraph) -> Option<&LocalMessageTaskGraphNode> {
    graph
        .nodes
        .iter()
        .find(|node| node.task.status == LocalTaskStatus::Blocked)
        .or_else(|| graph.nodes.iter().find(|node| node.is_current_message))
        .or_else(|| graph.nodes.first())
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
    if dependency_blocked(task, has_prerequisite) {
        return "dependency_blocked".into();
    }
    if task.status == Failed {
        return "execution_failed".into();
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

/// A review belongs to one execution version. A failed check cannot be
/// turned into a successful delivery by a client with a stale projection.
pub fn allows_delivery_review(
    status: LocalTaskStatus,
    outcome: Option<&Value>,
    already_approved: bool,
    approving: bool,
) -> bool {
    if !approving {
        return status != LocalTaskStatus::Cancelled;
    }
    status == LocalTaskStatus::Succeeded && !already_approved && delivery_blocker(outcome).is_none()
}

fn delivery_blocker(outcome: Option<&Value>) -> Option<&'static str> {
    outcome
        .and_then(|v| v.get("task_acceptance"))
        .and_then(acceptance_status)
        .filter(|gate| matches!(*gate, "result_blocked" | "acceptance_failed"))
}

/// Use the same gate for the compact project list and the write transaction.
pub fn delivery_status(
    status: &str,
    input: &Value,
    has_run: bool,
    outcome: Option<&Value>,
) -> String {
    if status == "succeeded" {
        if let Some(blocker) = delivery_blocker(outcome) {
            return blocker.to_owned();
        }
    }
    task_status_label(status, input, has_run)
}

pub fn display_status(task: &LocalTaskRecord) -> String {
    task.display_status
        .clone()
        .unwrap_or_else(|| base_status(task))
}

/// Populate the IPC copy only. A replayed receipt or an older Host may not
/// contain the projection, and durable records must not cache a UI decision.
pub fn project_task(task: &mut LocalTaskRecord) {
    task.display_status = Some(base_status(task));
    task.run_evidence_version = Some(1);
}

fn base_status(task: &LocalTaskRecord) -> String {
    task_status_label(
        task.status.as_str(),
        &task.input,
        task.active_run_id.is_some(),
    )
}

fn task_status_label(status: &str, input: &Value, has_run: bool) -> String {
    if matches!(status, "pending" | "ready" | "running") {
        match input
            .get("followup_review_state")
            .and_then(Value::as_str)
            .map(str::trim)
        {
            Some("pending") => return "reviewing_followup".to_owned(),
            Some("held") => return "waiting_confirmation".to_owned(),
            _ => {}
        }
    }
    if status == "ready" && has_run {
        return "queued".to_owned();
    }
    status.to_owned()
}

#[cfg(test)]
#[path = "task_presentation_tests.rs"]
mod tests;
