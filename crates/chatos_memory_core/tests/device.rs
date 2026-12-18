// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chatos_memory_core::{sync::SyncKey, Error, LocalMemory, Scope};
use memory_engine_sdk::{ComposeContextPolicy, EngineRecord, ProjectHistoryQuery};
use serde_json::json;
use sqlx::sqlite::{SqliteConnectOptions, SqlitePoolOptions};

async fn pool() -> sqlx::SqlitePool {
    SqlitePoolOptions::new()
        .max_connections(1)
        .connect("sqlite::memory:")
        .await
        .unwrap()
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
    let tmp = tempfile::tempdir().unwrap();
    let open = || {
        SqlitePoolOptions::new().max_connections(1).connect_with(
            SqliteConnectOptions::new()
                .filename(tmp.path().join("local.db"))
                .create_if_missing(true),
        )
    };
    let p = open().await.unwrap();
    let db = LocalMemory::open(p.clone(), p.clone(), "account", "chatos")
        .await
        .unwrap();
    let records = (1..=515).flat_map(turn).collect::<Vec<_>>();
    assert_eq!(db.import(&scope(), &records).await.unwrap(), 1030);
    assert_eq!(db.import(&scope(), &records[..4]).await.unwrap(), 0);
    p.close().await;
    let p = open().await.unwrap();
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

#[tokio::test]
async fn long_facts_and_corrections_survive_sync_and_use_the_recall_budget() {
    use memory_engine_sdk::{MemoryReviewAction as Action, MemoryReviewScope as Layer};
    let db = device().await;
    let scope = scope();
    db.import(&scope, &turn(1)).await.unwrap();
    db.request_summary(&scope).await.unwrap();
    let job = db.claim(4096).await.unwrap().unwrap();
    let name = "项目规范".repeat(20);
    let value = "保留完整内容。".repeat(200);
    let result = json!({"summary":"规范","facts":[
        {"scope":"thread","key":name,"value":value},
        {"scope":"thread","key":"bad\nkey","value":"invalid identifier"},
        {"scope":"thread","key":"empty","value":"  "}
    ]});
    db.finish(job, Some(result.to_string())).await.unwrap();
    let facts = db.review(&scope, Layer::Thread).await.unwrap();
    assert_eq!(facts.len(), 1);
    let fact = &facts[0];
    assert_eq!(fact.fact_key, name);
    assert_eq!(fact.value, value);

    let operation = uuid::Uuid::new_v4().to_string();
    let correct = |replacement| {
        db.change(
            &scope,
            Layer::Thread,
            &fact.fact_id,
            &operation,
            fact.revision,
            Action::Correct { replacement },
        )
    };
    assert!(matches!(
        correct(" \n ".into()).await,
        Err(Error::Invalid("replacement"))
    ));
    let replacement = "更正后的项目规范。\n".repeat(300);
    correct(replacement.clone()).await.unwrap();

    let key = SyncKey::new(&[42; 32]).unwrap();
    let page = db.prepare_upload(&key, 64).await.unwrap().unwrap();
    let frames = page
        .envelopes
        .into_iter()
        .enumerate()
        .map(|(i, envelope)| (i as i64 + 1, envelope))
        .collect::<Vec<_>>();
    let peer = device().await;
    peer.apply_page(&key, 0, &frames).await.unwrap();
    let small = compose(&peer).await;
    assert!(!small.blocks.iter().any(|b| b.block_id == fact.fact_id));
    let restored = peer.review(&scope, Layer::Thread).await.unwrap().remove(0);
    assert_eq!(restored.fact_key, name);
    assert_eq!(restored.value, replacement);
    assert!(restored.corrected);
    let large = ComposeContextPolicy {
        max_memory_tokens: 4096,
        max_thread_summary_tokens: 4096,
        ..policy()
    };
    let ctx = peer.compose(&scope, None, "rev", &large).await.unwrap();
    assert!(ctx
        .blocks
        .iter()
        .any(|b| b.block_id == fact.fact_id && b.text == format!("{name}: {replacement}")));
}

#[tokio::test]
async fn dream_scopes_edits_and_encrypted_forget_converge_even_before_sources() {
    use memory_engine_sdk::{MemoryReviewAction as Action, MemoryReviewScope as Layer};
    let db = device().await;
    db.import(&scope(), &turn(1)).await.unwrap();
    db.request_summary(&scope()).await.unwrap();
    let job = db.claim(4096).await.unwrap().unwrap();
    db.finish(job,Some(json!({"summary":"old summary","facts":[
        {"scope":"agent","key":"Language","value":"Chinese"},
        {"scope":"project","key":"format","value":"old format"},
        {"scope":"thread","key":"progress","value":"testing"},
        {"scope":"agent","key":"deadline","value":"expired","expires_at":"2020-01-01T00:00:00Z"},
        {"scope":"agent","key":"invalid","value":"","extra":"bad"}
    ]}).to_string())).await.unwrap();
    let p = ComposeContextPolicy {
        max_agent_memory_tokens: 160,
        max_project_memory_tokens: 160,
        ..policy()
    };
    let ctx = db.compose(&scope(), None, "v", &p).await.unwrap();
    assert_eq!(ctx.blocks.len(), 4);
    assert!(ctx.meta.budget_used.total <= p.max_memory_tokens);
    assert!(db
        .compose(&scope(), Some("1"), "v", &p)
        .await
        .unwrap()
        .blocks
        .is_empty());
    let other = Scope {
        thread: "other".into(),
        agent: "b".into(),
        ..scope()
    };
    let ctx = db.compose(&other, None, "v", &p).await.unwrap();
    assert_eq!(ctx.blocks.len(), 1);
    assert_eq!(ctx.blocks[0].block_type, "project_memory_fact");
    let peer = Scope {
        thread: "other".into(),
        ..scope()
    };
    assert_eq!(
        db.compose(&peer, None, "v", &p).await.unwrap().blocks.len(),
        2
    );
    let foreign = Scope {
        project: "project:q".into(),
        ..scope()
    };
    assert!(db
        .compose(&foreign, None, "v", &p)
        .await
        .unwrap()
        .blocks
        .is_empty());
    let f = db.review(&other, Layer::Project).await.unwrap().remove(0);
    let op = || uuid::Uuid::new_v4().to_string();
    let id = op();
    for _ in 0..2 {
        let receipt = db
            .change(
                &other,
                Layer::Project,
                &f.fact_id,
                &id,
                1,
                Action::Correct {
                    replacement: "new format".into(),
                },
            )
            .await
            .unwrap();
        assert_eq!(receipt.revision, 2);
    }
    assert!(db
        .change(&scope(), Layer::Project, &f.fact_id, &op(), 1, Action::Pin)
        .await
        .is_err());
    let ctx = db.compose(&scope(), None, "v", &p).await.unwrap();
    assert!(ctx.blocks.iter().any(|v| v.text.contains("new format")));
    assert!(!ctx.blocks.iter().any(|v| v.text.contains("old")));
    for (i, action) in [
        Action::Pin,
        Action::Unpin,
        Action::Deprioritize,
        Action::RestorePriority,
        Action::ClearCorrection,
        Action::Forget,
    ]
    .into_iter()
    .enumerate()
    {
        db.change(
            &scope(),
            Layer::Project,
            &f.fact_id,
            &op(),
            2 + i as i64,
            action,
        )
        .await
        .unwrap();
    }
    let key = SyncKey::new(&[17; 32]).unwrap();
    let page = db.prepare_upload(&key, 64).await.unwrap().unwrap();
    let frames = page
        .envelopes
        .into_iter()
        .rev()
        .enumerate()
        .map(|(n, e)| (1 + n as i64, e))
        .collect::<Vec<_>>();
    let b = device().await;
    b.apply_page(&key, 0, &frames).await.unwrap();
    for client in [&db, &b] {
        assert!(client
            .review(&scope(), Layer::Project)
            .await
            .unwrap()
            .is_empty());
        let ctx = client.compose(&scope(), None, "v", &p).await.unwrap();
        assert!(ctx.blocks.is_empty() && ctx.recent_records.is_empty());
        assert_eq!(
            client
                .transcript("t", "chat", None, 10)
                .await
                .unwrap()
                .records
                .len(),
            2
        );
    }
}

#[tokio::test]
async fn dream_merges_equivalents_and_withholds_unresolved_conflicts() {
    use memory_engine_sdk::{MemoryReviewAction as Action, MemoryReviewScope as Layer};
    let db = device().await;
    let policy = ComposeContextPolicy {
        max_agent_memory_tokens: 256,
        ..policy()
    };
    for (i, value) in ["green", "green", "red", "blue"].iter().enumerate() {
        let mut records = turn(i as u32);
        if i == 3 {
            for r in &mut records {
                r.created_at = "2026-12-19T11:00:00Z".into();
            }
        }
        db.import(&scope(), &records).await.unwrap();
        db.request_summary(&scope()).await.unwrap();
        let job = db.claim(4096).await.unwrap().unwrap();
        db.finish(
            job,
            Some(
                json!({"summary":value,"facts":[{"scope":"agent","key":"Color","value":value}]})
                    .to_string(),
            ),
        )
        .await
        .unwrap();
        let facts = db.review(&scope(), Layer::Agent).await.unwrap();
        assert_eq!(facts.len(), 1);
        let current = &facts[0];
        let ctx = db.compose(&scope(), None, "r", &policy).await.unwrap();
        match i {
            1 => {
                assert_eq!(current.equivalent_to.len(), 1);
                assert_eq!(ctx.blocks.len(), 2);
            }
            2 => {
                assert!(!current.conflicts_with.is_empty());
                assert!(ctx.blocks.is_empty());
                db.change(
                    &scope(),
                    Layer::Agent,
                    &current.fact_id,
                    &uuid::Uuid::new_v4().to_string(),
                    current.revision,
                    Action::Correct {
                        replacement: "black".into(),
                    },
                )
                .await
                .unwrap();
            }
            3 => {
                assert_eq!(current.value, "black");
                assert_eq!(ctx.blocks.len(), 1);
                assert_eq!(ctx.blocks[0].text, "color: black");
                db.change(
                    &scope(),
                    Layer::Agent,
                    &current.fact_id,
                    &uuid::Uuid::new_v4().to_string(),
                    current.revision,
                    Action::ClearCorrection,
                )
                .await
                .unwrap();
                let ctx = db.compose(&scope(), None, "r", &policy).await.unwrap();
                assert!(ctx.blocks.iter().all(|b| b.text.contains("blue")));
                assert_eq!(ctx.blocks.len(), 2);
            }
            _ => {}
        }
    }
}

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
