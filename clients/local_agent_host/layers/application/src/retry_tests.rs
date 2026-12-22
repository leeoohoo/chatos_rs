// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_client_storage::PostgresClientStorage;
use chatos_local_agent_protocol::{
    ClaimNextRunCommand, CommitStepCommand, CreateRunCommand, LocalAgentRunClaim, ResumeRunCommand,
    LOCAL_AGENT_PROTOCOL_VERSION,
};
use serde_json::json;
use std::sync::atomic::{AtomicI64, Ordering};

fn envelope(command_id: &str, command: HostCommand) -> HostRequestEnvelope {
    HostRequestEnvelope {
        protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
        command_id: command_id.to_string(),
        command,
    }
}

#[tokio::test]
async fn retry_preserves_the_next_model_attempt_across_claims() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let clock = Arc::new(AtomicI64::new(10_000));
    let runtime_clock = Arc::clone(&clock);
    let runtime = LocalAgentRuntime::with_clock(
        storage,
        Arc::new(move || Ok(runtime_clock.load(Ordering::Acquire))),
    );
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .handle(envelope(
            "create",
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-retry".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation".to_string(),
                owner_entity_id: "conversation-1".to_string(),
                profile_key: "main_chat".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({"message": "hello"}),
                max_iterations: 4,
            }),
        ))
        .await;
    let claimed = runtime
        .try_handle(envelope(
            "claim-1",
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "worker-1".to_string(),
                lease_duration_ms: 10_000,
            }),
        ))
        .await
        .expect("claim");
    let HostResult::Claim { claim: Some(claim) } = claimed else {
        panic!("expected claim")
    };
    let waiting = runtime
        .try_handle(envelope(
            "wait-user",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                outcome: LocalAgentStepOutcome::WaitForUser {
                    prompt: json!({"question": "continue?"}),
                    checkpoint: json!({"response": "checkpoint"}),
                },
            }),
        ))
        .await
        .expect("wait for user");
    let HostResult::Run { run: waiting } = waiting else {
        panic!("expected waiting run")
    };
    let resumed = runtime
        .try_handle(envelope(
            "resume",
            HostCommand::ResumeRun(ResumeRunCommand {
                owner_user_id: "user-1".to_string(),
                run_id: waiting.run_id,
                expected_version: waiting.version,
                expected_status: LocalAgentRunStatus::WaitingUser,
                reason: "user replied".to_string(),
                input: json!({"answer": "yes"}),
            }),
        ))
        .await
        .expect("resume");
    let HostResult::Run { run: resumed } = resumed else {
        panic!("expected resumed run")
    };
    let expected_continuation = resumed.continuation_input.expect("continuation");
    let claimed = runtime
        .try_handle(envelope(
            "claim-2",
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "worker-1".to_string(),
                lease_duration_ms: 10_000,
            }),
        ))
        .await
        .expect("claim continuation");
    let HostResult::Claim { claim: Some(claim) } = claimed else {
        panic!("expected continuation claim")
    };
    let scheduled = runtime
        .try_handle(envelope(
            "retry-1",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                outcome: LocalAgentStepOutcome::Retry {
                    retry_input_items: None,
                    resume_at_unix_ms: 11_000,
                    next_model_attempt: 2,
                    reason: "provider busy".to_string(),
                },
            }),
        ))
        .await
        .expect("schedule retry");
    let HostResult::Run { run } = scheduled else {
        panic!("expected run")
    };
    assert_eq!(run.model_attempt, 2);
    assert_eq!(run.continuation_input, Some(expected_continuation.clone()));

    clock.store(11_000, Ordering::Release);
    let reclaimed = runtime
        .try_handle(envelope(
            "claim-3",
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "worker-1".to_string(),
                lease_duration_ms: 10_000,
            }),
        ))
        .await
        .expect("reclaim");
    let HostResult::Claim { claim: Some(claim) } = reclaimed else {
        panic!("expected retry claim")
    };
    assert_eq!(claim.run.model_attempt, 2);
    assert_eq!(claim.run.continuation_input, Some(expected_continuation));
}

#[tokio::test]
async fn memory_context_retries_keep_the_deadline_and_leave_model_attempts_available() {
    let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let clock = Arc::new(AtomicI64::new(10_000));
    let runtime_clock = Arc::clone(&clock);
    let runtime = LocalAgentRuntime::with_clock(
        storage,
        Arc::new(move || Ok(runtime_clock.load(Ordering::Acquire))),
    );
    runtime.initialize("user-1").await.unwrap();
    runtime
        .try_handle(envelope(
            "create",
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-memory-retry".into(),
                owner_user_id: "user-1".into(),
                owner_entity_type: "conversation".into(),
                owner_entity_id: "conversation-1".into(),
                profile_key: "main_chat".into(),
                model_config_ref: "model-1".into(),
                model_config_revision: "revision-1".into(),
                capability_policy_revision: "policy-1".into(),
                input: json!({"message": "hello"}),
                max_iterations: 1,
            }),
        ))
        .await
        .unwrap();
    let claim = |index: u32| {
        runtime.try_handle(envelope(
            &format!("claim-{index}"),
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".into(),
                worker_id: "worker-1".into(),
                lease_duration_ms: 30_000,
            }),
        ))
    };
    let commit = |index: u32, claim: LocalAgentRunClaim, outcome| {
        runtime.try_handle(envelope(
            &format!("commit-{index}"),
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".into(),
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                outcome,
            }),
        ))
    };

    for index in 0..7 {
        let HostResult::Claim { claim: Some(next) } = claim(index).await.unwrap() else {
            panic!("expected a Memory retry claim");
        };
        assert_eq!(next.run.iteration, 1);
        assert_eq!(next.run.model_attempt, 1);
        assert_eq!(
            next.memory_context_deadline_unix_ms,
            (index != 0).then_some(100_000)
        );
        let resume_at = clock.load(Ordering::Acquire) + 5_000;
        let HostResult::Run { run } = commit(
            index,
            next,
            LocalAgentStepOutcome::RetryMemoryContext {
                resume_at_unix_ms: resume_at,
                deadline_unix_ms: 100_000,
            },
        )
        .await
        .unwrap() else {
            panic!("expected a scheduled retry");
        };
        assert_eq!(run.status, LocalAgentRunStatus::RetryScheduled);
        assert_eq!(run.iteration, 0);
        assert_eq!(run.model_attempt, 1);
        clock.store(resume_at, Ordering::Release);
    }

    let HostResult::Claim {
        claim: Some(interrupted),
    } = claim(7).await.unwrap()
    else {
        panic!("expected an interrupted Memory retry claim");
    };
    assert_eq!(interrupted.memory_context_deadline_unix_ms, Some(100_000));
    clock.store(
        interrupted.run.claim_until_unix_ms.unwrap() + 1,
        Ordering::Release,
    );
    let HostResult::Claim { claim: Some(next) } = claim(9).await.unwrap() else {
        panic!("expected the still-available first model attempt");
    };
    assert_eq!(next.memory_context_deadline_unix_ms, Some(100_000));
    assert_eq!(next.run.iteration, 1);
    assert_eq!(next.run.model_attempt, 1);
    let resume_at = clock.load(Ordering::Acquire) + 1_000;
    commit(
        7,
        next,
        LocalAgentStepOutcome::Retry {
            retry_input_items: None,
            resume_at_unix_ms: resume_at,
            next_model_attempt: 2,
            reason: "provider busy".into(),
        },
    )
    .await
    .unwrap();
    clock.store(resume_at, Ordering::Release);
    let HostResult::Claim { claim: Some(next) } = claim(8).await.unwrap() else {
        panic!("expected the provider retry");
    };
    assert_eq!(next.memory_context_deadline_unix_ms, None);
    assert_eq!(next.run.iteration, 1);
    assert_eq!(next.run.model_attempt, 2);

    let resume_at = clock.load(Ordering::Acquire) + 5_000;
    let HostResult::Run { run } = commit(
        8,
        next,
        LocalAgentStepOutcome::RetryMemoryContext {
            resume_at_unix_ms: resume_at,
            deadline_unix_ms: resume_at + 85_000,
        },
    )
    .await
    .unwrap() else {
        panic!("expected a Memory retry on the last permitted model iteration");
    };
    assert_eq!(run.status, LocalAgentRunStatus::RetryScheduled);
    assert_eq!(run.iteration, 0);
    assert_eq!(run.model_attempt, 2);
}
