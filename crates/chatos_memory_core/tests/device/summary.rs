// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

async fn due(p: &sqlx::SqlitePool) {
    sqlx::query("UPDATE mem_jobs SET due_ms=0")
        .execute(p)
        .await
        .unwrap();
}

fn pending_tokens(records: &[EngineRecord]) -> usize {
    let input: Vec<_> = records
        .iter()
        .map(|r| chatos_memory_core::SummaryInput {
            role: r.role.clone(),
            text: r.content.clone(),
        })
        .collect();
    memory_engine_sdk::estimate_text_tokens(&serde_json::to_string(&input).unwrap())
}

#[tokio::test]
async fn automatic_summary_uses_the_full_pending_window_before_batch_limits() {
    let p = pool().await;
    let db = LocalMemory::open(p.clone(), p.clone(), "account", "chatos")
        .await
        .unwrap();
    let mut records = (1..=65).flat_map(turn).collect::<Vec<_>>();
    records[0].content.push_str("中英文\n\"escaped\" \\ test");
    let threshold = pending_tokens(&records);
    // Include one large incomplete turn. Its bytes must not count towards the threshold.
    let mut incomplete = turn(66);
    incomplete[0].content = "x".repeat(10_000);
    db.import(&scope(), &incomplete[..1]).await.unwrap();
    db.import(&scope(), &records[..128]).await.unwrap();
    due(&p).await;
    assert!(db
        .claim_for_model(threshold, threshold / 2)
        .await
        .unwrap()
        .is_none());
    db.import(&scope(), &records[128..]).await.unwrap();
    due(&p).await;
    let job = db
        .claim_for_model(threshold, threshold / 2)
        .await
        .unwrap()
        .unwrap();
    assert!(!job.input.is_empty() && job.input.len() < 128);
    assert!(
        memory_engine_sdk::estimate_text_tokens(&serde_json::to_string(&job.input).unwrap())
            <= threshold / 2
    );
    db.finish(job, Some("summarized".into())).await.unwrap();
    due(&p).await;
    assert!(db.claim(threshold).await.unwrap().is_none());
    // The uncovered tail is still available to a manual or compose-budget request.
    db.request_summary(&scope()).await.unwrap();
    assert!(db.claim(threshold).await.unwrap().is_some());
}

#[tokio::test]
async fn below_threshold_never_runs_on_time_alone_and_forced_retry_keeps_its_intent() {
    let p = pool().await;
    let db = LocalMemory::open(p.clone(), p.clone(), "account", "chatos")
        .await
        .unwrap();
    let records = turn(1);
    db.import(&scope(), &records).await.unwrap();
    due(&p).await;
    assert!(db
        .claim(pending_tokens(&records) + 1)
        .await
        .unwrap()
        .is_none());
    assert_eq!(compose(&db).await.recent_records.len(), 2);
    db.request_summary(&scope()).await.unwrap();
    let job = db.claim(28_672).await.unwrap().unwrap();
    db.finish(job, None).await.unwrap();
    assert!(db.claim(28_672).await.unwrap().is_none());
    due(&p).await;
    let retry = db.claim(28_672).await.unwrap().unwrap();
    assert_eq!(retry.input.len(), 2);
    db.finish(retry, Some("manual".into())).await.unwrap();
    db.import(&scope(), &turn(2)).await.unwrap();
    due(&p).await;
    assert!(db.claim(28_672).await.unwrap().is_none());
}

#[tokio::test]
async fn missing_window_uses_a_complete_batch_or_explicit_request() {
    let p = pool().await;
    let db = LocalMemory::open(p.clone(), p.clone(), "account", "chatos")
        .await
        .unwrap();
    let mut records = (1..=64).flat_map(turn).collect::<Vec<_>>();
    records[0].content = "x".repeat(100_000);
    db.import(&scope(), &records[..126]).await.unwrap();
    due(&p).await;
    assert!(db.claim_without_window().await.unwrap().is_none());
    db.import(&scope(), &records[126..]).await.unwrap();
    due(&p).await;
    let job = db.claim_without_window().await.unwrap().unwrap();
    assert_eq!(job.input.len(), 128);
    db.finish(job, Some("batch".into())).await.unwrap();
    db.import(&scope(), &turn(65)).await.unwrap();
    db.request_summary(&scope()).await.unwrap();
    assert_eq!(
        db.claim_without_window()
            .await
            .unwrap()
            .unwrap()
            .input
            .len(),
        2
    );
}

#[tokio::test]
async fn smaller_rejected_summary_batch_only_covers_the_sent_turns() {
    let p = pool().await;
    let db = LocalMemory::open(p.clone(), p, "account", "chatos")
        .await
        .unwrap();
    let records = (1..=3).flat_map(turn).collect::<Vec<_>>();
    db.import(&scope(), &records).await.unwrap();
    db.request_summary(&scope()).await.unwrap();
    let mut job = db.claim_without_window().await.unwrap().unwrap();
    assert!(job.reduce_after_context_rejection());
    assert!(!job.reduce_after_context_rejection());
    assert_eq!(job.input.len(), 2);
    let summarized = job.input[0].text.clone();
    db.finish(job, Some("partial".into())).await.unwrap();
    db.request_summary(&scope()).await.unwrap();
    let tail = db.claim_without_window().await.unwrap().unwrap();
    assert_eq!(tail.input.len(), 4);
    assert!(tail.input.iter().all(|item| item.text != summarized));
}
