#[path = "control_plane_projection.rs"]
mod projection;

use crate::authentication::{
    model_credential_environment_variable, AuthenticationManager, GatewayAgentCapability,
    GatewayModelConfig,
};
use crate::host_lifecycle::transport::{request, ManagedHost};
use crate::{
    agent_plugin_runtime::capability_broker_tool_schemas,
    attachment_tool_worker::{
        attachment_read_tool_schema, project_dashboard_tool_schemas, team_asset_tool_schemas,
        team_chat_read_tool_schemas, team_chat_write_tool_schemas, todo_execution_tool_schemas,
        todo_planning_read_tool_schemas, todo_planning_write_tool_schemas,
    },
    plugin_installer_tool_worker::{
        plugin_installer_revision, plugin_installer_tool_schemas, PLUGIN_INSTALLER_INSTRUCTIONS,
    },
    terminal_tool_worker::{
        project_read_tool_schemas, project_write_tool_schemas, terminal_tool_schemas,
    },
};
use chatos_local_agent_protocol::{
    GetCapabilityPolicySnapshotCommand, GetLatestCapabilityPolicySnapshotCommand, HostCommand,
    HostResult, ListLatestModelConfigSnapshotsCommand, LocalCapabilityPolicySnapshot,
    LocalModelConfigSnapshot,
};
pub(crate) use projection::model_option_from_gateway;
use projection::{
    model_option_from_snapshot, model_revision, publish_capabilities, publish_model,
    task_max_iterations,
};
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet};

#[cfg(test)]
use crate::authentication::GatewayManagedRuntimeConfig;
#[cfg(test)]
use projection::{capability_revision, model_option, strip_skill_frontmatter};

const MAIN_CHAT_PROFILE: &str = "main_chat";
const TASK_EXECUTION_PROFILE: &str = "task_execution";
const TASK_POLICY_PROFILE: &str = "task_policy_internal";
const EXECUTION_AGENT_KEY: &str = "local_agent_execution_agent";
const WINDOWS_CAPABILITY_SCHEMA: &str = "windows-host-agent-plugin-skill-runtime-v23";
const MAX_TASK_ITERATIONS: u32 = 600;

const MAIN_CHAT_INSTRUCTIONS: &str = include_str!(
    "../../../macos/Sources/ChatOSCore/AgentSkills/Skills/chatos-main-chat-invariants/SKILL.md"
);
const TASK_EXECUTION_INSTRUCTIONS: &str = include_str!(
    "../../../macos/Sources/ChatOSCore/AgentSkills/Skills/chatos-task-execution-invariants/SKILL.md"
);

#[derive(Clone, Debug, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ControlPlaneModelOption {
    pub id: String,
    pub display_name: String,
    pub model_name: String,
    pub provider: String,
    pub default_thinking_level: String,
    pub supports_reasoning: bool,
    pub thinking_levels: Vec<String>,
    #[serde(skip)]
    pub model_config_revision: String,
}

pub(crate) struct PreparedControlPlane {
    pub credential_environment: BTreeMap<String, String>,
    pub model_options: Vec<ControlPlaneModelOption>,
    pub restored_offline: bool,
}

struct PersistedControlPlane {
    snapshots: Vec<LocalModelConfigSnapshot>,
    credential_environment: BTreeMap<String, String>,
    complete_capabilities: bool,
}

struct RefreshedControlPlane {
    credential_environment: BTreeMap<String, String>,
    model_options: Vec<ControlPlaneModelOption>,
}

pub(crate) async fn synchronize(
    authentication: &AuthenticationManager,
    host: &mut ManagedHost,
    owner_user_id: &str,
) -> Result<PreparedControlPlane, String> {
    let persisted = restore_persisted(authentication, host, owner_user_id).await?;
    match refresh_from_gateway(authentication, host, owner_user_id).await {
        Ok(refreshed) => Ok(PreparedControlPlane {
            credential_environment: refreshed.credential_environment,
            model_options: refreshed.model_options,
            restored_offline: false,
        }),
        Err(_network_error)
            if !persisted.snapshots.is_empty()
                && !persisted.credential_environment.is_empty()
                && persisted.complete_capabilities =>
        {
            Ok(PreparedControlPlane {
                credential_environment: persisted.credential_environment,
                model_options: persisted
                    .snapshots
                    .iter()
                    .map(model_option_from_snapshot)
                    .collect(),
                restored_offline: true,
            })
        }
        Err(network_error) => Err(format!(
            "无法准备模型配置：{network_error}。本机也没有完整的离线配置。"
        )),
    }
}

async fn restore_persisted(
    authentication: &AuthenticationManager,
    host: &mut ManagedHost,
    owner_user_id: &str,
) -> Result<PersistedControlPlane, String> {
    let result = request(
        host,
        HostCommand::ListLatestModelConfigSnapshots(ListLatestModelConfigSnapshotsCommand {
            owner_user_id: owner_user_id.to_owned(),
        }),
    )
    .await
    .map_err(|error| error.message)?;
    let HostResult::ModelConfigSnapshots { snapshots } = result else {
        return Err("Local Agent Host 返回了错误的模型配置响应。".into());
    };
    let mut credential_environment = BTreeMap::new();
    let mut usable_snapshots = Vec::new();
    let device_models = authentication
        .model_catalog_for_owner(owner_user_id)
        .await
        .map_err(|err| err.message)?;
    for snapshot in snapshots {
        if !device_models.iter().any(|m| {
            m.enabled
                && m.has_api_key
                && m.id == snapshot.model_config_ref
                && m.base_url.as_deref() == Some(snapshot.base_url.as_str())
                && m.provider == snapshot.provider
                && m.model == snapshot.model
        }) {
            continue;
        }
        if snapshot.owner_user_id != owner_user_id {
            continue;
        }
        let variable = model_credential_environment_variable(&snapshot.model_config_ref);
        if snapshot.credential_ref != format!("env:{variable}") {
            continue;
        }
        if credential_environment.contains_key(&variable) {
            usable_snapshots.push(snapshot);
            continue;
        }
        let Some(credential) = authentication
            .load_model_credential(owner_user_id, &snapshot.model_config_ref)?
            .and_then(non_empty)
        else {
            continue;
        };
        if credential_environment
            .insert(variable, credential)
            .is_some()
        {
            return Err("模型配置产生了重复的凭据环境变量。".into());
        }
        usable_snapshots.push(snapshot);
    }
    let complete_capabilities = persisted_capabilities_are_complete(host, owner_user_id).await;
    Ok(PersistedControlPlane {
        snapshots: usable_snapshots,
        credential_environment,
        complete_capabilities,
    })
}

async fn persisted_capabilities_are_complete(host: &mut ManagedHost, owner_user_id: &str) -> bool {
    let Ok(HostResult::CapabilityPolicySnapshot { snapshot: main }) = request(
        host,
        HostCommand::GetLatestCapabilityPolicySnapshot(GetLatestCapabilityPolicySnapshotCommand {
            owner_user_id: owner_user_id.to_owned(),
            profile_key: MAIN_CHAT_PROFILE.into(),
        }),
    )
    .await
    else {
        return false;
    };
    if !valid_main_chat_snapshot(&main, owner_user_id) {
        return false;
    }
    let Ok(HostResult::CapabilityPolicySnapshot {
        snapshot: plugin_installer,
    }) = request(
        host,
        HostCommand::GetCapabilityPolicySnapshot(GetCapabilityPolicySnapshotCommand {
            owner_user_id: owner_user_id.to_owned(),
            profile_key: MAIN_CHAT_PROFILE.into(),
            capability_policy_revision: plugin_installer_revision(&main.capability_policy_revision),
        }),
    )
    .await
    else {
        return false;
    };
    if !valid_plugin_installer_snapshot(&plugin_installer, owner_user_id) {
        return false;
    }
    for profile_key in [TASK_EXECUTION_PROFILE, TASK_POLICY_PROFILE] {
        let result = request(
            host,
            HostCommand::GetCapabilityPolicySnapshot(GetCapabilityPolicySnapshotCommand {
                owner_user_id: owner_user_id.to_owned(),
                profile_key: profile_key.into(),
                capability_policy_revision: main.capability_policy_revision.clone(),
            }),
        )
        .await;
        let Ok(HostResult::CapabilityPolicySnapshot { snapshot }) = result else {
            return false;
        };
        let valid = match profile_key {
            TASK_EXECUTION_PROFILE => valid_task_execution_snapshot(&snapshot, owner_user_id),
            TASK_POLICY_PROFILE => valid_task_policy_snapshot(&snapshot, owner_user_id),
            _ => false,
        };
        if !valid {
            return false;
        }
    }
    true
}

fn valid_main_chat_snapshot(snapshot: &LocalCapabilityPolicySnapshot, owner_user_id: &str) -> bool {
    let mut expected_tools = vec![attachment_read_tool_schema()];
    expected_tools.extend(team_asset_tool_schemas());
    expected_tools.extend(project_dashboard_tool_schemas());
    expected_tools.extend(team_chat_read_tool_schemas());
    expected_tools.extend(team_chat_write_tool_schemas());
    expected_tools.extend(todo_planning_read_tool_schemas());
    expected_tools.extend(todo_planning_write_tool_schemas());
    snapshot.owner_user_id == owner_user_id
        && snapshot.profile_key == MAIN_CHAT_PROFILE
        && snapshot.tools == expected_tools
}

fn valid_plugin_installer_snapshot(
    snapshot: &LocalCapabilityPolicySnapshot,
    owner_user_id: &str,
) -> bool {
    snapshot.owner_user_id == owner_user_id
        && snapshot.profile_key == MAIN_CHAT_PROFILE
        && snapshot.instructions.as_deref() == Some(PLUGIN_INSTALLER_INSTRUCTIONS)
        && snapshot.tools == plugin_installer_tool_schemas()
}

fn valid_task_execution_snapshot(
    snapshot: &LocalCapabilityPolicySnapshot,
    owner_user_id: &str,
) -> bool {
    let mut expected_tools = vec![attachment_read_tool_schema()];
    expected_tools.extend(team_asset_tool_schemas());
    expected_tools.extend(project_read_tool_schemas());
    expected_tools.extend(project_write_tool_schemas());
    expected_tools.extend(terminal_tool_schemas());
    expected_tools.extend(todo_execution_tool_schemas());
    expected_tools.extend(capability_broker_tool_schemas());
    snapshot.owner_user_id == owner_user_id
        && snapshot.profile_key == TASK_EXECUTION_PROFILE
        && snapshot.tools == expected_tools
}

fn valid_task_policy_snapshot(
    snapshot: &LocalCapabilityPolicySnapshot,
    owner_user_id: &str,
) -> bool {
    if snapshot.owner_user_id != owner_user_id
        || snapshot.profile_key != TASK_POLICY_PROFILE
        || !snapshot.tools.is_empty()
    {
        return false;
    }
    snapshot
        .instructions
        .as_deref()
        .and_then(|value| serde_json::from_str::<serde_json::Value>(value).ok())
        .and_then(|value| {
            value
                .get("enabled_builtin_kinds")
                .and_then(serde_json::Value::as_array)
                .cloned()
        })
        .is_some_and(|values| values == vec![json!("TerminalController")])
}

async fn refresh_from_gateway(
    authentication: &AuthenticationManager,
    host: &mut ManagedHost,
    owner_user_id: &str,
) -> Result<RefreshedControlPlane, String> {
    let catalog = authentication
        .model_catalog_for_owner(owner_user_id)
        .await
        .map_err(|error| error.message)?;
    let selectable = catalog
        .into_iter()
        .filter(|model| {
            model.owner_user_id == owner_user_id
                && model.enabled
                && model.has_api_key
                && !model.model.trim().is_empty()
                && chatos_service_runtime::model_workload::ModelWorkload::for_model(&model.model)
                    == chatos_service_runtime::model_workload::ModelWorkload::Chat
        })
        .collect::<Vec<_>>();
    if selectable.is_empty() {
        return Err("账号没有已启用且带凭据的模型。".into());
    }
    let model_config_refs = selectable
        .iter()
        .map(|model| model.id.clone())
        .collect::<Vec<_>>();
    let (resolved, capability, managed_runtime) = tokio::join!(
        authentication.resolved_models_for_owner(owner_user_id, model_config_refs),
        authentication.local_agent_capability_for_owner(owner_user_id),
        authentication.managed_runtime_config_for_owner(owner_user_id),
    );
    let resolved = resolved.map_err(|error| error.message)?;
    let capability = capability.map_err(|error| error.message)?;
    let managed_runtime = managed_runtime.map_err(|error| error.message)?;
    let task_max_iterations = task_max_iterations(&managed_runtime)?;
    validate_capability(&capability, owner_user_id)?;

    let count = authentication
        .model_settings_for_owner(owner_user_id)
        .await
        .map_err(|e| e.message)?
        .model_request_max_retries
        .unwrap_or(5)
        .clamp(0, 10) as u32;
    let mut environment = BTreeMap::new();
    let mut refreshed_variables = BTreeSet::new();
    let mut snapshots = Vec::new();
    let mut model_options = Vec::new();
    let mut skipped_invalid_models = 0usize;
    for (item, resolved) in selectable.into_iter().zip(resolved) {
        if item.id != resolved.id {
            return Err("模型目录刷新顺序不一致。".into());
        }
        let (mut snapshot, credential, variable) =
            match resolved_snapshot(resolved.clone(), owner_user_id) {
                Ok(snapshot) => snapshot,
                Err(_) => {
                    // macOS treats one incomplete model configuration as an unusable catalog item
                    // and continues with other complete models. Keep the same behavior on Windows;
                    // capability fields are safety-critical and must never be guessed or defaulted.
                    skipped_invalid_models += 1;
                    continue;
                }
            };
        snapshot.max_transient_retries = Some(count);
        snapshot
            .model_config_revision
            .push_str(&format!("-retry-{count}"));
        let mut option = model_option_from_gateway(&resolved);
        option.model_config_revision = snapshot.model_config_revision.clone();
        if !(refreshed_variables.insert(variable.clone())
            || environment.get(&variable) == Some(&credential))
        {
            return Err("模型标识产生了重复的凭据环境变量。".into());
        }
        environment.insert(variable, credential);
        publish_model(host, snapshot.clone()).await?;
        snapshots.push(snapshot);
        model_options.push(option);
    }
    if snapshots.is_empty() {
        return Err(if skipped_invalid_models > 0 {
            "账号没有可用于本地会话的完整模型配置。".into()
        } else {
            "账号没有可用于本地会话的模型。".into()
        });
    }
    publish_capabilities(
        host,
        owner_user_id,
        &capability.policy_revision,
        task_max_iterations,
    )
    .await?;
    Ok(RefreshedControlPlane {
        credential_environment: environment,
        model_options,
    })
}

fn validate_capability(
    capability: &GatewayAgentCapability,
    owner_user_id: &str,
) -> Result<(), String> {
    if capability.owner_user_id != owner_user_id
        || capability.agent_key != EXECUTION_AGENT_KEY
        || !capability.agent_enabled
        || capability.policy_revision.trim().is_empty()
    {
        return Err("账号的执行能力不可用。".into());
    }
    // Windows currently publishes only Host-owned tools. Server-side MCP/Plugin bindings are
    // intentionally not projected until a Windows platform tool worker exists.
    let _managed_binding_summary = capability
        .mcps
        .iter()
        .chain(capability.plugins.iter())
        .filter(|item| item.binding.enabled || item.binding.required)
        .map(|item| (item.available, item.status.as_str()))
        .collect::<Vec<_>>();
    Ok(())
}

fn resolved_snapshot(
    model: GatewayModelConfig,
    owner_user_id: &str,
) -> Result<(LocalModelConfigSnapshot, String, String), String> {
    if model.owner_user_id != owner_user_id || !model.enabled {
        return Err("模型配置与当前账号不匹配。".into());
    }
    let credential = model
        .api_key
        .and_then(non_empty)
        .ok_or_else(|| "模型配置没有可用凭据。".to_owned())?;
    let base_url = model
        .base_url
        .and_then(non_empty)
        .ok_or_else(|| "模型配置没有 API 地址。".to_owned())?;
    let parsed = reqwest::Url::parse(&base_url).map_err(|_| "模型 API 地址无效。")?;
    if !matches!(parsed.scheme(), "http" | "https")
        || parsed.host_str().is_none()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        return Err("模型 API 地址无效。".into());
    }
    let model_name = required("model", model.model)?;
    let provider = required("provider", model.provider)?;
    let model_config_ref = required("model_config_ref", model.id)?;
    let model_capability_revision = model
        .model_capability_revision
        .and_then(non_empty)
        .ok_or_else(|| "模型配置缺少 capability revision。".to_owned())?;
    let context_window_tokens = model
        .context_window_tokens
        .and_then(|value| u64::try_from(value).ok())
        .ok_or_else(|| "模型配置缺少有效的上下文窗口能力。".to_owned())?;
    let output_reserve_tokens = model
        .output_reserve_tokens
        .and_then(|value| u64::try_from(value).ok())
        .ok_or_else(|| "模型配置缺少有效的输出预留能力。".to_owned())?;
    let protocol_overhead_estimator_id =
        model
            .protocol_overhead_estimator_id
            .and_then(non_empty)
            .ok_or_else(|| "模型配置缺少协议开销估算器。".to_owned())?;
    let tokenizer_id = model.tokenizer_id.and_then(non_empty);
    let variable = model_credential_environment_variable(&model_config_ref);
    let instructions = projection::prompt_instructions(&provider, model.prompt_vendor.as_deref())?;
    let revision = model_revision(
        &model_config_ref,
        &provider,
        &model_name,
        &base_url,
        model.task_thinking_level.as_deref(),
        model.temperature,
        model.max_output_tokens,
        &model_capability_revision,
        context_window_tokens,
        output_reserve_tokens,
        &protocol_overhead_estimator_id,
        tokenizer_id.as_deref(),
        model.supports_images,
        model.supports_responses,
        model.responses_compaction_threshold,
        instructions,
    );
    Ok((
        LocalModelConfigSnapshot {
            owner_user_id: owner_user_id.to_owned(),
            model_config_ref,
            model_config_revision: revision,
            model_capability_revision,
            context_window_tokens,
            output_reserve_tokens,
            protocol_overhead_estimator_id,
            tokenizer_id,
            credential_ref: format!("env:{variable}"),
            base_url,
            model: model_name,
            provider,
            supports_responses: model.supports_responses,
            supports_images: Some(model.supports_images),
            instructions: instructions.map(str::to_owned),
            temperature: model.temperature,
            max_output_tokens: model.max_output_tokens,
            thinking_level: model.task_thinking_level.and_then(non_empty),
            include_prompt_cache_retention: false,
            request_body_limit_bytes: None,
            max_transient_retries: None,
            responses_compaction_threshold: model
                .responses_compaction_threshold
                .and_then(|value| u64::try_from(value).ok()),
            output_format: None,
        },
        credential,
        variable,
    ))
}

fn non_empty(value: String) -> Option<String> {
    let value = value.trim();
    (!value.is_empty()).then(|| value.to_owned())
}

fn required(field: &str, value: String) -> Result<String, String> {
    let value = value.trim().to_owned();
    if value.is_empty() || value.len() > 256 || value.chars().any(char::is_control) {
        Err(format!("{field} 无效。"))
    } else {
        Ok(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn revisions_are_deterministic_and_schema_scoped() {
        let first = capability_revision("server-revision-1");
        let second = capability_revision("server-revision-1");
        assert_eq!(first, second);
        assert_ne!(first, capability_revision("server-revision-2"));
        assert!(first.starts_with("windows-local-agent-"));
    }

    #[test]
    fn embedded_policy_uses_the_macos_source_without_yaml_frontmatter() {
        let policy = strip_skill_frontmatter(MAIN_CHAT_INSTRUCTIONS);
        assert!(policy.starts_with("# Main Chat policy"));
        assert!(!policy.contains("name: chatos-main-chat-invariants"));
    }

    #[test]
    fn model_options_reuse_the_shared_macos_reasoning_catalog() {
        let unconfigured = model_option(
            "model-1".into(),
            "GPT 6.1".into(),
            "gpt-6.1-sol".into(),
            "auto_responses".into(),
            None,
            true,
            "revision-1".into(),
        );
        assert_eq!(unconfigured.default_thinking_level, "auto");
        let option = model_option(
            "model-1".into(),
            "GPT 6.1".into(),
            "gpt-6.1-sol".into(),
            "openai".into(),
            Some("none".into()),
            false,
            "revision-1".into(),
        );
        assert!(option.supports_reasoning);
        assert_eq!(option.default_thinking_level, "low");
        assert_eq!(
            option.thinking_levels,
            ["auto", "low", "medium", "high", "xhigh", "max"]
        );
    }

    #[test]
    fn automatic_connections_share_the_six_templates_without_forcing_effort() {
        let mut prompts = std::collections::HashSet::new();
        for key in [
            "auto_responses",
            "deepseek_responses",
            "kimi_chat",
            "glm_chat",
            "anthropic_messages",
            "gemini_generate_content",
        ] {
            let prompt = projection::prompt_instructions(key, None).unwrap().unwrap();
            assert!(prompts.insert(prompt));
            let option = model_option(
                "id".into(),
                "Example".into(),
                "demo".into(),
                key.into(),
                None,
                true,
                "revision".into(),
            );
            assert!(option.supports_reasoning);
            assert_eq!(option.default_thinking_level, "none");
        }
    }

    #[test]
    fn incomplete_model_capability_is_rejected_without_guessing_defaults() {
        let model = GatewayModelConfig {
            id: "model-1".into(),
            owner_user_id: "owner-1".into(),
            name: "Incomplete".into(),
            provider: "openai".into(),
            prompt_vendor: None,
            model: "gpt-6.1-sol".into(),
            api_key: Some("secret".into()),
            base_url: Some("https://example.invalid/v1".into()),
            task_thinking_level: None,
            temperature: None,
            max_output_tokens: None,
            model_capability_revision: None,
            context_window_tokens: Some(128_000),
            output_reserve_tokens: Some(4_096),
            protocol_overhead_estimator_id: Some("json-v1".into()),
            tokenizer_id: None,
            responses_compaction_threshold: None,
            enabled: true,
            task_enabled: Some(true),
            has_api_key: true,
            supports_images: false,
            supports_reasoning: true,
            supports_responses: true,
        };
        let error =
            resolved_snapshot(model, "owner-1").expect_err("missing revision must fail closed");
        assert!(error.contains("capability revision"));
    }

    #[test]
    fn offline_restore_rejects_the_old_attachment_only_execution_snapshot() {
        let owner = "owner-1";
        let snapshot = LocalCapabilityPolicySnapshot {
            owner_user_id: owner.into(),
            profile_key: TASK_EXECUTION_PROFILE.into(),
            capability_policy_revision: "old-revision".into(),
            instructions: Some("instructions".into()),
            prefixed_input_items: Vec::new(),
            tools: vec![attachment_read_tool_schema()],
        };
        assert!(!valid_task_execution_snapshot(&snapshot, owner));
    }

    #[test]
    fn current_project_and_terminal_snapshots_pass_offline_completeness_checks() {
        let owner = "owner-1";
        let mut tools = vec![attachment_read_tool_schema()];
        tools.extend(team_asset_tool_schemas());
        tools.extend(project_read_tool_schemas());
        tools.extend(project_write_tool_schemas());
        tools.extend(terminal_tool_schemas());
        tools.extend(todo_execution_tool_schemas());
        tools.extend(capability_broker_tool_schemas());
        let execution = LocalCapabilityPolicySnapshot {
            owner_user_id: owner.into(),
            profile_key: TASK_EXECUTION_PROFILE.into(),
            capability_policy_revision: "current-revision".into(),
            instructions: Some("instructions".into()),
            prefixed_input_items: Vec::new(),
            tools,
        };
        let policy = LocalCapabilityPolicySnapshot {
            owner_user_id: owner.into(),
            profile_key: TASK_POLICY_PROFILE.into(),
            capability_policy_revision: "current-revision".into(),
            instructions: Some(
                json!({"enabled_builtin_kinds": ["TerminalController"]}).to_string(),
            ),
            prefixed_input_items: Vec::new(),
            tools: Vec::new(),
        };
        assert!(valid_task_execution_snapshot(&execution, owner));
        assert!(valid_task_policy_snapshot(&policy, owner));
    }

    #[test]
    fn managed_task_iterations_use_gateway_value_and_default_safely() {
        let configured: GatewayManagedRuntimeConfig = serde_json::from_value(json!({
            "local_task_execution_settings": { "max_iterations": 725 }
        }))
        .unwrap();
        assert_eq!(task_max_iterations(&configured).unwrap(), 725);
        assert_eq!(
            task_max_iterations(&GatewayManagedRuntimeConfig {
                native_agent_runtime_settings: None,
                local_task_execution_settings: None,
            })
            .unwrap(),
            MAX_TASK_ITERATIONS
        );
    }

    #[test]
    fn managed_task_iterations_reject_out_of_range_values() {
        let config: GatewayManagedRuntimeConfig = serde_json::from_value(json!({
            "local_task_execution_settings": { "max_iterations": 1 }
        }))
        .unwrap();
        assert!(task_max_iterations(&config).is_err());
    }
}
