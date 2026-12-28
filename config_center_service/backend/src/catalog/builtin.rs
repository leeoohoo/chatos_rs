use chatos_agent::{
    AGENT_MAX_ITERATIONS_CONFIG_KEY, AGENT_MAX_NO_PROGRESS_ROUNDS_CONFIG_KEY,
    AGENT_MAX_REQUEST_RETRIES_CONFIG_KEY, AGENT_REQUEST_TIMEOUT_SECONDS_CONFIG_KEY,
    AGENT_RUN_TIMEOUT_SECONDS_CONFIG_KEY, DEFAULT_AGENT_MAX_ITERATIONS,
    DEFAULT_AGENT_MAX_NO_PROGRESS_ROUNDS, DEFAULT_AGENT_MAX_REQUEST_RETRIES,
    DEFAULT_AGENT_REQUEST_TIMEOUT_SECONDS, DEFAULT_AGENT_RUN_TIMEOUT_SECONDS,
    DEFAULT_LOCAL_TASK_EXECUTION_MAX_ITERATIONS, LOCAL_TASK_EXECUTION_MAX_ITERATIONS_CONFIG_KEY,
};
use chrono::Utc;
use serde_json::{json, Value};

use super::constants::*;
use crate::models::ConfigDefinitionRecord;

#[path = "builtin/local_connector.rs"]
mod local_connector;
#[path = "builtin/plugin_management.rs"]
mod plugin_management;
#[path = "builtin/shared_agent.rs"]
mod shared_agent;
#[path = "builtin/user_service.rs"]
mod user_service;

pub fn builtin_definitions() -> Vec<ConfigDefinitionRecord> {
    let now = Utc::now().to_rfc3339();
    let mut definitions = Vec::new();
    definitions.extend(shared_agent::definitions(&now));
    definitions.extend(local_connector::definitions(&now));
    definitions.extend(plugin_management::definitions(&now));
    definitions.extend(user_service::definitions(&now));
    definitions
}

#[allow(clippy::too_many_arguments)]
fn definition(
    key: &str,
    display_name: &str,
    description: &str,
    category: &str,
    scope: &str,
    service_name: Option<&str>,
    value_type: &str,
    default_value: Value,
    min: Option<i64>,
    max: Option<i64>,
    enum_options: &[&str],
    reload_mode: &str,
    ui_order: i32,
    now: &str,
) -> ConfigDefinitionRecord {
    ConfigDefinitionRecord {
        id: key.to_string(),
        key: key.to_string(),
        display_name: display_name.to_string(),
        description: description.to_string(),
        category: category.to_string(),
        scope: scope.to_string(),
        service_name: service_name.map(ToOwned::to_owned),
        value_type: value_type.to_string(),
        default_value,
        nullable: false,
        min,
        max,
        enum_options: enum_options
            .iter()
            .map(|value| (*value).to_string())
            .collect(),
        sensitivity: "public".to_string(),
        reload_mode: reload_mode.to_string(),
        criticality: "normal".to_string(),
        env_aliases: chatos_service_runtime::config_sources::POLICIES
            .get(key)
            .copied()
            .flatten()
            .map(String::from)
            .into_iter()
            .collect(),
        owner_team: "platform".to_string(),
        ui_order,
        deprecated: false,
        created_at: now.to_string(),
        updated_at: now.to_string(),
    }
}
