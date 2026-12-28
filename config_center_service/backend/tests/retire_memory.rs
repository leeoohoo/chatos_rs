// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Supply a fresh loopback PostgreSQL database. Consul stays disabled.
use config_center_service_backend::{
    models::{ConfigDraftRecord, CurrentUser},
    store::MIGRATOR,
    AppConfig, AppState,
};
use serde_json::json;
use std::{collections::BTreeMap, time::Duration};

#[tokio::test]
#[ignore = "requires a fresh chatos_policy_test database on CHATOS_POLICY_TEST_PG_PORT"]
async fn retires_obsolete_settings_without_changing_active_policy() {
    let port: u16 = std::env::var("CHATOS_POLICY_TEST_PG_PORT")
        .unwrap()
        .parse()
        .unwrap();
    let database_url = format!("postgresql://postgres@127.0.0.1:{port}/chatos_policy_test");
    let config = AppConfig {
        database_url: database_url.clone(),
        default_environment: "test".into(),
        host: [127, 0, 0, 1].into(),
        port: 0,
        internal_mtls_port: 0,
        user_service_base_url: "http://127.0.0.1".into(),
        user_service_request_timeout: Duration::from_secs(1),
        consul_http_addr: None,
        consul_required: false,
        caller_signing_secrets: BTreeMap::new(),
        mtls_server_cert_path: Default::default(),
        mtls_server_key_path: Default::default(),
        mtls_client_ca_cert_path: Default::default(),
        cors_origins: vec![],
    };
    let pool =
        chatos_postgres::connect(&chatos_postgres::PostgresConfig::new(database_url).unwrap())
            .await
            .unwrap();
    assert!(
        sqlx::query_scalar::<_, bool>("SELECT to_regclass('public.config_releases') IS NULL")
            .fetch_one(&pool)
            .await
            .unwrap()
    );
    chatos_postgres::run_migrations(&pool, &MIGRATOR)
        .await
        .unwrap();
    let state = AppState::new(config.clone()).await.unwrap();
    let store = &state.store;
    let mut release = store.get_active_release("test").await.unwrap().unwrap();
    let definitions = store.list_definitions().await.unwrap();
    println!("built-in definitions: {}", definitions.len());
    let task_limit = "local_agent.task_execution.max_iterations";
    let task_cache = "local_agent.task_execution.prompt_cache.enabled";
    let plugin_keys = [
        (
            "plugin_management.local_connector.check_ttl_seconds",
            "PLUGIN_MANAGEMENT_LOCAL_CONNECTOR_CHECK_TTL_SECONDS",
        ),
        (
            "plugin_management.local_connector.max_tool_snapshot_bytes",
            "PLUGIN_MANAGEMENT_LOCAL_CONNECTOR_MAX_TOOL_SNAPSHOT_BYTES",
        ),
    ];
    let retired = [
        "memory_engine.worker.enabled",
        "memory_engine.postgres.pool.max_connections",
        "memory_engine.security.runtime_context_assertion_keys",
        "configuration_center.downstream.memory_engine_base_url",
        "project_service.cloud_import.max_files",
        "project_service.security.sync_secret",
        "local_connector.security.project_service_internal_api_secret",
        "plugin_management.downstream.project_service_internal_api_secret",
        "plugin_management.runtime.mongodb_database",
        "user_service.security.project_service_internal_secret",
        task_cache,
        "local_agent.task_execution.prompt_cache.retention_enabled",
        "local_agent.task_execution.review_checkpoint.read_only_iterations",
        "local_agent.task_execution.review_checkpoint.missing_read_failures",
        "local_agent.task_execution.review_checkpoint.repeat_interval_iterations",
        plugin_keys[0].0,
        plugin_keys[1].0,
    ];
    let mut changes = BTreeMap::new();
    for key in retired {
        let mut old = definitions[0].clone();
        old.key = key.into();
        old.id = key.into();
        old.env_aliases.clear();
        old.service_name = if key.starts_with("memory_engine.") {
            Some("memory-engine".into())
        } else if key.starts_with("local_agent.") {
            old.scope = "shared".into();
            None
        } else if let Some((_, alias)) = plugin_keys.iter().find(|(name, _)| *name == key) {
            old.env_aliases.push((*alias).into());
            Some("plugin-management-service".into())
        } else {
            Some("configuration-center".into())
        };
        // Older releases retained project keys even after their definitions were removed.
        if !key.contains("project_service") && key != "plugin_management.runtime.mongodb_database" {
            store.upsert_definition(&old).await.unwrap();
        }
        release.values.insert(key.into(), json!("obsolete"));
        release.changed_keys.push(key.into());
        changes.insert(key.into(), json!("obsolete"));
    }
    let login = "user_service.login.lockout_seconds";
    let plugin = "plugin_management.catalog.sync_interval_seconds";
    let moved = [
        "user_service.security.jwt_secret",
        "user_service.wechat_mini_program.app_id",
        "plugin_management.catalog.retry_delay_ms",
    ];
    for key in moved {
        let mut old = definitions[0].clone();
        old.key = key.into();
        old.id = key.into();
        store.upsert_definition(&old).await.unwrap();
        release
            .values
            .insert(key.into(), json!("synthetic-legacy-value"));
        release.changed_keys.push(key.into());
    }
    release.values.insert(task_limit.into(), json!(740));
    release.values.insert(login.into(), json!(410));
    release.values.insert(plugin.into(), json!(780));
    store.save_release(&release).await.unwrap();
    changes.insert(plugin.into(), json!(630));
    changes.insert(task_limit.into(), json!(850));
    store
        .save_draft(&ConfigDraftRecord {
            id: "policy-test".into(),
            environment: "test".into(),
            base_revision: release.revision,
            changes,
            validation_status: "valid".into(),
            validation_errors: vec![],
            updated_by: "test".into(),
            created_at: release.created_at.clone(),
            updated_at: release.created_at.clone(),
        })
        .await
        .unwrap();
    let mut obsolete_draft = store.get_draft("test").await.unwrap().unwrap();
    obsolete_draft.id = "obsolete-draft".into();
    obsolete_draft.environment = "staging".into();
    obsolete_draft.changes = BTreeMap::from([(task_cache.into(), json!(false))]);
    store.save_draft(&obsolete_draft).await.unwrap();
    for service in ["plugin-management-service", "local-connector-service"] {
        let mut old = store
            .get_active_snapshot("test", service)
            .await
            .unwrap()
            .unwrap();
        old.values.insert(task_limit.into(), json!(740));
        old.values.insert(task_cache.into(), json!(true));
        old.checksum = "obsolete-checksum".into();
        if service == "plugin-management-service" {
            for (key, alias) in plugin_keys {
                old.values.insert(key.into(), json!(60));
                old.env.insert(alias.into(), "60".into());
            }
        }
        store.save_snapshot(&old).await.unwrap();
    }
    let mut snapshot = store
        .get_active_snapshot("test", "user-service")
        .await
        .unwrap()
        .unwrap();
    snapshot.values.insert(retired[0].into(), json!(true));
    snapshot
        .env
        .insert("MEMORY_ENGINE_WORKER_ENABLED".into(), "true".into());
    store.save_snapshot(&snapshot).await.unwrap();
    snapshot.service_name = "memory-engine".into();
    store.insert_snapshot(&snapshot).await.unwrap();
    let export = sqlx::query_scalar::<_, serde_json::Value>(include_str!(
        "../../../scripts/config-source-export.sql"
    ))
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(export["active"][0]["release_id"], release.id);
    assert_eq!(
        export["active"][0]["values"][moved[0]],
        "synthetic-legacy-value"
    );
    assert!(export["defaults"].get(login).is_some());
    assert!(export["pending"]
        .as_array()
        .unwrap()
        .contains(&json!(plugin)));
    pool.close().await;
    std::env::remove_var("CONFIG_CENTER_MIGRATED_RELEASE_IDS");
    assert!(AppState::new(config.clone())
        .await
        .err()
        .unwrap()
        .contains("require export"));
    assert_eq!(
        store
            .get_active_release("test")
            .await
            .unwrap()
            .unwrap()
            .values,
        release.values
    );
    assert!(store.list_definitions().await.unwrap().len() > definitions.len());
    std::env::set_var("CONFIG_CENTER_MIGRATED_RELEASE_IDS", &release.id);
    let draft = store.get_draft("test").await.unwrap().unwrap();
    let mut pending = draft.clone();
    pending.changes.insert(moved[0].into(), json!("pending"));
    store.save_draft(&pending).await.unwrap();
    assert!(AppState::new(config.clone())
        .await
        .err()
        .unwrap()
        .contains("draft"));
    store.save_draft(&draft).await.unwrap();
    let retired = [retired.as_slice(), moved.as_slice()].concat();
    drop(state);

    let user = CurrentUser {
        user_id: "test".into(),
        username: "test".into(),
        display_name: "test".into(),
        role: "super_admin".into(),
    };
    for _ in 0..2 {
        let state = AppState::new(config.clone()).await.unwrap();
        let store = &state.store;
        assert_eq!(
            store.list_definitions().await.unwrap().len(),
            definitions.len()
        );
        std::env::remove_var("CONFIG_CENTER_MIGRATED_RELEASE_IDS");
        let active = state.effective("test").await.unwrap();
        assert_eq!(active.values[login], 410);
        assert_eq!(active.values[plugin], 780);
        assert_eq!(active.values[task_limit], 740);
        assert!(store.get_draft("staging").await.unwrap().is_none());
        let draft = store.get_draft("test").await.unwrap().unwrap();
        assert_eq!(
            draft.changes,
            BTreeMap::from([(plugin.into(), json!(630)), (task_limit.into(), json!(850)),])
        );
        assert_eq!(draft.validation_status, "pending");
        assert!(retired.iter().all(|key| !active.values.contains_key(*key)));
        for snapshot in store.list_all_snapshots().await.unwrap() {
            assert_ne!(snapshot.service_name, "memory-engine");
            assert_ne!(snapshot.checksum, "obsolete-checksum");
            for (_, alias) in plugin_keys {
                assert!(!snapshot.env.contains_key(alias));
            }
            assert!(!snapshot.env.contains_key("MEMORY_ENGINE_WORKER_ENABLED"));
            assert!(retired
                .iter()
                .all(|key| !snapshot.values.contains_key(*key)));
        }
        for &key in &retired {
            assert!(state
                .save_draft("test", BTreeMap::from([(key.into(), json!(true))]), &user)
                .await
                .is_err());
        }
        for stored in store.list_all_releases().await.unwrap() {
            assert!(retired.iter().all(|key| !stored.values.contains_key(*key)));
            assert!(stored
                .changed_keys
                .iter()
                .all(|key| !retired.contains(&key.as_str())));
        }
    }

    // Simulate an older writer that persists a stale revision during a rolling upgrade.
    let state = AppState::new(config).await.unwrap();
    for (key, aliases) in [
        (moved[0], vec![]),
        ("developer.password", vec!["USER_SERVICE_JWT_SECRET"]),
    ] {
        let request=serde_json::from_value(json!({
            "key": key, "display_name": "test", "scope": "shared", "value_type":"string",
            "default_value":"test", "reload_mode":"restart_required", "env_aliases":aliases, "environment":"test"
        })).unwrap();
        assert!(state
            .create_custom_definition(request, &user)
            .await
            .is_err());
    }
    state
        .save_draft(
            "test",
            BTreeMap::from([
                (
                    "local_connector.device_connect.active_session_lease_ttl_seconds".into(),
                    json!(300),
                ),
                (
                    "local_connector.coordination.device_presence_ttl_seconds".into(),
                    json!(120),
                ),
            ]),
            &user,
        )
        .await
        .unwrap();
    assert!(!state.validate_draft("test").await.unwrap().valid);
    release.id = "older-writer".into();
    release.revision += 1;
    state.store.insert_release(&release).await.unwrap();
    let rolled_back = state.rollback("test", &release.id, &user).await.unwrap();
    assert_eq!(rolled_back.values[task_limit], 740);
    assert!(retired
        .iter()
        .all(|key| !rolled_back.values.contains_key(*key)));
    assert!(rolled_back
        .changed_keys
        .iter()
        .all(|key| !retired.contains(&key.as_str())));
    let snapshot = state
        .snapshot("test", "local-connector-service")
        .await
        .unwrap();
    assert_eq!(snapshot.values[task_limit], 740);
    assert!(!snapshot.values.contains_key(task_cache));
}
