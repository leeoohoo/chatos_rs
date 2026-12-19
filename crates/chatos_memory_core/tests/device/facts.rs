// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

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
