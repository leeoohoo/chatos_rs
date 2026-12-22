// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn guidance_interrupts_an_active_claim_and_is_delivered_once() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create(&storage, "conversation-guidance").await;
    let initial = turn("conversation-guidance", 1, "guidance");
    start(&storage, &initial, 2_000).await.expect("start Turn");
    let claim = storage
        .claim_next_run(
            &idempotency("claim-before-guidance"),
            "user-1",
            "worker-1",
            "token-before-guidance",
            3_000,
            13_000,
            "event-claim-before-guidance",
        )
        .await
        .expect("claim")
        .expect("claimed Run");
    let command = GuideConversationTurnCommand {
        owner_user_id: "user-1".to_string(),
        conversation_id: "conversation-guidance".to_string(),
        expected_conversation_version: 2,
        turn_id: initial.turn_id.clone(),
        expected_run_version: Some(claim.run.version),
        message_id: "message-guidance-follow-up".to_string(),
        message: "also inspect the tests".to_string(),
        message_metadata: json!({"source": "guidance"}),
        attachments: Vec::new(),
    };
    let receipt = idempotency("guide-conversation-turn");
    let guided = storage
        .guide_conversation_turn(&receipt, &command, "event-guidance", 4_000)
        .await
        .expect("queue guidance");
    assert_eq!(guided.conversation.version, 3);
    assert_eq!(guided.run.status, LocalAgentRunStatus::ContinuationReady);
    assert!(guided.run.claim_token.is_none());
    assert_eq!(guided.message.as_ref().expect("message").ordinal, 2);

    let replay = storage
        .guide_conversation_turn(&receipt, &command, "ignored-event", 5_000)
        .await
        .expect("replay guidance");
    assert_eq!(replay, guided);

    // A new relay connection has a different command receipt. The durable message
    // identity must still prevent a second enqueue, even with a fresh version.
    let mut retry = command.clone();
    retry.expected_conversation_version = guided.conversation.version;
    retry.expected_run_version = None;
    let error = storage
        .guide_conversation_turn(
            &idempotency("companion-retry"),
            &retry,
            "event-duplicate",
            5_001,
        )
        .await
        .expect_err("duplicate user message");
    assert!(
        matches!(error, ClientStorageError::Conflict(ref message) if message.contains("message id already exists"))
    );

    let late = storage
        .apply_transition(
            &idempotency("late-guidance-commit"),
            &RunTransition {
                run_id: claim.run.run_id.clone(),
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                expected_status: LocalAgentRunStatus::ModelRunning,
                next_status: LocalAgentRunStatus::Succeeded,
                next_model_attempt: 1,
                next_attempt_at_unix_ms: None,
                pending_tool_batch: None,
                tool_batch: None,
                checkpoint: None,
                clear_continuation_input: true,
                terminal_outcome: Some(json!({"answer": "stale"})),
                event_id: "event-late-guidance".to_string(),
                event_type: "run_succeeded".to_string(),
                event_payload: json!({"answer": "stale"}),
                occurred_at_unix_ms: 5_000,
            },
        )
        .await;
    assert!(matches!(late, Err(ClientStorageError::Conflict(_))));

    let guided_claim = storage
        .claim_next_run(
            &idempotency("claim-after-guidance"),
            "user-1",
            "worker-1",
            "token-after-guidance",
            6_000,
            16_000,
            "event-claim-after-guidance",
        )
        .await
        .expect("claim guidance")
        .expect("guidance Run");
    assert_eq!(
        guided_claim.run.continuation_input.as_ref().expect("input")["type"],
        "guidance"
    );
    assert_eq!(
        guided_claim.run.continuation_input.as_ref().unwrap()["guidance"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        guided_claim.run.continuation_input.as_ref().expect("input")["guidance"][0]["message"],
        "also inspect the tests"
    );
}

#[tokio::test]
async fn legacy_open_survey_with_finished_source_is_read_as_expired() {
    use chatos_local_agent_ports::LocalRequirementSurveyStore;
    use chatos_local_agent_protocol::LocalRequirementSurveyStatus;

    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    create(&storage, "conversation-expired-survey").await;
    let initial = turn("conversation-expired-survey", 1, "expired-survey");
    start(&storage, &initial, 2_000).await.unwrap();
    sqlx::query("UPDATE local_agent_runs SET status = 'succeeded' WHERE run_id = $1")
        .bind(&initial.run_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
         owner_user_id, survey_id, project_resource_id, source_conversation_id, source_run_id, \
         title, questions_json, status, version, created_at_unix_ms, updated_at_unix_ms) \
         VALUES('user-1', 'survey-expired', 'project-1', $1, $2, 'Legacy form', '[]', 'open', 1, 2000, 2000)",
    )
    .bind(&initial.conversation_id)
    .bind(&initial.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();

    let expired = storage
        .get_requirement_survey("user-1", "survey-expired")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(expired.status, LocalRequirementSurveyStatus::Expired);
    assert!(expired.answers.is_none());
    assert!(storage
        .list_requirement_surveys(
            "user-1",
            None,
            None,
            Some(LocalRequirementSurveyStatus::Open),
            false,
            10,
        )
        .await
        .unwrap()
        .is_empty());
    assert_eq!(
        storage
            .list_requirement_surveys(
                "user-1",
                None,
                None,
                Some(LocalRequirementSurveyStatus::Expired),
                false,
                10,
            )
            .await
            .unwrap(),
        vec![expired]
    );
}

#[tokio::test]
async fn guidance_rejects_an_iteration_exhausted_run_without_appending_the_message() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    create(&storage, "conversation-exhausted-guidance").await;
    let initial = turn("conversation-exhausted-guidance", 1, "exhausted-guidance");
    start(&storage, &initial, 2_000).await.unwrap();
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'continuation_ready', \
         iteration = max_iterations WHERE run_id = $1",
    )
    .bind(&initial.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();

    let error = storage
        .guide_conversation_turn(
            &idempotency("guide-exhausted-run"),
            &GuideConversationTurnCommand {
                owner_user_id: "user-1".into(),
                conversation_id: initial.conversation_id.clone(),
                expected_conversation_version: 2,
                turn_id: initial.turn_id,
                expected_run_version: None,
                message_id: "message-must-not-be-appended".into(),
                message: "start this as a new turn".into(),
                message_metadata: json!({}),
                attachments: Vec::new(),
            },
            "event-guide-exhausted-run",
            3_000,
        )
        .await
        .expect_err("exhausted Run must reject guidance");
    assert!(matches!(error, ClientStorageError::Conflict(_)));
    let detail = storage
        .get_conversation("user-1", &initial.conversation_id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(detail.conversation.version, 2);
    assert_eq!(detail.messages.len(), 1);
}

#[tokio::test]
async fn recovery_closes_legacy_iteration_exhausted_conversation_runs() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    create(&storage, "conversation-exhausted-recovery").await;
    let initial = turn("conversation-exhausted-recovery", 1, "exhausted-recovery");
    start(&storage, &initial, 2_000).await.unwrap();
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'continuation_ready', \
         iteration = max_iterations, continuation_input_json = $1 WHERE run_id = $2",
    )
    .bind(serde_json::to_string(&json!({"type":"tool_results"})).unwrap())
    .bind(&initial.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();

    assert_eq!(
        storage
            .recover_expired_claims("user-1", 3_000)
            .await
            .unwrap(),
        1
    );
    let recovered = storage.get_run(&initial.run_id).await.unwrap().unwrap();
    assert_eq!(recovered.status, LocalAgentRunStatus::NeedsReview);
    assert_eq!(
        recovered.terminal_outcome.as_ref().unwrap()["reason_code"],
        "iteration_exhausted"
    );
    let detail = storage
        .get_conversation("user-1", &initial.conversation_id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(detail.turns[0].status, LocalConversationTurnStatus::Failed);
}

#[tokio::test]
async fn large_tool_result_continuation_does_not_block_guidance() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    create(&storage, "conversation-large-tool-guidance").await;
    let initial = turn("conversation-large-tool-guidance", 1, "large-tool-guidance");
    start(&storage, &initial, 2_000).await.unwrap();
    let claim = storage
        .claim_next_run(
            &idempotency("claim-large-tool-guidance"),
            "user-1",
            "worker-1",
            "token-large-tool-guidance",
            3_000,
            13_000,
            "event-claim-large-tool-guidance",
        )
        .await
        .unwrap()
        .unwrap();
    let continuation = json!({
        "type":"tool_results",
        "invocations":[{"result_json":{"image":"x".repeat(700_000)}}]
    });
    sqlx::query("UPDATE local_agent_runs SET continuation_input_json = $1 WHERE run_id = $2")
        .bind(serde_json::to_string(&continuation).unwrap())
        .bind(&initial.run_id)
        .execute(&storage.pool)
        .await
        .unwrap();

    let guided = storage
        .guide_conversation_turn(
            &idempotency("guide-after-large-tool-result"),
            &GuideConversationTurnCommand {
                owner_user_id: "user-1".to_string(),
                conversation_id: initial.conversation_id.clone(),
                expected_conversation_version: 2,
                turn_id: initial.turn_id,
                expected_run_version: Some(claim.run.version),
                message_id: "message-after-large-tool-result".to_string(),
                message: "also check the pending inventory tab".to_string(),
                message_metadata: json!({}),
                attachments: Vec::new(),
            },
            "event-guide-after-large-tool-result",
            4_000,
        )
        .await
        .expect("large tool results must not consume the guidance budget");
    assert_eq!(guided.run.status, LocalAgentRunStatus::ContinuationReady);
}

#[tokio::test]
async fn reviewed_turn_resumes_and_can_fail_again_then_finish_without_stale_terminal_state() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    create(&storage, "conversation-recover").await;
    storage
        .configure_memory_projection("user-1", "chatos", 1_500)
        .await
        .unwrap();
    let initial = turn("conversation-recover", 1, "recover");
    let mut record = run(&initial, 2_000);
    record.input["agent_id"] = json!("agent-1");
    storage
        .start_conversation_turn(
            &idempotency("recover-start"),
            &initial,
            &record,
            "recover-started",
            2_000,
        )
        .await
        .unwrap();
    for attempt in 0..3 {
        let now = 3_000 + attempt * 10_000;
        let claim = storage
            .claim_next_run(
                &idempotency(&format!("recover-claim-{attempt}")),
                "user-1",
                "worker-1",
                &format!("recover-token-{attempt}"),
                now,
                now + 10_000,
                &format!("recover-claimed-{attempt}"),
            )
            .await
            .unwrap()
            .unwrap();
        assert_eq!(claim.run.run_id, initial.run_id);
        let succeeded = attempt == 2;
        let result = storage
            .apply_transition(
                &idempotency(&format!("recover-commit-{attempt}")),
                &RunTransition {
                    run_id: claim.run.run_id,
                    claim_token: claim.claim_token,
                    expected_version: claim.run.version,
                    expected_status: LocalAgentRunStatus::ModelRunning,
                    next_status: if succeeded {
                        LocalAgentRunStatus::Succeeded
                    } else {
                        LocalAgentRunStatus::NeedsReview
                    },
                    next_model_attempt: 1,
                    next_attempt_at_unix_ms: None,
                    pending_tool_batch: None,
                    tool_batch: None,
                    checkpoint: Some(json!({"saved_progress": attempt})),
                    clear_continuation_input: true,
                    terminal_outcome: Some(if succeeded {
                        json!({"content":"recovered result"})
                    } else {
                        json!({"error":"summary wait interrupted"})
                    }),
                    event_id: format!("recover-result-{attempt}"),
                    event_type: "run_result".into(),
                    event_payload: json!({"attempt":attempt}),
                    occurred_at_unix_ms: now + 1,
                },
            )
            .await
            .unwrap();
        let detail = storage
            .get_conversation("user-1", "conversation-recover")
            .await
            .unwrap()
            .unwrap();
        if succeeded {
            assert_eq!(
                detail.turns[0].status,
                LocalConversationTurnStatus::Succeeded
            );
            let outputs: Vec<_> = detail
                .messages
                .iter()
                .filter(|m| m.message_id == format!("assistant:{}", initial.run_id))
                .collect();
            assert_eq!(outputs.len(), 1);
            assert_eq!(outputs[0].content["content"], "recovered result");
            break;
        }
        assert_eq!(detail.turns[0].status, LocalConversationTurnStatus::Failed);
        let command = ResumeConversationTurnCommand {
            owner_user_id: "user-1".into(),
            conversation_id: "conversation-recover".into(),
            expected_conversation_version: detail.conversation.version,
            turn_id: initial.turn_id.clone(),
            expected_run_version: result.version,
            expected_run_status: LocalAgentRunStatus::NeedsReview,
            message_id: format!("recover-message-{attempt}"),
            message: "continue".into(),
            message_metadata: json!({}),
            attachments: vec![],
            reason: "Human retry".into(),
        };
        let receipt = idempotency(&format!("recover-resume-{attempt}"));
        let resumed = storage
            .resume_conversation_turn(
                &receipt,
                &command,
                &json!({"type":"resume"}),
                &format!("recover-resumed-{attempt}"),
                now + 2,
            )
            .await
            .unwrap();
        assert_eq!(resumed.turn.status, LocalConversationTurnStatus::Running);
        assert_eq!(resumed.run.status, LocalAgentRunStatus::ContinuationReady);
        assert!(resumed.run.terminal_outcome.is_none());
        assert_eq!(resumed.run.checkpoint, json!({"saved_progress":attempt}));
        let replay = storage
            .resume_conversation_turn(
                &receipt,
                &command,
                &json!({"type":"resume"}),
                "unused",
                now + 3,
            )
            .await
            .unwrap();
        assert_eq!(replay, resumed);
    }
}
