// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{validate_identifier, CreateTaskGraphCommand, Value};

impl CreateTaskGraphCommand {
    pub fn direct_replacements(&self) -> Result<Vec<(&str, u64)>, String> {
        let [task] = self.tasks.as_slice() else {
            return Err("Expected one private Task".into());
        };
        let (ids, versions) = match (
            task.input.get("supersedes_task_ids"),
            task.input.get("direct_replacement_versions"),
        ) {
            (None, None) => return Ok(Vec::new()),
            (Some(Value::Array(ids)), Some(Value::Array(versions)))
                if (1..=50).contains(&ids.len()) && ids.len() == versions.len() =>
            {
                (ids, versions)
            }
            _ => return Err("Expected paired private Task IDs and versions".into()),
        };
        let mut seen = std::collections::HashSet::new();
        ids.iter()
            .zip(versions)
            .map(|(id, version)| {
                let id = id
                    .as_str()
                    .filter(|id| {
                        id.strip_prefix("agent-direct-task-").is_some_and(|key| {
                            key.len() == 64 && key.bytes().all(|byte| byte.is_ascii_hexdigit())
                        }) && *id != task.task_id
                            && seen.insert(*id)
                    })
                    .ok_or("Invalid replacement target")?;
                let version = version
                    .as_i64()
                    .filter(|v| *v > 0)
                    .ok_or("Invalid replacement version")?;
                Ok((id, version as u64))
            })
            .collect()
    }

    pub fn validate_direct_project_task(&self) -> Result<(), String> {
        self.validate()?;
        let [task] = self.tasks.as_slice() else {
            return Err("A private message can submit one Task per call".to_string());
        };
        if self.source_entity_type != "agent_direct_message"
            || task.profile_key != "task_execution"
            || !self.dependencies.is_empty()
        {
            return Err("Invalid private Task source or profile".to_string());
        }
        let key = self
            .graph_id
            .strip_prefix("agent-direct-graph-")
            .unwrap_or("");
        if key.len() != 64
            || !key.bytes().all(|byte| byte.is_ascii_hexdigit())
            || task.task_id.strip_prefix("agent-direct-task-") != Some(key)
        {
            return Err("Invalid private Task identity".to_string());
        }
        let fields = [
            "supersedes_task_ids",
            "direct_replacement_versions",
            "objective",
            "prompt",
            "prompt_language",
            "description",
            "source_user_message",
            "source_conversation_id",
            "agent_direct_room_id",
            "agent_direct_message_id",
            "agent_scope_digest",
            "agent_id",
            "remote_connection_id",
            "project_id",
            "project_name",
            "acceptance_report_version",
            "acceptance_criteria",
            "acceptance_criteria_grounded",
            "tool_options",
        ];
        let input = task.input.as_object().ok_or("Missing private Task input")?;
        if input.get("agent_scope_digest").is_some_and(|v| {
            v.as_str()
                .is_none_or(|s| s.len() != 64 || !s.bytes().all(|b| b.is_ascii_hexdigit()))
        }) {
            return Err("Invalid Agent scope digest".into());
        }
        if input.keys().any(|key| !fields.contains(&key.as_str()))
            || input
                .get("prompt_language")
                .is_some_and(|value| !matches!(value.as_str(), Some("en-US" | "zh-CN")))
            || input.get("agent_direct_message_id").and_then(Value::as_str)
                != Some(&self.source_entity_id)
        {
            return Err("Invalid private Task input".to_string());
        }
        for key in ["source_conversation_id", "agent_direct_room_id", "agent_id"] {
            validate_identifier(key, input.get(key).and_then(Value::as_str).unwrap_or(""))?;
        }
        self.direct_replacements()?;
        let project = input.get("project_id");
        if let Some(id) = project {
            validate_identifier("project_id", id.as_str().unwrap_or(""))?;
        } else if input.contains_key("project_name") {
            return Err("A private Task cannot have a project name without a project".into());
        }
        let options = task.input["tool_options"]
            .as_object()
            .ok_or("Missing private Task tool options")?;
        let kinds = options
            .get("enabled_builtin_kinds")
            .and_then(Value::as_array)
            .ok_or("Missing private Task tool capabilities")?;
        // A private task may carry one app-resolved target. Both halves must
        // be present. Never inherit a setting from the project conversation.
        let remote = input.get("remote_connection_id");
        if let Some(id) = remote {
            validate_identifier("remote_connection_id", id.as_str().unwrap_or(""))?;
        }
        let mut local = kinds.clone();
        local.retain(|kind| kind != "RemoteConnectionController");
        if kinds.len() - local.len() != usize::from(remote.is_some()) {
            return Err("Private Task remote target and capability must match".into());
        }
        let valid_kinds = if project.is_some() {
            (1..=3).contains(&local.len())
                && local
                    .iter()
                    .any(|kind| kind.as_str() == Some("CodeMaintainerRead"))
                && local.iter().all(|kind| {
                    matches!(
                        kind.as_str(),
                        Some("CodeMaintainerRead" | "CodeMaintainerWrite" | "TerminalController")
                    )
                })
        } else {
            matches!(local.as_slice(), [kind] if kind.as_str() == Some("TerminalController"))
        };
        if options.keys().any(|key| {
            ![
                "requires_execution",
                "enabled_builtin_kinds",
                "external_mcp_config_ids",
                "plugin_hints",
                "plugin_release_snapshots",
            ]
            .contains(&key.as_str())
        }) || options.get("requires_execution").and_then(Value::as_bool) != Some(true)
            || !["external_mcp_config_ids", "plugin_hints"]
                .iter()
                .all(|key| {
                    options
                        .get(*key)
                        .and_then(Value::as_array)
                        .is_some_and(Vec::is_empty)
                })
            || options
                .get("plugin_release_snapshots")
                .is_some_and(|value| !value.as_array().is_some_and(Vec::is_empty))
            || !valid_kinds
        {
            return Err("Invalid private Task capabilities".to_string());
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn direct_remote_target_and_capability_are_a_pair() {
        let key = "a".repeat(64);
        let mut graph: CreateTaskGraphCommand = serde_json::from_value(json!({
            "owner_user_id":"owner", "graph_id":format!("agent-direct-graph-{key}"),
            "source_entity_type":"agent_direct_message", "source_entity_id":"msg",
            "tasks":[{"task_id":format!("agent-direct-task-{key}"), "title":"Inspect",
                "profile_key":"task_execution", "model_config_ref":"model",
                "model_config_revision":"rev", "capability_policy_revision":"rev", "max_iterations":2,
                "input":{"source_conversation_id":"chat", "agent_direct_room_id":"room",
                    "agent_id":"agent", "agent_direct_message_id":"msg", "tool_options":{
                        "enabled_builtin_kinds":["TerminalController"], "requires_execution":true,
                        "external_mcp_config_ids":[], "plugin_hints":[]}}}]
        })).unwrap();
        let validate = |g: &CreateTaskGraphCommand| g.validate_direct_project_task().is_ok();
        assert!(validate(&graph));
        graph.tasks[0].input["remote_connection_id"] = json!("target");
        assert!(!validate(&graph));
        graph.tasks[0].input["tool_options"]["enabled_builtin_kinds"] =
            json!(["RemoteConnectionController", "TerminalController"]);
        assert!(validate(&graph));
        graph.tasks[0].input["project_id"] = json!("project");
        assert!(!validate(&graph));
        graph.tasks[0].input["tool_options"]["enabled_builtin_kinds"] = json!([
            "CodeMaintainerRead",
            "TerminalController",
            "RemoteConnectionController"
        ]);
        assert!(validate(&graph));
        for invalid in [json!(null), json!(""), json!(10)] {
            graph.tasks[0].input["remote_connection_id"] = invalid;
            assert!(!validate(&graph));
        }
        graph.tasks[0]
            .input
            .as_object_mut()
            .unwrap()
            .remove("remote_connection_id");
        assert!(!validate(&graph));
    }
}
