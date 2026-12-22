// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use crate::{
    infrastructure::PostgresClientStorage, LocalModelConfigSnapshot, LocalModelCredentialResolver,
    MemorySyncTick,
};
use memory_engine_sdk::ComposeContextPolicy;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

struct Credentials;
#[async_trait]
impl LocalModelCredentialResolver for Credentials {
    async fn resolve_model_api_key(&self, owner: &str, reference: &str) -> Result<String, String> {
        assert_eq!(owner, "account");
        assert_eq!(reference, "keychain:model/local");
        Ok("device-only-test-key".into())
    }
}
fn snapshot(url: String) -> LocalModelConfigSnapshot {
    LocalModelConfigSnapshot {
        owner_user_id: "account".into(),
        model_config_ref: "m".into(),
        model_config_revision: "r".into(),
        model_capability_revision: "test-rev".into(),
        context_window_tokens: 8192,
        output_reserve_tokens: 2048,
        protocol_overhead_estimator_id: "responses-json-v1".into(),
        tokenizer_id: None,
        credential_ref: "keychain:model/local".into(),
        base_url: url,
        model: "summary".into(),
        provider: "openai".into(),
        supports_responses: true,
        supports_images: Some(false),
        instructions: None,
        temperature: None,
        max_output_tokens: Some(512),
        thinking_level: None,
        include_prompt_cache_retention: false,
        request_body_limit_bytes: None,
        max_transient_retries: None,
        responses_compaction_threshold: Some(6000),
        output_format: None,
    }
}
#[tokio::test]
async fn host_outbox_to_device_to_provider_without_memory_or_auth_server() {
    run_summary(false).await;
}

#[tokio::test]
async fn compose_budget_pressure_can_request_a_summary_before_the_threshold() {
    run_summary(true).await;
}

async fn run_summary(compact: bool) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let mut stream = BufReader::new(stream);
        let mut headers = String::new();
        while !headers.ends_with("\r\n\r\n") {
            assert_ne!(stream.read_line(&mut headers).await.unwrap(), 0);
        }
        assert!(headers.starts_with("POST /responses "));
        assert!(headers
            .to_lowercase()
            .contains("authorization: bearer device-only-test-key"));
        let len = headers
            .lines()
            .find_map(|s| {
                s.to_ascii_lowercase()
                    .strip_prefix("content-length: ")?
                    .parse::<usize>()
                    .ok()
            })
            .unwrap();
        let mut body = vec![0u8; len];
        stream.read_exact(&mut body).await.unwrap();
        let body = String::from_utf8(body).unwrap();
        assert!(body.contains("first message") && body.contains("last message"));
        for field in [
            "HIDDEN_REASONING",
            "TASK_SNAPSHOT",
            "FOREIGN_SIGNATURE",
            "device-only-test-key",
            "previous_response_id",
        ] {
            assert!(!body.contains(field));
        }
        let reply = r#"{"id":"resp-1","status":"completed","output_text":"remember this"}"#;
        stream.get_mut().write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{reply}",reply.len()).as_bytes()).await.unwrap();
    });
    let store = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let db = store.device_memory("account", "chatos").await.unwrap();
    let services = LocalMemoryRuntimeServices::on_device(store, db.clone()).unwrap();
    let scope = MemoryScope::thread("account", "chatos", "thread")
        .with_subject_id("agent:a")
        .with_context_project_subject_id("project:demo")
        .with_compose_context(None, None, "test-rev")
        .with_policy(ComposeContextPolicy {
            max_memory_tokens: 1000,
            max_thread_summary_tokens: 500,
            max_recent_record_tokens: 500,
            max_agent_memory_tokens: 0,
            max_project_memory_tokens: 0,
        });
    let composer = MemoryContextComposer::on_device("chatos".into(), Arc::new(Device(db.clone())));
    for (role, text) in [("user", "first message"), ("assistant", "last message")] {
        let mut message=SaveRecordInput::message("thread",role,text).with_conversation_turn_id("turn")
            .with_message_id(role).with_metadata(json!({"tenant_id":"account","agent_id":"a","conversation_id":"chat",
                "thread_kind":"main_chat","memory_project_id":"demo","signature":"FOREIGN_SIGNATURE",
                "task_runner_async":{"payload":"TASK_SNAPSHOT"}}));
        message.reasoning = Some("HIDDEN_REASONING".into());
        composer
            .ensure_thread_for_record(&scope, &message)
            .await
            .unwrap();
        services
            .runner
            .runtime()
            .save_record(message)
            .await
            .unwrap();
        assert!(matches!(
            services.sync_worker.run_once().await.unwrap(),
            MemorySyncTick::Synced { .. }
        ));
    }
    assert_eq!(
        composer.compose(&scope).await.unwrap().recent_records.len(),
        2
    );
    let history = services
        .transcript_source
        .list_conversation_records("account", "thread", "chat", None, 5)
        .await
        .unwrap();
    assert_eq!(history.records.len(), 2);
    assert!(services
        .transcript_source
        .list_conversation_records("other", "thread", "chat", None, 5)
        .await
        .is_err());
    if compact {
        let mut constrained = scope.clone();
        constrained
            .policy
            .as_mut()
            .unwrap()
            .max_recent_record_tokens = 1;
        assert!(
            composer
                .compose(&constrained)
                .await
                .unwrap()
                .meta
                .needs_compaction
        );
    } else {
        services
            .runner
            .run_active_summary(&scope, None)
            .await
            .unwrap();
    }
    let worker = DeviceSummaryWorker::new(
        db.clone(),
        snapshot(format!("http://{addr}")),
        Arc::new(Credentials),
    )
    .unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        // Compose enqueues the request on a separate task.
        while !worker.run_once().await.unwrap() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    server.await.unwrap();
    let result = composer.compose(&scope).await.unwrap();
    assert_eq!(result.blocks[0].text, "remember this");
    assert!(result.recent_records.is_empty());
    db.forget(&Device(db.clone()).scope(&scope).unwrap(), "chat", "turn")
        .await
        .unwrap();
    assert!(composer.compose(&scope).await.unwrap().blocks.is_empty());
}
#[tokio::test]
async fn provider_rejects_foreign_owner_and_cleartext_remote_endpoint() {
    let db = PostgresClientStorage::connect_isolated()
        .await
        .unwrap()
        .device_memory("account", "chatos")
        .await
        .unwrap();
    let mut s = snapshot("https://example.invalid".into());
    s.owner_user_id = "other".into();
    assert!(DeviceSummaryWorker::new(db.clone(), s, Arc::new(Credentials)).is_err());
    assert!(DeviceSummaryWorker::new(
        db,
        snapshot("http://example.invalid".into()),
        Arc::new(Credentials)
    )
    .is_err());
}

mod history;
