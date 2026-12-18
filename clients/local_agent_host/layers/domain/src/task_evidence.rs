// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Task details follow macOS MessageTask. Reduce each ordered page before reading
//! the next one so even a long Run does not retain raw invocation payloads.
mod usage;

use super::task_presentation::acceptance_status;
use chatos_local_agent_protocol::{
    LocalAgentEventRecord, LocalRunCapabilityDisclosure, LocalTaskAcceptanceCheck,
    LocalTaskAcceptanceProgress, LocalTaskProcessEntry, LocalTaskProcessKind, LocalTaskRunEvidence,
};
use serde_json::Value;

const RECORD: &str = "task_run_process_record_process";
const REPORT: &str = "task_run_process_report_outcome";

pub struct TaskEvidence<'a> {
    run_id: &'a str,
    entries: Vec<LocalTaskProcessEntry>,
    checks: Vec<LocalTaskAcceptanceCheck>,
    usage: usage::Usage<'a>,
}

pub fn criteria(input: &Value) -> LocalTaskAcceptanceProgress {
    let checks: Vec<_> = array(&input["acceptance_criteria"])
        .iter()
        .filter_map(Value::as_str)
        .enumerate()
        .map(|(criterion_index, criterion)| LocalTaskAcceptanceCheck {
            criterion_index,
            criterion: criterion.to_owned(),
            status: "pending".into(),
            evidence: String::new(),
        })
        .collect();
    LocalTaskAcceptanceProgress {
        applicable: checks.len(),
        passed: 0,
        checks,
    }
}

impl<'a> TaskEvidence<'a> {
    pub fn new(
        run_id: &'a str,
        input: &'a Value,
        disclosures: &'a [LocalRunCapabilityDisclosure],
    ) -> Self {
        Self {
            run_id,
            entries: Vec::new(),
            checks: criteria(input).checks,
            usage: usage::Usage::new(input, disclosures),
        }
    }

    /// Feed completed pages before requested pages. Calls use the last known
    /// completion by ID, including completions from later pages.
    pub fn observe(&mut self, events: &[LocalAgentEventRecord]) {
        let mut ordered: Vec<_> = events.iter().filter(|e| e.run_id == self.run_id).collect();
        ordered.sort_by_key(|e| e.cursor);
        for event in ordered {
            match event.event_type.as_str() {
                "tool_batch_completed" => {
                    for (index, invocation) in
                        array(&event.payload["invocations"]).iter().enumerate()
                    {
                        self.usage.complete(invocation);
                        if invocation["status"] == "succeeded" {
                            self.record(event, index, invocation);
                        }
                    }
                }
                "tool_batch_requested" => self.usage.request(event),
                _ => {}
            }
        }
    }

    fn record(&mut self, event: &LocalAgentEventRecord, index: usize, invocation: &Value) {
        use LocalTaskProcessKind::*;
        let mut entry = LocalTaskProcessEntry {
            id: format!("{}-{index}", event.event_id),
            kind: Append,
            created_at_unix_ms: event.created_at_unix_ms,
            heading: None,
            content: None,
        };
        let name = invocation["tool_name"].as_str();
        if name == Some("process_wait") {
            entry.kind = match invocation["terminal_inspection"].as_str() {
                Some("checkpoint") => Checkpoint,
                Some("inspection_requested") => InspectionRequested,
                _ => return,
            };
            self.entries.push(entry);
            return;
        }
        let args = &invocation["arguments"];
        if !matches!(name, Some(RECORD | REPORT)) || !args.is_object() {
            return;
        }
        self.update_checks(&args["acceptance_checks"]);
        if name != Some(RECORD) {
            return;
        }
        let operation = args["operation"].as_str().unwrap_or("append");
        if matches!(operation, "replace" | "clear") {
            self.entries
                .retain(|entry| matches!(entry.kind, Checkpoint | InspectionRequested));
        }
        match operation {
            "replace" => entry.kind = Replace,
            "append" => entry.heading = trimmed(&args["heading"]),
            _ => return,
        }
        if let Some(content) = trimmed(&args["content"]) {
            entry.content = Some(content);
            self.entries.push(entry);
        }
    }

    fn update_checks(&mut self, checks: &Value) {
        for check in array(checks) {
            // Swift decodes event numbers as Double and requires an exact integer.
            let Some(index) = check["criterion_index"]
                .as_f64()
                .filter(|n| *n >= 0.0 && n.fract() == 0.0)
            else {
                continue;
            };
            let Some(row) = self.checks.get_mut(index as usize) else {
                continue;
            };
            let Some(
                status @ ("pending" | "in_progress" | "passed" | "failed" | "not_verified"
                | "blocked" | "not_applicable"),
            ) = check["status"].as_str()
            else {
                continue;
            };
            row.status = status.into();
            row.evidence = check["evidence"].as_str().unwrap_or_default().into();
        }
    }

    pub fn finish(
        mut self,
        task_id: &str,
        outcome: Option<&Value>,
        review_error: Option<String>,
    ) -> LocalTaskRunEvidence {
        if let Some(report) = outcome
            .and_then(|v| v.get("task_acceptance"))
            .filter(|r| acceptance_status(r).is_some())
        {
            self.update_checks(&report["acceptance_checks"]);
        }
        LocalTaskRunEvidence {
            run_id: self.run_id.to_owned(),
            task_id: task_id.to_owned(),
            process_entries: self.entries,
            acceptance: LocalTaskAcceptanceProgress {
                passed: self.checks.iter().filter(|c| c.status == "passed").count(),
                applicable: self
                    .checks
                    .iter()
                    .filter(|c| c.status != "not_applicable")
                    .count(),
                checks: self.checks,
            },
            capability_usage: self.usage.finish(),
            review_error,
        }
    }
}

fn array(value: &Value) -> &[Value] {
    value.as_array().map(Vec::as_slice).unwrap_or_default()
}

fn trimmed(value: &Value) -> Option<String> {
    value
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

#[cfg(test)]
mod tests;
