// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::Value;

/// Agent dispatches have a separate delivery and execution lifecycle. A model
/// finishing its turn is not evidence that the delegated objective was met.
pub fn requires_task_outcome(input: &Value) -> bool {
    input
        .get("agent_direct_room_id")
        .and_then(Value::as_str)
        .is_some()
        && input.get("team_executor_context").is_none()
        && input
            .get("acceptance_report_version")
            .and_then(Value::as_u64)
            == Some(1)
}

pub fn completed_task_acceptance_report(continuation: Option<&Value>) -> Option<&Value> {
    continuation?
        .get("invocations")?
        .as_array()?
        .iter()
        .rev()
        .find_map(|invocation| {
            (invocation.get("tool_name")?.as_str()? == "task_run_process_report_outcome"
                && invocation.get("status")?.as_str()? == "succeeded"
                && invocation.get("result")?.get("reported")?.as_bool()?)
            .then(|| invocation.get("result"))
            .flatten()
        })
}
