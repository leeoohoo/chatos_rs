#[tokio::test]
async fn offline_preview_skips_memory_and_reconnect_merges_the_same_turn_once() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    struct Reconnecting(AtomicUsize);
    #[async_trait]
    impl LocalConversationTranscriptSource for Reconnecting {
        async fn list_conversation_records(
            &self,
            owner: &str,
            thread: &str,
            conversation: &str,
            before: Option<&str>,
            limit: u32,
        ) -> Result<AuthoritativeConversationPage, String> {
            if self.0.fetch_add(1, Ordering::SeqCst) == 0 {
                return Err("offline".into());
            }
            TranscriptFixture
                .list_conversation_records(owner, thread, conversation, before, limit)
                .await
        }
    }

    let source = Arc::new(Reconnecting(AtomicUsize::new(0)));
    let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)))
        .with_conversation_transcript_source(source.clone());
    runtime.initialize("user-1").await.unwrap();
    let mut start = start_turn(1);
    start.conversation_if_missing = Some(create_conversation());
    runtime
        .try_handle(request(
            "start-offline",
            HostCommand::StartConversationTurn(start),
        ))
        .await
        .unwrap();
    let latest = GetConversationHistoryCommand {
        owner_user_id: "user-1".into(),
        conversation_id: "conversation-1".into(),
        before_cursor: None,
        limit: 10,
        local_turn_ids: None,
    };
    let error = runtime
        .conversation_history(latest.clone())
        .await
        .unwrap_err();
    assert!(error.to_string().contains("offline"));
    let local = runtime
        .conversation_history(GetConversationHistoryCommand {
            local_turn_ids: Some(vec![]),
            ..latest.clone()
        })
        .await
        .unwrap();
    assert_eq!(local.messages.len(), 1);
    assert_eq!(local.attachments.len(), 1);
    assert!(local.next_before_cursor.is_none());
    assert_eq!(source.0.load(Ordering::SeqCst), 1);
    let recovered = runtime.conversation_history(latest).await.unwrap();
    assert_eq!(recovered.next_before_cursor.as_deref(), Some("cursor-2"));
    assert_eq!(recovered.turns.len(), 1);
    assert_eq!(recovered.turns[0].turn_id, local.turns[0].turn_id);
    assert_eq!(recovered.messages.len(), 2);
    assert_eq!(
        recovered.messages[0].message_id,
        local.messages[0].message_id
    );
    assert_eq!(recovered.messages[1].content, json!("remote answer"));
    assert_eq!(recovered.attachments.len(), 1);
}

#[tokio::test]
async fn turn_started_during_memory_read_keeps_its_run_and_the_earlier_watermark() {
    struct StartingTurn(LocalAgentRuntime);
    #[async_trait]
    impl LocalConversationTranscriptSource for StartingTurn {
        async fn list_conversation_records(
            &self,
            _owner: &str,
            _thread: &str,
            _conversation: &str,
            _before: Option<&str>,
            _limit: u32,
        ) -> Result<AuthoritativeConversationPage, String> {
            self.0
                .try_handle(request(
                    "start-during-read",
                    HostCommand::StartConversationTurn(start_turn(1)),
                ))
                .await
                .unwrap();
            Ok(AuthoritativeConversationPage {
                unavailable_turn_ids: Vec::new(),
                complete_turn_ids: vec![],
                records: vec![],
                next_before_cursor: None,
            })
        }
    }

    let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let writer = LocalAgentRuntime::with_clock(storage.clone(), Arc::new(|| Ok(10_000)));
    let reader = LocalAgentRuntime::new(storage)
        .with_conversation_transcript_source(Arc::new(StartingTurn(writer)));
    reader.initialize("user-1").await.unwrap();
    reader
        .try_handle(request(
            "create",
            HostCommand::CreateConversation(create_conversation()),
        ))
        .await
        .unwrap();
    let page = reader
        .authoritative_conversation_history(GetConversationHistoryCommand {
            owner_user_id: "user-1".into(),
            conversation_id: "conversation-1".into(),
            before_cursor: None,
            limit: 10,
            local_turn_ids: None,
        })
        .await
        .unwrap();

    assert_eq!(page.conversation.version, 1);
    assert_eq!(page.turns.len(), 1);
    assert_eq!(page.turns[0].run_id, "run-1");
    assert_eq!(page.turns[0].status, LocalConversationTurnStatus::Running);
    assert_eq!(page.attachments.len(), 1);
}

#[tokio::test]
async fn malformed_turns_do_not_hide_healthy_history_or_restore_partial_local_copies() {
    let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let user = |id: &str| AuthoritativeConversationRecord {
        record_id: format!("user-{id}"),
        role: "user".into(),
        content: id.into(),
        structured_payload: None,
        metadata: Some(json!({"conversation_id":"conversation-1","conversation_turn_id":id})),
        created_at: "2026-11-07T10:00:00Z".into(),
    };
    let mut invalid_date = user("bad-time");
    invalid_date.created_at = "invalid".into();
    let mut invalid_digest = user("bad-digest");
    let mut specs = start_turn(1).attachments;
    specs[0].sha256 = "invalid".into();
    invalid_digest.metadata.as_mut().unwrap()["ui_attachments"] = json!(specs);
    let mut malformed = user("turn-1");
    malformed.metadata.as_mut().unwrap()["ui_attachments"] = json!([{"byte_size":"unknown"}]);
    let source = Arc::new(LiveTranscriptFixture {
        complete: false.into(),
        storage: storage.clone(),
        records: std::sync::Mutex::new(vec![malformed, invalid_date, invalid_digest, user("good")]),
        sync_during_read: false.into(),
    });
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)))
        .with_conversation_transcript_source(source);
    runtime.initialize("user-1").await.unwrap();
    let mut start = start_turn(1);
    start.conversation_if_missing = Some(create_conversation());
    runtime
        .try_handle(request("start", HostCommand::StartConversationTurn(start)))
        .await
        .unwrap();
    for before_cursor in [None, Some("previous".into())] {
        let page = runtime
            .authoritative_conversation_history(GetConversationHistoryCommand {
                owner_user_id: "user-1".into(),
                conversation_id: "conversation-1".into(),
                before_cursor,
                limit: 10,
                local_turn_ids: None,
            })
            .await
            .unwrap();
        assert_eq!(
            page.unavailable_turn_ids,
            ["bad-digest", "bad-time", "turn-1"]
        );
        assert_eq!(page.messages.len(), 1);
        assert_eq!(page.messages[0].turn_id, "good");
        assert_eq!(page.turns.len(), 1);
        assert!(page.attachments.is_empty());
        assert_eq!(page.next_before_cursor.as_deref(), Some("older"));
    }
}

#[tokio::test]
async fn committed_replies_are_visible_before_sync_and_remote_takes_over_without_duplicates() {
    use chatos_ai_runtime::SaveRecordInput;

    for sync_during_read in [false, true] {
        let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
        storage
            .configure_memory_projection("user-1", "chatos", 9_000)
            .await
            .unwrap();
        let user = SaveRecordInput::user_message("client-agent:agent:jiguli", "list files")
            .with_message_id("message-2")
            .with_conversation_turn_id("turn-2")
            .with_metadata(json!({"conversation_id":"conversation-1"}))
            .with_created_at("2026-11-10T10:00:00Z");
        let reply = SaveRecordInput::assistant_message("client-agent:agent:jiguli", "task created")
            .with_message_id("run-2:assistant:1")
            .with_conversation_turn_id("turn-2")
            .with_metadata(json!({"conversation_id":"conversation-1"}))
            .with_created_at("2026-11-10T10:00:01Z");
        let callback = |id: &str, event: &str, at: i64, content: &str| {
            SaveRecordInput::assistant_message("client-agent:agent:jiguli", content)
                .with_message_id(id)
                .with_conversation_turn_id("turn-2")
                .with_metadata(json!({
                    "conversation_id":"conversation-1",
                    "ui_message_id":"task-callback-2",
                    "task_runner_async":{"event":event,"callback_at_unix_ms":at}
                }))
                .with_created_at("2026-11-10T10:00:02Z")
        };
        let running = callback("event-running", "task.run.started", 1_000, "running");
        let completed = callback("event-completed", "task.completed", 2_000, "done");
        let record = |input: &SaveRecordInput| AuthoritativeConversationRecord {
            record_id: input.message_id.clone().unwrap(),
            role: input.role.clone(),
            content: input.content.clone(),
            structured_payload: input.structured_payload.clone(),
            metadata: input.packed_metadata(),
            created_at: input.created_at.clone().unwrap(),
        };
        for (index, input) in [&user, &reply, &completed].into_iter().enumerate() {
            let mut payload = serde_json::to_value(input).unwrap();
            if index == 0 {
                payload.as_object_mut().unwrap().remove("created_at");
            }
            storage
                .enqueue_memory_record(
                    input.message_id.as_deref().unwrap(),
                    "user-1",
                    "chatos",
                    "client-agent:agent:jiguli",
                    &payload,
                    1_794_304_800_000 + index as i64 * 1_000,
                )
                .await
                .unwrap();
        }
        let source = Arc::new(LiveTranscriptFixture {
            complete: false.into(),
            storage: storage.clone(),
            records: std::sync::Mutex::new(vec![record(&running)]),
            sync_during_read: std::sync::atomic::AtomicBool::new(sync_during_read),
        });
        let runtime = LocalAgentRuntime::with_clock(storage.clone(), Arc::new(|| Ok(10_000)))
            .with_conversation_transcript_source(source.clone());
        runtime.initialize("user-1").await.unwrap();
        runtime
            .try_handle(request(
                "create-live",
                HostCommand::CreateConversation(create_conversation()),
            ))
            .await
            .unwrap();
        let command = GetConversationHistoryCommand {
            owner_user_id: "user-1".to_string(),
            conversation_id: "conversation-1".to_string(),
            before_cursor: None,
            limit: 10,
            local_turn_ids: None,
        };
        let live = runtime
            .authoritative_conversation_history(command.clone())
            .await
            .unwrap();
        assert_eq!(live.pending_turn_ids, Some(vec!["turn-2".to_owned()]));
        assert_eq!(live.turns.len(), 1);
        assert_eq!(live.turns[0].user_message_id, "message-2");
        assert_eq!(live.messages.len(), 3);
        assert_eq!(live.messages[1].message_id, "run-2:assistant:1");
        assert_eq!(live.messages[1].content, json!("task created"));
        assert_eq!(live.messages[2].message_id, "task-callback-2");
        assert_eq!(live.messages[2].content, json!("done"));
        assert_eq!(live.next_before_cursor.as_deref(), Some("older"));

        let older = runtime
            .authoritative_conversation_history(GetConversationHistoryCommand {
                before_cursor: Some("older".to_string()),
                ..command.clone()
            })
            .await
            .unwrap();
        assert_eq!(
            older.messages.len(),
            1,
            "older pages must not repeat live updates"
        );
        assert_eq!(older.messages[0].content, json!("running"));

        *source.records.lock().unwrap() = vec![
            record(&user),
            record(&reply),
            record(&running),
            record(&completed),
        ];
        source
            .sync_during_read
            .store(true, std::sync::atomic::Ordering::SeqCst);
        runtime
            .authoritative_conversation_history(command.clone())
            .await
            .unwrap();
        assert!(storage
            .list_pending_conversation_memory_records(
                "user-1",
                "client-agent:agent:jiguli",
                "conversation-1"
            )
            .await
            .unwrap()
            .is_empty());
        let synced = runtime
            .authoritative_conversation_history(command)
            .await
            .unwrap();
        assert_eq!(synced.pending_turn_ids, Some(vec![]));
        assert_eq!(synced.messages, live.messages);
    }
}

#[test]
fn conversation_history_prefers_committed_callback_to_stale_memory_card() {
    use chatos_local_agent_protocol::LocalConversationRecord;

    let running = LocalConversationMessageRecord {
        message_id: "callback-1".to_string(),
        conversation_id: "conversation-1".to_string(),
        turn_id: "turn-1".to_string(),
        ordinal: 2_000,
        role: LocalConversationMessageRole::Assistant,
        content: json!("running"),
        metadata: json!({"task_runner_async": {"event": "task.run.started"}}),
        created_at_unix_ms: 2,
    };
    let completed = LocalConversationMessageRecord {
        ordinal: 9,
        content: json!("done"),
        metadata: json!({"task_runner_async": {"event": "task.completed"}}),
        ..running.clone()
    };
    let mut messages = vec![running];
    super::history_merge::merge_local_durable_messages(
        &mut messages,
        &mut Vec::new(),
        LocalConversationHistoryPage {
            pending_turn_ids: None,
            unavailable_turn_ids: Vec::new(),
            task_graph_turn_ids: None,
            active_task_turn_ids: None,
            conversation: LocalConversationRecord {
                conversation_id: "conversation-1".to_string(),
                owner_user_id: "user-1".to_string(),
                title: "Project".to_string(),
                resource: None,
                version: 3,
                created_at_unix_ms: 1,
                updated_at_unix_ms: 3,
            },
            turns: Vec::new(),
            messages: vec![completed],
            attachments: Vec::new(),
            visible_replies: None,
            next_before_cursor: None,
        },
        &HashSet::new(),
        false,
    );
    assert_eq!(messages.len(), 1);
    assert_eq!(messages[0].content, json!("done"));
    assert_eq!(messages[0].metadata["ui_history_local_ordinal"], "9");
}

#[test]
fn projection_history_keeps_latest_snapshot_regardless_of_record_order() {
    let snapshot =
        |id: &str, event: &str, at: i64, content: &str| AuthoritativeConversationRecord {
            record_id: id.to_string(),
            role: "assistant".to_string(),
            content: content.to_string(),
            structured_payload: None,
            metadata: Some(json!({
                "conversation_turn_id":"turn-1",
                "ui_message_id":"callback-1",
                "memory_projection_event":true,
                "task_runner_async":{
                    "event":event,
                    "callback_at_unix_ms":at
                }
            })),
            created_at: "2026-11-10T10:00:00Z".to_string(),
        };
    let running = snapshot("projection-event:z", "task.run.started", 1_000, "running");
    for completed_at in [1_000, 2_000] {
        let completed = snapshot("projection-event:a", "task.completed", completed_at, "done");
        for records in [
            vec![running.clone(), completed.clone()],
            vec![completed.clone(), running.clone()],
        ] {
            let messages = super::history_merge::authoritative_messages(
                "conversation-1",
                &records,
                &mut HashSet::new(),
            )
            .unwrap();
            assert_eq!(messages.len(), 1);
            assert_eq!(messages[0].message_id, "callback-1");
            assert_eq!(messages[0].content, json!("done"));
            assert_eq!(
                messages[0].metadata["task_runner_async"]["event"],
                "task.completed"
            );
        }
    }

    let mut open = running;
    open.metadata = Some(json!({
        "conversation_turn_id":"turn-1", "ui_message_id":"survey-1",
        "ui_structured_content":true, "memory_projection_event":true
    }));
    open.structured_payload = Some(json!({"type":"requirement_survey_status","status":"open"}));
    let mut resolved = open.clone();
    resolved.record_id = "projection-event:b".to_string();
    resolved.created_at = "2026-11-10T10:00:01Z".to_string();
    resolved.structured_payload =
        Some(json!({"type":"requirement_survey_status","status":"resolved"}));
    for records in [vec![open.clone(), resolved.clone()], vec![resolved, open]] {
        let messages = super::history_merge::authoritative_messages(
            "conversation-1",
            &records,
            &mut HashSet::new(),
        )
        .unwrap();
        assert_eq!(messages.len(), 1);
        assert_eq!(messages[0].content["status"], "resolved");
        assert_eq!(messages[0].created_at_unix_ms, 1_794_304_800_000);
    }
}

#[tokio::test]
async fn recent_attachment_catalog_uses_local_index_without_memory_transcript() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)));
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .try_handle(request(
            "create-local-attachment-conversation",
            HostCommand::CreateConversation(create_conversation()),
        ))
        .await
        .expect("create conversation");
    runtime
        .try_handle(request(
            "start-local-attachment-turn",
            HostCommand::StartConversationTurn(start_turn(1)),
        ))
        .await
        .expect("start turn");

    let attachments = runtime
        .recent_conversation_attachments("user-1", "conversation-1")
        .await
        .expect("read local attachment catalog");

    assert_eq!(attachments.len(), 1);
    assert_eq!(attachments[0].attachment_id, "attachment-1");
    assert_eq!(
        attachments[0].authorized_local_ref,
        "local-attachment:authority-1"
    );
}

#[tokio::test]
async fn configured_history_uses_memory_transcript_instead_of_local_messages() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)))
        .with_conversation_transcript_source(Arc::new(TranscriptFixture));
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .try_handle(request(
            "create-memory-authoritative-conversation",
            HostCommand::CreateConversation(create_conversation()),
        ))
        .await
        .expect("create conversation");
    let history = runtime
        .try_handle(request(
            "read-memory-authoritative-history",
            HostCommand::GetConversationHistory(GetConversationHistoryCommand {
                owner_user_id: "user-1".to_string(),
                conversation_id: "conversation-1".to_string(),
                before_cursor: None,
                limit: 10,
                local_turn_ids: None,
            }),
        ))
        .await
        .expect("read Memory transcript");
    let HostResult::ConversationHistory { page } = history else {
        panic!("unexpected result")
    };
    assert_eq!(page.messages.len(), 2);
    assert_eq!(page.messages[0].content, json!({"text": "remote hello"}));
    assert_eq!(page.messages[0].metadata["composer"], "main_chat");
    assert_eq!(page.messages[0].metadata["client_marker"], "authoritative");
    assert_eq!(page.messages[1].content, json!("remote answer"));
    let replies = page.visible_replies.as_ref().unwrap();
    assert_eq!(replies.len(), 1);
    assert_eq!(replies[0].message_id, page.messages[1].message_id);
    assert_eq!(page.turns.len(), 1);
    assert_eq!(page.turns[0].turn_id, "turn-1");
    assert_eq!(page.turns[0].user_message_id, "message-1");
    assert_eq!(page.next_before_cursor.as_deref(), Some("cursor-2"));
    assert_eq!(page.attachments.len(), 1);
    assert_eq!(page.attachments[0].metadata, json!({"origin": "memory"}));
}

#[tokio::test]
async fn older_compact_turn_restores_only_its_guidance_and_attachments() {
    let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    storage
        .configure_memory_projection("user-1", "chatos", 9_000)
        .await
        .unwrap();
    let source = Arc::new(LiveTranscriptFixture {
        complete: false.into(),
        storage: storage.clone(),
        records: std::sync::Mutex::new(vec![AuthoritativeConversationRecord {
            record_id: "message-1".into(),
            role: "user".into(),
            content: "hello".into(),
            structured_payload: None,
            metadata: Some(json!({"conversation_turn_id": "turn-1"})),
            created_at: "1970-01-01T00:00:10Z".into(),
        }]),
        sync_during_read: std::sync::atomic::AtomicBool::new(false),
    });
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(11_000)))
        .with_conversation_transcript_source(source.clone());
    runtime.initialize("user-1").await.unwrap();
    let mut start = start_turn(1);
    start.conversation_if_missing = Some(create_conversation());
    let mut attachment = start.attachments.remove(0);
    attachment.attachment_id = "attachment-guidance".into();
    runtime
        .try_handle(request("start", HostCommand::StartConversationTurn(start)))
        .await
        .unwrap();
    let guide = GuideConversationTurnCommand {
        owner_user_id: "user-1".into(),
        conversation_id: "conversation-1".into(),
        expected_conversation_version: 2,
        turn_id: "turn-1".into(),
        expected_run_version: Some(1),
        message_id: "guidance".into(),
        message: "include tests".into(),
        message_metadata: json!({}),
        attachments: vec![attachment],
    };
    runtime
        .try_handle(request("guide", HostCommand::GuideConversationTurn(guide)))
        .await
        .unwrap();
    let preview = GetConversationHistoryCommand {
        owner_user_id: "user-1".into(),
        conversation_id: "conversation-1".into(),
        before_cursor: None,
        limit: 1,
        local_turn_ids: Some(vec![]),
    };
    let local = runtime.conversation_history(preview.clone()).await.unwrap();
    assert_eq!(local.pending_turn_ids, Some(vec!["turn-1".into()]));
    assert_eq!(local.messages.len(), 2);
    assert_eq!(local.attachments.len(), 1);
    assert!(local.next_before_cursor.is_none());
    assert!(runtime
        .conversation_history(GetConversationHistoryCommand {
            owner_user_id: "user-2".into(),
            ..preview.clone()
        })
        .await
        .is_err());
    let history = GetConversationHistoryCommand {
        owner_user_id: "user-1".into(),
        conversation_id: "conversation-1".into(),
        before_cursor: Some("page-2".into()),
        limit: 10,
        local_turn_ids: None,
    };
    let HostResult::ConversationHistory { page } = runtime
        .try_handle(request(
            "history",
            HostCommand::GetConversationHistory(history.clone()),
        ))
        .await
        .unwrap()
    else {
        panic!("expected history")
    };
    assert_eq!(page.next_before_cursor.as_deref(), Some("older"));
    assert_eq!(page.messages.len(), 2);
    assert_eq!(page.messages[1].message_id, "guidance");
    assert_eq!(page.attachments.len(), 1);
    assert_eq!(page.attachments[0].message_id, "guidance");

    // A just-synced guide remains visible when the server snapshot predates
    // ingestion. Once synced, a full transcript omitting it must win.
    source
        .complete
        .store(true, std::sync::atomic::Ordering::SeqCst);
    source
        .sync_during_read
        .store(true, std::sync::atomic::Ordering::SeqCst);
    let syncing = runtime
        .authoritative_conversation_history(history.clone())
        .await
        .unwrap();
    assert_eq!(syncing.messages.len(), 2);
    assert_eq!(syncing.attachments.len(), 1);
    assert!(syncing.pending_turn_ids.is_none());
    let after_sync = runtime.conversation_history(preview).await.unwrap();
    assert_eq!(after_sync.pending_turn_ids, Some(vec![]));
    for before_cursor in [history.before_cursor.clone(), None] {
        let page = runtime
            .authoritative_conversation_history(GetConversationHistoryCommand {
                before_cursor,
                ..history.clone()
            })
            .await
            .unwrap();
        assert_eq!(page.messages.len(), 1, "retired guide must stay absent");
        assert!(page.attachments.is_empty());
    }
}

#[tokio::test]
async fn cloud_only_older_turn_keeps_followups_in_order_and_attachments_on_their_messages() {
    let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let message = |id: &str, second: u8, hidden: bool| AuthoritativeConversationRecord {
        record_id: id.into(),
        role: "user".into(),
        content: id.into(),
        structured_payload: None,
        metadata: Some(json!({
            "conversation_id": "conversation-1",
            "conversation_turn_id": "turn-1",
            "hidden": hidden,
            "ui_attachments": [{
                "attachment_id": format!("file-{id}"), "display_name": format!("{id}.pdf"),
                "media_type": "application/pdf", "byte_size": 128, "sha256": "a".repeat(64),
                "authorized_local_ref": format!("local-attachment:{id}"), "metadata": {}
            }]
        })),
        created_at: format!("2026-11-06T10:00:0{second}Z"),
    };
    let source = Arc::new(LiveTranscriptFixture {
        complete: true.into(),
        storage: storage.clone(),
        records: std::sync::Mutex::new(vec![
            message("guide", 3, false),
            message("removed", 2, true),
            message("first", 1, false),
        ]),
        sync_during_read: false.into(),
    });
    let runtime = LocalAgentRuntime::new(storage).with_conversation_transcript_source(source);
    runtime.initialize("user-1").await.unwrap();
    runtime
        .try_handle(request(
            "create",
            HostCommand::CreateConversation(create_conversation()),
        ))
        .await
        .unwrap();
    let page = runtime
        .authoritative_conversation_history(GetConversationHistoryCommand {
            owner_user_id: "user-1".into(),
            conversation_id: "conversation-1".into(),
            before_cursor: Some("page-2".into()),
            limit: 1,
            local_turn_ids: None,
        })
        .await
        .unwrap();
    assert_eq!(page.next_before_cursor.as_deref(), Some("older"));
    assert_eq!(page.turns.len(), 1);
    assert_eq!(page.turns[0].user_message_id, "first");
    assert_eq!(
        page.messages
            .iter()
            .map(|m| m.message_id.as_str())
            .collect::<Vec<_>>(),
        ["first", "guide"]
    );
    assert_eq!(
        page.attachments
            .iter()
            .map(|a| (a.message_id.as_str(), a.attachment_id.as_str()))
            .collect::<Vec<_>>(),
        [("first", "file-first"), ("guide", "file-guide")]
    );
}
