// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{validate_identifier, CreateTaskGraphCommand, Value};

impl CreateTaskGraphCommand {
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
            "objective",
            "prompt",
            "prompt_language",
            "description",
            "source_user_message",
            "source_conversation_id",
            "agent_direct_room_id",
            "agent_direct_message_id",
            "agent_id",
            "project_id",
            "project_name",
            "acceptance_report_version",
            "acceptance_criteria",
            "acceptance_criteria_grounded",
            "tool_options",
        ];
        let input = task.input.as_object().ok_or("Missing private Task input")?;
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
        let valid_kinds = if project.is_some() {
            (1..=3).contains(&kinds.len())
                && kinds
                    .iter()
                    .any(|kind| kind.as_str() == Some("CodeMaintainerRead"))
                && kinds.iter().all(|kind| {
                    matches!(
                        kind.as_str(),
                        Some("CodeMaintainerRead" | "CodeMaintainerWrite" | "TerminalController")
                    )
                })
        } else {
            matches!(kinds.as_slice(), [kind] if kind.as_str() == Some("TerminalController"))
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
