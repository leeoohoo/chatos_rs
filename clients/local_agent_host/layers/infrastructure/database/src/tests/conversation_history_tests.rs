// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use sqlx::Acquire;

#[tokio::test]
async fn history_pages_are_bounded_chronological_and_cursor_stable() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create(&storage, "conversation-history").await;
    let mut expected_version = 1;
    for (index, suffix) in ["one", "two", "three"].into_iter().enumerate() {
        let mut next = turn("conversation-history", expected_version, suffix);
        if suffix == "two" {
            next.attachments.push(LocalConversationAttachmentSpec {
                attachment_id: "attachment-history-two".to_string(),
                display_name: "two.txt".to_string(),
                media_type: "text/plain".to_string(),
                byte_size: 3,
                sha256: "c".repeat(64),
                authorized_local_ref: "local-attachment:history-two".to_string(),
                metadata: json!({}),
            });
        }
        let started = start(&storage, &next, 10_000 + index as i64)
            .await
            .expect("start history Turn");
        expected_version += 1;
        storage
            .cancel_run(
                &idempotency(&format!("cancel-history-{suffix}")),
                &started.run.run_id,
                Some(started.run.version),
                "finish fixture",
                &format!("event-cancel-history-{suffix}"),
                20_000 + index as i64,
            )
            .await
            .expect("cancel history Run");
        expected_version += 1;
    }

    let latest = storage
        .get_conversation_history("user-1", "conversation-history", None, 2)
        .await
        .expect("latest history page");
    assert_eq!(
        latest
            .messages
            .iter()
            .map(|message| message.ordinal)
            .collect::<Vec<_>>(),
        vec![2, 3]
    );
    assert_eq!(latest.next_before_cursor.as_deref(), Some("2"));
    assert_eq!(latest.turns.len(), 2);
    assert_eq!(latest.attachments.len(), 1);
    assert_eq!(latest.attachments[0].message_id, "message-two");

    let older = storage
        .get_conversation_history(
            "user-1",
            "conversation-history",
            latest
                .next_before_cursor
                .as_deref()
                .map(str::parse)
                .transpose()
                .unwrap(),
            2,
        )
        .await
        .expect("older history page");
    assert_eq!(older.messages.len(), 1);
    assert_eq!(older.messages[0].ordinal, 1);
    assert_eq!(older.next_before_cursor, None);
    assert!(older.attachments.is_empty());
}

#[tokio::test]
async fn history_pages_never_split_a_turn_from_its_user_message() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create(&storage, "conversation-complete-turn-history").await;

    let mut first = turn("conversation-complete-turn-history", 1, "first");
    first.attachments.push(LocalConversationAttachmentSpec {
        attachment_id: "attachment-complete-turn-first".to_string(),
        display_name: "original-request.txt".to_string(),
        media_type: "text/plain".to_string(),
        byte_size: 16,
        sha256: "d".repeat(64),
        authorized_local_ref: "local-attachment:complete-turn-first".to_string(),
        metadata: json!({}),
    });
    let first_started = start(&storage, &first, 10_000)
        .await
        .expect("start first Turn");
    storage
        .cancel_run(
            &idempotency("cancel-complete-turn-first"),
            &first_started.run.run_id,
            Some(first_started.run.version),
            "finish fixture",
            "event-cancel-complete-turn-first",
            11_000,
        )
        .await
        .expect("cancel first Run");

    let mut connection = storage.pool.acquire().await.expect("connection");
    for ordinal in 2_i64..=4 {
        sqlx::query(
            "INSERT INTO local_conversation_messages(\
             message_id, conversation_id, turn_id, ordinal, role, content_json, metadata_json, \
             created_at_unix_ms) VALUES($1, $2, $3, $4, 'assistant', $5, '{}', $6)",
        )
        .bind(format!("assistant-complete-turn-{ordinal}"))
        .bind("conversation-complete-turn-history")
        .bind(&first.turn_id)
        .bind(ordinal)
        .bind(serde_json::to_string(&json!({"text": format!("reply {ordinal}")})).unwrap())
        .bind(11_000 + ordinal)
        .execute(&mut *connection)
        .await
        .expect("insert assistant fixture");
    }
    drop(connection);

    let second = turn("conversation-complete-turn-history", 3, "second");
    let second_started = start(&storage, &second, 12_000)
        .await
        .expect("start second Turn");
    storage
        .cancel_run(
            &idempotency("cancel-complete-turn-second"),
            &second_started.run.run_id,
            Some(second_started.run.version),
            "finish fixture",
            "event-cancel-complete-turn-second",
            13_000,
        )
        .await
        .expect("cancel second Run");
    let mut connection = storage.pool.acquire().await.expect("connection");
    sqlx::query(
        "INSERT INTO local_conversation_messages(\
         message_id, conversation_id, turn_id, ordinal, role, content_json, metadata_json, \
         created_at_unix_ms) VALUES($1, $2, $3, 6, 'assistant', $4, '{}', $5)",
    )
    .bind("assistant-complete-turn-second")
    .bind("conversation-complete-turn-history")
    .bind(&second.turn_id)
    .bind(serde_json::to_string(&json!({"text": "second reply"})).unwrap())
    .bind(13_001_i64)
    .execute(&mut *connection)
    .await
    .expect("insert second assistant fixture");
    drop(connection);

    let latest = storage
        .get_conversation_history("user-1", "conversation-complete-turn-history", None, 2)
        .await
        .expect("latest page");
    assert_eq!(
        latest
            .messages
            .iter()
            .map(|message| message.ordinal)
            .collect::<Vec<_>>(),
        vec![5, 6]
    );
    assert_eq!(latest.next_before_cursor.as_deref(), Some("5"));

    let older = storage
        .get_conversation_history(
            "user-1",
            "conversation-complete-turn-history",
            latest
                .next_before_cursor
                .as_deref()
                .map(str::parse)
                .transpose()
                .unwrap(),
            2,
        )
        .await
        .expect("older page");
    assert_eq!(
        older
            .messages
            .iter()
            .map(|message| message.ordinal)
            .collect::<Vec<_>>(),
        vec![1, 2, 3, 4]
    );
    assert_eq!(older.next_before_cursor, None);
    assert_eq!(older.turns.len(), 1);
    let returned_turn = &older.turns[0];
    assert!(older.messages.iter().any(|message| {
        message.message_id == returned_turn.user_message_id
            && message.role == LocalConversationMessageRole::User
    }));
    assert_eq!(older.attachments.len(), 1);
    assert_eq!(
        older.attachments[0].message_id,
        returned_turn.user_message_id
    );

    let mut all_message_ids = latest
        .messages
        .iter()
        .chain(older.messages.iter())
        .map(|message| message.message_id.as_str())
        .collect::<Vec<_>>();
    all_message_ids.sort_unstable();
    all_message_ids.dedup();
    assert_eq!(all_message_ids.len(), 6);
}

#[tokio::test]
async fn history_pages_keep_ten_thousand_messages_bounded_and_cursor_stable() {
    const MESSAGE_COUNT: usize = 10_000;
    const PAGE_SIZE: u32 = 100;
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create(&storage, "conversation-history-10k").await;

    let mut connection = storage.pool.acquire().await.expect("connection");
    let mut transaction = connection.begin().await.expect("transaction");
    for index in 0..MESSAGE_COUNT {
        let ordinal = i64::try_from(index + 1).expect("ordinal");
        let run_id = format!("run-history-10k-{index}");
        let turn_id = format!("turn-history-10k-{index}");
        let message_id = format!("message-history-10k-{index}");
        let timestamp = 10_000_i64 + ordinal;
        sqlx::query(
            "INSERT INTO local_agent_runs(\
             run_id, owner_user_id, owner_entity_type, owner_entity_id, profile_key,\
             model_config_ref, model_config_revision, capability_policy_revision, input_json, status,\
             iteration, model_attempt, max_iterations, version, terminal_outcome_json, checkpoint_json,\
             created_at_unix_ms, updated_at_unix_ms\
             ) VALUES($1, 'user-1', 'conversation_turn', $2, 'main_chat',\
             'model-1', 'revision-1', 'policy-1', '{}', 'succeeded',\
             0, 1, 8, 1, 'null', 'null', $3, $4)",
        )
        .bind(&run_id)
        .bind(&turn_id)
        .bind(timestamp)
        .bind(timestamp)
        .execute(&mut *transaction)
        .await
        .expect("insert run");
        sqlx::query(
            "INSERT INTO local_conversation_turns(\
             turn_id, conversation_id, user_message_id, run_id, status,\
             created_at_unix_ms, updated_at_unix_ms\
             ) VALUES($1, 'conversation-history-10k', $2, $3, 'succeeded', $4, $5)",
        )
        .bind(&turn_id)
        .bind(&message_id)
        .bind(&run_id)
        .bind(timestamp)
        .bind(timestamp)
        .execute(&mut *transaction)
        .await
        .expect("insert turn");
        sqlx::query(
            "INSERT INTO local_conversation_messages(\
             message_id, conversation_id, turn_id, ordinal, role, content_json, metadata_json,\
             created_at_unix_ms\
             ) VALUES($1, 'conversation-history-10k', $2, $3, 'user', $4, '{}', $5)",
        )
        .bind(&message_id)
        .bind(&turn_id)
        .bind(ordinal)
        .bind(serde_json::to_string(&json!({"text": format!("message {index}")})).unwrap())
        .bind(timestamp)
        .execute(&mut *transaction)
        .await
        .expect("insert message");
    }
    transaction.commit().await.expect("commit history fixture");
    drop(connection);

    let mut before_cursor = None;
    let mut total_messages = 0;
    let mut pages = 0;
    let mut previous_oldest = MESSAGE_COUNT + 1;
    loop {
        let page = storage
            .get_conversation_history(
                "user-1",
                "conversation-history-10k",
                before_cursor
                    .as_deref()
                    .map(str::parse)
                    .transpose()
                    .unwrap(),
                PAGE_SIZE,
            )
            .await
            .expect("history page");
        assert!(page.messages.len() <= PAGE_SIZE as usize);
        let oldest = page
            .messages
            .first()
            .expect("page must contain messages")
            .ordinal as usize;
        assert!(oldest < previous_oldest);
        assert!(page
            .messages
            .windows(2)
            .all(|messages| messages[0].ordinal < messages[1].ordinal));
        total_messages += page.messages.len();
        pages += 1;
        previous_oldest = oldest;
        before_cursor = page.next_before_cursor;
        if before_cursor.is_none() {
            break;
        }
    }

    assert_eq!(total_messages, MESSAGE_COUNT);
    assert_eq!(pages, MESSAGE_COUNT / PAGE_SIZE as usize);
}

#[tokio::test]
async fn regression_history_preserves_intervening_turns_after_late_writeback() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    create(&storage, "audit").await;
    for (idx, suffix) in ["a", "b", "c"].into_iter().enumerate() {
        let spec = turn("audit", 1 + 2 * idx as u64, suffix);
        let started = start(&storage, &spec, 10000 + idx as i64 * 10)
            .await
            .unwrap();
        storage
            .cancel_run(
                &idempotency(&format!("cancel-{suffix}")),
                &started.run.run_id,
                Some(started.run.version),
                "finish fixture",
                &format!("cancel-event-{suffix}"),
                10001 + idx as i64 * 10,
            )
            .await
            .unwrap();
    }
    // Model the append made by write_back_graph when an older Turn finishes late.
    sqlx::query(
        "INSERT INTO local_conversation_messages(
        message_id, conversation_id, turn_id, ordinal, role, content_json, metadata_json,
        created_at_unix_ms) VALUES('late', 'audit', 'turn-a', 4, 'assistant', '{}', '{}', 11000)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    let mut cursor = None;
    let mut seen = Vec::new();
    for _ in 0..5 {
        let page = storage
            .get_conversation_history("user-1", "audit", cursor, 2)
            .await
            .unwrap();
        if cursor.is_none() {
            assert_eq!(page.next_before_cursor.as_deref(), Some("2"));
            assert_eq!(
                page.messages.iter().map(|m| m.ordinal).collect::<Vec<_>>(),
                vec![2, 3]
            );
        }
        seen.extend(page.messages.iter().map(|x| x.ordinal));
        cursor = page.next_before_cursor.map(|s| s.parse().unwrap());
        if cursor.is_none() {
            break;
        }
    }
    seen.sort();
    assert_eq!(seen, vec![1, 2, 3, 4]);
}

#[tokio::test]
async fn turn_mutations_do_not_decode_unrelated_history() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    create(&storage, "bounded").await;
    let first = turn("bounded", 1, "old");
    let started = start(&storage, &first, 10_000).await.unwrap();
    storage
        .cancel_run(
            &idempotency("cancel-old"),
            &started.run.run_id,
            Some(started.run.version),
            "end",
            "cancel-old-event",
            10_001,
        )
        .await
        .unwrap();
    // An unreadable old message fails any accidental transcript-wide JSON decoding.
    sqlx::query(
        "UPDATE local_conversation_messages SET content_json = 'invalid' WHERE message_id = $1",
    )
    .bind(&first.message_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    assert!(storage.get_conversation("user-1", "bounded").await.is_err());
    assert!(storage
        .get_conversation_record("other", "bounded")
        .await
        .unwrap()
        .is_none());
    let record = storage
        .get_conversation_record("user-1", "bounded")
        .await
        .unwrap()
        .unwrap();
    let second = turn("bounded", record.version, "new");
    let created = start(&storage, &second, 11_000).await.unwrap();
    assert_eq!(created.message.message_id, second.message_id);
    let updated = storage
        .cancel_conversation_turn(
            &idempotency("cancel-new"),
            &CancelConversationTurnCommand {
                owner_user_id: "user-1".into(),
                conversation_id: "bounded".into(),
                expected_conversation_version: created.conversation.version,
                turn_id: second.turn_id,
                expected_run_version: Some(created.run.version),
                reason: "end".into(),
            },
            "cancel-new-event",
            11_001,
        )
        .await
        .unwrap();
    assert_eq!(updated.turn.status, LocalConversationTurnStatus::Cancelled);
}

#[tokio::test]
async fn long_conversation_routing_keeps_event_pages_bounded() {
    use chatos_local_agent_protocol::{
        HostResponseEnvelope, HostResult, LocalAgentEventPayloadMode,
    };
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    create(&storage, "long").await;
    create(&storage, "other").await;
    sqlx::raw_sql(
        "WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i < 10001)
         INSERT INTO local_agent_runs(run_id, owner_user_id, owner_entity_type, owner_entity_id,
              profile_key, model_config_ref, model_config_revision, capability_policy_revision,
              input_json, status, iteration, max_iterations, version, created_at_unix_ms, updated_at_unix_ms)
         SELECT 'run-'||i, 'user-1', 'conversation_turn', 'turn-'||i, 'main_chat', 'm', 'r', 'c',
                '{}', 'succeeded', 0, 8, 1, i, i FROM seq;
         INSERT INTO local_conversation_turns (turn_id,conversation_id,user_message_id,run_id,status,
             created_at_unix_ms,updated_at_unix_ms)
         SELECT owner_entity_id, CASE WHEN created_at_unix_ms=10001 THEN 'other' ELSE 'long' END,
                'user-'||created_at_unix_ms,run_id,'succeeded',created_at_unix_ms,updated_at_unix_ms
         FROM local_agent_runs;
         INSERT INTO local_conversation_messages (message_id,conversation_id,turn_id,ordinal,role,
             content_json,metadata_json,created_at_unix_ms)
         SELECT user_message_id,conversation_id,turn_id,created_at_unix_ms,'user','{}','{}',created_at_unix_ms
         FROM local_conversation_turns;
         INSERT INTO local_agent_events(event_id,run_id,event_type,payload_json,created_at_unix_ms)
         VALUES ('unrelated','run-10001','run_succeeded','{}',1),
                ('old','run-4','run_succeeded','{}',2),
                ('new','run-10000','run_succeeded','{}',3);"
    ).execute(&storage.pool).await.unwrap();
    let context = storage
        .get_conversation_context("user-1", "long")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(context.turns.len(), 10_000);
    let bytes = |result| {
        serde_json::to_vec(&HostResponseEnvelope::success("read".into(), result))
            .unwrap()
            .len()
    };
    let legacy = bytes(HostResult::Conversation {
        conversation: context,
    });
    let page = storage
        .get_conversation_history("user-1", "long", None, 10)
        .await
        .unwrap();
    assert_eq!(page.turns.len(), 10);
    let events = storage
        .list_events_for_owner(
            "user-1",
            0,
            100,
            None,
            None,
            false,
            LocalAgentEventPayloadMode::Routing,
        )
        .await
        .unwrap();
    assert_eq!(events.len(), 3);
    let header = storage
        .get_conversation_record("user-1", "long")
        .await
        .unwrap()
        .unwrap();
    let header_bytes = bytes(HostResult::Conversation {
        conversation: LocalConversationDetail {
            conversation: header,
            turns: Vec::new(),
            messages: Vec::new(),
            attachments: Vec::new(),
        },
    });
    assert!(header_bytes < 512);
    assert_eq!(events[0].payload["conversation_id"], "other");
    assert_eq!(events[1].payload["run_turn_id"], "turn-4");
    assert_eq!(events[2].payload["run_turn_id"], "turn-10000");
    for event in &events[1..] {
        assert_eq!(event.payload["conversation_id"], "long");
        assert_eq!(event.payload["conversation_version"], 1);
    }
    let mut events = events;
    chatos_local_agent_domain::conversation_events::project_events(
        LocalAgentEventPayloadMode::Routing,
        &mut events,
    );
    assert_eq!(events[1].payload["turn_id"], "turn-4");
    assert_eq!(events[1].payload["history_refresh"], "always");
    assert!(events[1].payload.get("run_turn_id").is_none());
    let event_bytes = bytes(HostResult::Events {
        events,
        next_cursor: 3,
    });
    for (owner, count) in [("user-1", 1), ("other-owner", 0)] {
        let page = storage
            .list_events_for_owner(
                owner,
                0,
                100,
                Some("run-4"),
                None,
                false,
                LocalAgentEventPayloadMode::Routing,
            )
            .await
            .unwrap();
        assert_eq!(page.len(), count);
        if let Some(event) = page.first() {
            assert_eq!(event.payload["conversation_id"], "long");
            assert_eq!(event.payload["run_turn_id"], "turn-4");
        }
    }
    assert!(event_bytes < 1500);
    println!("legacy_context_bytes={legacy} header_bytes={header_bytes} latest_turns={} three_event_bytes={event_bytes}",page.turns.len());
}
