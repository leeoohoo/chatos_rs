// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[test]
fn memory_engine_runtime_backfill_adds_all_service_defaults() {
    let definitions = builtin_definitions();
    let defaults = memory_engine_runtime_default_values(&definitions);
    let mut values = BTreeMap::new();

    let changed_keys = ensure_memory_engine_runtime_values(&mut values, &defaults);

    assert_eq!(defaults.len(), MEMORY_ENGINE_RUNTIME_CONFIG_KEYS.len());
    assert_eq!(
        values.get(MEMORY_ENGINE_HOST_CONFIG_KEY),
        Some(&json!("0.0.0.0"))
    );
    assert_eq!(
        values.get(MEMORY_ENGINE_PORT_CONFIG_KEY),
        Some(&json!(7081))
    );
    assert_eq!(
        values.get(MEMORY_ENGINE_INTERNAL_MTLS_PORT_CONFIG_KEY),
        Some(&json!(7083))
    );
    assert_eq!(
        values.get(MEMORY_ENGINE_DATABASE_URL_CONFIG_KEY),
        Some(&json!(
            "postgresql://memory_engine_app:change_me@127.0.0.1:5433/memory_engine"
        ))
    );
    assert_eq!(
        values.get(MEMORY_ENGINE_USER_SERVICE_BASE_URL_CONFIG_KEY),
        Some(&json!("http://127.0.0.1:39190"))
    );
    assert_eq!(
        values.get(MEMORY_ENGINE_USER_SERVICE_INTERNAL_BASE_URL_CONFIG_KEY),
        Some(&json!("https://user-service-backend:39192"))
    );
    assert_eq!(
        values.get(MEMORY_ENGINE_USER_SERVICE_REQUEST_TIMEOUT_MS_CONFIG_KEY),
        Some(&json!(5_000))
    );
    assert_eq!(
        values.get(MEMORY_ENGINE_AI_REQUEST_TIMEOUT_SECS_CONFIG_KEY),
        Some(&json!(60))
    );
    assert_eq!(
        values.get(MEMORY_ENGINE_WORKER_ENABLED_CONFIG_KEY),
        Some(&json!(true))
    );
    assert_eq!(
        values.get(MEMORY_ENGINE_WORKER_PRESSURE_SUMMARY_CONCURRENCY_CONFIG_KEY),
        Some(&json!(1))
    );
    assert_eq!(
        values.get(MEMORY_ENGINE_WORKER_PRESSURE_REFRESH_INTERVAL_MS_CONFIG_KEY),
        Some(&json!(5_000))
    );
    assert_eq!(
        values.get(MEMORY_ENGINE_PRESSURE_QUEUE_ELEVATED_MESSAGES_CONFIG_KEY),
        Some(&json!(100))
    );
    assert_eq!(
        values.get(MEMORY_ENGINE_PRESSURE_QUEUE_CRITICAL_MESSAGES_CONFIG_KEY),
        Some(&json!(1_000))
    );
    assert!(changed_keys.contains(&MEMORY_ENGINE_HOST_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&MEMORY_ENGINE_PORT_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&MEMORY_ENGINE_INTERNAL_MTLS_PORT_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&MEMORY_ENGINE_DATABASE_URL_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&MEMORY_ENGINE_USER_SERVICE_BASE_URL_CONFIG_KEY.to_string()));
    assert!(
        changed_keys.contains(&MEMORY_ENGINE_USER_SERVICE_INTERNAL_BASE_URL_CONFIG_KEY.to_string())
    );
    assert!(changed_keys
        .contains(&MEMORY_ENGINE_USER_SERVICE_REQUEST_TIMEOUT_MS_CONFIG_KEY.to_string()));
    assert!(
        changed_keys.contains(&MEMORY_ENGINE_WORKER_RECONCILE_CONCURRENCY_CONFIG_KEY.to_string())
    );
}

#[test]
fn platform_pressure_backfill_adds_the_shared_authoritative_state() {
    let definitions = builtin_definitions();
    let defaults = platform_pressure_default_values(&definitions);
    let mut values = BTreeMap::new();

    let changed_keys = ensure_platform_pressure_values(&mut values, &defaults);

    assert_eq!(defaults.len(), PLATFORM_PRESSURE_CONFIG_KEYS.len());
    assert_eq!(
        values.get(PLATFORM_PRESSURE_LEVEL_CONFIG_KEY),
        Some(&json!("normal"))
    );
    assert_eq!(
        values.get(PLATFORM_PRESSURE_CONTROLLER_ENABLED_CONFIG_KEY),
        Some(&json!(true))
    );
    assert_eq!(changed_keys.len(), PLATFORM_PRESSURE_CONFIG_KEYS.len());
    assert!(changed_keys.contains(&PLATFORM_PRESSURE_LEVEL_CONFIG_KEY.to_string()));

    let snapshot = build_snapshot("local", "official-website", 1, &definitions, &values)
        .expect("shared pressure snapshot");
    assert_eq!(
        snapshot.values.get(PLATFORM_PRESSURE_LEVEL_CONFIG_KEY),
        Some(&json!("normal"))
    );
}

#[test]
fn runtime_pressure_state_overlays_snapshots_and_changes_their_etag() {
    let definitions = builtin_definitions();
    let values = platform_pressure_default_values(&definitions);
    let mut snapshot =
        build_snapshot("local", "memory-engine", 1, &definitions, &values).expect("base snapshot");
    let original_etag = snapshot.etag();

    overlay_pressure_state(
        &mut snapshot,
        &PlatformPressureStateRecord {
            id: "local".to_string(),
            environment: "local".to_string(),
            level: PlatformPressureLevel::Critical,
            contributors: vec!["memory-engine:one".to_string()],
            reason: "test".to_string(),
            updated_at: Utc::now().to_rfc3339(),
        },
    )
    .expect("pressure overlay");

    assert_eq!(
        snapshot.values.get(PLATFORM_PRESSURE_LEVEL_CONFIG_KEY),
        Some(&json!("critical"))
    );
    assert_ne!(snapshot.etag(), original_etag);
}

#[test]
fn memory_engine_snapshot_exposes_runtime_environment_aliases() {
    let definitions = builtin_definitions();
    let values = BTreeMap::from([
        (MEMORY_ENGINE_HOST_CONFIG_KEY.to_string(), json!("0.0.0.0")),
        (MEMORY_ENGINE_PORT_CONFIG_KEY.to_string(), json!(7081)),
        (
            MEMORY_ENGINE_INTERNAL_MTLS_PORT_CONFIG_KEY.to_string(),
            json!(7083),
        ),
        (
            MEMORY_ENGINE_DATABASE_URL_CONFIG_KEY.to_string(),
            json!("postgresql://memory_engine_app:change_me@127.0.0.1:5433/memory_engine"),
        ),
        (
            MEMORY_ENGINE_USER_SERVICE_BASE_URL_CONFIG_KEY.to_string(),
            json!("http://127.0.0.1:39190"),
        ),
        (
            MEMORY_ENGINE_USER_SERVICE_INTERNAL_BASE_URL_CONFIG_KEY.to_string(),
            json!("https://user-service-backend:39192"),
        ),
        (
            MEMORY_ENGINE_USER_SERVICE_REQUEST_TIMEOUT_MS_CONFIG_KEY.to_string(),
            json!(5_000),
        ),
        (
            MEMORY_ENGINE_AI_REQUEST_TIMEOUT_SECS_CONFIG_KEY.to_string(),
            json!(60),
        ),
        (
            MEMORY_ENGINE_WORKER_ENABLED_CONFIG_KEY.to_string(),
            json!(true),
        ),
        (
            MEMORY_ENGINE_WORKER_INTERVAL_SECS_CONFIG_KEY.to_string(),
            json!(30),
        ),
        (
            MEMORY_ENGINE_WORKER_MAX_THREADS_PER_TICK_CONFIG_KEY.to_string(),
            json!(10),
        ),
        (
            MEMORY_ENGINE_WORKER_SUMMARY_CONCURRENCY_CONFIG_KEY.to_string(),
            json!(4),
        ),
        (
            MEMORY_ENGINE_WORKER_ROLLUP_CONCURRENCY_CONFIG_KEY.to_string(),
            json!(3),
        ),
        (
            MEMORY_ENGINE_WORKER_SUBJECT_MEMORY_CONCURRENCY_CONFIG_KEY.to_string(),
            json!(2),
        ),
        (
            MEMORY_ENGINE_WORKER_RECONCILE_CONCURRENCY_CONFIG_KEY.to_string(),
            json!(2),
        ),
        (
            MEMORY_ENGINE_SUMMARY_RETRY_DELAY_MS_CONFIG_KEY.to_string(),
            json!(5_000),
        ),
        (
            MEMORY_ENGINE_SUMMARY_OUTBOX_RECONCILE_MS_CONFIG_KEY.to_string(),
            json!(5_000),
        ),
        (
            MEMORY_ENGINE_SUMMARY_OUTBOX_BATCH_SIZE_CONFIG_KEY.to_string(),
            json!(100),
        ),
        (
            MEMORY_ENGINE_ROLLUP_OUTBOX_RECONCILE_MS_CONFIG_KEY.to_string(),
            json!(30_000),
        ),
        (
            MEMORY_ENGINE_ROLLUP_OUTBOX_BATCH_SIZE_CONFIG_KEY.to_string(),
            json!(100),
        ),
        (
            MEMORY_ENGINE_SUBJECT_MEMORY_OUTBOX_RECONCILE_MS_CONFIG_KEY.to_string(),
            json!(30_000),
        ),
        (
            MEMORY_ENGINE_SUBJECT_MEMORY_OUTBOX_BATCH_SIZE_CONFIG_KEY.to_string(),
            json!(100),
        ),
        (
            MEMORY_ENGINE_SUBJECT_MEMORY_LOCK_TIMEOUT_SECS_CONFIG_KEY.to_string(),
            json!(300),
        ),
        (
            MEMORY_ENGINE_RECORD_SYNC_LEASE_TIMEOUT_SECS_CONFIG_KEY.to_string(),
            json!(300),
        ),
        (
            MEMORY_ENGINE_ROLLUP_LOCK_TIMEOUT_SECS_CONFIG_KEY.to_string(),
            json!(300),
        ),
    ]);

    let snapshot = build_snapshot("local", "memory-engine", 1, &definitions, &values)
        .expect("Memory Engine runtime snapshot");

    assert_eq!(
        snapshot.env.get("MEMORY_ENGINE_HOST"),
        Some(&"0.0.0.0".to_string())
    );
    assert_eq!(
        snapshot.env.get("MEMORY_ENGINE_PORT"),
        Some(&"7081".to_string())
    );
    assert_eq!(
        snapshot.env.get("MEMORY_ENGINE_DATABASE_URL"),
        Some(&"postgresql://memory_engine_app:change_me@127.0.0.1:5433/memory_engine".to_string())
    );
    assert_eq!(
        snapshot.env.get("MEMORY_ENGINE_USER_SERVICE_BASE_URL"),
        Some(&"http://127.0.0.1:39190".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("MEMORY_ENGINE_USER_SERVICE_INTERNAL_BASE_URL"),
        Some(&"https://user-service-backend:39192".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("MEMORY_ENGINE_USER_SERVICE_REQUEST_TIMEOUT_MS"),
        Some(&"5000".to_string())
    );
    assert_eq!(
        snapshot.env.get("MEMORY_ENGINE_AI_TIMEOUT_SECS"),
        Some(&"60".to_string())
    );
    assert_eq!(
        snapshot.env.get("MEMORY_ENGINE_WORKER_ENABLED"),
        Some(&"true".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("MEMORY_ENGINE_WORKER_RECONCILE_CONCURRENCY"),
        Some(&"2".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("MEMORY_ENGINE_RECORD_SYNC_LEASE_TIMEOUT_SECS"),
        Some(&"300".to_string())
    );
}
