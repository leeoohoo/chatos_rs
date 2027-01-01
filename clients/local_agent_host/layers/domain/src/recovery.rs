// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chatos_local_agent_protocol::LocalTaskGraph;
use serde_json::{json, Value};
use std::collections::HashMap;

pub const MISSING_TOOL_OUTPUT: &str = "missing_tool_output";
/// Older Responses failures only carried provider text. Keep this marker
/// available to the startup repair query for records without a reason code.
pub const MISSING_TOOL_OUTPUT_MARKER: &str = "No tool output found for function call";

/// An exhausted model budget is a known resource limit, including after restart.
pub fn iteration_exhausted_outcome() -> Value {
    json!({
        "status": "failed",
        "reason_code": "iteration_exhausted",
        "classification": "iteration_exhausted",
        "error": "模型执行已达到本次运行的轮次上限，任务未完成。",
        "reason": "maximum model iterations reached"
    })
}

pub fn model_failure_reason(error: &str, detail: &Value) -> Option<&'static str> {
    if detail["phase"] != "model_step" {
        return None;
    }
    match detail.get("reason_code").and_then(Value::as_str) {
        Some(MISSING_TOOL_OUTPUT) => Some(MISSING_TOOL_OUTPUT),
        Some(_) => None,
        None => error
            .to_ascii_lowercase()
            .contains(&MISSING_TOOL_OUTPUT_MARKER.to_ascii_lowercase())
            .then_some(MISSING_TOOL_OUTPUT),
    }
}

/// Project only the current graph's tasks. Preserve graph order and never
/// forward model-supplied affected task identifiers as recovery targets.
pub fn graph_recovery(
    graph: &LocalTaskGraph,
    summaries: &[Value],
    terminal_signature: &str,
    recovery_generation: u64,
) -> Value {
    let graph_id = &graph.graph_id;
    let by_task: HashMap<_, _> = summaries
        .iter()
        .filter_map(|item| Some((item.get("task_id")?.as_str()?, item)))
        .collect();
    // Share a finite context budget among tasks. Never shorten a path, ID or
    // acceptance item into a different requirement. Full inputs remain available via get_task.
    let per_task_bytes = 16_384 / graph.tasks.len().max(1);
    let tasks = graph
        .tasks
        .iter()
        .map(|task| {
            let fields = chatos_local_agent_protocol::TaskInputSummary::read(&task.input);
            let summary = by_task.get(task.task_id.as_str()).copied();
            let mut blocker = summary.and_then(|value| value.get("blocker")).cloned();
            if let Some(fields) = blocker.as_mut().and_then(Value::as_object_mut) {
                // Older reports may contain model-supplied IDs. Recovery is scoped by task.task_id.
                fields.remove("affected_task_ids");
            }
            let retry_allowed = crate::recovery_retry_allowed(
                task.status,
                blocker
                    .as_ref()
                    .and_then(|value| value.get("classification"))
                    .and_then(Value::as_str),
            );
            let mut item = json!({
                "task_id": task.task_id,
                "title": task.title,
                "objective": fields.objective,
                "enabled_builtin_kinds": fields.enabled_builtin_kinds,
                "owned_paths": fields.owned_paths,
                "status": task.status,
                "display_status": summary.and_then(|value| value.get("display_status")),
                "summary": summary.and_then(|value| value.get("summary")),
                "blocker": blocker,
                "version": task.version,
                "retry_allowed": retry_allowed,
            });
            let mut remaining = per_task_bytes;
            for key in [
                "prerequisite_task_ids",
                "expected_outputs",
                "acceptance_criteria",
            ] {
                if let Some(value) = task.input.get(key).filter(|v| !v.is_null()) {
                    let size = value.to_string().len();
                    if size <= remaining {
                        item[key] = value.clone();
                        remaining -= size;
                    } else {
                        item["additional_input_omitted"] = Value::Bool(true);
                    }
                }
            }
            item
        })
        .collect::<Vec<_>>();
    json!({
        "type": "task_graph_recovery",
        "context_authority": "current_run",
        "graph_id": graph_id,
        "graph_status": graph.status,
        "terminal_signature": terminal_signature,
        "recovery_generation": recovery_generation,
        "graph_goal": graph.tasks.iter().find_map(|task| task.input.get("graph_goal")),
        "decomposition_rationale": graph.tasks.iter().find_map(|task| task.input.get("decomposition_rationale")),
        "tasks": tasks,
    })
}
