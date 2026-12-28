// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{
    team_context::{
        agent_context_identifiers, agent_context_optional_text, agent_context_string,
        invalid_agent_context,
    },
    JIGULI_AGENT_ID,
};
use crate::LocalAgentRuntimeError;
use chatos_local_agent_protocol::{
    LocalConversationResourceBinding, LocalConversationResourceKind,
};
use serde_json::json;

pub(super) fn normalized_conversation_agent_identity(
    metadata: &serde_json::Value,
    conversation_resource: Option<&LocalConversationResourceBinding>,
) -> Result<(String, Option<String>), LocalAgentRuntimeError> {
    let values = metadata
        .as_object()
        .ok_or_else(|| invalid_agent_context("message metadata must be an object"))?;
    let agent_id = agent_context_string(values, "agent_id", 512, true)?;
    let conversation_resource = conversation_resource.ok_or_else(|| {
        invalid_agent_context("Ordinary Agent conversations require an Agent-bound resource")
    })?;
    match conversation_resource {
        LocalConversationResourceBinding {
            kind: LocalConversationResourceKind::Project,
            ..
        } if agent_id != JIGULI_AGENT_ID => {
            return Err(invalid_agent_context(
                "Project conversations must use the jiguli Agent identity",
            ));
        }
        LocalConversationResourceBinding {
            kind: LocalConversationResourceKind::Contact,
            resource_id,
        } if agent_id != resource_id => {
            return Err(invalid_agent_context(
                "Contact resource does not match the Agent identity",
            ));
        }
        _ => {}
    }
    let agent_name = values
        .get("agent_name")
        .map(|_| agent_context_string(values, "agent_name", 120, false))
        .transpose()?
        .map(ToOwned::to_owned);
    Ok((agent_id.to_string(), agent_name))
}

pub(super) fn normalized_agent_execution_context(
    metadata: &serde_json::Value,
    conversation_id: &str,
    conversation_resource: Option<&LocalConversationResourceBinding>,
    team_executor_context: Option<&serde_json::Value>,
) -> Result<Option<serde_json::Value>, LocalAgentRuntimeError> {
    let Some(context) = metadata.get("agent_execution_context") else {
        return Ok(None);
    };
    let source = metadata
        .get("source")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| invalid_agent_context("source is required"))?;
    if !matches!(source, "native_agent_direct" | "native_agent_team") {
        return Err(invalid_agent_context(
            "source is not an Agent execution surface",
        ));
    }
    let values = context
        .as_object()
        .ok_or_else(|| invalid_agent_context("context must be an object"))?;
    const DIRECT_KEYS: [&str; 7] = [
        "schema_version",
        "room_id",
        "agent_id",
        "agent_name",
        "role_prompt",
        "default_plugin_ids",
        "default_skill_ids",
    ];
    const TEAM_KEYS: [&str; 13] = [
        "schema_version",
        "room_id",
        "agent_id",
        "agent_name",
        "role_prompt",
        "default_plugin_ids",
        "default_skill_ids",
        "project_id",
        "team_name",
        "team_goal",
        "team_role",
        "team_responsibility",
        "is_project_manager",
    ];
    let schema_version = values
        .get("schema_version")
        .and_then(serde_json::Value::as_u64)
        .ok_or_else(|| invalid_agent_context("schema_version is required"))?;
    let expected_keys: &[&str] = match (source, schema_version) {
        ("native_agent_direct", 1) => &DIRECT_KEYS,
        ("native_agent_team", 2) => &TEAM_KEYS,
        _ => {
            return Err(invalid_agent_context(
                "source and schema_version do not match",
            ))
        }
    };
    // Older clients attached these five fields as one bundle. Accept that
    // exact wire shape on resume, but never forward the obsolete instructions.
    const LEGACY_FIELDS: [&str; 5] = [
        "profession_key",
        "profession_label",
        "profession_skill_ref",
        "profession_skill_sha256",
        "profession_skill_markdown",
    ];
    // Keep accepting pre-split clients and saved runs. An explicit empty list
    // must stay distinguishable from a missing permission field.
    let has_permissions = values.contains_key("permission_ids");
    let expected_size = expected_keys.len() + usize::from(has_permissions);
    let valid_size = values.len() == expected_size
        || (values.len() == expected_size + LEGACY_FIELDS.len()
            && LEGACY_FIELDS.iter().all(|key| values.contains_key(*key)));
    if !valid_size || !expected_keys.iter().all(|key| values.contains_key(*key)) {
        return Err(invalid_agent_context(
            "context fields do not match the schema",
        ));
    }
    let room_id = agent_context_string(values, "room_id", 512, true)?;
    let agent_id = agent_context_string(values, "agent_id", 512, true)?;
    if team_executor_context.is_none() {
        match conversation_resource {
            Some(LocalConversationResourceBinding {
                kind: LocalConversationResourceKind::Contact,
                resource_id,
            }) if resource_id == agent_id => {}
            Some(LocalConversationResourceBinding {
                kind: LocalConversationResourceKind::Contact,
                ..
            }) => {
                return Err(invalid_agent_context(
                    "Contact resource does not match the Agent identity",
                ))
            }
            Some(LocalConversationResourceBinding {
                kind: LocalConversationResourceKind::Project,
                ..
            }) => {
                return Err(invalid_agent_context(
                    "Agent conversations must use a Contact resource",
                ))
            }
            None => {
                return Err(invalid_agent_context(
                    "Agent conversations require a Contact resource",
                ))
            }
        }
    }
    let expected_conversation_id = if let Some(executor) = team_executor_context {
        for (field, expected) in [("team_id", room_id), ("agent_id", agent_id)] {
            if executor.get(field).and_then(serde_json::Value::as_str) != Some(expected) {
                return Err(invalid_agent_context(&format!(
                    "executor {field} does not match the Agent identity"
                )));
            }
        }
        conversation_id.to_string()
    } else if source == "native_agent_team" {
        format!("agent-team-v2-{room_id}-{agent_id}")
    } else {
        format!("agent-direct-v2-{room_id}")
    };
    if conversation_id != expected_conversation_id {
        return Err(invalid_agent_context(
            "room_id does not match the Host conversation identity",
        ));
    }
    let agent_name = agent_context_string(values, "agent_name", 120, false)?;
    let role_prompt = agent_context_string(values, "role_prompt", 32_000, false)?;
    let default_plugin_ids = agent_context_identifiers(values, "default_plugin_ids")?;
    let default_skill_ids = agent_context_identifiers(values, "default_skill_ids")?;
    let mut normalized = json!({
        "schema_version": 1,
        "room_id": room_id,
        "agent_id": agent_id,
        "agent_name": agent_name,
        "role_prompt": role_prompt,
        "default_plugin_ids": default_plugin_ids,
        "default_skill_ids": default_skill_ids,
    });
    if has_permissions {
        normalized["permission_ids"] = json!(agent_context_identifiers(values, "permission_ids")?);
    }
    if source == "native_agent_team" {
        let project_id = agent_context_string(values, "project_id", 512, true)?;
        if let Some(executor) = team_executor_context {
            if executor
                .get("project_id")
                .and_then(serde_json::Value::as_str)
                != Some(project_id)
            {
                return Err(invalid_agent_context(
                    "executor project_id does not match the Agent identity",
                ));
            }
        }
        let team_name = agent_context_string(values, "team_name", 160, false)?;
        let team_goal = agent_context_optional_text(values, "team_goal", 8_000)?;
        let team_role = agent_context_string(values, "team_role", 160, false)?;
        let team_responsibility =
            agent_context_optional_text(values, "team_responsibility", 8_000)?;
        let is_project_manager = values
            .get("is_project_manager")
            .and_then(serde_json::Value::as_bool)
            .ok_or_else(|| invalid_agent_context("is_project_manager must be a boolean"))?;
        let object = normalized
            .as_object_mut()
            .ok_or_else(|| invalid_agent_context("normalized Agent context must be an object"))?;
        if project_id == format!("group:{room_id}") {
            if team_executor_context.is_some() || is_project_manager {
                return Err(invalid_agent_context(
                    "group chats do not support team execution",
                ));
            }
            let (labels, partition) = group_selection(metadata, room_id, agent_id)?;
            object.insert("selected_projects".into(), json!(labels));
            object.insert("group_memory_id".into(), json!(partition));
        }
        object.insert("schema_version".into(), json!(2));
        object.insert("project_id".into(), json!(project_id));
        object.insert("team_name".into(), json!(team_name));
        object.insert("team_goal".into(), json!(team_goal));
        object.insert("team_role".into(), json!(team_role));
        object.insert("team_responsibility".into(), json!(team_responsibility));
        object.insert("is_project_manager".into(), json!(is_project_manager));
    }
    Ok(Some(normalized))
}

// Compute the memory identity here. A display name or caller-provided thread
// identifier must never select another room's or private conversation's memory.
fn group_selection(
    metadata: &serde_json::Value,
    room: &str,
    agent: &str,
) -> Result<(Vec<String>, String), LocalAgentRuntimeError> {
    use sha2::{Digest, Sha256};
    let projects = metadata["group_projects"]
        .as_array()
        .filter(|items| items.len() <= 32)
        .ok_or_else(|| invalid_agent_context("invalid group project selection"))?;
    let mut ids = std::collections::BTreeSet::new();
    let mut labels = Vec::new();
    for project in projects {
        let item = project
            .as_object()
            .filter(|obj| obj.len() == 2)
            .ok_or_else(|| invalid_agent_context("invalid group project"))?;
        let id = agent_context_string(item, "id", 512, true)?;
        if !ids.insert(id) {
            return Err(invalid_agent_context("duplicate group project"));
        }
        labels.push(agent_context_string(item, "name", 512, false)?.to_string());
    }
    let mut digest = Sha256::new();
    for key in [room, agent].into_iter().chain(ids) {
        digest.update(format!("{}:{key}", key.len()));
    }
    Ok((labels, format!("group-{:x}", digest.finalize())))
}
