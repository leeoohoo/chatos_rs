// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::Value;
use std::collections::HashSet;

/// Read-only view used by task listings and recovery messages. Preserve array
/// order and distinguish missing legacy fields from explicitly empty lists.
/// Authorization always uses the strict tool and write-scope validators.
#[derive(Debug, PartialEq, Eq)]
pub struct TaskInputSummary<'a> {
    pub objective: Option<&'a str>,
    pub enabled_builtin_kinds: Option<Vec<&'a str>>,
    pub owned_paths: Option<Vec<&'a str>>,
}

impl<'a> TaskInputSummary<'a> {
    pub fn read(input: &'a Value) -> Self {
        fn strings(value: &Value) -> Option<Vec<&str>> {
            value.as_array()?.iter().map(Value::as_str).collect()
        }
        Self {
            objective: input.get("objective").and_then(Value::as_str),
            enabled_builtin_kinds: input
                .pointer("/tool_options/enabled_builtin_kinds")
                .and_then(strings),
            owned_paths: input.get("owned_paths").and_then(strings),
        }
    }
}

/// Validated execution options. The original input stays intact so plugin
/// extensions and snapshots can round-trip through older clients.
#[derive(Debug, PartialEq, Eq)]
pub struct TaskToolOptions {
    pub requires_execution: bool,
    pub enabled: HashSet<String>,
    pub plugin_components: HashSet<(String, String)>,
    pub external_mcps: HashSet<String>,
}

impl TaskToolOptions {
    pub fn read(input: &Value) -> Result<Self, String> {
        let Some(options) = input.get("tool_options").and_then(Value::as_object) else {
            return Err("Task tool_options must be an object".to_string());
        };
        let requires_execution = options
            .get("requires_execution")
            .and_then(Value::as_bool)
            .ok_or_else(|| "Task tool_options.requires_execution must be a boolean".to_string())?;
        let enabled = options
            .get("enabled_builtin_kinds")
            .and_then(Value::as_array)
            .ok_or_else(|| "Task tool_options.enabled_builtin_kinds must be an array".to_string())?
            .iter()
            .map(|value| {
                value
                    .as_str()
                    .map(str::to_string)
                    .ok_or_else(|| "Task builtin capability must be a string".to_string())
            })
            .collect::<Result<HashSet<_>, _>>()?;
        let plugin_hints = options
            .get("plugin_hints")
            .and_then(Value::as_array)
            .ok_or_else(|| "Task tool_options.plugin_hints must be an array".to_string())?;
        let mut plugin_components = HashSet::new();
        for hint in plugin_hints {
            let plugin_key = hint
                .get("plugin_key")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .ok_or_else(|| "Task Plugin hint must contain plugin_key".to_string())?;
            let component_key = hint
                .get("component_key")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .ok_or_else(|| "Task Plugin hint must contain component_key".to_string())?;
            if !plugin_components.insert((plugin_key.to_string(), component_key.to_string())) {
                return Err("Task Plugin hints must contain unique plugin components".to_string());
            }
        }
        let external_mcps = match options.get("external_mcp_config_ids") {
            None => HashSet::new(),
            Some(value) => value
                .as_array()
                .ok_or_else(|| {
                    "Task tool_options.external_mcp_config_ids must be an array".to_string()
                })?
                .iter()
                .map(|value| {
                    value
                        .as_str()
                        .map(str::to_string)
                        .ok_or_else(|| "Task external MCP id must be a string".to_string())
                })
                .collect::<Result<HashSet<_>, _>>()?,
        };
        Ok(Self {
            requires_execution,
            enabled,
            plugin_components,
            external_mcps,
        })
    }
}

pub struct TaskRetry<'a> {
    pub coordinator_run_id: Option<&'a str>,
    pub instruction: Option<&'a str>,
}

impl TaskRetry<'_> {
    pub fn apply(self, input: &mut Value) -> Result<(), String> {
        let Some(object) = input.as_object_mut() else {
            return if self.instruction.is_some() || self.coordinator_run_id.is_some() {
                Err("task input must be a JSON object".into())
            } else {
                Ok(())
            };
        };
        if let Some(instruction) = self.instruction {
            let instruction = instruction.trim();
            if instruction.is_empty() {
                return Err("task retry instruction cannot be empty".into());
            }
            object
                .entry("retry_instructions")
                .or_insert_with(|| Value::Array(Vec::new()))
                .as_array_mut()
                .ok_or("task retry_instructions must be an array")?
                .push(Value::String(instruction.to_owned()));
        }
        if let Some(id) = self.coordinator_run_id {
            object.insert("retry_coordinator_run_id".into(), id.into());
        } else {
            object.remove("retry_coordinator_run_id");
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn summary_preserves_order_and_absent_fields_without_forwarding_extensions() {
        let input = json!({
            "objective":"review", "owned_paths":[],
            "tool_options":{"enabled_builtin_kinds":["Z","A"], "extra":42}
        });
        let summary = TaskInputSummary::read(&input);
        assert_eq!(summary.objective, Some("review"));
        assert_eq!(summary.enabled_builtin_kinds, Some(vec!["Z", "A"]));
        assert_eq!(summary.owned_paths, Some(vec![]));
        assert_eq!(TaskInputSummary::read(&json!({})).owned_paths, None);
        assert_eq!(
            TaskInputSummary::read(&json!({"owned_paths":["ok",1]})).owned_paths,
            None
        );
    }

    #[test]
    fn options_check_types_and_duplicate_components() {
        let mut input = json!({"tool_options":{"requires_execution":true,
            "enabled_builtin_kinds":["CodeMaintainerRead"], "plugin_hints":[],
            "plugin_extension":{"v":2}}});
        let options = TaskToolOptions::read(&input).unwrap();
        assert!(options.enabled.contains("CodeMaintainerRead"));
        assert!(options.external_mcps.is_empty());
        input["tool_options"]["requires_execution"] = json!("true");
        assert!(TaskToolOptions::read(&input).is_err());
        input["tool_options"]["requires_execution"] = json!(true);
        input["tool_options"]["plugin_hints"] = json!([
            {"plugin_key":"a","component_key":"b"}, {"plugin_key":"a","component_key":"b"}
        ]);
        assert!(TaskToolOptions::read(&input).is_err());
    }

    #[test]
    fn retry_preserves_extensions_and_clears_an_old_coordinator() {
        let mut input = json!({"extension":{"nested":[1,2]}, "retry_coordinator_run_id":"old"});
        let original = input.clone();
        assert!(TaskRetry {
            coordinator_run_id: None,
            instruction: Some(" ")
        }
        .apply(&mut input)
        .is_err());
        assert_eq!(input, original);
        TaskRetry {
            coordinator_run_id: None,
            instruction: Some(" next "),
        }
        .apply(&mut input)
        .unwrap();
        assert_eq!(
            input,
            json!({"extension":{"nested":[1,2]}, "retry_instructions":["next"]})
        );
    }
}
