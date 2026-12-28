// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[test]
fn catalog_only_contains_public_policies() {
    use chatos_service_runtime::config_sources::{MOVED_KEYS, POLICIES};
    let definitions = builtin_definitions();
    assert_eq!(definitions.len(), POLICIES.len());
    for (service, expected) in [
        (None, 9),
        (Some("local-connector-service"), 9),
        (Some("user-service"), 12),
        (Some("plugin-management-service"), 4),
    ] {
        assert_eq!(
            definitions
                .iter()
                .filter(|d| d.service_name.as_deref() == service)
                .count(),
            expected
        );
    }
    let mut keys = std::collections::BTreeSet::new();
    for definition in &definitions {
        assert!(keys.insert(&definition.key));
        assert_eq!(definition.sensitivity, "public");
        assert!(!MOVED_KEYS.contains(definition.key.as_str()));
        assert!(POLICIES.contains_key(definition.key.as_str()));
    }
    assert_eq!(
        keys.iter()
            .filter(|k| k.starts_with("user_service.wechat_mini_program."))
            .count(),
        3
    );
}

#[test]
fn catalog_does_not_reintroduce_retired_configuration() {
    let definitions = builtin_definitions();
    let retired = RETIRED_CONFIG_KEYS
        .iter()
        .copied()
        .collect::<std::collections::BTreeSet<_>>();
    assert_eq!(retired.len(), RETIRED_CONFIG_KEYS.len());
    assert!(definitions
        .iter()
        .all(|definition| !retired.contains(definition.key.as_str())
            && RETIRED_CONFIG_KEY_PREFIXES
                .iter()
                .all(|prefix| !definition.key.starts_with(prefix))
            && !definition
                .service_name
                .as_deref()
                .is_some_and(|service| RETIRED_CONFIG_SERVICES.contains(&service))));
    assert!(definitions.iter().all(|definition| {
        !definition.key.starts_with("chatos.")
            && definition.service_name.as_deref() != Some("chatos-backend")
    }));
    for retired_mongo_key in [
        "memory_engine.runtime.mongodb_uri",
        "project_service.runtime.database_url",
    ] {
        assert!(retired.contains(retired_mongo_key));
    }
}

#[test]
fn catalog_exposes_native_agent_runtime_policy() {
    let definitions = builtin_definitions();
    for (key, expected_default, expected_min, expected_max) in [
        (
            AGENT_MAX_REQUEST_RETRIES_CONFIG_KEY,
            json!(DEFAULT_AGENT_MAX_REQUEST_RETRIES),
            0,
            10,
        ),
        (
            AGENT_REQUEST_TIMEOUT_SECONDS_CONFIG_KEY,
            json!(DEFAULT_AGENT_REQUEST_TIMEOUT_SECONDS),
            5,
            1_800,
        ),
        (
            AGENT_RUN_TIMEOUT_SECONDS_CONFIG_KEY,
            json!(DEFAULT_AGENT_RUN_TIMEOUT_SECONDS),
            10,
            86_400,
        ),
        (
            AGENT_MAX_NO_PROGRESS_ROUNDS_CONFIG_KEY,
            json!(DEFAULT_AGENT_MAX_NO_PROGRESS_ROUNDS),
            1,
            100,
        ),
    ] {
        let definition = definitions
            .iter()
            .find(|definition| definition.key == key)
            .unwrap_or_else(|| panic!("missing managed definition {key}"));
        assert_eq!(definition.scope, "shared");
        assert_eq!(definition.service_name, None);
        assert_eq!(definition.default_value, expected_default);
        assert_eq!(definition.min, Some(expected_min));
        assert_eq!(definition.max, Some(expected_max));
        assert_eq!(definition.reload_mode, "next_run");
    }
}

#[test]
fn catalog_exposes_only_the_local_task_iteration_limit() {
    let definitions = builtin_definitions();
    let local_tasks = definitions
        .iter()
        .filter(|definition| definition.key.starts_with("local_agent.task_execution."))
        .collect::<Vec<_>>();
    assert_eq!(local_tasks.len(), 1);
    let definition = local_tasks[0];
    assert_eq!(
        definition.key,
        LOCAL_TASK_EXECUTION_MAX_ITERATIONS_CONFIG_KEY
    );
    assert_eq!(definition.scope, "shared");
    assert_eq!(definition.service_name, None);
    assert_eq!(
        definition.default_value,
        json!(DEFAULT_LOCAL_TASK_EXECUTION_MAX_ITERATIONS)
    );
    assert_eq!(definition.reload_mode, "next_run");
    assert!(definition.env_aliases.is_empty());
}

#[test]
fn memory_generation_has_no_independent_numeric_policy_defaults() {
    assert!(builtin_definitions()
        .iter()
        .all(|definition| !definition.key.starts_with("memory_engine.policy.")));
    assert!(RETIRED_CONFIG_KEY_PREFIXES.contains(&"memory_engine."));
    assert!(RETIRED_CONFIG_SERVICES.contains(&"memory-engine"));
}

#[test]
fn model_budgets_have_no_builtin_numeric_fallback() {
    use chatos_service_runtime::model_capability::{
        ACTIVE_MODEL_CAPABILITY_CONFIG_KEY, MODEL_CAPABILITIES_CONFIG_KEY,
    };
    let definitions = builtin_definitions();
    let catalog = definitions
        .iter()
        .find(|definition| definition.key == MODEL_CAPABILITIES_CONFIG_KEY)
        .unwrap();
    assert_eq!(catalog.scope, "shared");
    assert_eq!(catalog.default_value, json!({}));
    let active = definitions
        .iter()
        .find(|definition| definition.key == ACTIVE_MODEL_CAPABILITY_CONFIG_KEY)
        .unwrap();
    assert_eq!(active.default_value, json!(""));
    assert!(definitions
        .iter()
        .all(|definition| !definition.key.starts_with("memory_engine.policy.")));
    for key in [
        "agent.runtime.context_window_tokens",
        "agent.runtime.output_reserve_tokens",
        "memory_engine.compose.model_capabilities",
    ] {
        assert!(!definitions.iter().any(|definition| definition.key == key));
        assert!(RETIRED_CONFIG_KEYS.contains(&key));
    }
}
