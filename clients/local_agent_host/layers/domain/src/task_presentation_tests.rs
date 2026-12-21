// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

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
        display_status: None,
        run_evidence_version: None,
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
    let mut queued = task(LocalTaskStatus::Ready, "");
    project_task(&mut queued);
    assert_eq!(queued.status, LocalTaskStatus::Ready);
    assert_eq!(queued.display_status.as_deref(), Some("queued"));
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
    let mut node = fixture().nodes.remove(2);
    node.task.result_status = None;
    let edges = [
        ("prerequisite", "task-3"),
        ("prerequisite", "task-2"),
        ("related", "task-3"),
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

fn fixture() -> LocalMessageTaskGraph {
    let envelope: Value = serde_json::from_str(include_str!(
        "../../../../contracts/local-agent/v53/fixtures/message-task-graph-success.json"
    ))
    .unwrap();
    serde_json::from_value(envelope["result"]["graph"].clone()).unwrap()
}

#[test]
fn host_projection_matches_swift_reference_without_changing_lifecycle() {
    let expected = fixture();
    let mut raw = expected.clone();
    raw.refresh_policy = None;
    for node in &mut raw.nodes {
        node.presentation = None;
        node.task.display_status = None;
        node.task.run_evidence_version = None;
    }
    let summary = message_graph_summary("user-1".into(), &raw);
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../../contracts/local-agent/v53/fixtures/message-task-graph-summary-success.json"
    ))
    .unwrap();
    assert_eq!(json!(summary), fixture["result"]["summary"]);
    project_message_graph(&mut raw);
    assert_eq!(raw, expected);
    assert_eq!(message_graph_summary("user-1".into(), &raw), summary);
}

#[test]
fn workspace_prefers_blocked_then_current_then_first() {
    let mut graph = fixture();
    assert_eq!(preferred_node(&graph).unwrap().task.task_id, "task-4");
    graph
        .nodes
        .retain(|node| node.task.status != LocalTaskStatus::Blocked);
    graph.nodes[0].is_current_message = false;
    assert_eq!(preferred_node(&graph).unwrap().task.task_id, "task-2");
    for node in &mut graph.nodes {
        node.is_current_message = false;
    }
    assert_eq!(preferred_node(&graph).unwrap().task.task_id, "task-1");
    graph.nodes.clear();
    assert!(preferred_node(&graph).is_none());
}

#[test]
fn graph_refresh_is_bounded_to_initial_recovery_or_active_tasks() {
    let mut graph = fixture();
    graph.nodes.retain(|n| !is_active(&n.task));
    assert!(!graph.nodes.is_empty());
    project_message_graph(&mut graph);
    let finished = graph.refresh_policy.unwrap();
    assert!(!finished.has_active_tasks);
    assert_eq!(finished.empty_retry_limit, 0);
    graph.nodes.clear();
    project_message_graph(&mut graph);
    let empty = graph.refresh_policy.unwrap();
    assert!(!empty.has_active_tasks);
    assert_eq!(empty.empty_retry_limit, 3);
    assert_eq!(empty.empty_retry_interval_ms, 600);
}

#[test]
fn unrelated_or_superseded_runs_cannot_offer_restart_or_block_delivery() {
    let mut graph = fixture();
    graph.nodes[1].task.active_run_id = Some("replacement".into());
    graph.nodes[2].latest_run.as_mut().unwrap().owner_entity_id = "foreign".into();
    graph.nodes[2].task.result_status = Some("blocked".into());
    project_message_graph(&mut graph);
    assert!(
        !graph.nodes[1]
            .presentation
            .as_ref()
            .unwrap()
            .can_force_restart
    );
    assert_eq!(
        graph.nodes[3].presentation.as_ref().unwrap().status,
        "dependency_blocked"
    );
}

#[test]
fn interruption_marker_wins_but_an_explicit_empty_error_does_not_fall_through() {
    assert_eq!(
        execution_error(&json!({"error":"","reason":"process exited"})),
        Some("")
    );
    assert_eq!(
        execution_error(&json!({"reason":"heartbeat lost"})),
        Some("heartbeat lost")
    );
    let graph = fixture();
    let deps = TaskDependencies::new(&graph.nodes, &graph.edges);
    let interrupted = &graph.nodes[1];
    assert!(deps.presentation(interrupted).can_force_restart);
}

#[test]
fn review_error_uses_latest_concrete_failure_for_the_selected_run() {
    let event = |cursor, kind: &str, payload| LocalAgentEventRecord {
        cursor,
        event_id: format!("event-{cursor}"),
        run_id: "run".into(),
        event_type: kind.into(),
        payload,
        created_at_unix_ms: cursor,
    };
    let mut events = vec![
        event(
            5,
            "run_needs_review",
            json!({"reason":"  verify side effects  "}),
        ),
        event(
            4,
            "tool_invocation_completed",
            json!({"status":"succeeded","error":"process exited"}),
        ),
        event(2, "run_needs_review", json!({"reason":"older reason"})),
    ];
    assert_eq!(
        needs_review_error("run", &events),
        Some("verify side effects")
    );
    events.push(event(
        3,
        "tool_invocation_completed",
        json!({"status":"needs_review","error":" lease expired "}),
    ));
    assert_eq!(needs_review_error("run", &events), Some("lease expired"));
    events.push(event(
        6,
        "run_needs_review",
        json!({"detail":{"error":"heartbeat lost"},"error":"other"}),
    ));
    assert_eq!(needs_review_error("run", &events), Some("heartbeat lost"));
    assert_eq!(needs_review_error("unrelated", &events), None);
}

#[test]
fn review_checks_execution_and_the_terminal_report() {
    let report = serde_json::json!({"task_acceptance":{
        "result_status":"succeeded","reason":"exported",
        "acceptance_checks":[{"criterion_index":0,"status":"blocked","evidence":"unavailable"}]
    }});
    assert_eq!(
        delivery_status("succeeded", &serde_json::Value::Null, false, Some(&report)),
        "result_blocked"
    );
    assert!(!allows_delivery_review(
        LocalTaskStatus::Succeeded,
        Some(&report),
        false,
        true
    ));
    assert!(!allows_delivery_review(
        LocalTaskStatus::Succeeded,
        None,
        true,
        true
    ));
    assert!(allows_delivery_review(
        LocalTaskStatus::Succeeded,
        None,
        true,
        false
    ));
    assert!(!allows_delivery_review(
        LocalTaskStatus::Cancelled,
        None,
        false,
        false
    ));
}
