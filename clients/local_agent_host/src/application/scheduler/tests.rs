// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use async_trait::async_trait;
use chatos_ai_runtime::{MemoryRecordWriter, SaveRecordInput};
use chatos_client_storage::PostgresClientStorage;
use chatos_local_agent_ports::{LocalAgentRunStore, LocalMemoryOutboxStore};
use chatos_local_agent_protocol::{
    CreateConversationCommand, CreateRunCommand, CreateTaskGraphCommand, GetTaskGraphCommand,
    GuideConversationTurnCommand, LocalAgentRunClaim, LocalAgentRunStatus,
    LocalConversationResourceBinding, LocalConversationResourceKind, LocalTaskSpec,
    LocalTaskStatus, StartConversationTurnCommand,
};
use chatos_local_agent_runtime::LocalAgentProfile;

struct SuccessProfile;

#[async_trait]
impl LocalAgentProfile for SuccessProfile {
    async fn execute_step(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<LocalAgentStepOutcome, String> {
        Ok(LocalAgentStepOutcome::Succeed {
            output: serde_json::json!({"run_id": claim.run.run_id}),
        })
    }
}

struct DelayedSuccessProfile;

#[async_trait]
impl LocalAgentProfile for DelayedSuccessProfile {
    async fn execute_step(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<LocalAgentStepOutcome, String> {
        tokio::time::sleep(Duration::from_millis(1_300)).await;
        Ok(LocalAgentStepOutcome::Succeed {
            output: serde_json::json!({"run_id": claim.run.run_id}),
        })
    }
}

struct NeverCompletesProfile;

#[async_trait]
impl LocalAgentProfile for NeverCompletesProfile {
    async fn execute_step(
        &self,
        _claim: &LocalAgentRunClaim,
    ) -> Result<LocalAgentStepOutcome, String> {
        std::future::pending().await
    }
}

struct GuidanceProfile {
    runtime: Arc<LocalAgentRuntime>,
    memory: crate::LocalMemoryOutboxWriter,
}

#[async_trait]
impl LocalAgentProfile for GuidanceProfile {
    async fn execute_step(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<LocalAgentStepOutcome, String> {
        let record = SaveRecordInput::assistant_message(
            "conversation-guided-scheduler",
            if claim.run.continuation_input.is_some() {
                "guided"
            } else {
                "stale"
            },
        )
        .with_message_id(format!(
            "{}:assistant:{}",
            claim.run.run_id, claim.run.iteration
        ))
        .with_metadata(serde_json::json!({
            "tenant_id": "user-1",
            "local_agent_step_claim": {
                "run_id": claim.run.run_id,
                "claim_token": claim.claim_token,
                "version": claim.run.version,
            },
        }));
        self.memory.save_record(record.clone()).await?;
        if claim.run.continuation_input.is_some() {
            return Ok(LocalAgentStepOutcome::Succeed {
                output: serde_json::json!({"answer": "guided"}),
            });
        }
        self.runtime
            .try_handle(envelope(
                HostCommand::GuideConversationTurn(GuideConversationTurnCommand {
                    owner_user_id: "user-1".to_string(),
                    conversation_id: "conversation-guided-scheduler".to_string(),
                    expected_conversation_version: 2,
                    turn_id: "turn-guided-scheduler".to_string(),
                    expected_run_version: Some(claim.run.version),
                    message_id: "message-guided-scheduler-2".to_string(),
                    message: "change direction".to_string(),
                    message_metadata: serde_json::json!({}),
                    attachments: Vec::new(),
                }),
                "guide-active-step",
            ))
            .await
            .map_err(|error| error.to_string())?;
        // A model reply arriving after invalidation must also be fenced out.
        self.memory.save_record(record).await?;
        Ok(LocalAgentStepOutcome::Succeed {
            output: serde_json::json!({"answer": "stale"}),
        })
    }
}

#[tokio::test]
async fn scheduler_executes_one_registered_profile_step() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage));
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .try_handle(envelope(
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-scheduler".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation".to_string(),
                owner_entity_id: "conversation-1".to_string(),
                profile_key: "test_success".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: serde_json::json!({"message": "hello"}),
                max_iterations: 4,
            }),
            "create",
        ))
        .await
        .expect("create run");
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register("test_success", SuccessProfile)
        .expect("profile");
    let scheduler =
        LocalAgentScheduler::new(runtime, profiles, "user-1", "worker-1").expect("scheduler");

    let tick = scheduler.run_once().await.expect("run once");
    let SchedulerTick::Committed(run) = tick else {
        panic!("expected committed run")
    };
    assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
    assert_eq!(run.version, 3);
    assert_eq!(
        scheduler.run_once().await.expect("idle"),
        SchedulerTick::Idle
    );
}

#[tokio::test]
async fn scheduler_renews_claim_during_long_model_step() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage.clone()));
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .try_handle(envelope(
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-scheduler-heartbeat".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation".to_string(),
                owner_entity_id: "conversation-1".to_string(),
                profile_key: "delayed_success".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: serde_json::json!({"message": "hello"}),
                max_iterations: 4,
            }),
            "create-heartbeat",
        ))
        .await
        .expect("create run");
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register("delayed_success", DelayedSuccessProfile)
        .expect("profile");
    let scheduler = LocalAgentScheduler::new(runtime, profiles, "user-1", "worker-1")
        .expect("scheduler")
        .with_lease_duration_ms(1_000)
        .expect("short lease");

    let SchedulerTick::Committed(run) = scheduler.run_once().await.expect("long step") else {
        panic!("expected committed run")
    };
    assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
    let events = storage
        .list_events(0, 100, Some(&run.run_id))
        .await
        .expect("events");
    assert!(events
        .iter()
        .any(|event| event.event_type == "model_step_diagnostic"
            && event.payload["phase"] == "model_claim_renewed"
            && event.payload["diagnostic"]["trigger"] == "heartbeat"));
    assert!(events
        .iter()
        .any(|event| event.event_type == "model_step_diagnostic"
            && event.payload["phase"] == "model_step_commit_started"));
}

#[tokio::test]
async fn scheduler_times_out_and_stops_after_two_retries() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage));
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .try_handle(envelope(
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-scheduler-timeout".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation".to_string(),
                owner_entity_id: "conversation-1".to_string(),
                profile_key: "never_completes".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: serde_json::json!({"message": "hello"}),
                max_iterations: 4,
            }),
            "create-timeout",
        ))
        .await
        .expect("create run");
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register("never_completes", NeverCompletesProfile)
        .expect("profile");
    let scheduler = LocalAgentScheduler::new(runtime, profiles, "user-1", "worker-1")
        .expect("scheduler")
        .with_step_timeout_ms(50)
        .expect("short timeout");

    for expected_attempt in [2, 3] {
        let SchedulerTick::Committed(run) = scheduler.run_once().await.expect("timeout retry")
        else {
            panic!("expected committed retry")
        };
        assert_eq!(run.status, LocalAgentRunStatus::RetryScheduled);
        assert_eq!(run.model_attempt, expected_attempt);
        tokio::time::sleep(Duration::from_millis(1_050)).await;
    }

    let SchedulerTick::Committed(run) = scheduler.run_once().await.expect("timeout failure") else {
        panic!("expected committed failure")
    };
    assert_eq!(run.status, LocalAgentRunStatus::Failed);
    assert_eq!(
        run.terminal_outcome
            .as_ref()
            .and_then(|value| value["error"].as_str()),
        Some("model_step_timeout")
    );
    assert_eq!(
        run.terminal_outcome.as_ref().unwrap()["detail"]["attempt"],
        3
    );
}

#[tokio::test]
async fn scheduler_reconciles_a_model_claim_superseded_by_guidance() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage.clone()));
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .try_handle(envelope(
            HostCommand::CreateConversation(CreateConversationCommand {
                conversation_id: "conversation-guided-scheduler".to_string(),
                owner_user_id: "user-1".to_string(),
                title: "Guided scheduler".to_string(),
                resource: Some(LocalConversationResourceBinding {
                    kind: LocalConversationResourceKind::Contact,
                    resource_id: "jiguli".to_string(),
                }),
            }),
            "create-guided-conversation",
        ))
        .await
        .expect("create conversation");
    runtime
        .try_handle(envelope(
            HostCommand::StartConversationTurn(StartConversationTurnCommand {
                owner_user_id: "user-1".to_string(),
                conversation_id: "conversation-guided-scheduler".to_string(),
                expected_conversation_version: 1,
                conversation_if_missing: None,
                turn_id: "turn-guided-scheduler".to_string(),
                message_id: "message-guided-scheduler-1".to_string(),
                run_id: "run-guided-scheduler".to_string(),
                message: "start".to_string(),
                message_metadata: serde_json::json!({
                    "agent_id": "jiguli",
                    "agent_name": "叽咕狸",
                }),
                attachments: Vec::new(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                max_iterations: 4,
            }),
            "start-guided-turn",
        ))
        .await
        .expect("start Turn");
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register(
            "main_chat",
            GuidanceProfile {
                runtime: Arc::clone(&runtime),
                memory: crate::LocalMemoryOutboxWriter::new(storage.clone(), "chatos").unwrap(),
            },
        )
        .expect("profile");
    let scheduler =
        LocalAgentScheduler::new(runtime, profiles, "user-1", "worker-1").expect("scheduler");

    let SchedulerTick::Committed(interrupted) = scheduler.run_once().await.expect("interrupt")
    else {
        panic!("expected interrupted claim reconciliation")
    };
    assert_eq!(interrupted.status, LocalAgentRunStatus::ContinuationReady);
    let now = chrono::Utc::now().timestamp_millis();
    assert!(storage
        .claim_next_memory_record("user-1", "sync", now, now + 10_000)
        .await
        .unwrap()
        .is_none());
    let SchedulerTick::Committed(completed) = scheduler.run_once().await.expect("complete") else {
        panic!("expected guided completion")
    };
    assert_eq!(completed.status, LocalAgentRunStatus::Succeeded);
    assert_eq!(
        completed.terminal_outcome,
        Some(serde_json::json!({"answer": "guided"}))
    );
    let now = chrono::Utc::now().timestamp_millis();
    let memory = storage
        .claim_next_memory_record("user-1", "sync", now, now + 10_000)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(memory.payload["content"], "guided");
    assert!(memory.payload["metadata"]
        .get("local_agent_step_claim")
        .is_none());
}

#[tokio::test]
async fn scheduler_materializes_and_completes_a_ready_task() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage));
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .try_handle(envelope(
            HostCommand::CreateTaskGraph(CreateTaskGraphCommand {
                graph_id: "graph-scheduler".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation".to_string(),
                source_entity_id: "conversation-1".to_string(),
                tasks: vec![LocalTaskSpec {
                    task_id: "task-scheduler".to_string(),
                    title: "Scheduled task".to_string(),
                    profile_key: "test_success".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: serde_json::json!({"message": "hello"}),
                    max_iterations: 4,
                }],
                dependencies: Vec::new(),
            }),
            "create-task-graph",
        ))
        .await
        .expect("create graph");
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register("test_success", SuccessProfile)
        .expect("profile");
    let scheduler = LocalAgentScheduler::new(Arc::clone(&runtime), profiles, "user-1", "worker-1")
        .expect("scheduler");

    assert!(matches!(
        scheduler.run_once().await.expect("run task"),
        SchedulerTick::Committed(_)
    ));
    let graph = runtime
        .try_handle(envelope(
            HostCommand::GetTaskGraph(GetTaskGraphCommand {
                owner_user_id: "user-1".to_string(),
                graph_id: "graph-scheduler".to_string(),
            }),
            "get-task-graph",
        ))
        .await
        .expect("get graph");
    let HostResult::TaskGraph { graph } = graph else {
        panic!("expected task graph")
    };
    assert_eq!(graph.tasks[0].status, LocalTaskStatus::Succeeded);
    assert!(graph.tasks[0].active_run_id.is_none());
}
