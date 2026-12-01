// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::Value;

use crate::models::EngineRecord;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RecordSummaryDisposition {
    Ignored,
    Pending,
    Terminal {
        conversation_id: String,
        lineage_key: Option<String>,
        source_kind: &'static str,
    },
}

impl RecordSummaryDisposition {
    pub(crate) fn summary_status(&self) -> &'static str {
        match self {
            Self::Ignored => "ignored",
            Self::Pending | Self::Terminal { .. } => "pending",
        }
    }

    pub(crate) fn is_terminal(&self) -> bool {
        matches!(self, Self::Terminal { .. })
    }
}

pub(crate) fn classify_record(record: &EngineRecord) -> RecordSummaryDisposition {
    classify_record_parts(
        record.role.as_str(),
        record.structured_payload.as_ref(),
        record.metadata.as_ref(),
    )
}

pub(crate) fn classify_record_parts(
    role: &str,
    structured_payload: Option<&Value>,
    metadata: Option<&Value>,
) -> RecordSummaryDisposition {
    let kind = text(metadata, &["kind"]);
    let payload_type = text(structured_payload, &["type"]);

    if kind == Some("requirement_survey_status")
        || payload_type == Some("requirement_survey_status")
    {
        return RecordSummaryDisposition::Ignored;
    }

    if kind == Some("task_execution_callback") {
        let event = text(metadata, &["task_runner_async", "event"]);
        let notification_policy =
            text(metadata, &["task_runner_async", "notification_policy"]);
        if event == Some("task.run.started") {
            return RecordSummaryDisposition::Ignored;
        }
        if is_terminal_task_event(event) && notification_policy == Some("all_tasks") {
            return terminal(
                metadata,
                text(metadata, &["task_runner_async", "task_id"])
                    .map(|task_id| format!("task:{task_id}")),
                "task_callback",
            );
        }
        // progress_summary, milestones and graph_summary callbacks are display
        // updates. Their graph terminal record is the authoritative boundary.
        return RecordSummaryDisposition::Ignored;
    }

    if kind == Some("task_graph_terminal") || payload_type == Some("task_graph_terminal") {
        let graph_id = text(metadata, &["graph_id"])
            .or_else(|| text(structured_payload, &["graph_id"]))
            .map(|graph_id| format!("graph:{graph_id}"));
        return terminal(metadata, graph_id, "task_graph_terminal");
    }

    let message_mode = text(metadata, &["message_mode"]);
    let thread_kind = text(metadata, &["thread_kind"]);
    if role == "assistant"
        && message_mode == Some("task_run")
        && matches!(thread_kind, Some("agent_task" | "todo_execution"))
        && text(metadata, &["response_status"]) != Some("tool_calls")
    {
        let task_id = text(metadata, &["owner_entity_id"])
            .or_else(|| text(metadata, &["task_id"]))
            .map(|task_id| format!("task:{task_id}"));
        return terminal(metadata, task_id, "task_thread_final");
    }

    RecordSummaryDisposition::Pending
}

fn terminal(
    metadata: Option<&Value>,
    lineage_key: Option<String>,
    source_kind: &'static str,
) -> RecordSummaryDisposition {
    let Some(conversation_id) = text(metadata, &["conversation_id"]) else {
        // A terminal boundary without a conversation identity cannot safely
        // isolate a shared Agent thread, so fail closed to ordinary thresholding.
        return RecordSummaryDisposition::Pending;
    };
    RecordSummaryDisposition::Terminal {
        conversation_id: conversation_id.to_string(),
        lineage_key,
        source_kind,
    }
}

fn is_terminal_task_event(event: Option<&str>) -> bool {
    matches!(
        event,
        Some("task.completed" | "task.failed" | "task.blocked" | "task.cancelled")
    )
}

fn text<'a>(value: Option<&'a Value>, path: &[&str]) -> Option<&'a str> {
    let mut current = value?;
    for segment in path {
        current = current.get(*segment)?;
    }
    current
        .as_str()
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::{classify_record_parts, RecordSummaryDisposition};

    #[test]
    fn client_display_records_are_excluded_by_business_shape() {
        for (payload, metadata) in [
            (
                json!("started"),
                json!({"kind":"task_execution_callback","conversation_id":"c1","task_runner_async":{"event":"task.run.started","notification_policy":"all_tasks"}}),
            ),
            (
                json!("progress"),
                json!({"kind":"task_execution_callback","conversation_id":"c1","task_runner_async":{"event":"task.completed","notification_policy":"progress_summary"}}),
            ),
            (
                json!({"type":"requirement_survey_status"}),
                json!({"kind":"requirement_survey_status","conversation_id":"c1"}),
            ),
        ] {
            assert_eq!(
                classify_record_parts("assistant", Some(&payload), Some(&metadata)),
                RecordSummaryDisposition::Ignored
            );
        }
    }

    #[test]
    fn only_all_tasks_terminal_callbacks_force_before_graph_completion() {
        for policy in ["progress_summary", "milestones", "graph_summary"] {
            for event in [
                "task.completed",
                "task.failed",
                "task.blocked",
                "task.cancelled",
            ] {
                let metadata = json!({
                    "kind":"task_execution_callback",
                    "conversation_id":"c1",
                    "task_runner_async":{
                        "event":event,
                        "notification_policy":policy,
                        "task_id":"t1"
                    }
                });
                assert_eq!(
                    classify_record_parts("assistant", None, Some(&metadata)),
                    RecordSummaryDisposition::Ignored
                );
            }
        }
        for event in [
            "task.completed",
            "task.failed",
            "task.blocked",
            "task.cancelled",
        ] {
            let metadata = json!({
                "kind":"task_execution_callback",
                "conversation_id":"c1",
                "task_runner_async":{
                    "event":event,
                    "notification_policy":"all_tasks",
                    "task_id":"t1"
                }
            });
            assert!(matches!(
                classify_record_parts("assistant", None, Some(&metadata)),
                RecordSummaryDisposition::Terminal { .. }
            ));
        }
    }

    #[test]
    fn terminal_graph_and_all_tasks_callbacks_force_their_conversation() {
        let graph_payload = json!({"type":"task_graph_terminal","graph_id":"g1"});
        let graph_metadata =
            json!({"kind":"task_graph_terminal","graph_id":"g1","conversation_id":"c1"});
        assert!(matches!(
            classify_record_parts("assistant", Some(&graph_payload), Some(&graph_metadata)),
            RecordSummaryDisposition::Terminal { conversation_id, lineage_key: Some(lineage), source_kind: "task_graph_terminal" }
                if conversation_id == "c1" && lineage == "graph:g1"
        ));

        let callback_metadata = json!({
            "kind":"task_execution_callback",
            "conversation_id":"c1",
            "task_runner_async":{"event":"task.completed","notification_policy":"all_tasks","task_id":"t1"}
        });
        assert!(matches!(
            classify_record_parts("assistant", None, Some(&callback_metadata)),
            RecordSummaryDisposition::Terminal { lineage_key: Some(lineage), .. } if lineage == "task:t1"
        ));
    }

    #[test]
    fn final_task_assistant_is_a_server_detected_terminal_boundary() {
        for response_status in [Some("completed"), Some("stop"), None] {
            let metadata = json!({
                "conversation_id":"task-conversation",
                "message_mode":"task_run",
                "response_status":response_status,
                "thread_kind":"agent_task",
                "owner_entity_id":"task-1"
            });
            assert!(matches!(
                classify_record_parts("assistant", None, Some(&metadata)),
                RecordSummaryDisposition::Terminal { conversation_id, lineage_key: Some(lineage), source_kind: "task_thread_final" }
                    if conversation_id == "task-conversation" && lineage == "task:task-1"
            ));
        }
    }

    #[test]
    fn task_tool_call_assistant_remains_pending_until_the_final_response() {
        let metadata = json!({
            "conversation_id":"task-conversation",
            "message_mode":"task_run",
            "response_status":"tool_calls",
            "thread_kind":"agent_task",
            "owner_entity_id":"task-1"
        });
        assert_eq!(
            classify_record_parts("assistant", None, Some(&metadata)),
            RecordSummaryDisposition::Pending
        );
    }

    #[test]
    fn terminal_shape_without_conversation_id_cannot_force_a_shared_thread() {
        let metadata = json!({"kind":"task_graph_terminal","graph_id":"g1"});
        assert_eq!(
            classify_record_parts("assistant", None, Some(&metadata)),
            RecordSummaryDisposition::Pending
        );
    }
}
