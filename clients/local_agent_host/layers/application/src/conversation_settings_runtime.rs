// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{LocalAgentRuntime, LocalAgentRuntimeError};
use chatos_local_agent_ports::{ClientStorageError, IdempotentCommand};
use chatos_local_agent_protocol::{HostCommand, HostResult};

impl LocalAgentRuntime {
    pub(super) async fn handle_conversation_settings_command(
        &self,
        idempotency: &IdempotentCommand,
        command: HostCommand,
    ) -> Result<HostResult, LocalAgentRuntimeError> {
        match command {
            HostCommand::GetConversationRuntimeSettings(command) => {
                let settings = self
                    .store
                    .get_conversation_runtime_settings(
                        &command.owner_user_id,
                        &command.conversation_id,
                    )
                    .await?
                    .ok_or(ClientStorageError::NotFound(command.conversation_id))?;
                Ok(HostResult::ConversationRuntimeSettings { settings })
            }
            HostCommand::PutConversationRuntimeSettings(command) => {
                let snapshot = self
                    .store
                    .get_model_config_snapshot(
                        &command.owner_user_id,
                        &command.selected_model_config_ref,
                        &command.selected_model_config_revision,
                    )
                    .await?
                    .ok_or_else(|| {
                        ClientStorageError::NotFound(format!(
                            "{}@{}",
                            command.selected_model_config_ref,
                            command.selected_model_config_revision
                        ))
                    })?;
                validate_thinking_level(
                    &snapshot.provider,
                    &snapshot.model,
                    command.selected_thinking_level.as_deref(),
                    command.reasoning_enabled,
                )?;
                let settings = self
                    .store
                    .put_conversation_runtime_settings(idempotency, &command, self.now()?)
                    .await?;
                Ok(HostResult::ConversationRuntimeSettings { settings })
            }
            _ => unreachable!("non-settings command routed to conversation settings runtime"),
        }
    }
}

fn validate_thinking_level(
    provider: &str,
    model: &str,
    level: Option<&str>,
    reasoning_enabled: bool,
) -> Result<(), LocalAgentRuntimeError> {
    let normalized = level.map(str::trim).filter(|value| !value.is_empty());
    if reasoning_enabled && matches!(normalized, None | Some("none")) {
        return Err(LocalAgentRuntimeError::InvalidRequest(
            "reasoning_enabled requires a non-none selected_thinking_level".to_string(),
        ));
    }
    let Some(level) = normalized else {
        return Ok(());
    };
    if let Some(capability) = chatos_ai_runtime::model_reasoning::capabilities_for_model(model) {
        // Both desktop pickers offer "auto" alongside the explicit efforts.
        // The planner omits the effort from the provider request in this mode.
        let selectable =
            level == "auto" || capability.levels.iter().any(|accepted| accepted == level);
        return if reasoning_enabled && selectable {
            Ok(())
        } else {
            Err(LocalAgentRuntimeError::InvalidRequest(format!(
                "selected_thinking_level is not supported by model {model}"
            )))
        };
    }
    let accepted = chatos_ai_runtime::model_config::supported_thinking_levels(provider);
    if !accepted.contains(&level) {
        return Err(LocalAgentRuntimeError::InvalidRequest(format!(
            "selected_thinking_level is not supported by provider {provider}"
        )));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use chatos_client_storage::PostgresClientStorage;
    use chatos_local_agent_protocol::{
        GetConversationRuntimeSettingsCommand, HostRequestEnvelope, LocalModelConfigSnapshot,
        PutConversationRuntimeSettingsCommand, PutModelConfigSnapshotCommand,
        LOCAL_AGENT_PROTOCOL_VERSION,
    };
    use std::sync::Arc;

    #[test]
    fn direct_protocol_presets_accept_their_vendor_levels() {
        for (provider, level) in [
            ("deepseek_responses", "max"),
            ("kimi_responses", "auto"),
            ("openai_responses", "minimal"),
            ("glm_responses", "high"),
        ] {
            assert!(validate_thinking_level(provider, "demo", Some(level), true).is_ok());
        }
    }

    #[test]
    fn model_specific_levels_allow_automatic_or_explicit_reasoning_only() {
        for provider in [
            "gpt",
            "openai_compatible",
            "my_api",
            "auto_responses",
            "chat_compatible",
        ] {
            for level in ["auto", "low", "medium", "high", "xhigh", "max"] {
                assert!(
                    validate_thinking_level(provider, "gpt-6.1-sol", Some(level), true).is_ok()
                );
                assert!(
                    validate_thinking_level(provider, "gpt-6.1-sol", Some(level), false).is_err()
                );
            }
            for level in ["none", "minimal", "unknown"] {
                assert!(validate_thinking_level(
                    provider,
                    "gpt-6.1-sol",
                    Some(level),
                    level != "none"
                )
                .is_err());
            }
        }
        assert!(validate_thinking_level("gpt", "demo", Some("auto"), true).is_err());
    }

    fn request(command_id: &str, command: HostCommand) -> HostRequestEnvelope {
        HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: command_id.to_string(),
            command,
        }
    }

    fn model(owner_user_id: &str) -> LocalModelConfigSnapshot {
        LocalModelConfigSnapshot {
            model_capability_revision: "capability-v1".to_string(),
            context_window_tokens: 200_000,
            output_reserve_tokens: 30_000,
            protocol_overhead_estimator_id: "responses-json-v1".to_string(),
            tokenizer_id: Some("o200k_base".to_string()),
            owner_user_id: owner_user_id.to_string(),
            model_config_ref: "model-1".to_string(),
            model_config_revision: "revision-1".to_string(),
            credential_ref: "env:CHATOS_LOCAL_AGENT_MODEL_1".to_string(),
            base_url: "https://example.test/v1".to_string(),
            model: "test-model".to_string(),
            provider: "openai".to_string(),
            supports_responses: true,
            supports_images: None,
            instructions: None,
            temperature: None,
            max_output_tokens: None,
            thinking_level: Some("medium".to_string()),
            include_prompt_cache_retention: false,
            request_body_limit_bytes: None,
            max_transient_retries: None,
            responses_compaction_threshold: Some(170_000),
            output_format: None,
        }
    }

    fn settings(expected_version: Option<u64>) -> PutConversationRuntimeSettingsCommand {
        PutConversationRuntimeSettingsCommand {
            owner_user_id: "user-1".to_string(),
            conversation_id: "conversation-1".to_string(),
            selected_model_config_ref: "model-1".to_string(),
            selected_model_config_revision: "revision-1".to_string(),
            selected_thinking_level: Some("high".to_string()),
            remote_connection_id: Some("connection-1".to_string()),
            reasoning_enabled: true,
            expected_version,
        }
    }

    #[tokio::test]
    async fn automatic_reasoning_survives_creation_and_switching_back_from_an_explicit_level() {
        let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
        let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)));
        runtime.initialize("user-1").await.unwrap();
        let mut snapshot = model("user-1");
        snapshot.model = "gpt-6.1-sol".into();
        snapshot.provider = "auto_responses".into();
        snapshot.thinking_level = None;
        runtime
            .try_handle(request(
                "register",
                HostCommand::PutModelConfigSnapshot(PutModelConfigSnapshotCommand { snapshot }),
            ))
            .await
            .unwrap();

        for (version, level) in [(None, "auto"), (Some(1), "high"), (Some(2), "auto")] {
            let mut input = settings(version);
            input.selected_thinking_level = Some(level.into());
            runtime
                .try_handle(request(
                    &format!("save-{}", version.unwrap_or_default()),
                    HostCommand::PutConversationRuntimeSettings(input),
                ))
                .await
                .unwrap();
        }
        let result = runtime
            .try_handle(request(
                "read",
                HostCommand::GetConversationRuntimeSettings(
                    GetConversationRuntimeSettingsCommand {
                        owner_user_id: "user-1".into(),
                        conversation_id: "conversation-1".into(),
                    },
                ),
            ))
            .await
            .unwrap();
        assert!(
            matches!(result, HostResult::ConversationRuntimeSettings { settings }
            if settings.version == 3 && settings.reasoning_enabled
            && settings.selected_thinking_level.as_deref() == Some("auto")
            && settings.remote_connection_id.as_deref() == Some("connection-1"))
        );
    }

    #[tokio::test]
    async fn runtime_settings_require_an_owned_model_revision_and_version_updates() {
        let storage = Arc::new(
            PostgresClientStorage::connect_isolated()
                .await
                .expect("storage"),
        );
        let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)));
        runtime.initialize("user-1").await.expect("initialize");

        let missing = runtime
            .try_handle(request(
                "put-settings-missing-model",
                HostCommand::PutConversationRuntimeSettings(settings(None)),
            ))
            .await;
        assert!(matches!(
            missing,
            Err(LocalAgentRuntimeError::Storage(
                ClientStorageError::NotFound(_)
            ))
        ));

        runtime
            .try_handle(request(
                "put-model",
                HostCommand::PutModelConfigSnapshot(PutModelConfigSnapshotCommand {
                    snapshot: model("user-1"),
                }),
            ))
            .await
            .expect("put model");
        let created = runtime
            .try_handle(request(
                "put-settings",
                HostCommand::PutConversationRuntimeSettings(settings(None)),
            ))
            .await
            .expect("put settings");
        assert!(matches!(
            created,
            HostResult::ConversationRuntimeSettings { settings }
                if settings.version == 1 && settings.reasoning_enabled
        ));

        let mut update = settings(Some(1));
        update.reasoning_enabled = false;
        update.selected_thinking_level = Some("none".to_string());
        let updated = runtime
            .try_handle(request(
                "update-settings",
                HostCommand::PutConversationRuntimeSettings(update),
            ))
            .await
            .expect("update settings");
        assert!(matches!(
            updated,
            HostResult::ConversationRuntimeSettings { settings }
                if settings.version == 2 && !settings.reasoning_enabled
        ));

        let loaded = runtime
            .try_handle(request(
                "get-settings",
                HostCommand::GetConversationRuntimeSettings(
                    GetConversationRuntimeSettingsCommand {
                        owner_user_id: "user-1".to_string(),
                        conversation_id: "conversation-1".to_string(),
                    },
                ),
            ))
            .await
            .expect("get settings");
        assert!(matches!(
            loaded,
            HostResult::ConversationRuntimeSettings { settings }
                if settings.version == 2 && settings.selected_thinking_level.as_deref() == Some("none")
        ));
    }
}
