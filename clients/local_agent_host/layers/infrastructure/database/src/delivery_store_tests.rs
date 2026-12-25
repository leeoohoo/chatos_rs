// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_ports::LocalDeliveryStore;
use chatos_local_agent_protocol::{
    ListTaskReviewsCommand, LocateTaskMessageCommand, ReviewTaskDeliveryCommand,
};

async fn setup() -> PostgresClientStorage {
    let db = PostgresClientStorage::connect_isolated().await.unwrap();
    let mut chat = conversation("conversation-1");
    chat.resource = Some(LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Project,
        resource_id: "p".into(),
    });
    db.create_conversation(&idempotency("create"), &chat, 1000)
        .await
        .unwrap();
    start(&db, &turn("conversation-1", 1, "original"), 2000)
        .await
        .unwrap();
    let mut work = graph("graph", "turn-original", &["t"]);
    work.tasks[0].input["project_id"] = json!("p");
    db.create_task_graph(&idempotency("work"), &work, 3000)
        .await
        .unwrap();
    db
}

fn decision() -> ReviewTaskDeliveryCommand {
    ReviewTaskDeliveryCommand {
        owner_user_id: "user-1".into(),
        project_id: "p".into(),
        task_id: "t".into(),
        expected_version: 2,
        expected_review_id: 0,
        approved: true,
        note: "verified".into(),
    }
}

fn query() -> ListTaskReviewsCommand {
    ListTaskReviewsCommand {
        owner_user_id: "user-1".into(),
        project_id: "p".into(),
        task_ids: vec!["t".into()],
        after_id: 0,
    }
}

async fn finish(db: &PostgresClientStorage) {
    sqlx::query("UPDATE local_tasks SET version=2,status='succeeded' WHERE task_id='t'")
        .execute(&db.pool)
        .await
        .unwrap();
}

#[tokio::test]
async fn delivery_compare_and_swap_serializes_reviewers_and_replays_winner() {
    let db = setup().await;
    let q = decision();
    let a = idempotency("a");
    let b = idempotency("b");
    let mut not_ready = q.clone();
    not_ready.expected_version = 1;
    assert!(db.review_task_delivery(&a, &not_ready, 4000).await.is_err());
    finish(&db).await;
    for invalid in [
        not_ready,
        ReviewTaskDeliveryCommand {
            owner_user_id: "other".into(),
            ..q.clone()
        },
        ReviewTaskDeliveryCommand {
            project_id: "other".into(),
            ..q.clone()
        },
    ] {
        assert!(db.review_task_delivery(&a, &invalid, 4000).await.is_err());
    }
    let (first, second) = tokio::join!(
        db.review_task_delivery(&a, &q, 4001),
        db.review_task_delivery(&b, &q, 4002)
    );
    let (winner, record) = match (first, second) {
        (Ok(record), Err(ClientStorageError::Conflict(_))) => (&a, record),
        (Err(ClientStorageError::Conflict(_)), Ok(record)) => (&b, record),
        _ => panic!("one reviewer must win"),
    };
    assert_eq!(
        db.review_task_delivery(winner, &q, 4003).await.unwrap(),
        record
    );
    assert_eq!(
        db.list_task_reviews(&query()).await.unwrap().reviews,
        vec![record]
    );
    let mut foreign = query();
    foreign.owner_user_id = "other".into();
    assert!(db
        .list_task_reviews(&foreign)
        .await
        .unwrap()
        .reviews
        .is_empty());
}

#[tokio::test]
async fn delivery_phone_change_commits_with_message_and_history_is_stable() {
    let db = setup().await;
    finish(&db).await;
    let mut change = GuideConversationTurnCommand {
        owner_user_id: "user-1".into(),
        conversation_id: "conversation-1".into(),
        expected_conversation_version: 2,
        turn_id: "turn-original".into(),
        expected_run_version: None,
        message_id: "message_companion_edit".into(),
        message: "change".into(),
        message_metadata: json!({"companion_review_task_id":"unknown"}),
        attachments: vec![],
    };
    assert!(db
        .guide_conversation_turn(&idempotency("bad"), &change, "bad-event", 5000)
        .await
        .is_err());
    let location = LocateTaskMessageCommand {
        owner_user_id: "user-1".into(),
        conversation_id: "conversation-1".into(),
        message_id: change.message_id.clone(),
    };
    assert!(db.locate_task_message(&location).await.is_err());
    change.message_metadata = json!({"companion_review_task_id":"t"});
    db.guide_conversation_turn(&idempotency("edit"), &change, "changed", 5001)
        .await
        .unwrap();
    let found = db.locate_task_message(&location).await.unwrap();
    assert!(found.is_project);
    assert_eq!(found.user_message_id, "message-original");
    let rows = db.list_task_reviews(&query()).await.unwrap().reviews;
    assert_eq!(rows.len(), 1);
    assert_eq!(
        rows[0].message_id.as_deref(),
        Some("message_companion_edit")
    );
    assert!(db
        .review_task_delivery(&idempotency("stale"), &decision(), 5002)
        .await
        .is_err());
    sqlx::query(
        "INSERT INTO local_conversation_messages VALUES
         ('message_companion_corrupt','conversation-1','turn-original',3,'user','{}','invalid',5002),
         ('message_companion_bad_text','conversation-1','turn-original',4,'user','invalid',
           json_build_object('companion_review_task_id','t'),5003)",
    )
    .execute(&db.pool)
    .await
    .unwrap();
    assert_eq!(db.list_task_reviews(&query()).await.unwrap().reviews, rows);
}

#[tokio::test]
async fn delivery_history_pagination_and_old_message_lookup_are_scoped() {
    let db = setup().await;
    sqlx::query(
        "WITH RECURSIVE n(i) AS (VALUES(2) UNION ALL SELECT i+1 FROM n WHERE i<3001)
        INSERT INTO local_conversation_messages
        SELECT 'm-'||i,'conversation-1','turn-original',i,'assistant','{}','{}',i FROM n",
    )
    .execute(&db.pool)
    .await
    .unwrap();
    let mut snapshot = chatos_local_agent_protocol::GetConversationSnapshotCommand {
        owner_user_id: "user-1".into(),
        conversation_id: "conversation-1".into(),
        include_message_count: true,
        message_id: None,
    };
    let summary = db
        .get_conversation_snapshot(&snapshot)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(summary.message_count, Some(3001));
    assert_eq!(summary.active_turn.unwrap().turn_id, "turn-original");
    assert!(summary.message.is_none());
    snapshot.include_message_count = false;
    snapshot.message_id = Some("message-original".into());
    let receipt = db
        .get_conversation_snapshot(&snapshot)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(receipt.message.unwrap().message_id, "message-original");
    assert!(receipt.message_count.is_none());
    snapshot.message_id = Some("m-2".into());
    assert!(db
        .get_conversation_snapshot(&snapshot)
        .await
        .unwrap()
        .unwrap()
        .message
        .is_none());
    snapshot.owner_user_id = "other".into();
    assert!(db
        .get_conversation_snapshot(&snapshot)
        .await
        .unwrap()
        .is_none());
    let mut request = LocateTaskMessageCommand {
        owner_user_id: "user-1".into(),
        conversation_id: "conversation-1".into(),
        message_id: "m-2".into(),
    };
    assert_eq!(
        db.locate_task_message(&request).await.unwrap().turn_id,
        "turn-original"
    );
    request.owner_user_id = "other".into();
    assert!(db.locate_task_message(&request).await.is_err());
    request.owner_user_id = "user-1".into();
    request.conversation_id = "other".into();
    assert!(db.locate_task_message(&request).await.is_err());
    let mut q = decision();
    q.approved = false;
    q.expected_version = 1;
    for i in 1..=35 {
        q.expected_review_id = db
            .review_task_delivery(&idempotency(&format!("review-{i}")), &q, 5000 + i)
            .await
            .unwrap()
            .id;
    }
    let mut page = query();
    let first = db.list_task_reviews(&page).await.unwrap();
    assert_eq!(first.reviews.len(), 32);
    page.after_id = first.next_after_id.unwrap();
    let last = db.list_task_reviews(&page).await.unwrap();
    assert_eq!(last.reviews.len(), 3);
    assert_eq!(last.next_after_id, None);
    assert_eq!(last.reviews[2].id, q.expected_review_id);
}

#[tokio::test]
async fn delivery_revision_is_bound_to_the_original_and_replayed_across_commands() {
    use chatos_local_agent_protocol::{ChangeMode, DeliveryTarget, RequestTaskChangeCommand};
    let db = setup().await;
    finish(&db).await;
    let mut target = DeliveryTarget {
        owner_user_id: "user-1".into(),
        conversation_id: Some("conversation-1".into()),
        task_id: "t".into(),
        source_message_id: "message-original".into(),
        room_id: None,
        operation_id: None,
    };
    let original = db.get_delivery_target(&target).await.unwrap();
    assert_eq!(original.requirement_version, 1);
    for (owner, msg) in [("other", "message-original"), ("user-1", "message-B")] {
        let invalid = DeliveryTarget {
            owner_user_id: owner.into(),
            source_message_id: msg.into(),
            ..target.clone()
        };
        assert!(db.get_delivery_target(&invalid).await.is_err());
    }
    target.operation_id = Some("phone".into());
    let mut q = RequestTaskChangeCommand {
        target: target.clone(),
        expected_task_version: 2,
        expected_requirement_version: 1,
        expected_review_id: 0,
        pause_generation: None,
        mode: ChangeMode::Record,
        content: "Only names".into(),
    };
    let before = db
        .get_conversation_snapshot(
            &chatos_local_agent_protocol::GetConversationSnapshotCommand {
                owner_user_id: "user-1".into(),
                conversation_id: "conversation-1".into(),
                include_message_count: true,
                message_id: None,
            },
        )
        .await
        .unwrap()
        .unwrap();
    let saved = db
        .request_task_change(&q, &idempotency("post"), 4000)
        .await
        .unwrap();
    assert_eq!(saved.requirement_version, 2);
    assert_eq!(db.get_delivery_target(&target).await.unwrap(), saved);
    assert_eq!(
        db.request_task_change(&q, &idempotency("retry-post"), 4001)
            .await
            .unwrap(),
        saved
    );
    q.content = "different".into();
    assert!(db
        .request_task_change(&q, &idempotency("mismatch"), 4002)
        .await
        .is_err());
    let mut stale = decision();
    stale.expected_review_id = saved.review_id;
    assert!(db
        .review_task_delivery(&idempotency("old-basis"), &stale, 4003)
        .await
        .is_err());
    assert_eq!(
        db.list_task_reviews(&query()).await.unwrap().reviews.len(),
        1
    );
    q.mode = ChangeMode::Apply;
    q.expected_requirement_version = 2;
    q.expected_review_id = saved.review_id;
    q.target.operation_id = Some("desktop".into());
    let queued = db
        .request_task_change(&q, &idempotency("dispatch"), 4004)
        .await
        .unwrap();
    assert_eq!(queued.state, "queued");
    let after = db
        .get_conversation_snapshot(
            &chatos_local_agent_protocol::GetConversationSnapshotCommand {
                owner_user_id: "user-1".into(),
                conversation_id: "conversation-1".into(),
                include_message_count: true,
                message_id: None,
            },
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(before, after);
    let run = db
        .start_next_task_run("user-1", "revised", "revision-event", 5000)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(run.input["requirement_version"], 2);
    assert!(run.input["delivery_revisions"][0]
        .as_str()
        .unwrap()
        .contains("Only names"));
    assert_eq!(
        db.get_delivery_target(&q.target).await.unwrap().state,
        "applied"
    );
}

#[tokio::test]
async fn delivery_project_index_covers_ten_thousand_ties_and_rejects_changed_cursor() {
    use chatos_local_agent_protocol::ListProjectDeliveriesCommand;
    let db = setup().await;
    sqlx::raw_sql(
        "INSERT INTO local_tasks(task_id,graph_id,title,profile_key,model_config_ref,model_config_revision,
            capability_policy_revision,input_json,max_iterations,status,version,created_at_unix_ms,updated_at_unix_ms)
         SELECT 'bulk-'||n, 'graph','Export','task_execution','model','v','policy',
            json_build_object('project_id',CASE WHEN n=10000 THEN 'other' ELSE 'p' END,
                              'source_conversation_id','conversation-1')::text,
            5,'succeeded',1,100,100 FROM generate_series(1,10000) n")
        .execute(&db.pool).await.unwrap();
    let mut q = ListProjectDeliveriesCommand {
        owner_user_id: "user-1".into(),
        project_id: "p".into(),
        snapshot: None,
        after_task_id: None,
    };
    let mut ids = std::collections::HashSet::new();
    let started = std::time::Instant::now();
    let mut pages = 0;
    loop {
        let page = db.list_project_deliveries(&q).await.unwrap();
        pages += 1;
        for task in page.items {
            assert_eq!(task.input["delivery_message"], "message-original");
            assert_ne!(task.task_id, "bulk-10000");
            assert!(ids.insert(task.task_id));
        }
        let Some(next) = page.next_after_task_id else {
            break;
        };
        q.after_task_id = Some(next);
        q.snapshot = Some(page.snapshot);
    }
    eprintln!("10000 deliveries in {pages} pages: {:?}", started.elapsed());
    assert_eq!(ids.len(), 10000);
    finish(&db).await;
    assert!(matches!(
        db.list_project_deliveries(&q).await,
        Err(ClientStorageError::Conflict(_))
    ));
}
