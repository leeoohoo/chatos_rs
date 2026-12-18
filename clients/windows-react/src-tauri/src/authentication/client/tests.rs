use super::*;

#[test]
fn appends_the_same_user_service_prefix_as_macos() {
    let client = AuthenticationApiClient::new("https://example.test/prefix").unwrap();
    assert_eq!(
        client.user_service_url.as_str(),
        "https://example.test/prefix/api/user/"
    );
    assert_eq!(client.gateway_url.as_str(), "https://example.test/prefix/");
}

#[test]
fn keeps_user_auth_and_connector_control_plane_on_separate_hosts() {
    let client = AuthenticationApiClient::new_with_connector(
        "https://gateway.example.test",
        "https://connector.example.test",
    )
    .unwrap();
    assert_eq!(
        client.user_service_url.as_str(),
        "https://gateway.example.test/api/user/"
    );
    assert_eq!(
        client.connector_url.as_str(),
        "https://connector.example.test/"
    );
}

#[test]
fn login_response_accepts_both_token_field_names() {
    for field in ["token", "access_token"] {
        let body = format!(
            r#"{{"{field}":"secret","user":{{"id":"u1","username":"a@example.com","display_name":null,"role":"user"}}}}"#
        );
        let response: LoginResponse = serde_json::from_str(&body).unwrap();
        assert_eq!(response.token, "secret");
        assert_eq!(response.user.id, "u1");
    }
}

#[test]
fn decodes_current_connector_model_config_shape_without_echoing_secrets() {
    let model: GatewayModelConfig = serde_json::from_value(serde_json::json!({
        "id": "provider_model_1",
        "owner_user_id": "owner-1",
        "name": "my_api / gpt-6.1-sol",
        "provider": "gpt",
        "model": "gpt-6.1-sol",
        "api_key": "redacted-test-key",
        "base_url": "https://example.test/v1",
        "task_thinking_level": null,
        "temperature": null,
        "max_output_tokens": null,
        "model_capability_revision": "vendor-common-2026-11-12-v1",
        "context_window_tokens": 400000,
        "output_reserve_tokens": 128000,
        "protocol_overhead_estimator_id": "responses-json-v1",
        "tokenizer_id": null,
        "responses_compaction_threshold": null,
        "enabled": true,
        "task_enabled": true,
        "has_api_key": true,
        "supports_images": false,
        "supports_reasoning": true,
        "supports_responses": true,
        "model_name": "gpt-6.1-sol",
        "task_usage_scenario": "chat",
        "created_at": "2026-11-02T02:12:04Z",
        "updated_at": "2026-11-12T02:12:04Z"
    }))
    .unwrap();
    assert_eq!(model.model, "gpt-6.1-sol");
    assert_eq!(
        model.model_capability_revision.as_deref(),
        Some("vendor-common-2026-11-12-v1")
    );
    assert_eq!(model.context_window_tokens, Some(400000));
    assert!(model.supports_responses);
}

#[test]
fn response_decode_error_is_endpoint_scoped_without_response_body() {
    let error = serde_json::from_str::<Vec<String>>("{\"secret\":\"do-not-echo\"}").unwrap_err();
    let message = response_decode_error("/api/model-configs/provider_model_1", &error);
    assert!(message.contains("/api/model-configs/provider_model_1"));
    assert!(!message.contains("do-not-echo"));
}

#[test]
fn managed_runtime_config_decodes_native_agent_settings() {
    let config: GatewayManagedRuntimeConfig = serde_json::from_value(serde_json::json!({
        "native_agent_runtime_settings": {
            "maximum_model_calls": 725,
            "maximum_request_retries": 3,
            "request_timeout_seconds": 240,
            "run_timeout_seconds": 8000,
            "maximum_no_progress_rounds": 9,
            "context_window_tokens": 1500000,
            "output_reserve_tokens": 40000
        },
        "local_task_execution_settings": { "max_iterations": 725 }
    }))
    .unwrap();
    let settings = config.native_agent_runtime_settings.unwrap();
    assert_eq!(settings.maximum_model_calls, 725);
    assert_eq!(settings.maximum_request_retries, 3);
    assert_eq!(
        settings.context_window_tokens - settings.output_reserve_tokens,
        1460000
    );
}

#[test]
fn managed_runtime_config_decodes_current_gateway_shape_without_model_limits() {
    let config: GatewayManagedRuntimeConfig = serde_json::from_value(serde_json::json!({
        "native_agent_runtime_settings": {
            "maximum_model_calls": 600,
            "maximum_request_retries": 2,
            "request_timeout_seconds": 180,
            "run_timeout_seconds": 7200,
            "maximum_no_progress_rounds": 8
        },
        "local_task_execution_settings": {
            "max_iterations": 600,
            "review_read_only_iterations": 8,
            "review_missing_read_failures": 2,
            "review_repeat_interval_iterations": 8,
            "prompt_cache_enabled": true,
            "prompt_cache_retention_enabled": true
        },
        "remote_control_trust": {
            "require_signed_messages": true,
            "signature_max_skew_seconds": 300,
            "trusted_relay_public_keys": { "relay-key-1": "public-key" }
        }
    }))
    .expect("current gateway runtime config should decode");
    let settings = config
        .native_agent_runtime_settings
        .as_ref()
        .expect("native runtime settings");
    assert_eq!(settings.maximum_model_calls, 600);
    assert_eq!(settings.context_window_tokens, 2_000_000);
    assert_eq!(settings.output_reserve_tokens, 30_000);
    assert_eq!(
        config
            .local_task_execution_settings
            .as_ref()
            .expect("task settings")
            .max_iterations,
        600
    );
}

#[test]
fn rejects_urls_with_embedded_credentials() {
    assert!(AuthenticationApiClient::new("https://user:secret@example.test").is_err());
}
