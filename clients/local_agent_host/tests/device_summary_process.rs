// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chatos_ai_runtime::device_models::DeviceModel;
use chatos_local_agent_host::{
    infrastructure::PostgresClientStorage, LocalModelConfigSnapshot, LocalModelConfigSnapshotStore,
};
use chatos_local_agent_ports::IdempotentCommand;
use chatos_memory_core::Scope;
use memory_engine_sdk::ComposeContextPolicy;
use serde_json::json;
use std::{process::Stdio, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    process::Command,
    time::{sleep, timeout},
};

const KEY: &str = "synthetic-device-key";
const HOST: &str = env!("CARGO_BIN_EXE_chatos_local_agent_host");

async fn provider(server: TcpListener) {
    for (path, response) in [
        ("GET /v1/models ", json!({"data":[{"id":"chat-test"}]})),
        ("POST /v1/responses ", json!({"error":"Endpoint not found"})),
        (
            "POST /v1/chat/completions ",
            json!({"id":"completed","choices":[{"finish_reason":"stop","message":{"role":"assistant","content":json!({
                "summary":"device summary","facts":[{"scope":"agent","key":"theme","value":"light"}]
            }).to_string()}}]}),
        ),
    ] {
        let (mut socket, _) = server.accept().await.unwrap();
        let mut bytes = Vec::new();
        while !bytes.ends_with(b"\r\n\r\n") {
            bytes.push(socket.read_u8().await.unwrap());
            assert!(bytes.len() < 16384)
        }
        let headers = String::from_utf8(bytes).unwrap().to_lowercase();
        assert!(headers.starts_with(&path.to_lowercase()));
        assert!(headers.contains(&format!("authorization: bearer {KEY}")));
        if path.starts_with("POST") {
            let size: usize = headers
                .lines()
                .find_map(|s| s.strip_prefix("content-length: "))
                .unwrap()
                .parse()
                .unwrap();
            let mut body = vec![0; size];
            socket.read_exact(&mut body).await.unwrap();
            let data = String::from_utf8(body).unwrap();
            assert!(data.contains("test-turn") && data.contains("chat-test"));
            let request: serde_json::Value = serde_json::from_str(&data).unwrap();
            for key in ["max_tokens", "max_output_tokens", "context_management"] {
                assert!(request.get(key).is_none(), "unexpected field {key}");
            }
            if path == "POST /v1/responses " {
                assert!(request["input"].is_array() || request["input"].is_string());
                assert!(request.get("messages").is_none());
                let body = response.to_string();
                socket.write_all(format!("HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).as_bytes()).await.unwrap();
                continue;
            }
            for field in [
                "temperature",
                "max_output_tokens",
                "max_tokens",
                "context_management",
                "reasoning_effort",
                "prompt_cache_key",
            ] {
                assert!(request.get(field).is_none(), "unexpected {field}");
            }
            let system = &request["messages"][0];
            assert_eq!(system["role"], "system");
            assert_eq!(
                system["content"],
                chatos_device_policy::bundled()
                    .unwrap()
                    .summary
                    .system_prompt
            );
            assert!(!data.contains(KEY));
        }
        let body = response.to_string();
        socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).as_bytes()).await.unwrap();
    }
}

async fn device_command(
    host: &mut tokio::process::Child,
    operation: serde_json::Value,
) -> serde_json::Value {
    let bytes = serde_json::to_vec(&json!({
        "command_id":uuid::Uuid::new_v4().to_string(),
        "protocol_version":chatos_local_agent_protocol::LOCAL_AGENT_PROTOCOL_VERSION,
        "command":{"type":"device_agent_memory","tenant_id":"account","source_id":"chatos",
            "thread_id":"client-agent:agent:a","subject_id":"agent:a","operation":operation}
    }))
    .unwrap();
    let input = host.stdin.as_mut().unwrap();
    input.write_u32(bytes.len() as u32).await.unwrap();
    input.write_all(&bytes).await.unwrap();
    input.flush().await.unwrap();
    let output = host.stdout.as_mut().unwrap();
    let length = output.read_u32().await.unwrap();
    assert!(length < 65536);
    let mut response = vec![0; length as usize];
    output.read_exact(&mut response).await.unwrap();
    let mut response: serde_json::Value = serde_json::from_slice(&response).unwrap();
    assert_eq!(response["ok"], true);
    response["result"]["context"].take()
}

#[tokio::test]
async fn real_host_discovers_id_only_model_then_summarizes_with_pinned_revision() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let server = tokio::spawn(provider(listener));
    let mut discovery = Command::new(HOST)
        .arg("--device-models-stdio")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    discovery
        .stdin
        .take()
        .unwrap()
        .write_all(
            json!({"provider":"auto","base_url":base,"api_key":KEY})
                .to_string()
                .as_bytes(),
        )
        .await
        .unwrap();
    let output = timeout(Duration::from_secs(10), discovery.wait_with_output())
        .await
        .unwrap()
        .unwrap();
    assert!(output.status.success());
    assert!(!String::from_utf8_lossy(&output.stdout).contains(KEY));
    let catalog: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let model: DeviceModel = serde_json::from_value(catalog["models"][0].clone()).unwrap();
    assert_eq!(catalog["provider"], "auto_responses");
    assert_eq!(catalog["models"][0], json!({"model":model.model}));
    let base = catalog["baseURL"].as_str().unwrap();
    assert!(base.ends_with("/v1"));
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("agent.pgstore");
    let scope = Scope {
        thread: "client-agent:agent:a".into(),
        agent: "a".into(),
        project: "__none__".into(),
    };
    let model_id = format!("device-{}.{}", "a".repeat(64), "b".repeat(64));
    let variable = format!("CHATOS_LOCAL_AGENT_MODEL_DEVICE_{}", "A".repeat(64));
    {
        let store = PostgresClientStorage::connect_local(&file).await.unwrap();
        let mut snapshot:LocalModelConfigSnapshot=serde_json::from_value(json!({
            "owner_user_id":"account","model_config_ref":model_id,"model_config_revision":"pinned",
            "model_capability_revision":"device-v2-0","credential_ref":format!("env:{variable}"),
            "base_url":base,"model":model.model,"provider":catalog["provider"],"supports_responses":true,
            "context_window_tokens":model.reported_input_tokens.unwrap_or_default(),"output_reserve_tokens":0,
            "protocol_overhead_estimator_id":"responses-json-v1","include_prompt_cache_retention":false
        })).unwrap();
        for i in 1..=2 {
            if i == 2 {
                snapshot.model_config_revision = "other".into();
                snapshot.base_url = "http://127.0.0.1:1".into();
            }
            store
                .put_model_config_snapshot(
                    &IdempotentCommand {
                        command_id: format!("seed-{i}"),
                        request_fingerprint: format!("test-{i}"),
                        persist_receipt: true,
                    },
                    &snapshot,
                    i,
                )
                .await
                .unwrap();
        }
        let db = store.device_memory("account", "chatos").await.unwrap();
        let records = ["user", "assistant"].map(|role| {
            serde_json::from_value(json!({
                "id":role,"thread_id":scope.thread,"source_id":"chatos","tenant_id":"account",
                "role":role,"record_type":"message","content":format!("test-turn {role}"),
                "metadata":{"agent_id":"a","conversation_id":"chat","conversation_turn_id":"turn"},
                "created_at":"2026-12-18T00:00:00Z"
            }))
            .unwrap()
        });
        db.import(&scope, &records).await.unwrap();
        db.request_summary(&scope).await.unwrap();
    }
    let mut host = Command::new(HOST)
        .arg("--database")
        .arg(&file)
        .args([
            "--owner-user-id",
            "account",
            "--stdio",
            "--memory-local",
            "--memory-source-id",
            "chatos",
            "--memory-summary-model",
            &model_id,
        ])
        .env_remove("CHATOS_MEMORY_ACCESS_TOKEN")
        .env(&variable, KEY)
        .env("CHATOS_DEVICE_SUMMARY_REVISION", "pinned")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    timeout(Duration::from_secs(12), server)
        .await
        .unwrap()
        .unwrap();
    timeout(Duration::from_secs(8), async {
        let fact = loop {
            let values = device_command(&mut host, json!({"kind":"review","scope":"agent"})).await;
            if !values[0].is_null() {
                break values[0].clone();
            }
            sleep(Duration::from_millis(25)).await;
        };
        assert_eq!(fact["value"], "light");
        let id = uuid::Uuid::new_v4().to_string();
        let receipt = device_command(
            &mut host,
            json!({"kind":"change","scope":"agent",
            "fact_id":fact["fact_id"],"expected_revision":fact["revision"],"operation_id":id,
            "action":{"kind":"pin"}}),
        )
        .await;
        assert_eq!(receipt["operation_id"], id);
        let ctx = device_command(
            &mut host,
            json!({"kind":"compose","revision":"device-v2-0","budget":512,"current_turn_id":"new"}),
        )
        .await;
        assert_eq!(ctx["blocks"][0]["selection_reason"], "pinned");
    })
    .await
    .unwrap();
    drop(host.stdin.take());
    let status = timeout(Duration::from_secs(10), host.wait())
        .await
        .unwrap()
        .unwrap();
    assert!(status.success());
    let store = PostgresClientStorage::connect_local(&file).await.unwrap();
    let db = store.device_memory("account", "chatos").await.unwrap();
    let result = db
        .compose(
            &scope,
            None,
            "device-v2-0",
            &ComposeContextPolicy {
                max_memory_tokens: 1000,
                max_thread_summary_tokens: 800,
                max_recent_record_tokens: 800,
                max_project_memory_tokens: 0,
                max_agent_memory_tokens: 0,
            },
        )
        .await
        .unwrap();
    assert_eq!(result.blocks[0].text, "device summary");
    // Scan all persisted rows in the isolated Host schema for the synthetic key.
    let lease = chatos_desktop_postgres::DatabaseLease::acquire().unwrap();
    let pool = sqlx::PgPool::connect(&lease.url().unwrap()).await.unwrap();
    let schema = chatos_desktop_postgres::schema_name(&file).unwrap();
    let tables = sqlx::query_scalar::<_, String>(
        "SELECT quote_ident(tablename) FROM pg_tables WHERE schemaname = $1",
    )
    .bind(&schema)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert!(!tables.is_empty());
    for table in tables {
        let found: bool = sqlx::query_scalar(sqlx::AssertSqlSafe(format!(
            "SELECT EXISTS(SELECT FROM {schema}.{table} t WHERE strpos(to_jsonb(t)::text, $1) > 0)"
        )))
        .bind(KEY)
        .fetch_one(&pool)
        .await
        .unwrap();
        assert!(!found, "model key persisted in {table}");
    }
}
