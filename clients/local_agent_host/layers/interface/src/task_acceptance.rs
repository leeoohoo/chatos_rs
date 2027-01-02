// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::Value;

/// Read the Agent's recorded report without grading its contents.
pub fn completed_task_acceptance_report(continuation: Option<&Value>) -> Option<&Value> {
    let continuation = continuation?;
    // A report already in flight did not see later material for this attempt.
    if continuation
        .get("guidance")
        .and_then(Value::as_array)
        .is_some_and(|v| !v.is_empty())
    {
        return None;
    }
    continuation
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

/// An explicit report ends the task even if the Agent supplied no separate reply.
/// Keep the report intact, without generating a verdict or a second model turn.
pub fn task_report_output(report: &Value) -> Value {
    let mut output = serde_json::json!({"task_acceptance": report});
    if let Some(text) = ["final_response", "reason"]
        .into_iter()
        .filter_map(|key| report.get(key)?.as_str())
        .find(|text| !text.trim().is_empty())
    {
        output["content"] = Value::String(text.to_owned());
    }
    output
}
