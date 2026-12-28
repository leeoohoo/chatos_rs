// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::releases::overlay_pressure_state;
use super::support::*;

use super::*;

use chatos_agent::LOCAL_TASK_EXECUTION_MAX_ITERATIONS_CONFIG_KEY;

#[test]
fn retired_configuration_keys_are_removed_without_matching_active_policy() {
    for key in [
        "local_agent.task_execution.review_checkpoint.read_only_iterations",
        "local_agent.task_execution.review_checkpoint.missing_read_failures",
        "local_agent.task_execution.review_checkpoint.repeat_interval_iterations",
        "local_agent.task_execution.prompt_cache.enabled",
        "local_agent.task_execution.prompt_cache.retention_enabled",
        "plugin_management.local_connector.check_ttl_seconds",
        "plugin_management.local_connector.max_tool_snapshot_bytes",
        "local_connector.relay.plugin_hook_request_timeout_ms",
        "local_connector.runtime.internal_mtls_port",
        "local_connector.security.chatos_internal_api_secret",
        "local_connector.security.require_signed_internal_requests",
        "user_service.downstream.memory_engine_internal_api_secret",
        "plugin_management.downstream.memory_engine_internal_api_secret",
        "memory_engine.worker.enabled",
        "memory_engine.postgres.pool.max_connections",
        "memory_engine.security.runtime_context_assertion_keys",
        "configuration_center.downstream.memory_engine_base_url",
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
        LOCAL_TASK_EXECUTION_MAX_ITERATIONS_CONFIG_KEY,
        "local_agent.task_execution.prompt_cache.custom",
        "plugin_management.local_connector.custom",
        "developer.task_runner_notes",
    ] {
        assert!(!is_retired_config_key(key), "active key was retired: {key}");
    }
}

#[test]
fn mixed_revision_only_projects_the_target_services_policies() {
    let mut definitions = builtin_definitions();
    let mut custom = definitions[0].clone();
    custom.key = "developer.test".into();
    custom.scope = "shared".into();
    custom.env_aliases = vec!["USER_SERVICE_JWT_SECRET".into()];
    definitions.push(custom);
    let values = BTreeMap::from([
        (
            "user_service.wechat_mini_program.env_version".into(),
            json!("trial"),
        ),
        (
            "user_service.wechat_mini_program.app_id".into(),
            json!("unpublished"),
        ),
        ("user_service.security.jwt_secret".into(), json!("legacy")),
        (
            "local_connector.device_connect.active_session_lease_ttl_seconds".into(),
            json!(123),
        ),
        ("developer.test".into(), json!("private")),
    ]);
    let user = build_snapshot("local", "user-service", 3, &definitions, &values).unwrap();
    assert_eq!(
        user.env["USER_SERVICE_WECHAT_MINI_PROGRAM_ENV_VERSION"],
        "trial"
    );
    assert!(!user
        .env
        .contains_key("LOCAL_CONNECTOR_ACTIVE_SESSION_LEASE_TTL_SECONDS"));
    let local =
        build_snapshot("local", "local-connector-service", 3, &definitions, &values).unwrap();
    assert_eq!(
        local.env["LOCAL_CONNECTOR_ACTIVE_SESSION_LEASE_TTL_SECONDS"],
        "123"
    );
    assert!(!local
        .env
        .contains_key("USER_SERVICE_WECHAT_MINI_PROGRAM_ENV_VERSION"));
    for snapshot in [user, local] {
        assert!(snapshot
            .values
            .keys()
            .all(|k| !MOVED_KEYS.contains(k.as_str())));
        assert!(snapshot
            .env
            .keys()
            .all(|k| chatos_service_runtime::config_sources::policy_env(k)));
        assert_eq!(snapshot.values["developer.test"], "private");
    }
}

mod memory_and_pressure;
