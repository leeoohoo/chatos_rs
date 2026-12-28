use chatos_local_agent_domain::task_presentation::{display_status, TaskDependencies};
use chatos_local_agent_protocol::{
    LocalAgentEventRecord, LocalAgentRunRecord, LocalMessageTaskGraphNode, LocalTaskProcessEntry,
    LocalTaskProcessKind, LocalTaskRunEvidence,
};
use serde_json::Value;
use std::collections::BTreeMap;

use super::models::{
    RunInspectorEvent, RunInspectorProcessEntry, RunInspectorRun, RunInspectorToolCall,
    TaskInspectorDetail, TaskInspectorTask,
};

pub fn task(
    node: &LocalMessageTaskGraphNode,
    run: Option<&LocalAgentRunRecord>,
    dependencies: &TaskDependencies,
    evidence: Option<LocalTaskRunEvidence>,
) -> TaskInspectorDetail {
    let record = &node.task;
    let (process_entries, acceptance, capability_usage, review_error) = match evidence {
        Some(evidence) => (
            evidence
                .process_entries
                .into_iter()
                .map(process_entry)
                .collect(),
            evidence.acceptance,
            evidence.capability_usage,
            evidence.review_error,
        ),
        None => (
            Vec::new(),
            chatos_local_agent_domain::task_evidence::criteria(&record.input),
            None,
            None,
        ),
    };
    let mut projected_run = run.map(RunInspectorRun::from_record);
    if let Some(run) = projected_run.as_mut() {
        run.error_message = run.error_message.take().or(review_error);
    }
    let presentation = dependencies.detail_presentation(
        node,
        run,
        projected_run
            .as_ref()
            .and_then(|run| run.error_message.as_deref()),
    );
    let frozen_plan = record
        .input
        .pointer("/requirement_plan/snapshot")
        .and_then(|plan| {
            serde_json::from_value::<chatos_local_agent_protocol::LocalRequirementPlan>(
                plan.clone(),
            )
            .ok()
        })
        .filter(|plan| {
            plan.owner_user_id == record.owner_user_id && plan.confirmed_at_unix_ms.is_some()
        });
    let task = TaskInspectorTask {
        frozen_plan,
        task_id: record.task_id.clone(),
        title: record.title.clone(),
        status: display_status(record),
        write_lock_blocker: node.write_lock_blocker.clone(),
        presentation_status: presentation.status,
        can_retry: presentation.can_retry,
        can_cancel: presentation.can_cancel,
        can_force_restart: presentation.can_force_restart,
        version: record.version,
        description: string_field(&record.input, &["description"]),
        objective: string_field(&record.input, &["objective"]),
        result_summary: record.result_summary.clone().or_else(|| {
            projected_run
                .as_ref()
                .and_then(|value| value.result_summary.clone())
        }),
        process_entries,
        acceptance,
        last_run_id: run
            .map(|value| value.run_id.clone())
            .or_else(|| record.active_run_id.clone())
            .or_else(|| record.terminal_run_id.clone()),
        model_config_ref: record.model_config_ref.clone(),
        thinking_level: thinking_level(&record.input),
        capability_usage,
        created_at_unix_ms: record.created_at_unix_ms,
        updated_at_unix_ms: record.updated_at_unix_ms,
    };
    TaskInspectorDetail {
        task,
        run: projected_run,
    }
}

fn humanized_tool_name(name: &str) -> String {
    match name {
        "capability_search" => "查找工具能力".to_owned(),
        "capability_describe" => "读取工具说明".to_owned(),
        "capability_invoke" => "调用 Plugin 工具".to_owned(),
        _ => name.replace('_', " "),
    }
}

pub fn event(record: &LocalAgentEventRecord) -> RunInspectorEvent {
    RunInspectorEvent {
        cursor: record.cursor,
        event_id: record.event_id.clone(),
        event_type: record.event_type.clone(),
        summary: string_field(&record.payload, &["summary", "message", "reason", "error"]),
        status: string_field(&record.payload, &["status"]),
        created_at_unix_ms: record.created_at_unix_ms,
    }
}

pub fn tool_calls(events: &[LocalAgentEventRecord]) -> Vec<RunInspectorToolCall> {
    let mut latest = BTreeMap::<String, RunInspectorToolCall>::new();
    let mut ordered = events.iter().collect::<Vec<_>>();
    ordered.sort_by_key(|event| event.cursor);
    for event in ordered {
        if event.event_type != "tool_batch_completed" {
            continue;
        }
        let Some(invocations) = event.payload.get("invocations").and_then(Value::as_array) else {
            continue;
        };
        for invocation in invocations {
            let Some(call_id) = string_field(invocation, &["call_id"]) else {
                continue;
            };
            let Some(tool_name) = string_field(invocation, &["tool_name"]) else {
                continue;
            };
            let status =
                string_field(invocation, &["status"]).unwrap_or_else(|| "completed".to_owned());
            let route = string_field(invocation, &["execution_route"]);
            let result_size_bytes = invocation.get("result_size_bytes").and_then(Value::as_u64);
            latest.insert(
                call_id.clone(),
                RunInspectorToolCall {
                    call_id,
                    display_name: humanized_tool_name(&tool_name),
                    tool_name,
                    route,
                    status,
                    result_size_bytes,
                },
            );
        }
    }
    latest.into_values().collect()
}

fn process_entry(entry: LocalTaskProcessEntry) -> RunInspectorProcessEntry {
    let (heading, content) = match entry.kind {
        LocalTaskProcessKind::Checkpoint => (
            Some("终端状态已交回 Agent".to_owned()),
            "后台进程仍在运行，已把当前状态交回 Agent 检查。".to_owned(),
        ),
        LocalTaskProcessKind::InspectionRequested => (
            Some("终端状态已交回 Agent".to_owned()),
            "收到检查请求，已把后台进程状态交回 Agent。".to_owned(),
        ),
        _ => (entry.heading, entry.content.unwrap_or_default()),
    };
    RunInspectorProcessEntry {
        id: entry.id,
        kind: entry.kind,
        heading,
        content,
        created_at_unix_ms: entry.created_at_unix_ms,
    }
}

fn thinking_level(input: &Value) -> Option<String> {
    let settings = input.get("runtime_settings")?;
    if settings.get("reasoning_enabled").and_then(Value::as_bool) == Some(false) {
        return Some("none".to_owned());
    }
    string_field(settings, &["selected_thinking_level"])
}

pub fn string_field(value: &Value, fields: &[&str]) -> Option<String> {
    let object = value.as_object()?;
    fields.iter().find_map(|field| {
        object
            .get(*field)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(ToOwned::to_owned)
    })
}

pub fn model_output(outcome: &Value) -> Option<String> {
    string_field(outcome, &["content", "answer", "text", "output"])
}

#[cfg(test)]
mod tests {
    use chatos_local_agent_protocol::{LocalAgentEventRecord, LocalTaskRecord, LocalTaskStatus};
    use serde_json::json;

    use super::*;
    use chatos_local_agent_domain::task_evidence::TaskEvidence;
    use chatos_local_agent_protocol::LocalRunCapabilityDisclosure;
    const PROCESS_TOOL_NAME: &str = "task_run_process_record_process";

    fn process_event(cursor: i64, operation: &str, content: Option<&str>) -> LocalAgentEventRecord {
        LocalAgentEventRecord {
            cursor,
            event_id: format!("event-{cursor}"),
            run_id: "run-1".to_owned(),
            event_type: "tool_batch_completed".to_owned(),
            payload: json!({"invocations": [{
                "tool_name": PROCESS_TOOL_NAME,
                "status": "succeeded",
                "arguments": {"operation": operation, "heading": "阶段", "content": content}
            }]}),
            created_at_unix_ms: cursor,
        }
    }

    #[test]
    fn process_projection_matches_append_replace_and_clear_semantics() {
        let events = vec![
            process_event(1, "append", Some("one")),
            process_event(2, "replace", Some("two")),
            process_event(3, "append", Some("three")),
        ];
        let mut evidence = TaskEvidence::new("run-1", &Value::Null, &[]);
        evidence.observe(&events);
        let entries: Vec<_> = evidence
            .finish("task-1", None, None)
            .process_entries
            .into_iter()
            .map(process_entry)
            .collect();
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].content, "two");
        assert_eq!(entries[1].content, "three");
        assert_eq!(entries[0].kind, LocalTaskProcessKind::Replace);
        assert_eq!(entries[0].heading, None);
        let mut evidence = TaskEvidence::new("run-1", &Value::Null, &[]);
        evidence.observe(&events);
        evidence.observe(&[process_event(4, "clear", None)]);
        assert!(evidence
            .finish("task-1", None, None)
            .process_entries
            .is_empty());
    }

    #[test]
    fn event_projection_does_not_expose_arbitrary_payload_fields() {
        let record = LocalAgentEventRecord {
            cursor: 1,
            event_id: "event-1".to_owned(),
            run_id: "run-1".to_owned(),
            event_type: "tool_completed".to_owned(),
            payload: json!({"summary": "done", "secret": "hidden"}),
            created_at_unix_ms: 2,
        };
        let projected = event(&record);
        assert_eq!(projected.summary.as_deref(), Some("done"));
    }

    fn task_record() -> LocalTaskRecord {
        LocalTaskRecord {
            graph_id: "graph-1".to_owned(),
            owner_user_id: "owner-1".to_owned(),
            source_entity_type: "conversation_turn".to_owned(),
            source_entity_id: "turn-1".to_owned(),
            task_id: "task-1".to_owned(),
            title: "Task".to_owned(),
            profile_key: "task_execution".to_owned(),
            model_config_ref: "model-1".to_owned(),
            model_config_revision: "revision-1".to_owned(),
            capability_policy_revision: "policy-1".to_owned(),
            input: json!({"tool_options":{"plugin_hints":[{"plugin_key":"document-plugin","component_key":"document-mcp"}],"release_snapshots":[{"plugin_key":"document-plugin","plugin_id":"release-document"}]}}),
            max_iterations: 8,
            status: LocalTaskStatus::Succeeded,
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
    fn graph_and_detail_agree_on_lock_and_polling_until_terminal() {
        use super::super::models::MessageTaskGraphProjection;
        use chatos_local_agent_protocol::{LocalMessageTaskGraph, LocalTaskWriteLockBlocker};
        let mut record = task_record();
        record.status = LocalTaskStatus::Ready;
        record.active_run_id = None;
        let node = LocalMessageTaskGraphNode {
            task: record,
            presentation: None,
            latest_run: None,
            write_lock_blocker: Some(LocalTaskWriteLockBlocker {
                task_id: "writer".into(),
                title: "Writer".into(),
                paused: true,
                can_start_without_terminal: true,
            }),
            depth: 0,
            is_current_message: true,
            is_root: true,
        };
        let mut graph = LocalMessageTaskGraph {
            refresh_policy: None,
            root_task_ids: vec!["task-1".into()],
            nodes: vec![node],
            edges: vec![],
            source_conversation_id: "conversation".into(),
            source_turn_id: "turn".into(),
            source_user_message_id: None,
        };
        let projected = MessageTaskGraphProjection::from_graph(graph.clone());
        assert!(projected.has_active_tasks);
        assert_eq!(projected.refresh_policy.fallback_interval_ms, 2_000);
        assert_eq!(projected.refresh_policy.realtime_interval_ms, 60_000);
        assert_eq!(projected.nodes[0].display_status, "waiting_project_lock");
        let detail = serde_json::to_value(task(
            &graph.nodes[0],
            None,
            &TaskDependencies::new(&graph.nodes, &graph.edges),
            None,
        ))
        .unwrap();
        assert_eq!(
            detail["task"]["presentationStatus"],
            projected.nodes[0].display_status
        );
        let lock = &detail["task"]["writeLockBlocker"];
        assert_eq!(lock["task_id"], "writer");
        assert_eq!(lock["paused"], true);
        assert_eq!(lock["can_start_without_terminal"], true);
        graph.nodes[0].write_lock_blocker = None;
        let mut restricted = graph.clone();
        restricted.nodes[0].presentation =
            Some(chatos_local_agent_protocol::LocalMessageTaskPresentation {
                status: "waiting_confirmation".into(),
                can_retry: false,
                can_cancel: false,
                can_force_restart: false,
            });
        let detail = task(
            &restricted.nodes[0],
            None,
            &TaskDependencies::new(&restricted.nodes, &restricted.edges),
            None,
        );
        let projected = MessageTaskGraphProjection::from_graph(restricted);
        assert!(projected.has_active_tasks);
        assert!(!detail.task.can_cancel);
        assert_eq!(detail.task.presentation_status, "waiting_confirmation");
        assert_eq!(
            projected.nodes[0].display_status,
            detail.task.presentation_status
        );
        for gate in ["pending", "held"] {
            graph.nodes[0].task.input["followup_review_state"] = json!(gate);
            assert!(MessageTaskGraphProjection::from_graph(graph.clone()).has_active_tasks);
        }
        graph.nodes[0].task.status = LocalTaskStatus::Succeeded;
        assert!(!MessageTaskGraphProjection::from_graph(graph).has_active_tasks);
    }

    fn review_run() -> LocalAgentRunRecord {
        serde_json::from_value(json!({
            "run_id":"run-1", "owner_user_id":"owner-1", "owner_entity_type":"task",
            "owner_entity_id":"task-1", "profile_key":"task_execution", "model_config_ref":"model-1",
            "model_config_revision":"r", "capability_policy_revision":"p", "input":{},
            "status":"needs_review", "iteration":1, "model_attempt":1, "max_iterations":8,
            "version":1, "checkpoint":{}, "created_at_unix_ms":1, "updated_at_unix_ms":2,
            "terminal_outcome":{"reason_code":"execution_interrupted"}
        })).unwrap()
    }

    #[test]
    fn inspector_uses_linked_run_and_serializes_manual_actions() {
        let mut record = task_record();
        record.status = LocalTaskStatus::Blocked;
        record.active_run_id = None;
        let project = |record: &LocalTaskRecord, run: Option<&LocalAgentRunRecord>| {
            let node = LocalMessageTaskGraphNode {
                task: record.clone(),
                presentation: None,
                latest_run: None,
                write_lock_blocker: None,
                depth: 1,
                is_current_message: true,
                is_root: false,
            };
            let edges = [chatos_local_agent_protocol::LocalMessageTaskGraphEdge {
                kind: "prerequisite".into(),
                source_task_id: "root".into(),
                target_task_id: record.task_id.clone(),
            }];
            serde_json::to_value(task(&node, run, &TaskDependencies::new(&[], &edges), None))
                .unwrap()
        };
        let blocked = project(&record, None);
        assert_eq!(blocked["task"]["presentationStatus"], "dependency_blocked");
        assert_eq!(blocked["task"]["canRetry"], false);
        record.terminal_run_id = Some("run-1".into());
        let run = review_run();
        assert_eq!(super::super::linked_run_id(&record), Some("run-1"));
        assert!(super::super::validate_task_run(&run, "owner-1", "task-1").is_ok());
        assert!(super::super::validate_task_run(&run, "other", "task-1").is_err());
        assert!(super::super::validate_task_run(&run, "owner-1", "task-2").is_err());
        let interrupted = project(&record, Some(&run));
        assert_eq!(interrupted["task"]["lastRunId"], "run-1");
        assert_eq!(interrupted["task"]["canRetry"], true);
        assert_eq!(interrupted["task"]["canForceRestart"], true);
        assert_eq!(interrupted["task"]["canCancel"], false);
        record.active_run_id = Some("run-2".into());
        assert_eq!(super::super::linked_run_id(&record), Some("run-2"));
        let stale = project(&record, Some(&run));
        assert_eq!(stale["task"]["canForceRestart"], false);
    }

    #[test]
    fn fresher_review_evidence_replaces_the_graph_decision_only_in_details() {
        use chatos_local_agent_protocol::LocalMessageTaskGraph;
        let envelope: Value = serde_json::from_str(include_str!(
            "../../../../contracts/local-agent/v54/fixtures/message-task-graph-success.json"
        ))
        .unwrap();
        let mut graph: LocalMessageTaskGraph =
            serde_json::from_value(envelope["result"]["graph"].clone()).unwrap();
        let mut node = graph.nodes.remove(1);
        let mut run = review_run();
        run.owner_user_id.clone_from(&node.task.owner_user_id);
        run.owner_entity_id.clone_from(&node.task.task_id);
        let summary = node.latest_run.as_mut().unwrap();
        run.run_id.clone_from(&summary.run_id);
        run.terminal_outcome = None;
        summary.status = run.status;
        summary.terminal_outcome = None;
        let dependencies = TaskDependencies::new(&graph.nodes, &graph.edges);
        node.presentation = Some(dependencies.presentation(&node));
        assert!(!node.presentation.as_ref().unwrap().can_force_restart);
        let detail = task(
            &node,
            Some(&run),
            &dependencies,
            Some(TaskEvidence::new(&run.run_id, &run.input, &[]).finish(
                &node.task.task_id,
                None,
                Some("heartbeat lost".into()),
            )),
        );
        assert_eq!(
            detail.run.unwrap().error_message.as_deref(),
            Some("heartbeat lost")
        );
        assert!(detail.task.can_force_restart);
        assert!(!node.presentation.as_ref().unwrap().can_force_restart);
    }

    #[test]
    fn capability_usage_projects_counts_without_tool_arguments() {
        let task = task_record();
        let requested = vec![LocalAgentEventRecord {
            cursor: 1,
            event_id: "requested".to_owned(),
            run_id: "run-1".to_owned(),
            event_type: "tool_batch_requested".to_owned(),
            created_at_unix_ms: 10,
            payload: json!({"tool_calls":[{"call_id":"call-1","tool_name":"capability_invoke","arguments":{"plugin_option":"document-plugin","tool_option":"document-create","secret":"must-not-leak"}}]}),
        }];
        let completed = vec![LocalAgentEventRecord {
            cursor: 2,
            event_id: "completed".to_owned(),
            run_id: "run-1".to_owned(),
            event_type: "tool_batch_completed".to_owned(),
            created_at_unix_ms: 20,
            payload: json!({"invocations":[{"call_id":"call-1","tool_name":"capability_invoke","execution_route":"plugin","status":"succeeded","arguments":{"secret":"must-not-leak"}}]}),
        }];
        let disclosures = vec![LocalRunCapabilityDisclosure {
            plugin_option: "document-plugin".to_owned(),
            tool_option: "document-create".to_owned(),
            tool_name: "Document Create".to_owned(),
            provider_id: "plugin:release-document".to_owned(),
            schema_sha256: "a".repeat(64),
        }];
        let mut evidence = TaskEvidence::new("run-1", &task.input, &disclosures);
        evidence.observe(&completed);
        evidence.observe(&requested);
        let usage = evidence
            .finish(&task.task_id, None, None)
            .capability_usage
            .expect("usage");
        assert_eq!(usage["plugins"][0]["call_count"], 1);
        assert_eq!(usage["tools"][0]["call_count"], 1);
        assert!(usage.to_string().contains("document-plugin"));
        assert!(!usage.to_string().contains("must-not-leak"));
    }

    #[test]
    fn tool_call_projection_is_safe_and_keeps_latest_status() {
        let events = vec![
            LocalAgentEventRecord {
                cursor: 2,
                event_id: "completed-2".to_owned(),
                run_id: "run-1".to_owned(),
                event_type: "tool_batch_completed".to_owned(),
                created_at_unix_ms: 20,
                payload: json!({"invocations":[{
                    "call_id":"call-1",
                    "tool_name":"capability_invoke",
                    "execution_route":"plugin",
                    "status":"failed",
                    "result_size_bytes":17,
                    "arguments":{"secret":"do-not-project"},
                    "result":{"token":"do-not-project"}
                }]}),
            },
            LocalAgentEventRecord {
                cursor: 1,
                event_id: "completed-1".to_owned(),
                run_id: "run-1".to_owned(),
                event_type: "tool_batch_completed".to_owned(),
                created_at_unix_ms: 10,
                payload: json!({"invocations":[{
                    "call_id":"call-1",
                    "tool_name":"capability_invoke",
                    "execution_route":"plugin",
                    "status":"running",
                    "arguments":{"secret":"do-not-project"}
                }]}),
            },
        ];

        let projected = tool_calls(&events);
        assert_eq!(projected.len(), 1);
        assert_eq!(projected[0].status, "failed");
        assert_eq!(projected[0].display_name, "调用 Plugin 工具");
        assert_eq!(projected[0].result_size_bytes, Some(17));
        let serialized = serde_json::to_string(&projected).expect("serialize projection");
        assert!(!serialized.contains("do-not-project"));
        assert!(!serialized.contains("token"));
    }

    #[test]
    fn tool_call_projection_ignores_incomplete_invocations() {
        let events = vec![LocalAgentEventRecord {
            cursor: 1,
            event_id: "completed-1".to_owned(),
            run_id: "run-1".to_owned(),
            event_type: "tool_batch_completed".to_owned(),
            created_at_unix_ms: 10,
            payload: json!({"invocations":[
                {"tool_name":"missing-call-id", "status":"succeeded"},
                {"call_id":"call-2", "status":"succeeded"}
            ]}),
        }];

        assert!(tool_calls(&events).is_empty());
    }
}
