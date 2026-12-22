// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

#[path = "device/facts.rs"]
mod facts;
#[path = "device/summary.rs"]
mod summary;

use chatos_memory_core::{sync::SyncKey, Error, LocalMemory, Scope};
use memory_engine_sdk::{ComposeContextPolicy, EngineRecord, ProjectHistoryQuery};
use serde_json::json;
use sqlx::postgres::{PgConnectOptions, PgPoolOptions};
use std::str::FromStr;

async fn open_pool(schema: &str) -> sqlx::PgPool {
    let lease = chatos_desktop_postgres::DatabaseLease::acquire().unwrap();
    let options = PgConnectOptions::from_str(&lease.url().unwrap())
        .unwrap()
        .options([("search_path", schema)]);
    let pool = PgPoolOptions::new()
        .max_connections(1)
        .after_connect(move |_, _| {
            let _ = &lease;
            Box::pin(async { Ok(()) })
        })
        .connect_with(options)
        .await
        .unwrap();
    sqlx::query(sqlx::AssertSqlSafe(format!(
        "CREATE SCHEMA IF NOT EXISTS {schema}"
    )))
    .execute(&pool)
    .await
    .unwrap();
    pool
}

async fn pool() -> sqlx::PgPool {
    open_pool(&format!("test_{}", uuid::Uuid::new_v4().simple())).await
}
async fn device() -> LocalMemory {
    let p = pool().await;
    LocalMemory::open(p.clone(), p, "account", "chatos")
        .await
        .unwrap()
}
fn scope() -> Scope {
    Scope {
        thread: "t".into(),
        agent: "alice".into(),
        project: "project:p".into(),
    }
}
fn turn(n: u32) -> Vec<EngineRecord> {
    ["user","assistant"].into_iter().enumerate().map(|(i,role)|serde_json::from_value(json!({
        "id":format!("{n:06}-{i}"),"thread_id":"t","source_id":"chatos","tenant_id":"account",
        "role":role,"record_type":"message","content":format!("记忆引擎 客户端 {n} {role}"),
        "metadata":{"agent_id":"alice","conversation_id":"chat","conversation_turn_id":n.to_string(),
           "thread_kind":"main_chat","memory_project_id":"p","response_id":"NO_RESPONSE",
           "reasoning":"NO_REASONING","api_key":"NO_SECRET","task_runner_async":{"status":"NO_SNAPSHOT"}},
        "created_at":"2026-12-18T12:34:56+08:00"
    })).unwrap()).collect()
}
fn query(s: &str) -> ProjectHistoryQuery {
    ProjectHistoryQuery {
        query: Some(s.into()),
        message_id: None,
        offset: None,
        cursor: None,
    }
}
fn policy() -> ComposeContextPolicy {
    ComposeContextPolicy {
        max_memory_tokens: 1000,
        max_thread_summary_tokens: 800,
        max_recent_record_tokens: 800,
        max_project_memory_tokens: 0,
        max_agent_memory_tokens: 0,
    }
}
async fn compose(db: &LocalMemory) -> memory_engine_sdk::ComposeContextResponse {
    db.compose(&scope(), None, "rev", &policy()).await.unwrap()
}

#[tokio::test]
async fn durable_history_and_literal_search() {
    let schema = format!("test_{}", uuid::Uuid::new_v4().simple());
    let p = open_pool(&schema).await;
    let db = LocalMemory::open(p.clone(), p.clone(), "account", "chatos")
        .await
        .unwrap();
    let records = (1..=515).flat_map(turn).collect::<Vec<_>>();
    assert_eq!(db.import(&scope(), &records).await.unwrap(), 1030);
    assert_eq!(db.import(&scope(), &records[..4]).await.unwrap(), 0);
    p.close().await;
    let p = open_pool(&schema).await;
    let db = LocalMemory::open(p.clone(), p, "account", "chatos")
        .await
        .unwrap();
    let mut before = None;
    let mut ids = std::collections::HashSet::new();
    loop {
        let page = db
            .transcript("t", "chat", before.as_deref(), 43)
            .await
            .unwrap();
        assert_eq!(page.turns.len() * 2, page.records.len());
        for r in page.records {
            assert!(ids.insert(r.id));
        }
        before = page.before;
        if before.is_none() {
            break;
        }
    }
    assert_eq!(ids.len(), 1030);
    for term in ["记忆", "记忆引擎", "客户端 515"] {
        let page = db.project_history("project:p", &query(term)).await.unwrap();
        assert!(!page.messages.is_empty());
    }
    for term in ["%", "_", "OR \"", "记忆\"", "NO_SECRET"] {
        assert!(db
            .project_history("project:p", &query(term))
            .await
            .unwrap()
            .messages
            .is_empty());
    }
    let mut q = query("记忆");
    let page = db.project_history("project:p", &q).await.unwrap();
    q.cursor = page.next_cursor;
    let next = db.project_history("project:p", &q).await.unwrap();
    assert!(next
        .messages
        .iter()
        .all(|r| !page.messages.iter().any(|p| p.message_id == r.message_id)));
    assert!(db.project_history("project:q", &q).await.is_err());
}

#[tokio::test]
async fn boundaries_and_atomic_units() {
    let db = device().await;
    let mut bad = turn(1);
    bad[1].tenant_id = "another".into();
    assert!(db.import(&scope(), &bad).await.is_err());
    assert_eq!(db.epoch().await.unwrap(), 0);
    let mut r = turn(1);
    r[1].metadata.as_mut().unwrap()["memory_project_id"] = json!("q");
    assert!(db.import(&scope(), &r).await.is_err());
    db.import(&scope(), &turn(1)).await.unwrap();
    let mut changed = turn(1);
    changed[0].content = "changed".into();
    assert!(matches!(
        db.import(&scope(), &changed).await,
        Err(Error::Conflict)
    ));
    let response = compose(&db).await;
    assert_eq!(response.recent_records.len(), 2);
    assert!(!serde_json::to_string(&response).unwrap().contains("NO_"));
    assert!(db
        .compose(&scope(), Some("1"), "rev", &policy())
        .await
        .unwrap()
        .recent_records
        .is_empty());
    let p = ComposeContextPolicy {
        max_recent_record_tokens: 30,
        ..policy()
    };
    let small = db.compose(&scope(), None, "rev", &p).await.unwrap();
    assert!(small.meta.needs_compaction && small.recent_records.is_empty());
    let s = Scope {
        project: "project:q".into(),
        ..scope()
    };
    assert!(db
        .compose(&s, None, "rev", &policy())
        .await
        .unwrap()
        .recent_records
        .is_empty());
    let other = Scope {
        agent: "mallory".into(),
        ..scope()
    };
    assert!(db.request_summary(&other).await.is_err());
}

#[tokio::test]
async fn stale_generation_and_partial_withdrawal() {
    let db = device().await;
    db.import(&scope(), &turn(1)).await.unwrap();
    db.import(&scope(), &turn(2)).await.unwrap();
    assert!(db.claim(4096).await.unwrap().is_none());
    db.request_summary(&scope()).await.unwrap();
    let job = db.claim(4096).await.unwrap().unwrap();
    assert_eq!(job.input.len(), 4);
    assert!(db.claim(4096).await.unwrap().is_none());
    db.forget(&scope(), "chat", "1").await.unwrap();
    assert!(!db.current(&job).await.unwrap());
    assert!(matches!(
        db.finish(job, Some("old".into())).await,
        Err(Error::Stale)
    ));
    assert_eq!(db.import(&scope(), &turn(1)).await.unwrap(), 0);
    db.request_summary(&scope()).await.unwrap();
    let job = db.claim(4096).await.unwrap().unwrap();
    db.finish(job, Some("new".into())).await.unwrap();
    let ctx = compose(&db).await;
    assert_eq!(ctx.blocks[0].text, "new");
    assert!(ctx.recent_records.is_empty());
    assert!(db
        .compose(&scope(), Some("2"), "rev", &policy())
        .await
        .unwrap()
        .blocks
        .is_empty());
    db.forget(&scope(), "chat", "2").await.unwrap();
    assert!(compose(&db).await.blocks.is_empty());
    assert!(db
        .project_history("project:p", &query("记忆引擎"))
        .await
        .unwrap()
        .messages
        .is_empty());
}

#[tokio::test]
async fn encrypted_replication_is_atomic_idempotent_and_delete_wins() {
    let a = device().await;
    let b = device().await;
    let key = SyncKey::new(&[7; 32]).unwrap();
    a.import(&scope(), &turn(1)).await.unwrap();
    a.request_summary(&scope()).await.unwrap();
    let job = a.claim(512).await.unwrap().unwrap();
    a.finish(job, Some("secret summary".into())).await.unwrap();
    let page = a.prepare_upload(&key, 64).await.unwrap().unwrap();
    let mut frames = page.envelopes.clone();
    assert_eq!(frames.len(), 3);
    frames.reverse();
    let events = frames
        .iter()
        .cloned()
        .enumerate()
        .map(|(i, e)| (i as i64 + 1, e))
        .collect::<Vec<_>>();
    let mut corrupt = events.clone();
    corrupt[2].1.ciphertext[0] ^= 1;
    assert!(matches!(
        b.apply_page(&key, 0, &corrupt).await,
        Err(Error::Authentication)
    ));
    assert_eq!(b.pull_cursor().await.unwrap(), 0);
    assert_eq!(b.epoch().await.unwrap(), 0);
    let p = pool().await;
    let other = LocalMemory::open(p.clone(), p, "account-b", "chatos")
        .await
        .unwrap();
    assert!(matches!(
        other.apply_page(&key, 0, &events).await,
        Err(Error::Authentication)
    ));
    assert!(b.apply_page(&key, 0, &events[1..]).await.is_err());
    b.apply_page(&key, 0, &events).await.unwrap();
    assert!(b.prepare_upload(&key, 64).await.unwrap().is_none());
    assert_eq!(compose(&b).await.blocks[0].text, "secret summary");
    assert!(!serde_json::to_string(&compose(&b).await)
        .unwrap()
        .contains("NO_"));
    let epoch = b.epoch().await.unwrap();
    b.apply_page(&key, 3, &[(4, frames[0].clone())])
        .await
        .unwrap();
    assert_eq!(b.epoch().await.unwrap(), epoch);
    assert!(b.apply_page(&key, 0, &events).await.is_err());
    a.confirm_upload(page).await.unwrap();
    b.forget(&scope(), "chat", "1").await.unwrap();
    let deleted = b.prepare_upload(&key, 32).await.unwrap().unwrap();
    let tombstone = deleted.envelopes[0].clone();
    a.apply_page(&key, 0, &[(1, tombstone.clone())])
        .await
        .unwrap();
    assert!(compose(&a).await.blocks.is_empty());
    let late = device().await;
    late.apply_page(
        &key,
        0,
        &[
            (1, tombstone),
            (2, frames[0].clone()),
            (3, frames[1].clone()),
            (4, frames[2].clone()),
        ],
    )
    .await
    .unwrap();
    let ctx = compose(&late).await;
    assert!(ctx.blocks.is_empty() && ctx.recent_records.is_empty());
}

#[tokio::test]
async fn new_turn_does_not_cancel_frozen_inputs_and_late_followup_reopens_coverage() {
    let db = device().await;
    db.import(&scope(), &turn(1)).await.unwrap();
    db.request_summary(&scope()).await.unwrap();
    let g = db.claim(1024).await.unwrap().unwrap();
    db.import(&scope(), &turn(2)).await.unwrap();
    assert!(db.current(&g).await.unwrap());
    db.finish(g, Some("first".into())).await.unwrap();
    let ctx = compose(&db).await;
    assert_eq!(ctx.blocks.len(), 1);
    assert_eq!(ctx.recent_records.len(), 2);
    let mut followup = turn(1);
    followup[0].id = "followup".into();
    db.import(&scope(), &followup[..1]).await.unwrap();
    let ctx = compose(&db).await;
    assert!(ctx.blocks.is_empty());
    assert_eq!(ctx.recent_records.len(), 5);
}

#[tokio::test]
async fn concurrently_generated_overlapping_ranges_converge() {
    let key = SyncKey::new(&[9; 32]).unwrap();
    let a = device().await;
    let b = device().await;
    for (db, range, text) in [(&a, 1..=3, "one-three"), (&b, 3..=4, "three-four")] {
        db.import(&scope(), &range.flat_map(turn).collect::<Vec<_>>())
            .await
            .unwrap();
        db.request_summary(&scope()).await.unwrap();
        let g = db.claim(2048).await.unwrap().unwrap();
        db.finish(g, Some(text.into())).await.unwrap();
    }
    for (src, dst) in [(&a, &b), (&b, &a)] {
        let mut frames = src
            .prepare_upload(&key, 128)
            .await
            .unwrap()
            .unwrap()
            .envelopes;
        frames.reverse();
        let events = frames
            .into_iter()
            .enumerate()
            .map(|(i, e)| (i as i64 + 1, e))
            .collect::<Vec<_>>();
        dst.apply_page(&key, 0, &events).await.unwrap();
    }
    for db in [&a, &b] {
        let ctx = compose(db).await;
        assert_eq!(ctx.blocks.len(), 1);
        assert_eq!(ctx.blocks[0].text, "one-three");
        assert_eq!(ctx.recent_records.len(), 2);
        db.forget(&scope(), "chat", "3").await.unwrap();
        let ctx = compose(db).await;
        assert!(ctx.blocks.is_empty());
        assert_eq!(ctx.recent_records.len(), 6);
    }
}

#[tokio::test]
async fn independent_sources_can_share_one_account_database() {
    let p = pool().await;
    let first = LocalMemory::open(p.clone(), p.clone(), "account", "chatos")
        .await
        .unwrap();
    let other = LocalMemory::open(p.clone(), p, "account", "other")
        .await
        .unwrap();
    first.import(&scope(), &turn(1)).await.unwrap();
    assert!(other
        .transcript("t", "chat", None, 5)
        .await
        .unwrap()
        .records
        .is_empty());
    assert!(other.import(&scope(), &turn(1)).await.is_err());
}

#[tokio::test]
async fn enrollment_separates_device_credentials_from_recovery_and_owner() {
    use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
    use chatos_memory_core::replica::{recovery_code, Replica};
    let db = device().await;
    let code = recovery_code().unwrap();
    let (first, action) = Replica::enroll(&db, &code).unwrap();
    let (other, _) = Replica::enroll(&db, &code).unwrap();
    assert_ne!(first.device(), other.device());
    let stored = first.credential().unwrap();
    let (packet, _) = first.begin(&db, action).await.unwrap();
    let wire = serde_json::to_string(&packet).unwrap();
    let internal = String::from_utf8(B64.decode(&stored).unwrap()).unwrap();
    assert!(!internal.contains(&code[5..]) && !wire.contains(&code[5..]));
    let fields: serde_json::Value = serde_json::from_str(&internal).unwrap();
    for key in ["encryption", "device_seed"] {
        assert!(!wire.contains(fields[key].as_str().unwrap()));
    }
    assert_eq!(
        Replica::restore(&db, &stored).unwrap().device(),
        first.device()
    );
    let p = pool().await;
    let wrong = LocalMemory::open(p.clone(), p, "another", "chatos")
        .await
        .unwrap();
    assert!(Replica::restore(&wrong, &stored).is_err());
}
