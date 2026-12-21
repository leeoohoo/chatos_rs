// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Supply a fresh loopback PostgreSQL database and the Configuration Center
//! PostgreSQL pool settings from docker/compose.yml. Consul stays disabled.
use config_center_service_backend::{
    models::{ConfigDraftRecord, CurrentUser},
    store::MIGRATOR,
    AppConfig, AppState,
};
use serde_json::json;
use std::{collections::BTreeMap, time::Duration};

#[tokio::test]
#[ignore = "requires a fresh chatos_policy_test database on CHATOS_POLICY_TEST_PG_PORT"]
async fn upgrades_old_memory_settings_without_changing_other_services() {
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
    pool.close().await;
    let state = AppState::new(config.clone()).await.unwrap();
    let store = &state.store;
    let mut release = store.get_active_release("test").await.unwrap().unwrap();
    let definitions = store.list_definitions().await.unwrap();
    println!("built-in definitions: {}", definitions.len());
    let retired = [
        "memory_engine.worker.enabled",
        "memory_engine.postgres.pool.max_connections",
        "memory_engine.security.runtime_context_assertion_keys",
        "configuration_center.downstream.memory_engine_base_url",
    ];
    let mut changes = BTreeMap::new();
    for key in retired {
        let mut old = definitions[0].clone();
        old.key = key.into();
        old.id = key.into();
        old.service_name = Some(
            if key.starts_with("memory_engine.") {
                "memory-engine"
            } else {
                "configuration-center"
            }
            .into(),
        );
        store.upsert_definition(&old).await.unwrap();
        release.values.insert(key.into(), json!("obsolete"));
        release.changed_keys.push(key.into());
        changes.insert(key.into(), json!("obsolete"));
    }
    let login = "user_service.security.jwt_secret";
    let plugin = "plugin_management.runtime.host";
    release
        .values
        .insert(login.into(), json!("test-only-login-secret"));
    release
        .values
        .insert(plugin.into(), json!("test-plugin-host"));
    store.save_release(&release).await.unwrap();
    changes.insert(plugin.into(), json!("unpublished-edit"));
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
        let active = state.effective("test").await.unwrap();
        assert_eq!(active.values[login], "test-only-login-secret");
        assert_eq!(active.values[plugin], "test-plugin-host");
        let draft = store.get_draft("test").await.unwrap().unwrap();
        assert_eq!(
            draft.changes,
            BTreeMap::from([(plugin.into(), json!("unpublished-edit"))])
        );
        assert_eq!(draft.validation_status, "pending");
        assert!(retired.iter().all(|key| !active.values.contains_key(*key)));
        for snapshot in store.list_all_snapshots().await.unwrap() {
            assert_ne!(snapshot.service_name, "memory-engine");
            assert!(!snapshot.env.contains_key("MEMORY_ENGINE_WORKER_ENABLED"));
            assert!(retired
                .iter()
                .all(|key| !snapshot.values.contains_key(*key)));
        }
        assert!(state
            .save_draft(
                "test",
                BTreeMap::from([(retired[0].into(), json!(true))]),
                &user
            )
            .await
            .is_err());
    }
}
