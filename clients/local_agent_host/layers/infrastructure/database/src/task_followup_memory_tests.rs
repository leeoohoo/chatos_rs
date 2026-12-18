// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_ports::{LocalMemoryOutboxStore, LocalMemoryRunClaim};
use sqlx::{sqlite::SqliteConnectOptions, Connection};
use std::time::Duration;

async fn stage(
    storage: &SqliteClientStorage,
    claim: &LocalAgentRunClaim,
    text: &str,
    now: i64,
) -> Result<(), ClientStorageError> {
    storage
        .stage_step_memory_record(
            &LocalMemoryRunClaim {
                run_id: claim.run.run_id.clone(),
                claim_token: claim.claim_token.clone(),
                version: claim.run.version,
            },
            &format!("{}:assistant:{}", claim.run.run_id, claim.run.iteration),
            "user-1",
            "chatos",
            "root",
            &json!({"content": text}),
            now,
        )
        .await
}

async fn assert_not_syncable(storage: &SqliteClientStorage, now: i64) {
    assert!(storage
        .claim_next_memory_record("user-1", "sync", now, now + 100_000)
        .await
        .unwrap()
        .is_none());
}

async fn staged_count(storage: &SqliteClientStorage) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM local_agent_step_memory")
        .fetch_one(&storage.pool)
        .await
        .unwrap()
}

#[tokio::test]
async fn model_reply_is_saved_after_a_competing_writer_releases_the_lock() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("client.sqlite");
    let options = SqliteConnectOptions::new()
        .filename(&path)
        .create_if_missing(true)
        .foreign_keys(true)
        .journal_mode(sqlx::sqlite::SqliteJournalMode::Wal)
        .busy_timeout(Duration::ZERO);
    let storage = SqliteClientStorage::connect_with_options(
        options.clone(),
        Some((&path, false)),
        path.with_extension("artifacts"),
        path.with_extension("artifact-staging"),
        None,
        1,
    )
    .await
    .unwrap();
    let claim = fixture(&storage).await;
    let mut competing_writer = SqliteConnection::connect_with(&options).await.unwrap();
    let transaction = competing_writer
        .begin_with("BEGIN IMMEDIATE")
        .await
        .unwrap();

    let save_reply = stage(&storage, &claim, "model reply", 7_000);
    tokio::pin!(save_reply);
    tokio::select! {
        biased;
        result = &mut save_reply => panic!("reply completed while the writer held the lock: {result:?}"),
        _ = tokio::time::sleep(Duration::from_millis(100)) => {}
    }
    transaction.rollback().await.unwrap();
    save_reply.await.unwrap();

    assert_eq!(staged_count(&storage).await, 1);
    let done = transition(&claim, LocalAgentRunStatus::Succeeded, "reply-after-busy");
    let run = storage
        .apply_transition(&idempotency("reply-after-busy"), &done)
        .await
        .unwrap();
    assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
    let record = storage
        .claim_next_memory_record("user-1", "sync", 21_000, 30_000)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(record.payload["content"], "model reply");
    assert_not_syncable(&storage, 21_001).await;
}

#[tokio::test]
async fn explicit_hold_discards_old_memory_before_or_after_model_reply_and_reuses_iteration() {
    for reply_before_interrupt in [true, false] {
        let storage = SqliteClientStorage::connect_memory().await.unwrap();
        let old = fixture(&storage).await;
        if reply_before_interrupt {
            stage(&storage, &old, "obsolete reply", 7_000)
                .await
                .unwrap();
            assert_eq!(staged_count(&storage).await, 1);
            assert_not_syncable(&storage, 8_000).await;
        }
        guide(&storage, "followup-memory").await;
        hold_all(&storage, "followup-memory", 10_001).await;
        assert_eq!(staged_count(&storage).await, 0);
        assert!(matches!(
            stage(&storage, &old, "late obsolete reply", 10_001).await,
            Err(ClientStorageError::Conflict(_))
        ));
        blocked(&storage).await;
        guide(&storage, "release-memory-review").await;
        assert_eq!(
            claim(&storage, "release-memory-main", 12_100)
                .await
                .unwrap()
                .run
                .run_id,
            "run-original"
        );
        storage
            .resolve_task_followup(
                &idempotency("release-memory"),
                &unchanged("release-memory-review"),
                13_000,
            )
            .await
            .unwrap();
        let resumed = claim(&storage, "resumed-memory", 14_000).await.unwrap();
        assert_eq!(resumed.run.iteration, old.run.iteration);
        stage(&storage, &resumed, "current reply", 15_000)
            .await
            .unwrap();
        // Idempotent duplicates are allowed, differing content still conflicts.
        stage(&storage, &resumed, "current reply", 15_001)
            .await
            .unwrap();
        assert!(matches!(
            stage(&storage, &resumed, "different reply", 15_002).await,
            Err(ClientStorageError::Conflict(_))
        ));
        assert_not_syncable(&storage, 16_000).await;
        let command = idempotency("commit-memory");
        let done = transition(&resumed, LocalAgentRunStatus::Succeeded, "memory-done");
        let run = storage.apply_transition(&command, &done).await.unwrap();
        assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
        assert_eq!(staged_count(&storage).await, 0);
        storage.apply_transition(&command, &done).await.unwrap();
        let record = storage
            .claim_next_memory_record("user-1", "sync", 21_000, 30_000)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(record.payload["content"], "current reply");
        assert_eq!(
            record.record_id,
            format!("{}:assistant:{}", old.run.run_id, old.run.iteration)
        );
        assert_not_syncable(&storage, 21_001).await;
    }
}

#[tokio::test]
async fn failed_run_commit_rolls_back_memory_publication_and_recovery_discards_staging() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let old = fixture(&storage).await;
    stage(&storage, &old, "uncommitted reply", 7_000)
        .await
        .unwrap();
    let mut expired = transition(&old, LocalAgentRunStatus::Succeeded, "expired");
    expired.occurred_at_unix_ms = 200_000;
    assert!(matches!(
        storage
            .apply_transition(&idempotency("expired"), &expired)
            .await,
        Err(ClientStorageError::Conflict(_))
    ));
    assert_not_syncable(&storage, 200_001).await;
    assert_eq!(staged_count(&storage).await, 1);
    assert!(stage(&storage, &old, "late reply", 200_002).await.is_err());
    storage
        .recover_expired_claims("user-1", 200_003)
        .await
        .unwrap();
    assert_eq!(staged_count(&storage).await, 0);
    assert_not_syncable(&storage, 200_004).await;
}

#[tokio::test]
async fn cancelling_a_run_discards_staged_memory() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let old = fixture(&storage).await;
    stage(&storage, &old, "cancelled reply", 7_000)
        .await
        .unwrap();
    storage
        .cancel_run(
            &idempotency("cancel-memory"),
            &old.run.run_id,
            Some(old.run.version),
            "stop",
            "cancel-memory",
            8_000,
        )
        .await
        .unwrap();
    assert_eq!(staged_count(&storage).await, 0);
    assert_not_syncable(&storage, 9_000).await;
    assert!(stage(&storage, &old, "late reply", 9_001).await.is_err());
}
