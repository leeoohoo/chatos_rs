// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{task_tool_support::validate_nonempty_text, task_tools::TaskRequirement};
use chatos_local_agent_protocol::LocalAgentRunRecord;
use serde_json::Value;
use std::collections::HashSet;

pub(super) fn bind_task_requirements(
    parent: &LocalAgentRunRecord,
    requirements: &mut [TaskRequirement],
) -> Result<(), String> {
    let message_id = parent
        .input
        .get("message_id")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let mut ids = HashSet::new();
    for requirement in requirements {
        let id = requirement.requirement_id.trim();
        validate_nonempty_text(id, "requirement_id")?;
        if !ids.insert(id.to_owned()) {
            return Err(format!("requirement_id is duplicated: {id}"));
        }
        requirement.source_message_id = message_id.to_owned();
    }
    Ok(())
}
