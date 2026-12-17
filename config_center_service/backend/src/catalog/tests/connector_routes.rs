// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[test]
fn catalog_exposes_local_connector_runtime_routes_via_env_projection() {
    let definitions = builtin_definitions();
    for (key, env_alias, expected_value_type) in [
        (
            LOCAL_CONNECTOR_HOST_CONFIG_KEY,
            "LOCAL_CONNECTOR_SERVICE_HOST",
            "string",
        ),
        (
            LOCAL_CONNECTOR_PORT_CONFIG_KEY,
            "LOCAL_CONNECTOR_SERVICE_PORT",
            "integer",
        ),
        (
            LOCAL_CONNECTOR_DATABASE_URL_CONFIG_KEY,
            "LOCAL_CONNECTOR_DATABASE_URL",
            "string",
        ),
        (
            LOCAL_CONNECTOR_USER_SERVICE_BASE_URL_CONFIG_KEY,
            "LOCAL_CONNECTOR_USER_SERVICE_BASE_URL",
            "string",
        ),
        (
            LOCAL_CONNECTOR_USER_SERVICE_REQUEST_TIMEOUT_MS_CONFIG_KEY,
            "LOCAL_CONNECTOR_USER_SERVICE_REQUEST_TIMEOUT_MS",
            "duration_ms",
        ),
        (
            LOCAL_CONNECTOR_PUBLIC_BASE_URL_CONFIG_KEY,
            "LOCAL_CONNECTOR_PUBLIC_BASE_URL",
            "string",
        ),
        (
            LOCAL_CONNECTOR_REQUIRE_DEVICE_CONNECT_SIGNATURE_CONFIG_KEY,
            "LOCAL_CONNECTOR_REQUIRE_DEVICE_CONNECT_SIGNATURE",
            "boolean",
        ),
        (
            LOCAL_CONNECTOR_RELAY_REQUEST_TIMEOUT_MS_CONFIG_KEY,
            "LOCAL_CONNECTOR_RELAY_REQUEST_TIMEOUT_MS",
            "duration_ms",
        ),
        (
            LOCAL_CONNECTOR_DEVICE_CONNECT_SIGNATURE_MAX_SKEW_SECONDS_CONFIG_KEY,
            "LOCAL_CONNECTOR_DEVICE_SIGNATURE_MAX_SKEW_SECONDS",
            "integer",
        ),
        (
            LOCAL_CONNECTOR_ACTIVE_SESSION_LEASE_TTL_SECONDS_CONFIG_KEY,
            "LOCAL_CONNECTOR_ACTIVE_SESSION_LEASE_TTL_SECONDS",
            "integer",
        ),
        (
            LOCAL_CONNECTOR_VALKEY_URL_CONFIG_KEY,
            "LOCAL_CONNECTOR_VALKEY_URL",
            "string",
        ),
        (
            LOCAL_CONNECTOR_VALKEY_KEY_PREFIX_CONFIG_KEY,
            "LOCAL_CONNECTOR_VALKEY_KEY_PREFIX",
            "string",
        ),
        (
            LOCAL_CONNECTOR_DEVICE_PRESENCE_TTL_SECONDS_CONFIG_KEY,
            "LOCAL_CONNECTOR_DEVICE_PRESENCE_TTL_SECONDS",
            "integer",
        ),
        (
            LOCAL_CONNECTOR_VALKEY_RECONNECT_MS_CONFIG_KEY,
            "LOCAL_CONNECTOR_VALKEY_RECONNECT_MS",
            "duration_ms",
        ),
        (
            LOCAL_CONNECTOR_RELAY_CORRELATION_GRACE_SECONDS_CONFIG_KEY,
            "LOCAL_CONNECTOR_RELAY_CORRELATION_GRACE_SECONDS",
            "integer",
        ),
        (
            LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_BUNDLE_TTL_SECONDS_CONFIG_KEY,
            "LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_BUNDLE_TTL_SECONDS",
            "integer",
        ),
        (
            LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_TOML_PATH_CONFIG_KEY,
            "LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_TOML_PATH",
            "string",
        ),
        (
            LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_SIGNING_KEY_PATH_CONFIG_KEY,
            "LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_SIGNING_KEY_PATH",
            "string",
        ),
        (
            LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_SIGNING_KEY_ID_CONFIG_KEY,
            "LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_SIGNING_KEY_ID",
            "string",
        ),
        (
            LOCAL_CONNECTOR_CONTROLLED_NETWORK_POLICY_TTL_SECONDS_CONFIG_KEY,
            "LOCAL_CONNECTOR_CONTROLLED_NETWORK_POLICY_TTL_SECONDS",
            "integer",
        ),
        (
            LOCAL_CONNECTOR_CONTROLLED_NETWORK_SIGNING_KEY_PATH_CONFIG_KEY,
            "LOCAL_CONNECTOR_CONTROLLED_NETWORK_SIGNING_KEY_PATH",
            "string",
        ),
        (
            LOCAL_CONNECTOR_CONTROLLED_NETWORK_SIGNING_KEY_ID_CONFIG_KEY,
            "LOCAL_CONNECTOR_CONTROLLED_NETWORK_SIGNING_KEY_ID",
            "string",
        ),
    ] {
        let definition = definitions
            .iter()
            .find(|definition| definition.key == key)
            .unwrap_or_else(|| panic!("missing definition for {key}"));
        assert_eq!(definition.scope, "service");
        assert_eq!(
            definition.service_name.as_deref(),
            Some("local-connector-service")
        );
        assert_eq!(definition.value_type, expected_value_type);
        assert_eq!(definition.reload_mode, "restart_required");
        assert_eq!(definition.env_aliases, vec![env_alias.to_string()]);
    }
}

#[test]
fn local_connector_valkey_url_is_an_authenticated_secret() {
    let definitions = builtin_definitions();
    let definition = definitions
        .iter()
        .find(|definition| definition.key == LOCAL_CONNECTOR_VALKEY_URL_CONFIG_KEY)
        .expect("Local Connector Valkey URL definition");

    assert_eq!(definition.sensitivity, "secret");
    assert_eq!(
        definition.default_value,
        json!("redis://:change_me_valkey_password@127.0.0.1:6379/0")
    );
}

#[test]
fn catalog_exposes_configuration_center_memory_engine_route() {
    let definitions = builtin_definitions();
    let definition = definitions
        .iter()
        .find(|definition| definition.key == CONFIGURATION_CENTER_MEMORY_ENGINE_BASE_URL_CONFIG_KEY)
        .expect("Configuration Center Memory Engine route definition");
    assert_eq!(
        definition.service_name.as_deref(),
        Some("configuration-center")
    );
    assert_eq!(definition.sensitivity, "public");
    assert_eq!(
        definition.env_aliases,
        vec!["CONFIGURATION_CENTER_MEMORY_ENGINE_BASE_URL".to_string()]
    );
    assert_eq!(
        definition.default_value,
        json!("https://memory-engine-backend:7083/api/memory-engine/v1")
    );
}

#[test]
fn catalog_exposes_configuration_center_plugin_management_route() {
    let definitions = builtin_definitions();
    let definition = definitions
        .iter()
        .find(|definition| {
            definition.key == CONFIGURATION_CENTER_PLUGIN_MANAGEMENT_BASE_URL_CONFIG_KEY
        })
        .expect("Configuration Center Plugin Management route definition");
    assert_eq!(
        definition.service_name.as_deref(),
        Some("configuration-center")
    );
    assert_eq!(definition.sensitivity, "public");
    assert!(definition.env_aliases.is_empty());
    assert_eq!(
        definition.default_value,
        json!("http://127.0.0.1:9080/api/plugin")
    );
}

#[test]
fn catalog_exposes_memory_engine_runtime_routes_via_env_projection() {
    let definitions = builtin_definitions();
    for (key, env_alias, expected_value_type, expect_nullable) in [
        (
            MEMORY_ENGINE_HOST_CONFIG_KEY,
            "MEMORY_ENGINE_HOST",
            "string",
            false,
        ),
        (
            MEMORY_ENGINE_PORT_CONFIG_KEY,
            "MEMORY_ENGINE_PORT",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_DATABASE_URL_CONFIG_KEY,
            "MEMORY_ENGINE_DATABASE_URL",
            "string",
            false,
        ),
        (
            MEMORY_ENGINE_USER_SERVICE_BASE_URL_CONFIG_KEY,
            "MEMORY_ENGINE_USER_SERVICE_BASE_URL",
            "string",
            false,
        ),
        (
            MEMORY_ENGINE_USER_SERVICE_INTERNAL_BASE_URL_CONFIG_KEY,
            "MEMORY_ENGINE_USER_SERVICE_INTERNAL_BASE_URL",
            "string",
            false,
        ),
        (
            MEMORY_ENGINE_USER_SERVICE_REQUEST_TIMEOUT_MS_CONFIG_KEY,
            "MEMORY_ENGINE_USER_SERVICE_REQUEST_TIMEOUT_MS",
            "duration_ms",
            false,
        ),
        (
            MEMORY_ENGINE_AI_REQUEST_TIMEOUT_SECS_CONFIG_KEY,
            "MEMORY_ENGINE_AI_TIMEOUT_SECS",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_WORKER_ENABLED_CONFIG_KEY,
            "MEMORY_ENGINE_WORKER_ENABLED",
            "boolean",
            false,
        ),
        (
            MEMORY_ENGINE_WORKER_INTERVAL_SECS_CONFIG_KEY,
            "MEMORY_ENGINE_WORKER_INTERVAL_SECS",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_WORKER_MAX_THREADS_PER_TICK_CONFIG_KEY,
            "MEMORY_ENGINE_WORKER_MAX_THREADS_PER_TICK",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_WORKER_SUMMARY_CONCURRENCY_CONFIG_KEY,
            "MEMORY_ENGINE_WORKER_SUMMARY_CONCURRENCY",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_WORKER_ROLLUP_CONCURRENCY_CONFIG_KEY,
            "MEMORY_ENGINE_WORKER_ROLLUP_CONCURRENCY",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_WORKER_SUBJECT_MEMORY_CONCURRENCY_CONFIG_KEY,
            "MEMORY_ENGINE_WORKER_SUBJECT_MEMORY_CONCURRENCY",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_WORKER_RECONCILE_CONCURRENCY_CONFIG_KEY,
            "MEMORY_ENGINE_WORKER_RECONCILE_CONCURRENCY",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_SUMMARY_RETRY_DELAY_MS_CONFIG_KEY,
            "MEMORY_ENGINE_SUMMARY_RETRY_DELAY_MS",
            "duration_ms",
            false,
        ),
        (
            MEMORY_ENGINE_SUMMARY_OUTBOX_RECONCILE_MS_CONFIG_KEY,
            "MEMORY_ENGINE_SUMMARY_OUTBOX_RECONCILE_MS",
            "duration_ms",
            false,
        ),
        (
            MEMORY_ENGINE_SUMMARY_OUTBOX_BATCH_SIZE_CONFIG_KEY,
            "MEMORY_ENGINE_SUMMARY_OUTBOX_BATCH_SIZE",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_ROLLUP_OUTBOX_RECONCILE_MS_CONFIG_KEY,
            "MEMORY_ENGINE_ROLLUP_OUTBOX_RECONCILE_MS",
            "duration_ms",
            false,
        ),
        (
            MEMORY_ENGINE_ROLLUP_OUTBOX_BATCH_SIZE_CONFIG_KEY,
            "MEMORY_ENGINE_ROLLUP_OUTBOX_BATCH_SIZE",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_SUBJECT_MEMORY_OUTBOX_RECONCILE_MS_CONFIG_KEY,
            "MEMORY_ENGINE_SUBJECT_MEMORY_OUTBOX_RECONCILE_MS",
            "duration_ms",
            false,
        ),
        (
            MEMORY_ENGINE_SUBJECT_MEMORY_OUTBOX_BATCH_SIZE_CONFIG_KEY,
            "MEMORY_ENGINE_SUBJECT_MEMORY_OUTBOX_BATCH_SIZE",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_SUBJECT_MEMORY_LOCK_TIMEOUT_SECS_CONFIG_KEY,
            "MEMORY_ENGINE_SUBJECT_MEMORY_LOCK_TIMEOUT_SECS",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_RECORD_SYNC_LEASE_TIMEOUT_SECS_CONFIG_KEY,
            "MEMORY_ENGINE_RECORD_SYNC_LEASE_TIMEOUT_SECS",
            "integer",
            false,
        ),
        (
            MEMORY_ENGINE_ROLLUP_LOCK_TIMEOUT_SECS_CONFIG_KEY,
            "MEMORY_ENGINE_ROLLUP_LOCK_TIMEOUT_SECS",
            "integer",
            false,
        ),
    ] {
        let definition = definitions
            .iter()
            .find(|definition| definition.key == key)
            .unwrap_or_else(|| panic!("missing definition for {key}"));
        assert_eq!(definition.scope, "service");
        assert_eq!(definition.service_name.as_deref(), Some("memory-engine"));
        assert_eq!(definition.value_type, expected_value_type);
        assert_eq!(definition.nullable, expect_nullable);
        assert_eq!(definition.reload_mode, "restart_required");
        assert_eq!(definition.env_aliases, vec![env_alias.to_string()]);
    }
}
