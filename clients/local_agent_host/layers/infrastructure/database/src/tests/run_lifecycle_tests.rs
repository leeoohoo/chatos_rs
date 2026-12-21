// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_ports::LocalMemoryRunClaim;

#[tokio::test]
async fn dispatched_model_attempts_do_not_reset_when_ownership_expires() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    storage
        .create_run(&command("create", "create"), &run(1_000), "created")
        .await
        .unwrap();
    for (attempt, start) in [(1, 2_000), (2, 4_000)] {
        let key = format!("claim-{attempt}");
        let claim = storage
            .claim_next_run(
                &command(&key, "claim"),
                "user-1",
                "worker-1",
                &key,
                start,
                start + 1_000,
                &format!("claimed-{attempt}"),
            )
            .await
            .unwrap()
            .unwrap();
        assert_eq!(claim.run.iteration, 1);
        assert_eq!(claim.run.model_attempt, attempt);
        assert!(storage
            .register_model_dispatch(&claim, 2, start)
            .await
            .unwrap());
        storage
            .recover_expired_claims("user-1", start + 1_001)
            .await
            .unwrap();
    }
    let failed = storage.get_run("run-1").await.unwrap().unwrap();
    assert_eq!(failed.status, LocalAgentRunStatus::Failed);
    assert_eq!(
        failed.terminal_outcome.unwrap()["detail"]["reason_code"],
        "model_attempts_exhausted"
    );
}

#[tokio::test]
async fn saved_model_step_and_its_memory_survive_expiry_and_database_reopen() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("client.sqlite");
    let storage = SqliteClientStorage::connect_file(&path).await.unwrap();
    storage
        .create_run(&command("create", "create"), &run(1_000), "created")
        .await
        .unwrap();
    let claim = storage
        .claim_next_run(
            &command("claim-1", "claim"),
            "user-1",
            "worker-1",
            "token-1",
            2_000,
            3_000,
            "claimed-1",
        )
        .await
        .unwrap()
        .unwrap();
    assert!(storage
        .register_model_dispatch(&claim, 1, 2_001)
        .await
        .unwrap());
    storage
        .stage_step_memory_record(
            &LocalMemoryRunClaim {
                run_id: claim.run.run_id.clone(),
                claim_token: claim.claim_token.clone(),
                version: claim.run.version,
            },
            "model-reply",
            "user-1",
            "source",
            "thread",
            &serde_json::json!({"content":"saved"}),
            2_002,
        )
        .await
        .unwrap();
    let expected = serde_json::json!({"stage":"response", "data":{"content":"saved"}});
    storage
        .save_model_step(&claim, &expected, 2_003)
        .await
        .unwrap();
    drop(storage);

    let storage = SqliteClientStorage::connect_file(&path).await.unwrap();
    let recovered = storage
        .claim_next_run(
            &command("claim-2", "claim"),
            "user-1",
            "worker-2",
            "token-2",
            4_000,
            5_000,
            "claimed-2",
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(recovered.run.model_attempt, 1);
    assert_eq!(
        storage.load_model_step(&recovered).await.unwrap(),
        Some(expected)
    );
    assert!(storage.load_model_step(&claim).await.unwrap().is_none());
    let count: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM local_agent_step_memory WHERE claim_token = 'token-2' AND record_id = 'model-reply'",
    ).fetch_one(&storage.pool).await.unwrap();
    assert_eq!(count, 1);
}

#[tokio::test]
async fn large_checkpoint_is_compressed_at_rest_and_loaded_losslessly() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    storage
        .create_run(&command("create", "create"), &run(1_000), "created")
        .await
        .unwrap();
    let claim = storage
        .claim_next_run(
            &command("claim", "claim"),
            "user-1",
            "worker-1",
            "token-1",
            2_000,
            12_000,
            "claimed",
        )
        .await
        .unwrap()
        .unwrap();
    let checkpoint = serde_json::json!({
        "response": {
            "request_input_items": [{
                "type": "function_call_output",
                "call_id": "call-1",
                "output": "T".repeat(1_000_000)
            }]
        }
    });
    let updated = storage
        .apply_transition(
            &command("continue", "continue"),
            &RunTransition {
                run_id: claim.run.run_id.clone(),
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                expected_status: LocalAgentRunStatus::ModelRunning,
                next_status: LocalAgentRunStatus::ContinuationReady,
                next_model_attempt: 1,
                next_attempt_at_unix_ms: None,
                pending_tool_batch: None,
                tool_batch: None,
                checkpoint: Some(checkpoint.clone()),
                clear_continuation_input: true,
                terminal_outcome: None,
                event_id: "continued".into(),
                event_type: "continuation_requested".into(),
                event_payload: serde_json::json!({"reason": "test"}),
                occurred_at_unix_ms: 2_001,
            },
        )
        .await
        .unwrap();

    let stored: Vec<u8> =
        sqlx::query_scalar("SELECT checkpoint_json FROM local_agent_runs WHERE run_id = ?")
            .bind(&claim.run.run_id)
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    assert!(stored.starts_with(b"chatos-checkpoint-gzip-v1\0"));
    assert!(stored.len() < 768 * 1_024);
    assert_eq!(updated.checkpoint, checkpoint);
    assert_eq!(
        storage
            .get_run(&claim.run.run_id)
            .await
            .unwrap()
            .unwrap()
            .checkpoint,
        checkpoint
    );
}

#[tokio::test]
async fn transport_events_only_attach_to_the_current_model_claim() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    storage
        .create_run(&command("create-1", "create"), &run(1_000), "event-created")
        .await
        .unwrap();
    let claim = storage
        .claim_next_run(
            &command("claim-1", "claim"),
            "user-1",
            "worker-1",
            "token-1",
            2_000,
            12_000,
            "event-claimed",
        )
        .await
        .unwrap()
        .unwrap();
    let phase = serde_json::json!({"phase":"response_headers","elapsed_ms":6});
    storage
        .record_model_transport_phase(&(&claim).into(), "headers", &phase, 2_006)
        .await
        .unwrap();
    let body_ended = serde_json::json!({
        "phase": "response_body_ended", "diagnostic": {"reason":"eof"}
    });
    storage
        .record_model_transport_phase(&(&claim).into(), "body-ended", &body_ended, 2_007)
        .await
        .unwrap();
    let compact =
        serde_json::json!({"phase":"compaction_started", "diagnostic":{"threshold":922000}});
    storage
        .record_model_transport_phase(&(&claim).into(), "compaction", &compact, 2_008)
        .await
        .unwrap();
    let mut stale = claim.clone();
    stale.claim_token = "old-token".to_string();
    storage
        .record_model_transport_phase(&(&stale).into(), "stale", &phase, 2_007)
        .await
        .unwrap();
    storage
        .record_model_transport_phase(&(&claim).into(), "expired", &phase, 12_000)
        .await
        .unwrap();

    let events = storage
        .list_events(0, 100, Some(&claim.run.run_id))
        .await
        .unwrap();
    let model_events = events
        .iter()
        .filter(|event| event.event_type == "model_transport_phase")
        .collect::<Vec<_>>();
    assert_eq!(model_events.len(), 2);
    assert_eq!(model_events[1].payload, compact);
    assert_eq!(model_events[0].created_at_unix_ms, 2_006);
    assert_eq!(model_events[0].payload, phase);
    let diagnostic = events
        .iter()
        .find(|event| event.event_type == "model_step_diagnostic")
        .expect("response body diagnostic");
    assert_eq!(diagnostic.payload, body_ended);
    assert_eq!(
        storage
            .get_run(&claim.run.run_id)
            .await
            .unwrap()
            .unwrap()
            .version,
        claim.run.version
    );
}

#[tokio::test]
async fn create_and_claim_are_atomic_and_idempotent() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    let created = storage
        .create_run(&command("create-1", "create"), &run(1_000), "event-created")
        .await
        .expect("create");
    assert_eq!(
        storage
            .next_retry_at("user-1")
            .await
            .expect("retry deadline"),
        None
    );
    let replay = storage
        .create_run(&command("create-1", "create"), &run(1_000), "ignored")
        .await
        .expect("replay");
    assert_eq!(created, replay);

    let claim = storage
        .claim_next_run(
            &command("claim-1", "claim"),
            "user-1",
            "worker-1",
            "token-1",
            2_000,
            12_000,
            "event-claimed",
        )
        .await
        .expect("claim")
        .expect("claimed run");
    assert_eq!(claim.run.status, LocalAgentRunStatus::ModelRunning);
    assert_eq!(claim.run.iteration, 1);
    assert_eq!(claim.run.version, 2);
    assert!(storage
        .claim_next_run(
            &command("claim-2", "claim-next"),
            "user-1",
            "worker-2",
            "token-2",
            2_001,
            12_001,
            "event-unused",
        )
        .await
        .expect("second claim")
        .is_none());

    storage
        .apply_transition(
            &command("retry-1", "retry"),
            &RunTransition {
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                expected_status: LocalAgentRunStatus::ModelRunning,
                next_status: LocalAgentRunStatus::RetryScheduled,
                next_model_attempt: 2,
                next_attempt_at_unix_ms: Some(20_000),
                pending_tool_batch: None,
                tool_batch: None,
                checkpoint: None,
                clear_continuation_input: false,
                terminal_outcome: None,
                event_id: "event-retry".to_string(),
                event_type: "run_retry_scheduled".to_string(),
                event_payload: serde_json::json!({"next_attempt_at_unix_ms": 20_000}),
                occurred_at_unix_ms: 2_002,
            },
        )
        .await
        .expect("schedule retry");
    assert_eq!(
        storage
            .next_retry_at("user-1")
            .await
            .expect("retry deadline"),
        Some(20_000)
    );
}

#[tokio::test]
async fn expired_model_step_is_requeued_without_user_review() {
    let database_path = std::env::temp_dir().join(format!(
        "chatos-local-agent-storage-{}.sqlite",
        Uuid::new_v4()
    ));
    let storage = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("storage");
    storage
        .create_run(&command("create-1", "create"), &run(1_000), "event-created")
        .await
        .expect("create");
    storage
        .claim_next_run(
            &command("claim-1", "claim"),
            "user-1",
            "worker-1",
            &Uuid::new_v4().to_string(),
            2_000,
            3_000,
            "event-claimed",
        )
        .await
        .expect("claim");
    storage.pool.close().await;
    drop(storage);

    let storage = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("reopened storage");
    assert_eq!(
        storage
            .recover_expired_claims("user-1", 3_001)
            .await
            .expect("recover"),
        1
    );
    let recovered = storage.get_run("run-1").await.expect("get").expect("run");
    assert_eq!(recovered.status, LocalAgentRunStatus::ModelReady);
    assert_eq!(recovered.iteration, 0);
    assert!(recovered.claim_token.is_none());
    let events = storage
        .list_events(0, 100, Some("run-1"))
        .await
        .expect("events");
    let requeued = events
        .iter()
        .find(|event| event.event_type == "claim_expired_requeued")
        .expect("expired claim event");
    assert_eq!(requeued.payload["run_version"], recovered.version - 1);
    assert_eq!(requeued.payload["claim_until_unix_ms"], 3_000);
    assert_eq!(requeued.payload["expired_for_ms"], 1);
    storage.pool.close().await;
    drop(storage);
    for path in [
        database_path.clone(),
        database_path.with_extension("sqlite-wal"),
        database_path.with_extension("sqlite-shm"),
    ] {
        if let Err(error) = std::fs::remove_file(&path) {
            assert_eq!(error.kind(), std::io::ErrorKind::NotFound);
        }
    }
}

#[tokio::test]
async fn recovery_claiming_and_retry_deadlines_are_owner_scoped() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    for (run_id, owner) in [("run-user-1", "user-1"), ("run-user-2", "user-2")] {
        storage
            .create_run(
                &command(&format!("create-{run_id}"), &format!("create-{run_id}")),
                &owned_run(run_id, owner, 1_000),
                &format!("event-create-{run_id}"),
            )
            .await
            .expect("create run");
        storage
            .claim_next_run(
                &command(&format!("claim-{run_id}"), &format!("claim-{run_id}")),
                owner,
                &format!("worker-{owner}"),
                &format!("token-{owner}"),
                2_000,
                3_000,
                &format!("event-claim-{run_id}"),
            )
            .await
            .expect("claim run")
            .expect("claimed run");
    }

    assert_eq!(
        storage
            .next_retry_at("user-1")
            .await
            .expect("user-1 claim expiry"),
        Some(3_000)
    );
    assert_eq!(
        storage
            .next_retry_at("user-2")
            .await
            .expect("user-2 claim expiry"),
        Some(3_000)
    );

    assert_eq!(
        storage
            .recover_expired_claims("user-1", 3_001)
            .await
            .expect("recover user-1"),
        1
    );
    assert_eq!(
        storage
            .get_run("run-user-1")
            .await
            .expect("get user-1")
            .expect("user-1 run")
            .status,
        LocalAgentRunStatus::ModelReady
    );
    assert_eq!(
        storage
            .get_run("run-user-2")
            .await
            .expect("get user-2")
            .expect("user-2 run")
            .status,
        LocalAgentRunStatus::ModelRunning
    );

    storage
        .claim_next_run(
            &command("claim-user-1-again", "claim-user-1-again"),
            "user-1",
            "worker-user-1",
            "token-user-1-again",
            4_000,
            5_000,
            "event-claim-user-1-again",
        )
        .await
        .expect("claim without cross-account recovery");
    assert_eq!(
        storage
            .get_run("run-user-2")
            .await
            .expect("get user-2")
            .expect("user-2 run")
            .status,
        LocalAgentRunStatus::ModelRunning
    );

    sqlx::query(
        "UPDATE local_agent_runs SET status = 'retry_scheduled', \
         next_attempt_at_unix_ms = CASE owner_user_id \
           WHEN 'user-1' THEN 20_000 ELSE 10_000 END, \
         claim_token = NULL, claim_until_unix_ms = NULL",
    )
    .execute(&storage.pool)
    .await
    .expect("schedule retries");
    assert_eq!(
        storage.next_retry_at("user-1").await.expect("user-1 retry"),
        Some(20_000)
    );
    assert_eq!(
        storage.next_retry_at("user-2").await.expect("user-2 retry"),
        Some(10_000)
    );
}

#[tokio::test]
async fn tool_recovery_is_owner_scoped() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    for (run_id, owner) in [("run-user-1", "user-1"), ("run-user-2", "user-2")] {
        storage
            .create_run(
                &command(&format!("create-{run_id}"), &format!("create-{run_id}")),
                &owned_run(run_id, owner, 1_000),
                &format!("event-create-{run_id}"),
            )
            .await
            .expect("create run");
        sqlx::query("UPDATE local_agent_runs SET status = 'waiting_tool_result' WHERE run_id = ?")
            .bind(run_id)
            .execute(&storage.pool)
            .await
            .expect("set waiting tool");
        sqlx::query(
            "INSERT INTO local_agent_tool_invocations(\
               invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
               side_effecting, status, version, claim_token, claim_until_unix_ms, \
               created_at_unix_ms, updated_at_unix_ms\
             ) VALUES(?, ?, 'batch-1', 'call-1', 'read_file', '{}', 0, 'running', \
               1, ?, 3_000, 1_000, 2_000)",
        )
        .bind(format!("invocation-{owner}"))
        .bind(run_id)
        .bind(format!("tool-token-{owner}"))
        .execute(&storage.pool)
        .await
        .expect("insert running tool");
    }

    assert_eq!(
        storage
            .next_retry_at("user-1")
            .await
            .expect("user-1 claim expiry"),
        Some(3_000)
    );
    assert_eq!(
        storage
            .next_retry_at("user-2")
            .await
            .expect("user-2 claim expiry"),
        Some(3_000)
    );

    assert_eq!(
        storage
            .recover_expired_tool_claims("user-1", 3_001)
            .await
            .expect("recover user-1 tools"),
        1
    );
    let statuses: Vec<(String, String)> = sqlx::query_as(
        "SELECT invocation_id, status FROM local_agent_tool_invocations ORDER BY invocation_id",
    )
    .fetch_all(&storage.pool)
    .await
    .expect("tool statuses");
    assert_eq!(
        statuses,
        vec![
            ("invocation-user-1".to_string(), "pending".to_string()),
            ("invocation-user-2".to_string(), "running".to_string()),
        ]
    );

    storage
        .claim_next_tool(
            &command("claim-user-1-tool", "claim-user-1-tool"),
            "user-1",
            "tool-worker-user-1",
            "tool-token-user-1-next",
            4_000,
            5_000,
            "event-claim-user-1-tool",
            None,
            &[],
            None,
        )
        .await
        .expect("claim user-1 tool")
        .expect("claimed user-1 tool");
    let user_2_status: String = sqlx::query_scalar(
        "SELECT status FROM local_agent_tool_invocations WHERE invocation_id = ?",
    )
    .bind("invocation-user-2")
    .fetch_one(&storage.pool)
    .await
    .expect("user-2 tool status");
    assert_eq!(user_2_status, "running");
}

mod receipts;

#[tokio::test]
async fn exclusive_restart_recovers_only_model_claims_without_open_tools() {
    for (saved, open_tool) in [(false, false), (true, false), (false, true)] {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("client.sqlite");
        let storage = SqliteClientStorage::connect_file(&path).await.unwrap();
        storage
            .create_run(&command("create", "create"), &run(1000), "created")
            .await
            .unwrap();
        let claim = storage
            .claim_next_run(
                &command("claim-1", "claim"),
                "user-1",
                "worker-1",
                "token-1",
                2000,
                302000,
                "claimed-1",
            )
            .await
            .unwrap()
            .unwrap();
        assert!(storage
            .register_model_dispatch(&claim, 2, 2001)
            .await
            .unwrap());
        let response = serde_json::json!({"stage":"response","data":{"content":"already saved"}});
        if saved {
            storage
                .save_model_step(&claim, &response, 2002)
                .await
                .unwrap();
        }
        if open_tool {
            sqlx::query(
                "INSERT INTO local_agent_tool_invocations(invocation_id,run_id,batch_id,call_id,tool_name,arguments_json,side_effecting,requires_approval,approval_status,status,version,created_at_unix_ms,updated_at_unix_ms)
                 VALUES('write','run-1','batch','call','write_file','{}',1,0,'not_required','pending',1,2002,2002)"
            ).execute(&storage.pool).await.unwrap();
        }
        storage.pool.close().await;
        drop(storage);
        let storage = SqliteClientStorage::connect_file(&path).await.unwrap();
        assert_eq!(
            storage
                .recover_expired_claims("user-1", 3000)
                .await
                .unwrap(),
            0
        );
        assert_eq!(
            storage
                .expire_previous_host_model_claims("different-owner", 3000)
                .await
                .unwrap(),
            0
        );
        let expected = u64::from(!open_tool);
        assert_eq!(
            storage
                .expire_previous_host_model_claims("user-1", 3000)
                .await
                .unwrap(),
            expected
        );
        assert_eq!(
            storage
                .recover_expired_claims("user-1", 3001)
                .await
                .unwrap(),
            expected
        );
        if open_tool {
            assert_eq!(
                storage
                    .get_run("run-1")
                    .await
                    .unwrap()
                    .unwrap()
                    .claim_until_unix_ms,
                Some(302000)
            );
            continue;
        }
        let next = storage
            .claim_next_run(
                &command("claim-2", "claim"),
                "user-1",
                "worker-2",
                "token-2",
                3002,
                303002,
                "claimed-2",
            )
            .await
            .unwrap()
            .unwrap();
        assert_eq!(next.run.iteration, 1);
        assert_eq!(next.run.model_attempt, if saved { 1 } else { 2 });
        assert_eq!(
            storage.load_model_step(&next).await.unwrap(),
            saved.then_some(response)
        );
    }
}
