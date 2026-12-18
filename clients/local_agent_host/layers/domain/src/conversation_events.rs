// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chatos_local_agent_protocol::{LocalAgentEventPayloadMode, LocalAgentEventRecord};
use serde_json::Value;

/// A routing hint cannot grant access. The owner and conversation/run filters
/// still apply before either client acts on the event.
pub fn conversation_change(event_type: &str) -> &'static str {
    match event_type {
        "task_callback_written_back"
        | "task_graph_written_back"
        | "requirement_plan_review_written_back"
        | "conversation_turn_started"
        | "conversation_turn_resumed"
        | "conversation_guidance_queued" => "writeback",
        "memory_transcript_record_synced" => "transcript",
        "user_input_requested" => "prompt",
        "run_succeeded"
        | "run_failed"
        | "run_cancelled"
        | "run_needs_review"
        | "iteration_limit_reached"
        | "claim_expired_needs_review" => "terminal",
        _ => "other",
    }
}

pub fn project_events(mode: LocalAgentEventPayloadMode, events: &mut [LocalAgentEventRecord]) {
    if mode != LocalAgentEventPayloadMode::Routing {
        return;
    }
    for event in events {
        // Explicit null distinguishes a resolved, unrelated Run from a legacy
        // page that may still require an unfiltered context read.
        if !event.payload.is_object() {
            event.payload = Value::Object(Default::default());
        }
        let Some(payload) = event.payload.as_object_mut() else {
            continue;
        };
        let has_version = payload
            .entry("conversation_version")
            .or_insert(Value::Null)
            .is_u64();
        let change = conversation_change(&event.event_type);
        payload.insert("conversation_change".into(), Value::from(change));
        // A writeback has its own target. The Run link can be different
        // (for example when delivering a callback to an earlier Turn).
        let main_turn = payload.remove("run_turn_id");
        if !has_version {
            continue;
        }
        let refresh = match change {
            "writeback" => "always",
            "transcript" => continue,
            _ if event.payload["task_turn_id"].is_string() => continue,
            "terminal" if main_turn.is_some() => "always",
            _ => "if_changed",
        };
        if change != "writeback" {
            if let Some(turn) = main_turn {
                event.payload["turn_id"] = turn;
            }
        }
        event.payload["history_refresh"] = Value::from(refresh);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn projected_refresh_rules_match_the_shared_client_page() {
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../../contracts/local-agent/v53/fixtures/conversation-routing-success.json"
        ))
        .unwrap();
        let expected = &fixture["result"]["events"];
        let mut raw: Vec<LocalAgentEventRecord> = serde_json::from_value(expected.clone()).unwrap();
        for event in &mut raw {
            let payload = event.payload.as_object_mut().unwrap();
            payload.remove("conversation_change");
            payload.remove("history_refresh");
            if event.event_type != "task_callback_written_back" {
                if let Some(turn) = payload.remove("turn_id") {
                    payload.insert("run_turn_id".into(), turn);
                }
            }
            if event.event_id == "unbound" {
                event.payload = Value::Null;
            }
        }
        project_events(LocalAgentEventPayloadMode::Routing, &mut raw);
        assert_eq!(serde_json::to_value(raw).unwrap(), *expected);
    }

    #[test]
    fn routing_distinguishes_local_overlays_from_cloud_sync_and_prompts() {
        for name in [
            "task_callback_written_back",
            "task_graph_written_back",
            "requirement_plan_review_written_back",
            "conversation_turn_started",
            "conversation_turn_resumed",
            "conversation_guidance_queued",
        ] {
            assert_eq!(conversation_change(name), "writeback");
        }
        assert_eq!(conversation_change("user_input_requested"), "prompt");
        assert_eq!(
            conversation_change("memory_transcript_record_synced"),
            "transcript"
        );
        assert_eq!(conversation_change("run_succeeded"), "terminal");
        assert_eq!(conversation_change("tool_started"), "other");
    }
}
