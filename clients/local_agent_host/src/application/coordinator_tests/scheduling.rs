// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn ready_tool_is_not_stranded_behind_slow_model_backlog() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage));
    runtime.initialize("user-1").await.expect("initialize");

    runtime
        .try_handle(HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: "create-tool-owner".to_string(),
            command: HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-tool-owner".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation".to_string(),
                owner_entity_id: "conversation-tool".to_string(),
                profile_key: "mixed".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({"message": "tool owner"}),
                max_iterations: 4,
            }),
        })
        .await
        .expect("create Tool owner Run");
    let HostResult::Claim {
        claim: Some(tool_owner_claim),
    } = runtime
        .try_handle(HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: "claim-tool-owner".to_string(),
            command: HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "fixture-model-worker".to_string(),
                lease_duration_ms: 30_000,
            }),
        })
        .await
        .expect("claim Tool owner Run")
    else {
        panic!("expected Tool owner claim")
    };
    runtime
        .try_handle(HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: "enqueue-ready-tool".to_string(),
            command: HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: tool_owner_claim.run.run_id,
                claim_token: tool_owner_claim.claim_token,
                expected_version: tool_owner_claim.run.version,
                outcome: LocalAgentStepOutcome::WaitForTool {
                    batch_id: "mixed-batch".to_string(),
                    tool_calls: vec![LocalAgentToolCall {
                        call_id: "mixed-tool-call".to_string(),
                        tool_name: "signaling_tool".to_string(),
                        arguments: json!({}),
                        side_effecting: false,
                        requires_approval: false,
                    }],
                    checkpoint: json!({"phase": "waiting_for_tool"}),
                },
            }),
        })
        .await
        .expect("enqueue ready Tool");

    for index in 0..2 {
        runtime
            .try_handle(HostRequestEnvelope {
                protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
                command_id: format!("create-slow-model-{index}"),
                command: HostCommand::CreateRun(CreateRunCommand {
                    run_id: format!("run-slow-model-{index}"),
                    owner_user_id: "user-1".to_string(),
                    owner_entity_type: "conversation".to_string(),
                    owner_entity_id: format!("conversation-slow-{index}"),
                    profile_key: "mixed".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: json!({"message": index}),
                    max_iterations: 4,
                }),
            })
            .await
            .expect("create slow model Run");
    }

    let (model_started_tx, mut model_started_rx) = mpsc::unbounded_channel();
    let model_release = Arc::new(Notify::new());
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register(
            "mixed",
            BlockingMixedProfile {
                started: model_started_tx,
                release: Arc::clone(&model_release),
            },
        )
        .expect("mixed profile");
    let model_scheduler = LocalAgentScheduler::new(
        Arc::clone(&runtime),
        profiles,
        "user-1",
        "mixed-model-worker",
    )
    .expect("model scheduler");
    let tool_started = Arc::new(Notify::new());
    let mut tools = LocalToolRegistry::new();
    tools
        .register(
            "signaling_tool",
            SignalingToolExecutor {
                started: Arc::clone(&tool_started),
            },
        )
        .expect("signaling Tool");
    let tool_scheduler =
        LocalToolScheduler::new(Arc::clone(&runtime), tools, "user-1", "mixed-tool-worker")
            .expect("tool scheduler");
    let coordinator = Arc::new(
        LocalAgentHostCoordinator::new(
            Arc::clone(&runtime),
            "user-1",
            Some(model_scheduler),
            Some(tool_scheduler),
        )
        .expect("coordinator")
        .with_maximum_concurrent_work_items(2)
        .expect("two shared slots"),
    );
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let coordinator_task = tokio::spawn({
        let coordinator = Arc::clone(&coordinator);
        async move { coordinator.run_until_shutdown(shutdown_rx).await }
    });
    coordinator.wake();

    tokio::time::timeout(Duration::from_secs(1), model_started_rx.recv())
        .await
        .expect("a model Run started")
        .expect("model start event");
    tokio::time::timeout(Duration::from_secs(1), tool_started.notified())
        .await
        .expect("ready Tool must receive a shared slot while model work is blocked");
    tokio::time::timeout(Duration::from_secs(1), model_started_rx.recv())
        .await
        .expect("the released Tool slot refills with the second model Run")
        .expect("second model start event");

    model_release.notify_waiters();
    shutdown_tx.send(true).expect("shutdown");
    coordinator.wake();
    coordinator_task
        .await
        .expect("coordinator task")
        .expect("coordinator shutdown");
}

#[test]
fn read_only_ipc_does_not_wake_scheduler_or_signal_activity() {
    let commands = [
        HostCommand::Health,
        HostCommand::SetSchedulerPressure(
            chatos_local_agent_protocol::SetSchedulerPressureCommand {
                pressure_level:
                    chatos_local_agent_protocol::LocalAgentResourcePressureLevel::Elevated,
                target_concurrent_work_items: 1,
            },
        ),
        HostCommand::SetSchedulerAdmission(
            chatos_local_agent_protocol::SetSchedulerAdmissionCommand {
                accepting_new_work: false,
            },
        ),
        HostCommand::GetEventCursor(GetEventCursorCommand {
            owner_user_id: "user-1".to_string(),
        }),
        HostCommand::ListEvents(ListEventsCommand {
            owner_user_id: "user-1".to_string(),
            after_cursor: 0,
            limit: 100,
            run_id: None,
            event_type: None,
            newest_first: false,
            payload_mode: chatos_local_agent_protocol::LocalAgentEventPayloadMode::Full,
        }),
    ];
    for command in commands {
        assert!(!command_wakes_scheduler(&command));
        assert_eq!(
            command_activity_signal_policy(&command),
            ActivitySignalPolicy::Never
        );
    }

    let tool_claim = HostCommand::ClaimNextTool(ClaimNextToolCommand {
        owner_user_id: "user-1".to_string(),
        worker_id: "native-worker".to_string(),
        lease_duration_ms: 10_000,
        include_tool_names: None,
        exclude_tool_names: Vec::new(),
        execution_route: None,
    });
    assert!(!command_wakes_scheduler(&tool_claim));
    assert_eq!(
        command_activity_signal_policy(&tool_claim),
        ActivitySignalPolicy::ToolClaimed
    );
    assert!(!response_signals_activity(
        ActivitySignalPolicy::ToolClaimed,
        &HostResponseEnvelope::success(
            "empty-tool-claim".to_string(),
            HostResult::ToolClaim { claim: None },
        )
    ));

    let tool_renewal = HostCommand::RenewToolClaim(RenewToolClaimCommand {
        owner_user_id: "user-1".to_string(),
        invocation_id: "invocation-1".to_string(),
        claim_token: "claim-1".to_string(),
        expected_version: 2,
        lease_duration_ms: 10_000,
    });
    assert!(!command_wakes_scheduler(&tool_renewal));
    assert_eq!(
        command_activity_signal_policy(&tool_renewal),
        ActivitySignalPolicy::Never
    );
}
