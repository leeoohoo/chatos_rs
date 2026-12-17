// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::releases::overlay_pressure_state;
use super::support::*;

use super::*;

#[path = "tests/user_service_password_worker.rs"]
mod user_service_password_worker;

#[test]
fn retired_configuration_keys_are_removed_without_matching_active_policy() {
    for key in [
        "local_connector.relay.plugin_hook_request_timeout_ms",
        "local_connector.runtime.internal_mtls_port",
        "local_connector.security.chatos_internal_api_secret",
        "local_connector.security.require_signed_internal_requests",
        "memory_engine.queue.rollup_dead_letter_queue",
        "memory_engine.queue.rollup_max_delivery_attempts",
        "memory_engine.queue.rollup_queue",
        "memory_engine.queue.rollup_retry_delay_ms",
        "memory_engine.queue.rollup_retry_queue",
        "memory_engine.queue.subject_memory_dead_letter_queue",
        "memory_engine.queue.subject_memory_max_delivery_attempts",
        "memory_engine.queue.subject_memory_queue",
        "memory_engine.queue.subject_memory_retry_delay_ms",
        "memory_engine.queue.subject_memory_retry_queue",
        "memory_engine.queue.summary_dead_letter_queue",
        "memory_engine.queue.summary_max_delivery_attempts",
        "memory_engine.queue.summary_queue",
        "memory_engine.queue.summary_retry_queue",
        "memory_engine.security.chatos_internal_api_secret",
        "memory_engine.security.require_signed_internal_requests",
        "plugin_management.catalog.dead_letter_queue",
        "plugin_management.catalog.queue",
        "plugin_management.catalog.retry_queue",
        "plugin_management.catalog.schedule_queue",
        "plugin_management.downstream.chatos_internal_api_secret",
        "plugin_management.security.require_signed_internal_requests",
        "shared.logging.level",
        "task_runner.runtime.port",
        "task_runner.custom.future_setting",
        "chatos.downstream.task_runner_base_url",
        "mcp_management.runtime.port",
        "user_service.auth.task_runner_audience",
        "plugin_management.downstream.task_runner_internal_api_secret",
        "project_service.downstream.task_runner_base_url",
        "project_service.downstream.task_runner_internal_secret",
        "project_service.downstream.task_runner_request_timeout_ms",
        "project_service.security.mcp_management_internal_api_secret",
        "project_service.security.task_runner_internal_api_secret",
        "user_service.security.chatos_internal_secret",
    ] {
        assert!(is_retired_config_key(key), "retired key survived: {key}");
    }
    for key in [
        "shared.local_task_execution.max_iterations",
        "developer.task_runner_notes",
    ] {
        assert!(!is_retired_config_key(key), "active key was retired: {key}");
    }
}
use crate::catalog::{
    LOCAL_CONNECTOR_ACTIVE_SESSION_LEASE_TTL_SECONDS_CONFIG_KEY,
    LOCAL_CONNECTOR_CONTROLLED_NETWORK_POLICY_TTL_SECONDS_CONFIG_KEY,
    LOCAL_CONNECTOR_CONTROLLED_NETWORK_SIGNING_KEY_ID_CONFIG_KEY,
    LOCAL_CONNECTOR_CONTROLLED_NETWORK_SIGNING_KEY_PATH_CONFIG_KEY,
    LOCAL_CONNECTOR_DATABASE_URL_CONFIG_KEY,
    LOCAL_CONNECTOR_DEVICE_CONNECT_SIGNATURE_MAX_SKEW_SECONDS_CONFIG_KEY,
    LOCAL_CONNECTOR_DEVICE_PRESENCE_TTL_SECONDS_CONFIG_KEY, LOCAL_CONNECTOR_HOST_CONFIG_KEY,
    LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_BUNDLE_TTL_SECONDS_CONFIG_KEY,
    LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_SIGNING_KEY_ID_CONFIG_KEY,
    LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_SIGNING_KEY_PATH_CONFIG_KEY,
    LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_TOML_PATH_CONFIG_KEY, LOCAL_CONNECTOR_PORT_CONFIG_KEY,
    LOCAL_CONNECTOR_PRESSURE_PENDING_RELAY_CRITICAL_CONFIG_KEY,
    LOCAL_CONNECTOR_PRESSURE_PENDING_RELAY_ELEVATED_CONFIG_KEY,
    LOCAL_CONNECTOR_PRESSURE_REPORT_INTERVAL_MS_CONFIG_KEY,
    LOCAL_CONNECTOR_PUBLIC_BASE_URL_CONFIG_KEY,
    LOCAL_CONNECTOR_RELAY_CORRELATION_GRACE_SECONDS_CONFIG_KEY,
    LOCAL_CONNECTOR_RELAY_REQUEST_TIMEOUT_MS_CONFIG_KEY,
    LOCAL_CONNECTOR_REQUIRE_DEVICE_CONNECT_SIGNATURE_CONFIG_KEY,
    LOCAL_CONNECTOR_USER_SERVICE_BASE_URL_CONFIG_KEY,
    LOCAL_CONNECTOR_USER_SERVICE_REQUEST_TIMEOUT_MS_CONFIG_KEY,
    LOCAL_CONNECTOR_VALKEY_KEY_PREFIX_CONFIG_KEY, LOCAL_CONNECTOR_VALKEY_RECONNECT_MS_CONFIG_KEY,
    LOCAL_CONNECTOR_VALKEY_URL_CONFIG_KEY, MEMORY_ENGINE_AI_REQUEST_TIMEOUT_SECS_CONFIG_KEY,
    MEMORY_ENGINE_DATABASE_URL_CONFIG_KEY, MEMORY_ENGINE_HOST_CONFIG_KEY,
    MEMORY_ENGINE_PORT_CONFIG_KEY, MEMORY_ENGINE_RECORD_SYNC_LEASE_TIMEOUT_SECS_CONFIG_KEY,
    MEMORY_ENGINE_ROLLUP_LOCK_TIMEOUT_SECS_CONFIG_KEY,
    MEMORY_ENGINE_ROLLUP_OUTBOX_BATCH_SIZE_CONFIG_KEY,
    MEMORY_ENGINE_ROLLUP_OUTBOX_RECONCILE_MS_CONFIG_KEY,
    MEMORY_ENGINE_SUBJECT_MEMORY_LOCK_TIMEOUT_SECS_CONFIG_KEY,
    MEMORY_ENGINE_SUBJECT_MEMORY_OUTBOX_BATCH_SIZE_CONFIG_KEY,
    MEMORY_ENGINE_SUBJECT_MEMORY_OUTBOX_RECONCILE_MS_CONFIG_KEY,
    MEMORY_ENGINE_SUMMARY_OUTBOX_BATCH_SIZE_CONFIG_KEY,
    MEMORY_ENGINE_SUMMARY_OUTBOX_RECONCILE_MS_CONFIG_KEY,
    MEMORY_ENGINE_SUMMARY_RETRY_DELAY_MS_CONFIG_KEY,
    MEMORY_ENGINE_USER_SERVICE_BASE_URL_CONFIG_KEY,
    MEMORY_ENGINE_USER_SERVICE_REQUEST_TIMEOUT_MS_CONFIG_KEY,
    MEMORY_ENGINE_WORKER_ENABLED_CONFIG_KEY, MEMORY_ENGINE_WORKER_INTERVAL_SECS_CONFIG_KEY,
    MEMORY_ENGINE_WORKER_MAX_THREADS_PER_TICK_CONFIG_KEY,
    MEMORY_ENGINE_WORKER_RECONCILE_CONCURRENCY_CONFIG_KEY,
    MEMORY_ENGINE_WORKER_ROLLUP_CONCURRENCY_CONFIG_KEY,
    MEMORY_ENGINE_WORKER_SUBJECT_MEMORY_CONCURRENCY_CONFIG_KEY,
    MEMORY_ENGINE_WORKER_SUMMARY_CONCURRENCY_CONFIG_KEY,
    PLUGIN_MANAGEMENT_ARTIFACT_MAX_BYTES_CONFIG_KEY,
    PLUGIN_MANAGEMENT_ARTIFACT_PUBLIC_BASE_URL_CONFIG_KEY,
    PLUGIN_MANAGEMENT_ARTIFACT_STORAGE_DIR_CONFIG_KEY,
    PLUGIN_MANAGEMENT_CATALOG_CONSUMER_CONCURRENCY_CONFIG_KEY,
    PLUGIN_MANAGEMENT_CATALOG_MAX_BYTES_CONFIG_KEY,
    PLUGIN_MANAGEMENT_CATALOG_MAX_DELIVERY_ATTEMPTS_CONFIG_KEY,
    PLUGIN_MANAGEMENT_CATALOG_OUTBOX_BATCH_SIZE_CONFIG_KEY,
    PLUGIN_MANAGEMENT_CATALOG_OUTBOX_RECONCILE_MS_CONFIG_KEY,
    PLUGIN_MANAGEMENT_CATALOG_REQUEST_TIMEOUT_MS_CONFIG_KEY,
    PLUGIN_MANAGEMENT_CATALOG_RETRY_DELAY_MS_CONFIG_KEY,
    PLUGIN_MANAGEMENT_CATALOG_SYNC_ENABLED_CONFIG_KEY,
    PLUGIN_MANAGEMENT_CATALOG_SYNC_INTERVAL_SECONDS_CONFIG_KEY,
    PLUGIN_MANAGEMENT_CATALOG_SYNC_LOCK_TIMEOUT_SECONDS_CONFIG_KEY,
    PLUGIN_MANAGEMENT_CORS_ORIGINS_CONFIG_KEY, PLUGIN_MANAGEMENT_DATABASE_URL_CONFIG_KEY,
    PLUGIN_MANAGEMENT_HOST_CONFIG_KEY,
    PLUGIN_MANAGEMENT_LOCAL_CONNECTOR_CHECK_TTL_SECONDS_CONFIG_KEY,
    PLUGIN_MANAGEMENT_LOCAL_CONNECTOR_MAX_TOOL_SNAPSHOT_BYTES_CONFIG_KEY,
    PLUGIN_MANAGEMENT_PORT_CONFIG_KEY,
    PLUGIN_MANAGEMENT_PRESSURE_QUEUE_CRITICAL_MESSAGES_CONFIG_KEY,
    PLUGIN_MANAGEMENT_PRESSURE_QUEUE_ELEVATED_MESSAGES_CONFIG_KEY,
    PLUGIN_MANAGEMENT_PRESSURE_REPORT_INTERVAL_MS_CONFIG_KEY,
    PLUGIN_MANAGEMENT_SERVICE_USER_SERVICE_BASE_URL_CONFIG_KEY,
    PLUGIN_MANAGEMENT_SERVICE_USER_SERVICE_REQUEST_TIMEOUT_MS_CONFIG_KEY,
    USER_SERVICE_DOWNSTREAM_REQUEST_TIMEOUT_MS_CONFIG_KEY, USER_SERVICE_EMAIL_FROM_CONFIG_KEY,
    USER_SERVICE_EMAIL_FROM_NAME_CONFIG_KEY, USER_SERVICE_HARNESS_BASE_URL_CONFIG_KEY,
    USER_SERVICE_HARNESS_PROJECT_PAT_PREFIX_CONFIG_KEY,
    USER_SERVICE_HARNESS_PROVISIONING_ENABLED_CONFIG_KEY,
    USER_SERVICE_HARNESS_REQUEST_TIMEOUT_MS_CONFIG_KEY,
    USER_SERVICE_HARNESS_SPACE_PREFIX_CONFIG_KEY,
    USER_SERVICE_HARNESS_SYNTHETIC_EMAIL_DOMAIN_CONFIG_KEY, USER_SERVICE_JWT_ISSUER_CONFIG_KEY,
    USER_SERVICE_LOGIN_FAILURE_WINDOW_SECONDS_CONFIG_KEY,
    USER_SERVICE_LOGIN_LOCKOUT_SECONDS_CONFIG_KEY,
    USER_SERVICE_LOGIN_MAX_FAILED_ATTEMPTS_CONFIG_KEY,
    USER_SERVICE_REGISTER_CODE_HOURLY_LIMIT_CONFIG_KEY,
    USER_SERVICE_REGISTER_CODE_MAX_ATTEMPTS_CONFIG_KEY,
    USER_SERVICE_REGISTER_CODE_RESEND_SECONDS_CONFIG_KEY,
    USER_SERVICE_REGISTER_CODE_TTL_SECONDS_CONFIG_KEY, USER_SERVICE_SMTP_HOST_CONFIG_KEY,
    USER_SERVICE_SMTP_PASSWORD_CONFIG_KEY, USER_SERVICE_SMTP_PORT_CONFIG_KEY,
    USER_SERVICE_SMTP_USERNAME_CONFIG_KEY, USER_SERVICE_USER_ACCESS_TTL_SECONDS_CONFIG_KEY,
    USER_SERVICE_USER_AUDIENCE_CONFIG_KEY,
};
use chatos_agent::{
    LOCAL_TASK_EXECUTION_MAX_ITERATIONS_CONFIG_KEY,
    LOCAL_TASK_EXECUTION_PROMPT_CACHE_ENABLED_CONFIG_KEY,
    LOCAL_TASK_EXECUTION_PROMPT_CACHE_RETENTION_ENABLED_CONFIG_KEY,
    LOCAL_TASK_EXECUTION_REVIEW_MISSING_READ_FAILURES_CONFIG_KEY,
    LOCAL_TASK_EXECUTION_REVIEW_READ_ONLY_ITERATIONS_CONFIG_KEY,
    LOCAL_TASK_EXECUTION_REVIEW_REPEAT_INTERVAL_CONFIG_KEY,
};

#[test]
fn plugin_management_internal_urls_are_forced_to_https_without_inserting_draft_keys() {
    let definitions = builtin_definitions();
    let cases = [(
        SHARED_PLUGIN_MANAGEMENT_SERVICE_INTERNAL_URL_CONFIG_KEY,
        plugin_management_service_runtime_default_values(&definitions),
        ensure_plugin_management_runtime_values
            as fn(&mut BTreeMap<String, Value>, &BTreeMap<String, Value>) -> Vec<String>,
    )];

    for (key, defaults, ensure_values) in cases {
        let mut values = BTreeMap::from([(
            key.to_string(),
            json!("http://plugin-management-backend:39260"),
        )]);
        let changed_keys = ensure_values(&mut values, &defaults);
        assert!(changed_keys.contains(&key.to_string()));
        assert_eq!(values.get(key), defaults.get(key));

        let mut draft = BTreeMap::new();
        let fallback = defaults.get(key).expect("Plugin Management HTTPS default");
        assert!(!migrate_https_url_draft(&mut draft, key, fallback));
        assert!(!draft.contains_key(key));
    }
}

#[test]
fn local_connector_runtime_backfill_adds_all_service_defaults() {
    let definitions = builtin_definitions();
    let defaults = local_connector_service_runtime_default_values(&definitions);
    let mut values = BTreeMap::new();

    let changed_keys = ensure_local_connector_runtime_values(&mut values, &defaults);

    assert!(!changed_keys.is_empty());
    for key in defaults.keys() {
        assert!(
            values.contains_key(key),
            "missing Local Connector config key {key}"
        );
    }
    assert!(changed_keys.contains(&LOCAL_CONNECTOR_HOST_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&LOCAL_CONNECTOR_PORT_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&LOCAL_CONNECTOR_DATABASE_URL_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&LOCAL_CONNECTOR_USER_SERVICE_BASE_URL_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&LOCAL_CONNECTOR_PUBLIC_BASE_URL_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&LOCAL_CONNECTOR_REQUIRE_DEVICE_CONNECT_SIGNATURE_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_TOML_PATH_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_SIGNING_KEY_PATH_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_SIGNING_KEY_ID_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&LOCAL_CONNECTOR_CONTROLLED_NETWORK_POLICY_TTL_SECONDS_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&LOCAL_CONNECTOR_CONTROLLED_NETWORK_SIGNING_KEY_PATH_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&LOCAL_CONNECTOR_CONTROLLED_NETWORK_SIGNING_KEY_ID_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&LOCAL_CONNECTOR_RELAY_REQUEST_TIMEOUT_MS_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&LOCAL_CONNECTOR_VALKEY_URL_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&LOCAL_CONNECTOR_PRESSURE_PENDING_RELAY_ELEVATED_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&LOCAL_CONNECTOR_PRESSURE_PENDING_RELAY_CRITICAL_CONFIG_KEY.to_string()));
    assert!(
        changed_keys.contains(&LOCAL_CONNECTOR_PRESSURE_REPORT_INTERVAL_MS_CONFIG_KEY.to_string())
    );
    for key in [
        LOCAL_TASK_EXECUTION_MAX_ITERATIONS_CONFIG_KEY,
        LOCAL_TASK_EXECUTION_REVIEW_READ_ONLY_ITERATIONS_CONFIG_KEY,
        LOCAL_TASK_EXECUTION_REVIEW_MISSING_READ_FAILURES_CONFIG_KEY,
        LOCAL_TASK_EXECUTION_REVIEW_REPEAT_INTERVAL_CONFIG_KEY,
        LOCAL_TASK_EXECUTION_PROMPT_CACHE_ENABLED_CONFIG_KEY,
        LOCAL_TASK_EXECUTION_PROMPT_CACHE_RETENTION_ENABLED_CONFIG_KEY,
    ] {
        assert!(
            changed_keys.contains(&key.to_string()),
            "missing task execution config key {key}"
        );
    }
}

#[test]
fn local_connector_snapshot_exposes_runtime_environment_aliases() {
    let definitions = builtin_definitions();
    let values = BTreeMap::from([
        (
            LOCAL_CONNECTOR_HOST_CONFIG_KEY.to_string(),
            json!("127.0.0.1"),
        ),
        (LOCAL_CONNECTOR_PORT_CONFIG_KEY.to_string(), json!(39230)),
        (
            LOCAL_CONNECTOR_DATABASE_URL_CONFIG_KEY.to_string(),
            json!(
                "postgresql://local_connector_app:change_me@127.0.0.1:5433/local_connector_service"
            ),
        ),
        (
            LOCAL_CONNECTOR_USER_SERVICE_BASE_URL_CONFIG_KEY.to_string(),
            json!("http://127.0.0.1:39190"),
        ),
        (
            LOCAL_CONNECTOR_USER_SERVICE_REQUEST_TIMEOUT_MS_CONFIG_KEY.to_string(),
            json!(5_000),
        ),
        (
            LOCAL_CONNECTOR_PUBLIC_BASE_URL_CONFIG_KEY.to_string(),
            json!("https://connector.example.com"),
        ),
        (
            LOCAL_CONNECTOR_REQUIRE_DEVICE_CONNECT_SIGNATURE_CONFIG_KEY.to_string(),
            json!(true),
        ),
        (
            LOCAL_CONNECTOR_RELAY_REQUEST_TIMEOUT_MS_CONFIG_KEY.to_string(),
            json!(30_000),
        ),
        (
            LOCAL_CONNECTOR_DEVICE_CONNECT_SIGNATURE_MAX_SKEW_SECONDS_CONFIG_KEY.to_string(),
            json!(300),
        ),
        (
            LOCAL_CONNECTOR_ACTIVE_SESSION_LEASE_TTL_SECONDS_CONFIG_KEY.to_string(),
            json!(90),
        ),
        (
            LOCAL_CONNECTOR_VALKEY_URL_CONFIG_KEY.to_string(),
            json!("redis://:change_me_valkey_password@127.0.0.1:6379/0"),
        ),
        (
            LOCAL_CONNECTOR_VALKEY_KEY_PREFIX_CONFIG_KEY.to_string(),
            json!("chatos:local-connector"),
        ),
        (
            LOCAL_CONNECTOR_DEVICE_PRESENCE_TTL_SECONDS_CONFIG_KEY.to_string(),
            json!(120),
        ),
        (
            LOCAL_CONNECTOR_VALKEY_RECONNECT_MS_CONFIG_KEY.to_string(),
            json!(2_000),
        ),
        (
            LOCAL_CONNECTOR_RELAY_CORRELATION_GRACE_SECONDS_CONFIG_KEY.to_string(),
            json!(30),
        ),
        (
            LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_BUNDLE_TTL_SECONDS_CONFIG_KEY.to_string(),
            json!(24 * 60 * 60),
        ),
        (
            LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_TOML_PATH_CONFIG_KEY.to_string(),
            json!("/etc/chatos/managed-requirements.toml"),
        ),
        (
            LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_SIGNING_KEY_PATH_CONFIG_KEY.to_string(),
            json!("/etc/chatos/managed-requirements-signing-key.pem"),
        ),
        (
            LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_SIGNING_KEY_ID_CONFIG_KEY.to_string(),
            json!("managed-req-key-1"),
        ),
        (
            LOCAL_CONNECTOR_CONTROLLED_NETWORK_POLICY_TTL_SECONDS_CONFIG_KEY.to_string(),
            json!(300),
        ),
        (
            LOCAL_CONNECTOR_CONTROLLED_NETWORK_SIGNING_KEY_PATH_CONFIG_KEY.to_string(),
            json!("/etc/chatos/controlled-network-signing-key.pk8"),
        ),
        (
            LOCAL_CONNECTOR_CONTROLLED_NETWORK_SIGNING_KEY_ID_CONFIG_KEY.to_string(),
            json!("controlled-network-key-1"),
        ),
    ]);

    let snapshot = build_snapshot("local", "local-connector-service", 1, &definitions, &values)
        .expect("Local Connector runtime snapshot");

    assert_eq!(
        snapshot.env.get("LOCAL_CONNECTOR_SERVICE_HOST"),
        Some(&"127.0.0.1".to_string())
    );
    assert_eq!(
        snapshot.env.get("LOCAL_CONNECTOR_SERVICE_PORT"),
        Some(&"39230".to_string())
    );
    assert_eq!(
        snapshot.env.get("LOCAL_CONNECTOR_DATABASE_URL"),
        Some(
            &"postgresql://local_connector_app:change_me@127.0.0.1:5433/local_connector_service"
                .to_string()
        )
    );
    assert_eq!(
        snapshot.env.get("LOCAL_CONNECTOR_USER_SERVICE_BASE_URL"),
        Some(&"http://127.0.0.1:39190".to_string())
    );
    assert_eq!(
        snapshot.env.get("LOCAL_CONNECTOR_PUBLIC_BASE_URL"),
        Some(&"https://connector.example.com".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("LOCAL_CONNECTOR_REQUIRE_DEVICE_CONNECT_SIGNATURE"),
        Some(&"true".to_string())
    );
    assert_eq!(
        snapshot.env.get("LOCAL_CONNECTOR_RELAY_REQUEST_TIMEOUT_MS"),
        Some(&"30000".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("LOCAL_CONNECTOR_DEVICE_SIGNATURE_MAX_SKEW_SECONDS"),
        Some(&"300".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("LOCAL_CONNECTOR_ACTIVE_SESSION_LEASE_TTL_SECONDS"),
        Some(&"90".to_string())
    );
    assert_eq!(
        snapshot.env.get("LOCAL_CONNECTOR_VALKEY_URL"),
        Some(&"redis://:change_me_valkey_password@127.0.0.1:6379/0".to_string())
    );
    assert_eq!(
        snapshot.env.get("LOCAL_CONNECTOR_VALKEY_KEY_PREFIX"),
        Some(&"chatos:local-connector".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("LOCAL_CONNECTOR_DEVICE_PRESENCE_TTL_SECONDS"),
        Some(&"120".to_string())
    );
    assert_eq!(
        snapshot.env.get("LOCAL_CONNECTOR_VALKEY_RECONNECT_MS"),
        Some(&"2000".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("LOCAL_CONNECTOR_RELAY_CORRELATION_GRACE_SECONDS"),
        Some(&"30".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_BUNDLE_TTL_SECONDS"),
        Some(&(24 * 60 * 60).to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_TOML_PATH"),
        Some(&"/etc/chatos/managed-requirements.toml".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_SIGNING_KEY_PATH"),
        Some(&"/etc/chatos/managed-requirements-signing-key.pem".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("LOCAL_CONNECTOR_MANAGED_REQUIREMENTS_SIGNING_KEY_ID"),
        Some(&"managed-req-key-1".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("LOCAL_CONNECTOR_CONTROLLED_NETWORK_POLICY_TTL_SECONDS"),
        Some(&"300".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("LOCAL_CONNECTOR_CONTROLLED_NETWORK_SIGNING_KEY_PATH"),
        Some(&"/etc/chatos/controlled-network-signing-key.pk8".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("LOCAL_CONNECTOR_CONTROLLED_NETWORK_SIGNING_KEY_ID"),
        Some(&"controlled-network-key-1".to_string())
    );
}

mod memory_and_pressure;
mod plugins;
mod user_service;
