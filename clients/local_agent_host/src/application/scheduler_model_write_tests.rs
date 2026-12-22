// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{LocalAgentScheduler, LocalMemoryOutboxWriter, SchedulerTick};
use async_trait::async_trait;
use chatos_agent_profiles::{
    ChatosAiRuntimeStepExecutor, ConservativeToolSafetyPolicy, DurableAiProfile,
    LocalAiStepPlanner, PreparedLocalAiStep,
};
use chatos_ai_runtime::{
    AiRuntime, AiRuntimeOptions, ContextualTurnRequest, ContextualTurnRunner, ModelRuntimeConfig,
    RuntimeRecordOptions,
};
use chatos_client_storage::PostgresClientStorage;
use chatos_local_agent_ports::{IdempotentCommand, LocalAgentRunStore, LocalMemoryOutboxStore};
use chatos_local_agent_protocol::{
    CreateRunCommand, HostCommand, HostRequestEnvelope, LocalAgentRunClaim, LocalAgentRunStatus,
    LocalAgentStepOutcome, LOCAL_AGENT_PROTOCOL_VERSION,
};
use chatos_local_agent_runtime::{
    LocalAgentProfile, LocalAgentProfileRegistry, LocalAgentRuntime, SavedModelStep,
};
use serde_json::json;
use std::{sync::Arc, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::TcpListener,
};

const OWNER: &str = "stream-owner";
const RUN: &str = "stream-run";
const RECORD: &str = "stream-assistant-record";
const ANSWER: &str = "The streamed answer was saved.";

struct StreamingPlanner {
    runner: Arc<ContextualTurnRunner>,
    model: ModelRuntimeConfig,
}

#[async_trait]
impl LocalAiStepPlanner for StreamingPlanner {
    async fn prepare_ai_step(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<PreparedLocalAiStep, String> {
        let records = RuntimeRecordOptions::persist_all()
            .with_assistant_message_id(RECORD)
            .with_assistant_metadata(json!({
                "tenant_id": OWNER,
                "local_agent_step_claim": {
                    "run_id": claim.run.run_id,
                    "claim_token": claim.claim_token,
                    "version": claim.run.version,
                },
            }));
        let request = ContextualTurnRequest::for_user_text(
            &self.model,
            AiRuntimeOptions::for_conversation("stream-conversation").with_record_options(records),
            "Send a test response.",
        );
        Ok(PreparedLocalAiStep {
            runner: self.runner.clone(),
            request,
            reason: "initial".into(),
            external_tool_results: Vec::new(),
        })
    }
}

async fn stream_one_response(listener: TcpListener) {
    let (socket, _) = listener.accept().await.unwrap();
    let mut connection = BufReader::new(socket);
    let mut line = String::new();
    connection.read_line(&mut line).await.unwrap();
    assert_eq!(line.trim_end(), "POST /responses HTTP/1.1");
    let mut content_length = None;
    loop {
        line.clear();
        assert_ne!(connection.read_line(&mut line).await.unwrap(), 0);
        if line == "\r\n" {
            break;
        }
        if let Some((name, value)) = line.split_once(':') {
            if name.eq_ignore_ascii_case("content-length") {
                content_length = Some(value.trim().parse::<usize>().unwrap());
            }
        }
    }
    let mut request = vec![0; content_length.unwrap()];
    connection.read_exact(&mut request).await.unwrap();

    let delta = json!({"type":"response.output_text.delta","delta":ANSWER});
    let completed = json!({
        "type":"response.completed",
        "response":{"id":"test-response","status":"completed","output":[{
            "type":"message","role":"assistant",
            "content":[{"type":"output_text","text":ANSWER}]
        }]}
    });
    let first = format!("data: {delta}\n\n");
    let terminal = format!("data: {completed}\n\n");
    let headers = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        first.len() + terminal.len(),
    );
    let socket = connection.get_mut();
    socket.write_all(headers.as_bytes()).await.unwrap();
    socket.write_all(first.as_bytes()).await.unwrap();
    // Let the scheduler renew the claim while the provider stream is open.
    tokio::time::sleep(Duration::from_millis(500)).await;
    socket.write_all(terminal.as_bytes()).await.unwrap();
}

#[tokio::test]
async fn streamed_response_commits_once_with_telemetry_and_file_postgres() {
    let root = tempfile::tempdir().unwrap();
    let storage = Arc::new(
        PostgresClientStorage::connect_local(&root.path().join("client.pgstore"))
            .await
            .unwrap(),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage.clone()));
    runtime.initialize(OWNER).await.unwrap();
    create_test_run(&runtime).await;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut model = ModelRuntimeConfig::openai_compatible(
        format!("http://{}", listener.local_addr().unwrap()),
        "test-key",
        "test-model",
        "openai",
    );
    model.model_capability_revision = "test-published".into();
    model.context_window_tokens = 128_000;
    model.output_reserve_tokens = 8_000;
    model.protocol_overhead_estimator_id = "responses-json-v1".into();
    let writer = LocalMemoryOutboxWriter::new(storage.clone(), "test-source").unwrap();
    let runner = ContextualTurnRunner::new(
        AiRuntime::default().with_record_writer(Some(Arc::new(writer))),
        None,
    );
    let executor = ChatosAiRuntimeStepExecutor::new(StreamingPlanner {
        runner: Arc::new(runner),
        model,
    })
    .with_durable_step_runtime(runtime.clone());
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register(
            "test_stream",
            DurableAiProfile::new(executor, ConservativeToolSafetyPolicy),
        )
        .unwrap();
    let scheduler = LocalAgentScheduler::new(runtime, profiles, OWNER, "test-worker")
        .unwrap()
        .with_lease_duration_ms(1_500)
        .unwrap();
    let (tick, ()) = tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(scheduler.run_once(), stream_one_response(listener))
    })
    .await
    .expect("the step and its transport writes must finish");
    let SchedulerTick::Committed(run) = tick.unwrap() else {
        panic!("expected a committed model step");
    };
    assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
    assert_eq!(run.terminal_outcome.unwrap()["content"], ANSWER);

    let events = storage.list_events(0, 100, Some(RUN)).await.unwrap();
    assert_eq!(
        events
            .iter()
            .filter(|event| event.event_type == "run_claimed")
            .count(),
        1
    );
    for event_type in [
        "model_request_dispatched",
        "model_response_saved",
        "run_succeeded",
    ] {
        assert_eq!(
            events
                .iter()
                .filter(|event| event.event_type == event_type)
                .count(),
            1
        );
    }
    assert!(events
        .iter()
        .any(|event| event.payload["phase"] == "model_claim_renewed"
            && event.payload["diagnostic"]["trigger"] == "heartbeat"));
    let now = chrono::Utc::now().timestamp_millis();
    let record = storage
        .claim_next_memory_record(OWNER, "outbox-test", now, now + 30_000)
        .await
        .unwrap()
        .expect("the model result and its outbox record commit together");
    assert_eq!(record.record_id, RECORD);
    assert_eq!(record.payload["content"], ANSWER);
}

async fn create_test_run(runtime: &LocalAgentRuntime) {
    runtime
        .try_handle(HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: "create-stream-run".into(),
            command: HostCommand::CreateRun(CreateRunCommand {
                run_id: RUN.into(),
                owner_user_id: OWNER.into(),
                owner_entity_type: "conversation".into(),
                owner_entity_id: "stream-conversation".into(),
                profile_key: "test_stream".into(),
                model_config_ref: "test-model".into(),
                model_config_revision: "test-revision".into(),
                capability_policy_revision: "test-policy".into(),
                input: json!({"message": "Send a test response."}),
                max_iterations: 4,
            }),
        })
        .await
        .unwrap();
}

struct MustNotExecute;

#[async_trait]
impl LocalAgentProfile for MustNotExecute {
    async fn execute_step(&self, _: &LocalAgentRunClaim) -> Result<LocalAgentStepOutcome, String> {
        panic!("an already saved result must commit without executing the profile")
    }
}

#[tokio::test]
async fn restarted_scheduler_commits_saved_result_without_contacting_model() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("client.pgstore");
    let now = chrono::Utc::now().timestamp_millis();
    {
        let storage = Arc::new(PostgresClientStorage::connect_local(&path).await.unwrap());
        let runtime = LocalAgentRuntime::new(storage.clone());
        create_test_run(&runtime).await;
        let claim = storage
            .claim_next_run(
                &IdempotentCommand {
                    command_id: "interrupted-scheduler-claim".into(),
                    request_fingerprint: String::new(),
                    persist_receipt: false,
                },
                OWNER,
                "old-worker",
                "old-token",
                now - 2_000,
                now - 1_000,
                "old-claim",
            )
            .await
            .unwrap()
            .unwrap();
        assert!(storage
            .register_model_dispatch(&claim, 1, now - 1_999)
            .await
            .unwrap());
        let saved = serde_json::to_value(SavedModelStep::ReadyToCommit(
            LocalAgentStepOutcome::Succeed {
                output: json!({"content": ANSWER}),
            },
        ))
        .unwrap();
        storage
            .save_model_step(&claim, &saved, now - 1_998)
            .await
            .unwrap();
    }

    let storage = Arc::new(PostgresClientStorage::connect_local(&path).await.unwrap());
    let runtime = Arc::new(LocalAgentRuntime::new(storage.clone()));
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles.register("test_stream", MustNotExecute).unwrap();
    let scheduler = LocalAgentScheduler::new(runtime, profiles, OWNER, "new-worker").unwrap();
    let SchedulerTick::Committed(run) = scheduler.run_once().await.unwrap() else {
        panic!("the restarted worker should commit the saved result");
    };
    assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
    assert_eq!(run.model_attempt, 1);
    assert_eq!(run.terminal_outcome.unwrap()["content"], ANSWER);

    let events = storage.list_events(0, 100, Some(RUN)).await.unwrap();
    for event_type in ["model_request_dispatched", "run_succeeded"] {
        assert_eq!(
            events
                .iter()
                .filter(|event| event.event_type == event_type)
                .count(),
            1
        );
    }
    assert!(events
        .iter()
        .any(|event| event.event_type == "run_claimed"
            && event.payload["resume_saved_response"] == true));
}
