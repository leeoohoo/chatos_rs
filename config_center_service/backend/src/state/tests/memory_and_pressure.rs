// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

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
    let mut snapshot = build_snapshot("local", "local-connector-service", 1, &definitions, &values)
        .expect("base snapshot");
    let original_etag = snapshot.etag();

    overlay_pressure_state(
        &mut snapshot,
        &PlatformPressureStateRecord {
            id: "local".to_string(),
            environment: "local".to_string(),
            level: PlatformPressureLevel::Critical,
            contributors: vec!["local-connector-service:one".to_string()],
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
