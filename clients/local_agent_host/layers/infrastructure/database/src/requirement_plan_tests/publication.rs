// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn plan_publication_creates_a_reviewable_draft_without_a_planning_template() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    let mut project = conversation("project-chat");
    project.resource = Some(LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Contact,
        resource_id: "jiguli".into(),
    });
    storage
        .create_conversation(&idempotency("create-project"), &project, 1_000)
        .await
        .unwrap();
    let started = start_project_turn(&storage, "project-chat", "workflow-policy", 2_000).await;
    activate_plan_first_policy(&storage).await;
    let coordinator_claim = claim(&storage, &started.run.run_id, "workflow-policy", 2_100).await;

    let mut planning = graph(&started.turn.turn_id, "planning");
    planning.tasks[0].input["task_kind"] = json!("planning");
    planning.tasks[0].input["tool_options"] = json!({
        "requires_execution": true,
        "enabled_builtin_kinds": ["RequirementSurveyWrite"]
    });
    let created = storage
        .create_task_graph(&idempotency("planning"), &planning, 3_200)
        .await
        .unwrap();
    let before: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM local_requirement_workflow_heads")
        .fetch_one(&storage.pool)
        .await
        .unwrap();
    assert_eq!(before, 0);
    finish(
        &storage,
        coordinator_claim,
        true,
        "Planning Task started",
        "workflow-policy",
        3_250,
    )
    .await;
    let planning_run = storage
        .start_next_task_run_for_graph(
            "user-1",
            &created.graph_id,
            "planning-run",
            "start-planning-run",
            3_300,
        )
        .await
        .unwrap()
        .unwrap();
    let planning_claim = claim(&storage, &planning_run.run_id, "planning-run", 3_400).await;
    let markdown = "## Implementation plan\nUse the inspected project evidence.";
    let direct = storage
        .save_requirement_plan(
            &idempotency("save-direct-plan"),
            &SaveRequirementPlanCommand {
                owner_user_id: "user-1".into(),
                survey_id: "plan-review:planning-run".into(),
                source_run_id: "planning-run".into(),
                expected_revision: 0,
                markdown: markdown.into(),
            },
            3_500,
        )
        .await
        .unwrap();
    let head = sqlx::query(
        "SELECT state, source_task_id, plan_id, version \
         FROM local_requirement_workflow_heads WHERE owner_user_id='user-1' \
           AND project_resource_id='conversation:project-chat' \
           AND source_conversation_id='project-chat'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(head.get::<String, _>("state"), "pending_draft");
    assert_eq!(head.get::<String, _>("source_task_id"), "task-planning");
    assert_eq!(head.get::<String, _>("plan_id"), direct.plan_id);
    assert_eq!(head.get::<i64, _>("version"), 1);
    assert_eq!(direct.source_survey_id, "plan-review:planning-run");
    assert_eq!(direct.project_resource_id, "conversation:project-chat");
    let review = storage
        .get_requirement_survey("user-1", "plan-review:planning-run")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(review.status, LocalRequirementSurveyStatus::Resolved);
    assert!(review.questions.is_empty());
    let notice_id = format!("plan-review-status:{}", direct.plan_id);
    let notice = sqlx::query(
        "SELECT turn_id, payload_field(content_json, '$.status') AS status, \
                payload_field(metadata_json, '$.survey_id') AS survey_id \
         FROM local_conversation_messages WHERE message_id = $1",
    )
    .bind(&notice_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(notice.get::<String, _>("turn_id"), started.turn.turn_id);
    assert_eq!(notice.get::<String, _>("status"), "plan_waiting");
    assert_eq!(
        notice.get::<String, _>("survey_id"),
        direct.source_survey_id
    );

    let revised_markdown = "## Revised implementation plan\nUse the inspected project evidence.";
    storage
        .save_requirement_plan(
            &idempotency("revise-direct-plan"),
            &SaveRequirementPlanCommand {
                owner_user_id: "user-1".into(),
                survey_id: direct.source_survey_id.clone(),
                source_run_id: "planning-run".into(),
                expected_revision: 1,
                markdown: revised_markdown.into(),
            },
            3_550,
        )
        .await
        .unwrap();
    let revision: i64 = sqlx::query_scalar(
        "SELECT payload_field(content_json, '$.plan_revision')::bigint FROM local_conversation_messages WHERE message_id = $1",
    ).bind(&notice_id).fetch_one(&storage.pool).await.unwrap();
    assert_eq!(revision, 2);

    finish(
        &storage,
        planning_claim,
        true,
        revised_markdown,
        "planning-run",
        3_600,
    )
    .await;
    let mut lookup = inbox::query();
    lookup.source_conversation_id = Some("project-chat".into());
    lookup.source_task_id = Some("task-planning".into());
    lookup.pending_only = true;
    let page = storage.list_requirement_items(&lookup).await.unwrap();
    assert_eq!(page.pending_count, 1);
    let review = &page.items[0];
    assert_eq!(review.phase, "review");
    assert_eq!(review.survey_id, direct.source_survey_id);
    assert_eq!(review.revision, Some(2));
    assert!(review.can_revise);
    let confirm = ConfirmRequirementPlanCommand {
        owner_user_id: "user-1".into(),
        survey_id: direct.source_survey_id,
        expected_revision: 2,
        expected_markdown_sha256: review.markdown_sha256.clone(),
        expected_binding_version: review.binding_version,
    };
    storage
        .confirm_requirement_plan(&idempotency("confirm-direct-plan"), &confirm, 3_700)
        .await
        .unwrap();
    let statuses: Vec<String> = sqlx::query_scalar(
        "SELECT payload_field(content_json, '$.status') FROM local_conversation_messages \
         WHERE conversation_id = 'project-chat' AND message_id LIKE 'plan-review-status:%'",
    )
    .fetch_all(&storage.pool)
    .await
    .unwrap();
    assert_eq!(statuses, ["plan_confirmed"]);
    let events: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_agent_events WHERE run_id = 'planning-run' \
           AND event_type = 'requirement_plan_review_written_back' \
           AND payload_field(payload_json, '$.conversation_id') = 'project-chat' \
           AND payload_field(payload_json, '$.turn_id') = $1",
    )
    .bind(&started.turn.turn_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(events, 3);
}

#[tokio::test]
async fn confirmed_replacement_plan_retires_old_replan_and_dispatches_execution() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    let mut project = conversation("project-chat");
    project.resource = Some(LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Project,
        resource_id: "project-1".into(),
    });
    storage
        .create_conversation(&idempotency("create-project"), &project, 1_000)
        .await
        .unwrap();
    activate_plan_first_policy(&storage).await;
    let started = start_project_turn(&storage, "project-chat", "replan", 2_000).await;
    let main_run_id = &started.run.run_id;
    sqlx::query(
        "UPDATE local_agent_runs SET input_json = jsonb_set(input_json::jsonb, '{requirement_plan_binding}', '{\"state\":\"consumed\",\"source_survey_id\":\"old-consumed-survey\"}'::jsonb)::text \
         WHERE run_id = $1",
    )
    .bind(main_run_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    let coordinator = claim(&storage, main_run_id, "initial-planning", 2_100).await;
    let mut planning = graph(&started.turn.turn_id, "blocked-planning");
    planning.tasks[0].input = json!({
        "task_kind": "planning",
        "after_plan_confirmation": "execute_plan",
        "source_conversation_id": "project-chat",
        "tool_options": {
            "requires_execution": true,
            "enabled_builtin_kinds": [
                "CodeMaintainerRead", "AskUser", "RequirementSurveyRead", "RequirementSurveyWrite"
            ]
        }
    });
    let original = storage
        .create_task_graph(&idempotency("original-planning"), &planning, 2_200)
        .await
        .unwrap();
    finish(
        &storage,
        coordinator,
        true,
        "Planning started",
        "initial-planning",
        2_250,
    )
    .await;

    let blocked_run = storage
        .start_next_task_run_for_graph(
            "user-1",
            &original.graph_id,
            "blocked-planning-run",
            "start-blocked-planning",
            2_300,
        )
        .await
        .unwrap()
        .unwrap();
    let blocked = claim(&storage, &blocked_run.run_id, "blocked-planning", 2_350).await;
    let report = json!({
        "reported": true,
        "result_status": "blocked",
        "reason": "Required read capability is unavailable",
        "blocker": {"classification": "replan_required", "evidence": "Capability missing"}
    });
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id,run_id,batch_id,call_id,tool_name,arguments_json,side_effecting,\
         status,result_json,version,created_at_unix_ms,updated_at_unix_ms) VALUES('report-blocked-planning',$1,'report-batch','report-call',\
         'task_run_process_report_outcome','{}',FALSE,'succeeded',$2,2,2375,2375)",
    )
    .bind(&blocked_run.run_id)
    .bind(report.to_string())
    .execute(&storage.pool)
    .await
    .unwrap();
    finish(
        &storage,
        blocked,
        true,
        "Replan needed",
        "blocked-planning",
        2_400,
    )
    .await;

    let recovery = claim(&storage, main_run_id, "recovery", 2_500).await;
    let original_task_id = &original.tasks[0].task_id;
    let recovered = &recovery.run.input["task_graph_recovery"];
    assert_eq!(recovered["tasks"][0]["task_id"], *original_task_id);
    assert_eq!(
        recovered["tasks"][0]["blocker"]["classification"],
        "replan_required"
    );
    let signature = recovered["terminal_signature"].clone();
    storage
        .cancel_task(
            &idempotency("cancel-blocked-planning"),
            "user-1",
            original_task_id,
            None,
            "Replacing blocked planning Task",
            &[],
            "blocked-planning-cancelled",
            2_600,
        )
        .await
        .unwrap();
    planning.graph_id = "graph-replacement-planning".into();
    planning.tasks[0].task_id = "task-replacement-planning".into();
    planning.tasks[0].input["supersedes_task_ids"] = json!([original_task_id]);
    let replacement = storage
        .create_task_graph(&idempotency("replacement-planning"), &planning, 2_700)
        .await
        .unwrap();
    finish(
        &storage,
        recovery,
        true,
        "Replacement started",
        "recovery",
        2_750,
    )
    .await;
    let replacement_run = storage
        .start_next_task_run_for_graph(
            "user-1",
            &replacement.graph_id,
            "replacement-planning-run",
            "start-replacement",
            2_800,
        )
        .await
        .unwrap()
        .unwrap();
    let proposal = claim(&storage, &replacement_run.run_id, "replacement", 2_850).await;
    let markdown =
        "## Revised plan\nUse the available read capability and deliver the requested work.";
    let draft = storage
        .save_requirement_plan(
            &idempotency("save-replacement-plan"),
            &SaveRequirementPlanCommand {
                owner_user_id: "user-1".into(),
                survey_id: format!("plan-review:{}", replacement_run.run_id),
                source_run_id: replacement_run.run_id,
                expected_revision: 0,
                markdown: markdown.into(),
            },
            2_900,
        )
        .await
        .unwrap();
    finish(&storage, proposal, true, markdown, "replacement", 2_950).await;
    let mut confirm = confirmation(draft.revision);
    confirm.survey_id = draft.source_survey_id.clone();
    storage
        .confirm_requirement_plan(&idempotency("confirm-replacement"), &confirm, 3_000)
        .await
        .unwrap();

    let dispatch = claim(&storage, main_run_id, "dispatch-replacement", 3_100).await;
    let binding = &dispatch.run.input["requirement_plan_binding"];
    assert_eq!(binding["state"], "confirmed_ready");
    assert_eq!(binding["confirmed_for_this_run"], true);
    assert_eq!(binding["source_survey_id"], draft.source_survey_id);
    assert_eq!(binding["source_task_id"], replacement.tasks[0].task_id);
    assert_eq!(
        dispatch.run.input["task_graph_recovery"]["tasks"],
        json!([])
    );
    assert_eq!(
        dispatch.run.input["task_graph_recovery"]["terminal_signature"],
        signature
    );
    assert_eq!(
        dispatch.run.continuation_input.as_ref().unwrap()["input"]["control_event"]
            ["resolved_replan_task_ids"],
        json!([original_task_id]),
    );

    let mut execution_graph = plan_graph(&started.turn.turn_id, "replacement-execution", &draft);
    execution_graph.tasks[0].input["context_summary"] =
        json!("Deliver the confirmed revised plan.");
    let execution = storage
        .create_task_graph(
            &idempotency("dispatch-replacement"),
            &execution_graph,
            3_200,
        )
        .await
        .unwrap();
    assert_eq!(
        execution.tasks[0].input["requirement_plan"]["snapshot"]["plan_id"],
        draft.plan_id
    );
    assert_eq!(
        execution.tasks[0].input["requirement_plan"]["snapshot"]["markdown"],
        markdown
    );
}
