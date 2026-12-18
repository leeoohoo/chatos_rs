// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[test]
fn plugin_management_runtime_backfill_adds_all_service_defaults() {
    let definitions = builtin_definitions();
    let defaults = plugin_management_service_runtime_default_values(&definitions);
    let mut values = BTreeMap::new();

    let changed_keys = ensure_plugin_management_runtime_values(&mut values, &defaults);

    assert!(!changed_keys.is_empty());
    for key in defaults.keys() {
        assert!(
            values.contains_key(key),
            "missing Plugin Management config key {key}"
        );
    }
    assert!(changed_keys.contains(&PLUGIN_MANAGEMENT_HOST_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&PLUGIN_MANAGEMENT_PORT_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&PLUGIN_MANAGEMENT_DATABASE_URL_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&PLUGIN_MANAGEMENT_SERVICE_USER_SERVICE_BASE_URL_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&PLUGIN_MANAGEMENT_CORS_ORIGINS_CONFIG_KEY.to_string()));
    assert!(
        changed_keys.contains(&PLUGIN_MANAGEMENT_CATALOG_REQUEST_TIMEOUT_MS_CONFIG_KEY.to_string())
    );
    assert!(changed_keys
        .contains(&PLUGIN_MANAGEMENT_CATALOG_OUTBOX_RECONCILE_MS_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&PLUGIN_MANAGEMENT_PRESSURE_QUEUE_ELEVATED_MESSAGES_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&PLUGIN_MANAGEMENT_PRESSURE_QUEUE_CRITICAL_MESSAGES_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&PLUGIN_MANAGEMENT_PRESSURE_REPORT_INTERVAL_MS_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&PLUGIN_MANAGEMENT_SUPER_ADMIN_PASSWORD_CONFIG_KEY.to_string()));
}

#[test]
fn plugin_management_runtime_backfill_projects_shared_values_to_other_services() {
    let definitions = builtin_definitions();
    let defaults = plugin_management_service_runtime_default_values(&definitions);
    let snapshot_defaults =
        plugin_management_snapshot_default_values(&defaults, "official-website");
    let mut values = BTreeMap::new();

    let changed_keys = ensure_plugin_management_runtime_values(&mut values, &snapshot_defaults);
    let env = compatibility_env(&definitions, &values, |definition| {
        definition.scope == "shared"
            || definition.service_name.as_deref() == Some("official-website")
    });

    assert_eq!(changed_keys.len(), 3);
    assert_eq!(
        env.get("PLUGIN_MANAGEMENT_SERVICE_URL"),
        Some(&"http://127.0.0.1:39260".to_string())
    );
    assert_eq!(
        env.get("PLUGIN_MANAGEMENT_SERVICE_INTERNAL_URL"),
        Some(&"https://plugin-management-backend:39262".to_string())
    );
    assert_eq!(
        env.get("PLUGIN_MANAGEMENT_REQUEST_TIMEOUT_MS"),
        Some(&"5000".to_string())
    );
    assert!(!env.contains_key("PLUGIN_MANAGEMENT_INTERNAL_API_SECRET"));
}

#[test]
fn plugin_management_snapshot_exposes_runtime_environment_aliases() {
    let definitions = builtin_definitions();
    let values = BTreeMap::from([
        (
            "plugin_management.security.internal_api_secret".to_string(),
            json!("retired-global-secret-must-not-be-projected"),
        ),
        (
            PLUGIN_MANAGEMENT_HOST_CONFIG_KEY.to_string(),
            json!("127.0.0.1"),
        ),
        (PLUGIN_MANAGEMENT_PORT_CONFIG_KEY.to_string(), json!(39260)),
        (
            PLUGIN_MANAGEMENT_DATABASE_URL_CONFIG_KEY.to_string(),
            json!(
                "postgresql://plugin_management_app:change_me@127.0.0.1:5433/plugin_management_service"
            ),
        ),
        (
            PLUGIN_MANAGEMENT_SERVICE_USER_SERVICE_BASE_URL_CONFIG_KEY.to_string(),
            json!("http://127.0.0.1:39190"),
        ),
        (
            PLUGIN_MANAGEMENT_SERVICE_USER_SERVICE_REQUEST_TIMEOUT_MS_CONFIG_KEY.to_string(),
            json!(5_000),
        ),
        (
            PLUGIN_MANAGEMENT_CORS_ORIGINS_CONFIG_KEY.to_string(),
            json!("http://127.0.0.1:39261,http://localhost:39261"),
        ),
        (
            PLUGIN_MANAGEMENT_LOCAL_CONNECTOR_CHECK_TTL_SECONDS_CONFIG_KEY.to_string(),
            json!(60),
        ),
        (
            PLUGIN_MANAGEMENT_LOCAL_CONNECTOR_MAX_TOOL_SNAPSHOT_BYTES_CONFIG_KEY.to_string(),
            json!(512 * 1024),
        ),
        (
            PLUGIN_MANAGEMENT_CATALOG_SYNC_ENABLED_CONFIG_KEY.to_string(),
            json!(true),
        ),
        (
            PLUGIN_MANAGEMENT_CATALOG_SYNC_INTERVAL_SECONDS_CONFIG_KEY.to_string(),
            json!(15 * 60),
        ),
        (
            PLUGIN_MANAGEMENT_CATALOG_MAX_DELIVERY_ATTEMPTS_CONFIG_KEY.to_string(),
            json!(5),
        ),
        (
            PLUGIN_MANAGEMENT_CATALOG_RETRY_DELAY_MS_CONFIG_KEY.to_string(),
            json!(30_000),
        ),
        (
            PLUGIN_MANAGEMENT_CATALOG_CONSUMER_CONCURRENCY_CONFIG_KEY.to_string(),
            json!(2),
        ),
        (
            PLUGIN_MANAGEMENT_CATALOG_OUTBOX_RECONCILE_MS_CONFIG_KEY.to_string(),
            json!(60_000),
        ),
        (
            PLUGIN_MANAGEMENT_CATALOG_OUTBOX_BATCH_SIZE_CONFIG_KEY.to_string(),
            json!(100),
        ),
        (
            PLUGIN_MANAGEMENT_CATALOG_SYNC_LOCK_TIMEOUT_SECONDS_CONFIG_KEY.to_string(),
            json!(3_600),
        ),
        (
            PLUGIN_MANAGEMENT_CATALOG_REQUEST_TIMEOUT_MS_CONFIG_KEY.to_string(),
            json!(30_000),
        ),
        (
            PLUGIN_MANAGEMENT_CATALOG_MAX_BYTES_CONFIG_KEY.to_string(),
            json!(8 * 1024 * 1024),
        ),
        (
            PLUGIN_MANAGEMENT_ARTIFACT_STORAGE_DIR_CONFIG_KEY.to_string(),
            json!(".chatos/plugin-artifacts"),
        ),
        (
            PLUGIN_MANAGEMENT_ARTIFACT_PUBLIC_BASE_URL_CONFIG_KEY.to_string(),
            json!("https://plugin.jgoool.com"),
        ),
        (
            PLUGIN_MANAGEMENT_ARTIFACT_MAX_BYTES_CONFIG_KEY.to_string(),
            json!(128 * 1024 * 1024),
        ),
        (
            PLUGIN_MANAGEMENT_SUPER_ADMIN_USERNAME_CONFIG_KEY.to_string(),
            json!("admin"),
        ),
        (
            PLUGIN_MANAGEMENT_SUPER_ADMIN_PASSWORD_CONFIG_KEY.to_string(),
            json!("admin123456"),
        ),
        (
            PLUGIN_MANAGEMENT_SEED_SYSTEM_RESOURCES_CONFIG_KEY.to_string(),
            json!(true),
        ),
    ]);

    let snapshot = build_snapshot(
        "local",
        "plugin-management-service",
        1,
        &definitions,
        &values,
    )
    .expect("Plugin Management runtime snapshot");

    assert!(!snapshot
        .env
        .contains_key("PLUGIN_MANAGEMENT_INTERNAL_API_SECRET"));
    assert_eq!(
        snapshot.env.get("PLUGIN_MANAGEMENT_SERVICE_HOST"),
        Some(&"127.0.0.1".to_string())
    );
    assert_eq!(
        snapshot.env.get("PLUGIN_MANAGEMENT_SERVICE_PORT"),
        Some(&"39260".to_string())
    );
    assert_eq!(
        snapshot.env.get("PLUGIN_MANAGEMENT_SERVICE_DATABASE_URL"),
        Some(
            &"postgresql://plugin_management_app:change_me@127.0.0.1:5433/plugin_management_service"
                .to_string()
        )
    );
    assert_eq!(
        snapshot
            .env
            .get("PLUGIN_MANAGEMENT_SERVICE_USER_SERVICE_BASE_URL"),
        Some(&"http://127.0.0.1:39190".to_string())
    );
    assert_eq!(
        snapshot.env.get("PLUGIN_MANAGEMENT_CORS_ORIGINS"),
        Some(&"http://127.0.0.1:39261,http://localhost:39261".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("PLUGIN_MANAGEMENT_CATALOG_REQUEST_TIMEOUT_MS"),
        Some(&"30000".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("PLUGIN_MANAGEMENT_CATALOG_OUTBOX_RECONCILE_MS"),
        Some(&"60000".to_string())
    );
    assert_eq!(
        snapshot.env.get("PLUGIN_MANAGEMENT_CATALOG_MAX_BYTES"),
        Some(&(8 * 1024 * 1024).to_string())
    );
    assert_eq!(
        snapshot.env.get("PLUGIN_MANAGEMENT_ARTIFACT_STORAGE_DIR"),
        Some(&".chatos/plugin-artifacts".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("PLUGIN_MANAGEMENT_ARTIFACT_PUBLIC_BASE_URL"),
        Some(&"https://plugin.jgoool.com".to_string())
    );
    assert_eq!(
        snapshot.env.get("PLUGIN_MANAGEMENT_ARTIFACT_MAX_BYTES"),
        Some(&(128 * 1024 * 1024).to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("PLUGIN_MANAGEMENT_SERVICE_SUPER_ADMIN_USERNAME"),
        Some(&"admin".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("PLUGIN_MANAGEMENT_SERVICE_SEED_SYSTEM_RESOURCES"),
        Some(&"true".to_string())
    );
}
