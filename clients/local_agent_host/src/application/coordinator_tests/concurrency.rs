// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn coordinator_executes_independent_model_runs_concurrently() {
    let storage = Arc::new(
        SqliteClientStorage::connect_memory()
            .await
            .expect("storage"),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage));
    runtime.initialize("user-1").await.expect("initialize");
    for index in 0..4 {
        runtime
            .try_handle(HostRequestEnvelope {
                protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
                command_id: format!("create-concurrent-{index}"),
                command: HostCommand::CreateRun(CreateRunCommand {
                    run_id: format!("run-concurrent-{index}"),
                    owner_user_id: "user-1".to_string(),
                    owner_entity_type: "conversation".to_string(),
                    owner_entity_id: format!("conversation-{index}"),
                    profile_key: "concurrent".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: json!({"message": format!("work-{index}")}),
                    max_iterations: 4,
                }),
            })
            .await
            .expect("create concurrent Run");
    }
    let started = Arc::new(AtomicUsize::new(0));
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register(
            "concurrent",
            ConcurrentSuccessProfile {
                barrier: Arc::new(Barrier::new(4)),
                started: Arc::clone(&started),
            },
        )
        .expect("profile");
    let scheduler =
        LocalAgentScheduler::new(Arc::clone(&runtime), profiles, "user-1", "model-worker")
            .expect("scheduler");
    let coordinator =
        LocalAgentHostCoordinator::new(Arc::clone(&runtime), "user-1", Some(scheduler), None)
            .expect("coordinator")
            .with_maximum_concurrent_work_items(4)
            .expect("four model slots");
    let (_shutdown_tx, shutdown_rx) = watch::channel(false);

    tokio::time::timeout(
        Duration::from_secs(2),
        coordinator.drain_ready_work(&shutdown_rx),
    )
    .await
    .expect("four model Runs should reach the barrier together")
    .expect("drain concurrent Runs");

    assert_eq!(started.load(Ordering::SeqCst), 4);
    for index in 0..4 {
        let run = runtime
            .get_run_for_host_worker(&format!("run-concurrent-{index}"))
            .await
            .expect("get Run")
            .expect("persisted Run");
        assert_eq!(run.status.as_str(), "succeeded");
    }
}

#[tokio::test]
async fn coordinator_refills_an_idle_slot_when_a_run_arrives_mid_execution() {
    let storage = Arc::new(
        SqliteClientStorage::connect_memory()
            .await
            .expect("storage"),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage));
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .try_handle(HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: "create-first".to_string(),
            command: HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-first".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation".to_string(),
                owner_entity_id: "conversation-first".to_string(),
                profile_key: "late-arrival".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({"message": "first"}),
                max_iterations: 4,
            }),
        })
        .await
        .expect("create first Run");

    let first_started = Arc::new(Notify::new());
    let release_first = Arc::new(Notify::new());
    let second_started = Arc::new(Notify::new());
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register(
            "late-arrival",
            LateArrivalProfile {
                first_started: Arc::clone(&first_started),
                release_first: Arc::clone(&release_first),
                second_started: Arc::clone(&second_started),
            },
        )
        .expect("profile");
    let scheduler =
        LocalAgentScheduler::new(Arc::clone(&runtime), profiles, "user-1", "model-worker")
            .expect("scheduler");
    let coordinator = Arc::new(
        LocalAgentHostCoordinator::new(Arc::clone(&runtime), "user-1", Some(scheduler), None)
            .expect("coordinator")
            .with_maximum_concurrent_work_items(2)
            .expect("two work slots"),
    );
    let (shutdown_sender, shutdown_receiver) = watch::channel(false);
    let coordinator_task = tokio::spawn({
        let coordinator = Arc::clone(&coordinator);
        async move { coordinator.run_until_shutdown(shutdown_receiver).await }
    });

    tokio::time::timeout(Duration::from_secs(1), first_started.notified())
        .await
        .expect("first Run started");
    runtime
        .try_handle(HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: "create-second".to_string(),
            command: HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-second".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation".to_string(),
                owner_entity_id: "conversation-second".to_string(),
                profile_key: "late-arrival".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({"message": "second"}),
                max_iterations: 4,
            }),
        })
        .await
        .expect("create second Run");
    coordinator.wake();

    tokio::time::timeout(Duration::from_secs(1), second_started.notified())
        .await
        .expect("an idle slot should claim the late-arriving Run");

    release_first.notify_one();
    tokio::time::timeout(Duration::from_secs(1), async {
        loop {
            let first = runtime
                .get_run_for_host_worker("run-first")
                .await
                .expect("read first Run")
                .expect("first Run");
            let second = runtime
                .get_run_for_host_worker("run-second")
                .await
                .expect("read second Run")
                .expect("second Run");
            if first.status == chatos_local_agent_protocol::LocalAgentRunStatus::Succeeded
                && second.status == chatos_local_agent_protocol::LocalAgentRunStatus::Succeeded
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("both Runs completed");

    shutdown_sender.send(true).expect("shutdown");
    coordinator.wake();
    coordinator_task
        .await
        .expect("coordinator task")
        .expect("coordinator shutdown");
}

#[tokio::test]
async fn coordinator_executes_independent_tool_calls_concurrently() {
    let storage = Arc::new(
        SqliteClientStorage::connect_memory()
            .await
            .expect("storage"),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage));
    runtime.initialize("user-1").await.expect("initialize");
    for index in 0..4 {
        runtime
            .try_handle(HostRequestEnvelope {
                protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
                command_id: format!("create-tool-run-{index}"),
                command: HostCommand::CreateRun(CreateRunCommand {
                    run_id: format!("tool-run-{index}"),
                    owner_user_id: "user-1".to_string(),
                    owner_entity_type: "conversation".to_string(),
                    owner_entity_id: format!("tool-conversation-{index}"),
                    profile_key: "tool-test".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: json!({"message": format!("tool-work-{index}")}),
                    max_iterations: 4,
                }),
            })
            .await
            .expect("create tool Run");
        let HostResult::Claim { claim: Some(claim) } = runtime
            .try_handle(HostRequestEnvelope {
                protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
                command_id: format!("claim-tool-run-{index}"),
                command: HostCommand::ClaimNextRun(ClaimNextRunCommand {
                    owner_user_id: "user-1".to_string(),
                    worker_id: "model-worker".to_string(),
                    lease_duration_ms: 30_000,
                }),
            })
            .await
            .expect("claim tool Run")
        else {
            panic!("expected tool Run claim")
        };
        runtime
            .try_handle(HostRequestEnvelope {
                protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
                command_id: format!("wait-for-tool-{index}"),
                command: HostCommand::CommitStep(CommitStepCommand {
                    owner_user_id: "user-1".to_string(),
                    run_id: claim.run.run_id,
                    claim_token: claim.claim_token,
                    expected_version: claim.run.version,
                    outcome: LocalAgentStepOutcome::WaitForTool {
                        batch_id: format!("tool-batch-{index}"),
                        tool_calls: vec![LocalAgentToolCall {
                            call_id: format!("tool-call-{index}"),
                            tool_name: "concurrent_tool".to_string(),
                            arguments: json!({"index": index}),
                            side_effecting: false,
                            requires_approval: false,
                        }],
                        checkpoint: json!({"index": index}),
                    },
                }),
            })
            .await
            .expect("commit tool batch");
    }
    let started = Arc::new(AtomicUsize::new(0));
    let mut tools = LocalToolRegistry::new();
    tools
        .register(
            "concurrent_tool",
            ConcurrentToolExecutor {
                barrier: Arc::new(Barrier::new(4)),
                started: Arc::clone(&started),
            },
        )
        .expect("register concurrent tool");
    let scheduler = LocalToolScheduler::new(Arc::clone(&runtime), tools, "user-1", "tool-worker")
        .expect("tool scheduler");
    let coordinator =
        LocalAgentHostCoordinator::new(Arc::clone(&runtime), "user-1", None, Some(scheduler))
            .expect("coordinator")
            .with_maximum_concurrent_work_items(4)
            .expect("four tool slots");
    let (_shutdown_tx, shutdown_rx) = watch::channel(false);

    tokio::time::timeout(
        Duration::from_secs(2),
        coordinator.drain_ready_work(&shutdown_rx),
    )
    .await
    .expect("four tool calls should reach the barrier together")
    .expect("drain concurrent tools");

    assert_eq!(started.load(Ordering::SeqCst), 4);
}
