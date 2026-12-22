// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_ports::LocalMemoryOutboxStore;
use chatos_local_agent_protocol::LocalMemorySyncStatus;
use std::time::{Duration, Instant};

struct SelectiveWriter(mpsc::UnboundedSender<(String, Instant)>);

#[async_trait]
impl MemoryRecordWriter for SelectiveWriter {
    async fn save_record(&self, input: SaveRecordInput) -> Result<(), String> {
        let id = input.message_id.unwrap();
        self.0.send((id.clone(), Instant::now())).unwrap();
        if id.starts_with("bad") {
            Err("record rejected".into())
        } else {
            Ok(())
        }
    }
}

#[tokio::test]
async fn retrying_one_record_does_not_starve_an_already_queued_conversation() {
    let (status, _) = deliver(&[("bad-a", "a"), ("good-b1", "b"), ("good-b2", "b")]).await;
    assert_eq!(status.synced_count, 2);
    assert_eq!(status.retry_scheduled_count, 1);
    assert_eq!(status.pending_count, 0);
    assert!(status.next_retry_at_unix_ms.is_some());
}

#[tokio::test]
async fn consecutive_rejections_slow_delivery_without_stopping_the_queue() {
    let (status, attempts) = deliver(&[
        ("bad-a", "a"),
        ("bad-b", "b"),
        ("bad-c", "c"),
        ("good-d", "d"),
    ])
    .await;
    assert!(attempts[2] - attempts[1] >= Duration::from_millis(100));
    assert!(attempts[3] - attempts[2] >= Duration::from_millis(200));
    assert_eq!(status.synced_count, 1);
    assert_eq!(status.retry_scheduled_count, 3);
    assert_eq!(status.pending_count, 0);
}

async fn deliver(records: &[(&str, &str)]) -> (LocalMemorySyncStatus, Vec<Instant>) {
    let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let runtime = Arc::new(LocalAgentRuntime::new(storage.clone()));
    runtime.initialize("user-1").await.unwrap();
    let writer =
        LocalMemoryOutboxWriter::with_clock(storage.clone(), "local_agent", Arc::new(|| Ok(1_000)))
            .unwrap();
    // All conversations use the same agent thread. No further enqueue wakes
    // the worker after it has scheduled the first record for a five-second retry.
    for &(id, conversation) in records {
        writer
            .save_record(
                SaveRecordInput::user_message("shared-thread", "hi")
                    .with_message_id(id)
                    .with_conversation_turn_id(format!("turn-{conversation}"))
                    .with_metadata(json!({"tenant_id":"user-1", "conversation_id":conversation})),
            )
            .await
            .unwrap();
    }
    let (sent, mut received) = mpsc::unbounded_channel();
    let worker =
        LocalMemorySyncWorker::new(storage.clone(), Arc::new(SelectiveWriter(sent)), "user-1")
            .unwrap();
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles.register("main_chat", SuccessProfile).unwrap();
    let scheduler =
        LocalAgentScheduler::new(runtime.clone(), profiles, "user-1", "model-worker").unwrap();
    let coordinator = LocalAgentHostCoordinator::new(runtime, "user-1", Some(scheduler), None)
        .unwrap()
        .with_memory_sync_worker(worker)
        .unwrap();
    let (shutdown, receiver) = watch::channel(false);
    let runner = tokio::spawn(async move { coordinator.run_until_shutdown(receiver).await });
    let result = tokio::time::timeout(Duration::from_secs(3), async {
        let mut attempts = Vec::new();
        for &(id, _) in records {
            let (received_id, at) = received.recv().await.unwrap();
            assert_eq!(received_id, id);
            attempts.push(at);
        }
        attempts
    })
    .await;
    shutdown.send(true).unwrap();
    runner.await.unwrap().unwrap();
    let attempts =
        result.expect("other conversations must drain before the failed record's retry deadline");
    let status = storage
        .get_memory_sync_status("user-1", "local_agent")
        .await
        .unwrap();
    (status, attempts)
}
