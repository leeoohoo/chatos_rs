use super::*;

pub(super) fn validate_mutation_input(input: &AgentProfileMutationInput) -> Result<(), String> {
    validate_text(input.name.trim(), 120, false).map_err(|_| invalid_input())?;
    validate_text(input.description.trim(), 2_000, true).map_err(|_| invalid_input())?;
    validate_text(input.role_prompt.trim(), 32_000, false).map_err(|_| invalid_input())?;
    validate_identifier(input.model_config_id.trim()).map_err(|_| invalid_input())?;
    if let Some(thinking) = normalized_optional(input.thinking_level.as_deref()) {
        if !matches!(
            thinking.as_str(),
            "auto" | "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
        ) {
            return Err(invalid_input());
        }
    }
    if !PROFESSION_KEYS.contains(&input.profession_key.as_str())
        || !(60..=86_400).contains(&input.heartbeat_interval_seconds)
    {
        return Err(invalid_input());
    }
    validate_text(input.heartbeat_prompt.trim(), 8_000, true).map_err(|_| invalid_input())?;
    Ok(())
}

pub(super) fn model_option_from_gateway(model: &GatewayModelConfig) -> AgentModelOption {
    let thinking_levels = if model.supports_reasoning {
        agent_thinking_levels(&model.provider, &model.model)
    } else {
        Vec::new()
    };
    let default_thinking_level = model
        .task_thinking_level
        .as_deref()
        .map(str::trim)
        .filter(|value| thinking_levels.iter().any(|candidate| candidate == *value))
        .map(str::to_owned);
    AgentModelOption {
        id: model.id.clone(),
        display_name: if model.name.trim().is_empty() {
            model.model.clone()
        } else {
            model.name.trim().to_owned()
        },
        model_name: model.model.clone(),
        provider: model.provider.clone(),
        default_thinking_level,
        supports_reasoning: model.supports_reasoning,
        thinking_levels,
    }
}

pub(super) fn agent_thinking_levels(provider: &str, model: &str) -> Vec<String> {
    pub(super) static CATALOG: std::sync::OnceLock<ModelReasoningCatalog> =
        std::sync::OnceLock::new();
    let catalog = CATALOG.get_or_init(|| {
        serde_json::from_str(MODEL_REASONING_CAPABILITIES)
            .expect("shared model reasoning capabilities must be valid")
    });
    let normalized_model = model.trim().to_ascii_lowercase();
    if let Some(capability) = catalog.models.iter().find(|capability| {
        normalized_model == capability.model
            || normalized_model
                .strip_prefix(&format!("{}-", capability.model))
                .is_some_and(|suffix| {
                    suffix.len() == 10
                        && suffix
                            .chars()
                            .all(|value| value.is_ascii_digit() || value == '-')
                })
    }) {
        return std::iter::once("auto".to_owned())
            .chain(capability.levels.iter().cloned())
            .collect();
    }
    let provider = provider.trim().to_ascii_lowercase().replace('-', "_");
    let values: &[&str] = match provider.as_str() {
        "deepseek" => &["auto", "none", "high", "max"],
        "kimi" | "kimik2" | "moonshot" => &["auto", "none"],
        "glm" | "zhipu" | "zai" => &["auto", "none", "low", "medium", "high", "xhigh"],
        _ => &["auto", "none", "minimal", "low", "medium", "high", "xhigh"],
    };
    values.iter().map(|value| (*value).to_owned()).collect()
}

pub(super) fn normalized_optional(value: Option<&str>) -> Option<String> {
    value
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
}

pub(super) fn normalized_permissions(
    permissions: Vec<String>,
    can_manage_staff: bool,
    can_access_local_projects: bool,
) -> Vec<String> {
    let mut values: std::collections::BTreeSet<_> = permissions.into_iter().collect();
    values.remove(LEGACY_PROJECT_STEWARD);
    values.remove(STAFF_HIRE);
    values.remove(STAFF_TERMINATE);
    values.remove(LOCAL_PROJECT_LIST);
    if can_manage_staff {
        values.insert(STAFF_HIRE.into());
        values.insert(STAFF_TERMINATE.into());
    }
    if can_access_local_projects {
        values.insert(LOCAL_PROJECT_LIST.into());
    }
    values.into_iter().collect()
}

pub(super) fn next_heartbeat_at(
    enabled: bool,
    interval_seconds: i64,
    previous_enabled: bool,
    previous_interval_seconds: i64,
    previous_next: Option<i64>,
    now: i64,
) -> Option<i64> {
    enabled.then(|| {
        if !previous_enabled || interval_seconds != previous_interval_seconds {
            now.saturating_add(interval_seconds.saturating_mul(1_000))
        } else {
            previous_next
                .unwrap_or_else(|| now.saturating_add(interval_seconds.saturating_mul(1_000)))
        }
    })
}

pub(super) fn invalid_input() -> String {
    "Agent 资料无效，请检查后重试。".into()
}

pub(super) fn open_database(path: &Path, read_only: bool) -> Result<Connection, String> {
    let flags = if read_only {
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX
    } else {
        OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_CREATE
            | OpenFlags::SQLITE_OPEN_NO_MUTEX
    };
    let connection = Connection::open_with_flags(path, flags).map_err(|_| store_error())?;
    connection
        .busy_timeout(std::time::Duration::from_secs(2))
        .map_err(|_| store_error())?;
    Ok(connection)
}

pub(super) fn confined_connector_directory(app_data_directory: &Path) -> Result<PathBuf, String> {
    connector_storage::confined_connector_directory(app_data_directory).map_err(|_| store_error())
}

pub(super) fn reject_link_or_non_file(path: &Path) -> Result<(), String> {
    connector_storage::reject_link_or_non_file(path).map_err(|_| store_error())
}

pub(super) fn invalid_row() -> rusqlite::Error {
    rusqlite::Error::InvalidQuery
}

pub(super) fn store_error() -> String {
    "Agent 管理数据不可用，请检查本机存储后重试。".into()
}
