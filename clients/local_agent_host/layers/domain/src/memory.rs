// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::{json, Value};

/// Identity of the source conversation, resolved from Run metadata first.
/// Older main-chat Runs may require a lookup of the original contact or project.
#[derive(Debug, PartialEq, Eq)]
pub struct MemoryIdentity {
    pub agent_id: String,
    pub name: Option<String>,
}

impl MemoryIdentity {
    pub fn from_input(input: &Value) -> Option<Self> {
        Some(Self {
            agent_id: memory_identity_value(input, "agent_id")?.to_owned(),
            name: memory_identity_value(input, "agent_name").map(str::to_owned),
        })
    }

    pub fn legacy(
        profile: &str,
        kind: Option<&str>,
        id: Option<String>,
        title: String,
    ) -> Option<Self> {
        if profile != "main_chat" {
            return None;
        }
        match (kind, id) {
            (Some("contact"), Some(agent_id)) if !agent_id.trim().is_empty() => Some(Self {
                agent_id,
                name: (!title.trim().is_empty()).then_some(title),
            }),
            (Some("project"), Some(_)) => Some(Self {
                agent_id: "jiguli".into(),
                name: None,
            }),
            _ => None,
        }
    }
}

pub struct ProgramMessage<'a> {
    pub owner_user_id: &'a str,
    pub source_run_id: &'a str,
    pub source_run_input: &'a Value,
    pub conversation_id: &'a str,
    pub turn_id: &'a str,
    pub message_id: &'a str,
    pub content: &'a Value,
    pub metadata: &'a Value,
}

impl ProgramMessage<'_> {
    pub fn project(self, identity: MemoryIdentity, created_at: &str) -> (String, Value) {
        let Self {
            owner_user_id,
            source_run_id,
            source_run_input,
            conversation_id,
            turn_id,
            message_id,
            content,
            metadata,
        } = self;
        let MemoryIdentity {
            agent_id,
            name: legacy_agent_name,
        } = identity;
        let agent_name =
            memory_identity_value(source_run_input, "agent_name").or(legacy_agent_name.as_deref());
        let project_id = memory_identity_value(source_run_input, "project_id");
        let project_name = memory_identity_value(source_run_input, "project_name");
        let (agent_id, project_id) =
            match chatos_local_agent_protocol::group_memory_identity(source_run_input) {
                Some(partition) => (partition.to_owned(), None),
                None => (agent_id, project_id),
            };
        let thread_kind = if agent_id == "jiguli" {
            "main_chat"
        } else {
            "agent_conversation"
        };
        let thread_id = format!("client-agent:agent:{agent_id}");
        let mut remote_metadata = metadata.as_object().cloned().unwrap_or_default();
        remote_metadata.insert("tenant_id".to_string(), json!(owner_user_id));
        remote_metadata.insert("conversation_id".to_string(), json!(conversation_id));
        remote_metadata.insert("run_id".to_string(), json!(source_run_id));
        remote_metadata.insert("agent_id".to_string(), json!(agent_id));
        remote_metadata.insert("agent_name".to_string(), json!(agent_name));
        remote_metadata.insert("project_id".to_string(), json!(project_id));
        remote_metadata.insert("project_name".to_string(), json!(project_name));
        remote_metadata.insert("memory_project_id".to_string(), json!(project_id));
        remote_metadata.insert("thread_project_aggregation_id".to_string(), Value::Null);
        remote_metadata.insert("thread_kind".to_string(), json!(thread_kind));
        remote_metadata.insert("ui_message_id".to_string(), json!(message_id));
        remote_metadata.insert("ui_structured_content".to_string(), json!(true));
        remote_metadata.insert("memory_projection_mutable".to_string(), json!(true));
        let display_text = content
            .as_str()
            .map(ToOwned::to_owned)
            .or_else(|| {
                content
                    .get("delivery_text")
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned)
            })
            .or_else(|| {
                content
                    .get("summary")
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned)
            })
            .unwrap_or_else(|| content.to_string());
        let payload = json!({
            "conversation_id": thread_id,
            "conversation_turn_id": turn_id,
            "message_id": message_id,
            "role": "assistant",
            "content": display_text,
            "structured_payload": content,
            "metadata": remote_metadata,
            "message_mode": "main_chat",
            "message_source": "program_projection",
            "created_at": created_at,
        });
        (thread_id, payload)
    }
}

fn memory_identity_value<'a>(input: &'a Value, key: &str) -> Option<&'a str> {
    input
        .get(key)
        .and_then(Value::as_str)
        .or_else(|| {
            input
                .pointer(&format!("/agent_execution_context/{key}"))
                .and_then(Value::as_str)
        })
        .or_else(|| {
            input
                .pointer(&format!("/agent_team_execution/{key}"))
                .and_then(Value::as_str)
        })
        .or_else(|| {
            input
                .pointer(&format!("/team_executor_context/{key}"))
                .and_then(Value::as_str)
        })
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn project_and_contact_fallbacks_are_limited_to_legacy_main_chat() {
        assert!(
            MemoryIdentity::legacy("task", Some("project"), Some("p".into()), "P".into()).is_none()
        );
        assert!(
            MemoryIdentity::legacy("main_chat", Some("contact"), Some(" ".into()), "P".into())
                .is_none()
        );
        let project =
            MemoryIdentity::legacy("main_chat", Some("project"), Some("p".into()), "P".into())
                .unwrap();
        assert_eq!(project.agent_id, "jiguli");
    }

    #[test]
    fn nested_identity_and_delivery_text_override_untrusted_metadata() {
        let input = json!({"agent_execution_context":{"agent_id":" contact ", "project_id":"p"}});
        let identity = MemoryIdentity::from_input(&input).unwrap();
        let (thread, payload) = ProgramMessage {
            owner_user_id: "owner",
            source_run_id: "run",
            source_run_input: &input,
            conversation_id: "chat",
            turn_id: "turn",
            message_id: "message",
            content: &json!({"delivery_text":"report", "summary":"short"}),
            metadata: &json!({"tenant_id":"wrong", "agent_id":"wrong", "extra":1}),
        }
        .project(identity, "2026-01-01T00:00:00Z");
        assert_eq!(thread, "client-agent:agent:contact");
        assert_eq!(payload["content"], "report");
        assert_eq!(payload["metadata"]["tenant_id"], "owner");
        assert_eq!(payload["metadata"]["agent_id"], "contact");
        assert_eq!(payload["metadata"]["memory_project_id"], "p");
        assert_eq!(payload["metadata"]["extra"], 1);
    }
}
