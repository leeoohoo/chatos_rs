// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::Value;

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
