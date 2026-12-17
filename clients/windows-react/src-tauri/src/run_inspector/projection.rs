use chatos_local_agent_domain::task_presentation::{
    display_status, manual_actions, TaskDependencies,
};
use chatos_local_agent_protocol::{
    LocalAgentEventRecord, LocalAgentRunRecord, LocalMessageTaskGraphNode,
    LocalRunCapabilityDisclosure, LocalTaskRecord,
};
use serde_json::Value;
use std::collections::BTreeMap;

use super::models::{
    RunInspectorEvent, RunInspectorProcessEntry, RunInspectorRun, RunInspectorToolCall,
    TaskInspectorDetail, TaskInspectorTask,
};

const PROCESS_TOOL_NAME: &str = "task_run_process_record_process";

pub fn task(
    node: &LocalMessageTaskGraphNode,
    run: Option<&LocalAgentRunRecord>,
    dependencies: &TaskDependencies,
    process_entries: Vec<RunInspectorProcessEntry>,
    completed_events: &[LocalAgentEventRecord],
    requested_events: &[LocalAgentEventRecord],
    disclosures: &[LocalRunCapabilityDisclosure],
) -> TaskInspectorDetail {
    let record = &node.task;
    let projected_run = run.map(RunInspectorRun::from_record);
    let actions = manual_actions(
        record,
        dependencies.has_prerequisite(record),
        projected_run
            .as_ref()
            .and_then(|run| run.error_message.as_deref()),
    );
    let task = TaskInspectorTask {
        task_id: record.task_id.clone(),
        title: record.title.clone(),
        status: display_status(record),
        write_lock_blocker: node.write_lock_blocker.clone(),
        presentation_status: dependencies.status(
            node,
            run.map(|r| r.status),
            run.and_then(|r| r.terminal_outcome.as_ref()),
        ),
        can_retry: actions.can_retry,
        can_cancel: actions.can_cancel,
        can_force_restart: actions.can_force_restart,
        version: record.version,
        description: string_field(&record.input, &["description"]),
        objective: string_field(&record.input, &["objective"]),
        result_summary: record.result_summary.clone().or_else(|| {
            projected_run
                .as_ref()
                .and_then(|value| value.result_summary.clone())
        }),
        process_entries,
        last_run_id: run
            .map(|value| value.run_id.clone())
            .or_else(|| record.active_run_id.clone())
            .or_else(|| record.terminal_run_id.clone()),
        model_config_ref: record.model_config_ref.clone(),
        thinking_level: thinking_level(&record.input),
        capability_usage: capability_usage(record, requested_events, completed_events, disclosures),
        created_at_unix_ms: record.created_at_unix_ms,
        updated_at_unix_ms: record.updated_at_unix_ms,
    };
    TaskInspectorDetail {
        task,
        run: projected_run,
    }
}

/// Build the same small, redacted capability summary shown by macOS. Raw tool
/// arguments and results are deliberately never included in this projection.
pub fn capability_usage(
    task: &LocalTaskRecord,
    requested_events: &[LocalAgentEventRecord],
    completed_events: &[LocalAgentEventRecord],
    disclosures: &[LocalRunCapabilityDisclosure],
) -> Option<Value> {
    let hints = task
        .input
        .pointer("/tool_options/plugin_hints")
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(|item| {
                    let object = item.as_object()?;
                    let key = object.get("plugin_key")?.as_str()?.trim();
                    let component = object.get("component_key")?.as_str()?.trim();
                    if key.is_empty() || component.is_empty() {
                        return None;
                    }
                    Some((key.to_owned(), component.to_owned()))
                })
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    let release_ids = task
        .input
        .pointer("/tool_options/plugin_release_snapshots")
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(|item| {
                    let object = item.as_object()?;
                    let key = object.get("plugin_key")?.as_str()?.trim();
                    let id = object.get("plugin_id")?.as_str()?.trim();
                    if key.is_empty() || id.is_empty() {
                        return None;
                    }
                    Some((id.to_owned(), key.to_owned()))
                })
                .collect::<BTreeMap<_, _>>()
        })
        .unwrap_or_default();

    #[derive(Clone)]
    struct Call {
        name: String,
        display: String,
        route: String,
        plugin: Option<String>,
        status: String,
        at: i64,
    }
    let mut requested = BTreeMap::<String, (String, Option<String>, Option<String>)>::new();
    for event in requested_events {
        let Some(calls) = event.payload.get("tool_calls").and_then(Value::as_array) else {
            continue;
        };
        for call in calls {
            let Some(object) = call.as_object() else {
                continue;
            };
            let Some(id) = object.get("call_id").and_then(Value::as_str) else {
                continue;
            };
            let Some(name) = object.get("tool_name").and_then(Value::as_str) else {
                continue;
            };
            let args = object.get("arguments").and_then(Value::as_object);
            let plugin = args
                .and_then(|value| value.get("plugin_option"))
                .and_then(Value::as_str)
                .map(str::to_owned);
            let tool = args
                .and_then(|value| value.get("tool_option"))
                .and_then(Value::as_str)
                .map(str::to_owned);
            requested.insert(id.to_owned(), (name.to_owned(), plugin, tool));
        }
    }
    let mut calls = Vec::<Call>::new();
    for event in completed_events {
        let Some(invocations) = event.payload.get("invocations").and_then(Value::as_array) else {
            continue;
        };
        for invocation in invocations {
            let Some(object) = invocation.as_object() else {
                continue;
            };
            let Some(id) = object.get("call_id").and_then(Value::as_str) else {
                continue;
            };
            let Some(name) = object.get("tool_name").and_then(Value::as_str) else {
                continue;
            };
            let (requested_name, plugin_option, tool_option) = requested
                .get(id)
                .cloned()
                .unwrap_or_else(|| (name.to_owned(), None, None));
            let disclosure = plugin_option.as_ref().and_then(|plugin| {
                disclosures.iter().find(|item| {
                    item.plugin_option == *plugin
                        && tool_option
                            .as_deref()
                            .is_some_and(|tool| item.tool_option == tool)
                })
            });
            let plugin = disclosure
                .and_then(|item| item.provider_id.strip_prefix("plugin:"))
                .map(|value| value.split(':').next().unwrap_or(value).to_owned())
                .or(plugin_option);
            let plugin = plugin.map(|value| release_ids.get(&value).cloned().unwrap_or(value));
            let display = disclosure
                .map(|item| item.tool_name.clone())
                .unwrap_or_else(|| humanized_tool_name(&requested_name));
            let route = object
                .get("execution_route")
                .and_then(Value::as_str)
                .unwrap_or("platform")
                .to_owned();
            let status = object
                .get("status")
                .and_then(Value::as_str)
                .unwrap_or("running")
                .to_owned();
            calls.push(Call {
                name: requested_name,
                display,
                route,
                plugin,
                status,
                at: event.created_at_unix_ms,
            });
        }
    }
    if hints.is_empty() && calls.is_empty() {
        return None;
    }
    let mut counts = BTreeMap::<String, usize>::new();
    for call in &calls {
        if let Some(plugin) = &call.plugin {
            *counts.entry(plugin.clone()).or_default() += 1;
        }
    }
    let plugins = hints.iter().map(|(key, component)| {
        let count = counts.get(key).copied().unwrap_or(0);
        serde_json::json!({"id": key, "key": key, "component_key": component, "display_name": key, "call_count": count, "status": if count > 0 { "used" } else { "available" }})
    }).collect::<Vec<_>>();
    let mut grouped = BTreeMap::<String, Vec<&Call>>::new();
    for call in &calls {
        grouped
            .entry(format!(
                "{}:{}:{}",
                call.plugin.as_deref().unwrap_or("builtin"),
                call.display,
                call.status
            ))
            .or_default()
            .push(call);
    }
    let tools = grouped.into_values().filter_map(|group| {
        let latest = group.iter().max_by_key(|call| call.at)?;
        Some(serde_json::json!({"name": latest.name, "display_name": latest.display, "route": latest.route, "plugin_id": latest.plugin, "plugin_name": latest.plugin, "status": latest.status, "call_count": group.len(), "latest_at_unix_ms": latest.at}))
    }).collect::<Vec<_>>();
    Some(serde_json::json!({"version": 1, "plugins": plugins, "tools": tools}))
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

pub fn process_entries(events: &[LocalAgentEventRecord]) -> Vec<RunInspectorProcessEntry> {
    let mut ordered = events.iter().collect::<Vec<_>>();
    ordered.sort_by_key(|event| event.cursor);
    let mut entries = Vec::new();
    for event in ordered {
        let Some(invocations) = event.payload.get("invocations").and_then(Value::as_array) else {
            continue;
        };
        for (index, invocation) in invocations.iter().enumerate() {
            if string_field(invocation, &["tool_name"]).as_deref() != Some(PROCESS_TOOL_NAME)
                || string_field(invocation, &["status"]).as_deref() != Some("succeeded")
            {
                continue;
            }
            let Some(arguments) = invocation.get("arguments") else {
                continue;
            };
            let operation =
                string_field(arguments, &["operation"]).unwrap_or_else(|| "append".to_owned());
            let heading = string_field(arguments, &["heading"]);
            let content = string_field(arguments, &["content"]);
            match operation.as_str() {
                "clear" => entries.clear(),
                "replace" => {
                    entries.clear();
                    if let Some(content) = content {
                        entries.push(process_entry(event, index, heading, content));
                    }
                }
                "append" => {
                    if let Some(content) = content {
                        entries.push(process_entry(event, index, heading, content));
                    }
                }
                _ => {}
            }
        }
    }
    entries
}

fn process_entry(
    event: &LocalAgentEventRecord,
    index: usize,
    heading: Option<String>,
    content: String,
) -> RunInspectorProcessEntry {
    RunInspectorProcessEntry {
        id: format!("{}-{index}", event.event_id),
        heading,
        content,
        created_at_unix_ms: event.created_at_unix_ms,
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

pub fn execution_error(outcome: &Value) -> Option<String> {
    if string_field(outcome, &["reason_code"]).as_deref() == Some("execution_interrupted") {
        return Some("任务执行意外中断，无法确认当前步骤的结果。请先检查执行记录，再决定是否重试，避免重复操作。".to_owned());
    }
    string_field(outcome, &["error", "reason"])
}

#[cfg(test)]
mod tests {
    use chatos_local_agent_protocol::{LocalAgentEventRecord, LocalTaskRecord, LocalTaskStatus};
    use serde_json::json;

    use super::*;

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
        let entries = process_entries(&events);
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].content, "two");
        assert_eq!(entries[1].content, "three");
        assert!(process_entries(&[process_event(4, "clear", None)]).is_empty());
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
            input: json!({"tool_options":{"plugin_hints":[{"plugin_key":"document-plugin","component_key":"document-mcp"}],"plugin_release_snapshots":[{"plugin_key":"document-plugin","plugin_id":"release-document"}]}}),
            max_iterations: 8,
            status: LocalTaskStatus::Succeeded,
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
            root_task_ids: vec!["task-1".into()],
            nodes: vec![node],
            edges: vec![],
            source_conversation_id: "conversation".into(),
            source_turn_id: "turn".into(),
            source_user_message_id: None,
        };
        let projected = MessageTaskGraphProjection::from_graph(graph.clone());
        assert!(projected.has_active_tasks);
        assert_eq!(projected.nodes[0].display_status, "waiting_project_lock");
        let detail = serde_json::to_value(task(
            &graph.nodes[0],
            None,
            &TaskDependencies::new(&graph.nodes, &graph.edges),
            vec![],
            &[],
            &[],
            &[],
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
        for gate in ["pending", "held"] {
            graph.nodes[0].task.input["followup_review_state"] = json!(gate);
            assert!(MessageTaskGraphProjection::from_graph(graph.clone()).has_active_tasks);
        }
        graph.nodes[0].task.status = LocalTaskStatus::Succeeded;
        assert!(!MessageTaskGraphProjection::from_graph(graph).has_active_tasks);
    }

    #[test]
    fn inspector_uses_linked_run_and_serializes_manual_actions() {
        let mut record = task_record();
        record.status = LocalTaskStatus::Blocked;
        record.active_run_id = None;
        let project = |record: &LocalTaskRecord, run: Option<&LocalAgentRunRecord>| {
            let node = LocalMessageTaskGraphNode {
                task: record.clone(),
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
            serde_json::to_value(task(
                &node,
                run,
                &TaskDependencies::new(&[], &edges),
                vec![],
                &[],
                &[],
                &[],
            ))
            .unwrap()
        };
        let blocked = project(&record, None);
        assert_eq!(blocked["task"]["presentationStatus"], "dependency_blocked");
        assert_eq!(blocked["task"]["canRetry"], false);
        record.terminal_run_id = Some("run-1".into());
        let run: LocalAgentRunRecord = serde_json::from_value(json!({
            "run_id":"run-1", "owner_user_id":"owner-1", "owner_entity_type":"task",
            "owner_entity_id":"task-1", "profile_key":"task_execution", "model_config_ref":"model-1",
            "model_config_revision":"r", "capability_policy_revision":"p", "input":{},
            "status":"needs_review", "iteration":1, "model_attempt":1, "max_iterations":8,
            "version":1, "checkpoint":{}, "created_at_unix_ms":1, "updated_at_unix_ms":2,
            "terminal_outcome":{"reason_code":"execution_interrupted"}
        })).unwrap();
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
            provider_id: "plugin:release-document:document-mcp".to_owned(),
            schema_sha256: "a".repeat(64),
        }];
        let usage = capability_usage(&task, &requested, &completed, &disclosures).expect("usage");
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
