// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{LocalControlPlaneSnapshot, LocalModelCredentialResolver, PostgresClientStorage};
use crate::{
    LocalCapabilityResolver, LocalModelRuntimeResolver, ResolvedLocalCapabilities,
    MAIN_CHAT_PROFILE_KEY, TASK_EXECUTION_PROFILE_KEY,
};
use async_trait::async_trait;
use chatos_ai_runtime::{AiRuntime, ContextualTurnRunner};
use chatos_local_agent_ports::LocalModelConfigSnapshot;
use std::sync::{
    atomic::{AtomicUsize, Ordering},
    Arc,
};

const OWNER: &str = "user-1";

#[tokio::test]
async fn capabilities_are_resolved_by_exact_profile_and_revision() {
    let snapshot = LocalControlPlaneSnapshot::new();
    snapshot
        .publish_capabilities(
            OWNER,
            MAIN_CHAT_PROFILE_KEY,
            "policy-1",
            ResolvedLocalCapabilities {
                instructions: Some("main chat".to_string()),
                ..ResolvedLocalCapabilities::default()
            },
        )
        .await
        .expect("publish");
    let resolved = snapshot
        .resolve_capabilities(OWNER, MAIN_CHAT_PROFILE_KEY, "policy-1")
        .await
        .expect("resolve");
    assert_eq!(resolved.instructions.as_deref(), Some("main chat"));
    assert!(snapshot
        .resolve_capabilities(OWNER, TASK_EXECUTION_PROFILE_KEY, "policy-1")
        .await
        .is_err());
    assert!(snapshot
        .resolve_capabilities(OWNER, MAIN_CHAT_PROFILE_KEY, "policy-2")
        .await
        .is_err());
    assert!(snapshot
        .evict_capabilities(OWNER, MAIN_CHAT_PROFILE_KEY, "policy-1")
        .expect("remove"));
}

#[tokio::test]
async fn capability_cache_keeps_identical_revisions_separate_by_owner() {
    let snapshot = LocalControlPlaneSnapshot::new();
    for (owner, instructions) in [("user-1", "policy a"), ("user-2", "policy b")] {
        snapshot
            .publish_capabilities(
                owner,
                MAIN_CHAT_PROFILE_KEY,
                "policy-shared",
                ResolvedLocalCapabilities {
                    instructions: Some(instructions.to_string()),
                    ..ResolvedLocalCapabilities::default()
                },
            )
            .await
            .expect("publish owner policy");
    }

    let first = snapshot
        .resolve_capabilities("user-1", MAIN_CHAT_PROFILE_KEY, "policy-shared")
        .await
        .expect("resolve first owner");
    let second = snapshot
        .resolve_capabilities("user-2", MAIN_CHAT_PROFILE_KEY, "policy-shared")
        .await
        .expect("resolve second owner");
    assert_eq!(first.instructions.as_deref(), Some("policy a"));
    assert_eq!(second.instructions.as_deref(), Some("policy b"));
    assert!(snapshot
        .resolve_capabilities("user-3", MAIN_CHAT_PROFILE_KEY, "policy-shared")
        .await
        .is_err());
}

#[tokio::test]
async fn capabilities_reload_from_postgres_after_process_cache_is_recreated() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let first = LocalControlPlaneSnapshot::new().with_capability_store(storage.clone());
    first
        .publish_capabilities(
            OWNER,
            MAIN_CHAT_PROFILE_KEY,
            "policy-durable",
            ResolvedLocalCapabilities {
                instructions: Some("durable policy".to_string()),
                tools: vec![serde_json::json!({"name": "read_file"})],
                ..ResolvedLocalCapabilities::default()
            },
        )
        .await
        .expect("publish");

    let restarted = LocalControlPlaneSnapshot::new().with_capability_store(storage);
    let resolved = restarted
        .resolve_capabilities(OWNER, MAIN_CHAT_PROFILE_KEY, "policy-durable")
        .await
        .expect("resolve persisted revision");
    assert_eq!(resolved.instructions.as_deref(), Some("durable policy"));
    assert_eq!(
        resolved.tools,
        vec![serde_json::json!({"name": "read_file"})]
    );
}

#[tokio::test]
async fn oversized_capabilities_are_rejected_before_entering_memory() {
    let snapshot = LocalControlPlaneSnapshot::new();
    let error = snapshot
        .publish_capabilities(
            OWNER,
            MAIN_CHAT_PROFILE_KEY,
            "policy-too-large",
            ResolvedLocalCapabilities {
                instructions: Some(
                    "x".repeat(chatos_local_agent_ports::MAX_CAPABILITY_INSTRUCTIONS_BYTES + 1),
                ),
                ..ResolvedLocalCapabilities::default()
            },
        )
        .await
        .expect_err("oversized snapshot must fail");
    assert!(error.contains("instructions"));
}

struct Credentials {
    resolutions: AtomicUsize,
}

#[async_trait]
impl LocalModelCredentialResolver for Credentials {
    async fn resolve_model_api_key(
        &self,
        owner_user_id: &str,
        credential_ref: &str,
    ) -> Result<String, String> {
        if owner_user_id != OWNER || credential_ref != "keychain:model/default" {
            return Err("unexpected credential reference".to_string());
        }
        self.resolutions.fetch_add(1, Ordering::SeqCst);
        Ok("resolved-secret".to_string())
    }
}

#[tokio::test]
async fn model_config_rehydrates_from_postgres_and_resolves_secret_only_on_demand() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runner = Arc::new(ContextualTurnRunner::new(AiRuntime::default(), None));
    let credentials = Arc::new(Credentials {
        resolutions: AtomicUsize::new(0),
    });
    let first = LocalControlPlaneSnapshot::new().with_model_store(
        storage.clone(),
        runner.clone(),
        credentials.clone(),
    );
    first
        .publish_model_config(&model_snapshot())
        .await
        .expect("publish model config");
    assert_eq!(credentials.resolutions.load(Ordering::SeqCst), 0);

    let restarted = LocalControlPlaneSnapshot::new().with_model_store(
        storage,
        runner.clone(),
        credentials.clone(),
    );
    let runtime = restarted
        .resolve_model_runtime(OWNER, "default", "revision-1")
        .await
        .expect("rehydrate runtime");
    assert!(Arc::ptr_eq(&runtime.runner, &runner));
    assert_eq!(runtime.model_config.api_key, "resolved-secret");
    assert_eq!(runtime.model_config.model, "model-a");
    assert_eq!(runtime.model_config.max_output_tokens, None);
    assert_eq!(
        runtime.model_config.responses_compaction_threshold,
        Some(170_000)
    );
    assert_eq!(
        runtime.model_config.request_body_limit_bytes,
        Some(1_048_576)
    );
    assert_eq!(runtime.model_config.max_transient_retries, Some(5));
    assert!(runtime.model_config.prompt_cache_key.is_none());
    assert!(runtime.model_config.previous_response_id.is_none());
    assert!(runtime.model_config.request_cwd.is_none());
    assert_eq!(credentials.resolutions.load(Ordering::SeqCst), 1);
}

fn model_snapshot() -> LocalModelConfigSnapshot {
    LocalModelConfigSnapshot {
        owner_user_id: OWNER.to_string(),
        model_config_ref: "default".to_string(),
        model_config_revision: "revision-1".to_string(),
        model_capability_revision: "capability-v1".to_string(),
        context_window_tokens: 200_000,
        output_reserve_tokens: 30_000,
        protocol_overhead_estimator_id: "responses-json-v1".to_string(),
        tokenizer_id: Some("o200k_base".to_string()),
        credential_ref: "keychain:model/default".to_string(),
        base_url: "https://api.example.test/v1".to_string(),
        model: "model-a".to_string(),
        provider: "openai".to_string(),
        supports_responses: true,
        supports_images: Some(true),
        instructions: Some("be concise".to_string()),
        temperature: Some(0.2),
        max_output_tokens: Some(4096),
        thinking_level: Some("high".to_string()),
        include_prompt_cache_retention: true,
        request_body_limit_bytes: Some(1_048_576),
        max_transient_retries: Some(5),
        responses_compaction_threshold: Some(170_000),
        output_format: None,
    }
}

#[tokio::test]
async fn old_runs_use_current_published_capacity_without_changing_the_frozen_model() {
    let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let runner = Arc::new(ContextualTurnRunner::new(AiRuntime::default(), None));
    let credentials = Arc::new(Credentials {
        resolutions: AtomicUsize::new(0),
    });
    let control = LocalControlPlaneSnapshot::new().with_model_store(
        storage.clone(),
        runner.clone(),
        credentials.clone(),
    );
    let old = model_snapshot();
    control.publish_model_config(&old).await.unwrap();
    let mut runtime = control
        .resolve_model_runtime(OWNER, "default", "revision-1")
        .await
        .unwrap();
    runtime.model_config.max_output_tokens = old.max_output_tokens;
    control
        .publish_model_runtime(OWNER, "default", "cached-old", runtime)
        .unwrap();
    let mut current = old.clone();
    current.model_config_revision = "revision-2".into();
    current.model_capability_revision = "current-shared-capacity".into();
    current.context_window_tokens = 913_777;
    current.output_reserve_tokens = 3_777;
    current.responses_compaction_threshold = None;
    current.max_output_tokens = None;
    current.tokenizer_id = None;
    current.model = "other-model-settings".into();
    control.publish_model_config(&current).await.unwrap();
    for revision in ["revision-1", "cached-old"] {
        let runtime = control
            .resolve_model_runtime(OWNER, "default", revision)
            .await
            .unwrap();
        assert_eq!(runtime.model_config.model, old.model);
        assert_eq!(runtime.model_config.max_output_tokens, None);
        assert_eq!(
            runtime.model_config.model_capability_revision,
            current.model_capability_revision
        );
        assert_eq!(
            runtime.model_config.context_window_tokens as u64,
            current.context_window_tokens
        );
        assert_eq!(
            runtime.model_config.output_reserve_tokens as u64,
            current.output_reserve_tokens
        );
        assert_eq!(runtime.model_config.tokenizer_id, None);
        assert_eq!(runtime.model_config.responses_compaction_threshold, None);
    }
    let restarted = LocalControlPlaneSnapshot::new().with_model_store(storage, runner, credentials);
    let runtime = restarted
        .resolve_model_runtime(OWNER, "default", "revision-1")
        .await
        .unwrap();
    assert_eq!(
        runtime.model_config.model_capability_revision,
        current.model_capability_revision
    );
    assert_eq!(runtime.model_config.model, old.model);
}

#[tokio::test]
async fn device_model_preserves_explicit_output_even_above_the_recall_reserve() {
    let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let runner = Arc::new(ContextualTurnRunner::new(AiRuntime::default(), None));
    let credentials = Arc::new(Credentials {
        resolutions: AtomicUsize::new(0),
    });
    let control = LocalControlPlaneSnapshot::new().with_model_store(storage, runner, credentials);
    let mut snapshot = model_snapshot();
    snapshot.provider = "chat_compatible".into();
    snapshot.context_window_tokens = 32_768;
    snapshot.output_reserve_tokens = 4096;
    snapshot.responses_compaction_threshold = None;
    snapshot.max_output_tokens = Some(12_000);
    snapshot.model_capability_revision = "device-32768-4096".into();
    control.publish_model_config(&snapshot).await.unwrap();
    let runtime = control
        .resolve_model_runtime(OWNER, "default", "revision-1")
        .await
        .unwrap();
    let request = runtime
        .model_config
        .to_model_request(serde_json::Value::Null, vec![]);
    assert!(request.provider_managed_limits);
    assert_eq!(request.max_output_tokens, Some(12_000));
    assert_eq!(
        (request.context_window_tokens, request.output_reserve_tokens),
        (0, 0)
    );
    assert_eq!(request.responses_compaction_threshold, None);
}
