// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_ports::{
    LocalAgentTaskStore, LocalAgentToolStore, LocalRequirementSurveyStore,
};
use chatos_local_agent_protocol::{
    ConfirmRequirementPlanCommand, CreateTaskGraphCommand, LocalAgentToolBatch, LocalAgentToolCall,
    LocalAgentToolExecutionRoute, LocalAgentToolOutcome, LocalConversationResourceBinding,
    LocalConversationResourceKind, LocalRequirementPlan, LocalRequirementSurveyStatus,
    LocalTaskSpec, RequirementWorkflowTransition, SaveRequirementPlanCommand,
    TransitionRequirementWorkflowCommand, LOCAL_REQUIREMENT_PLAN_SAVE_TOOL_NAME,
};

async fn start_project_turn(
    storage: &SqliteClientStorage,
    conversation_id: &str,
    suffix: &str,
    now: i64,
) -> LocalConversationTurnStart {
    let conversation = storage
        .get_conversation("user-1", conversation_id)
        .await
        .unwrap()
        .unwrap();
    let turn = turn(conversation_id, conversation.conversation.version, suffix);
    let mut record = run(&turn, now);
    record.input = json!({"conversation_id": conversation_id, "message": turn.message});
    storage
        .start_conversation_turn(
            &idempotency(&format!("start-{suffix}")),
            &turn,
            &record,
            &format!("start-event-{suffix}"),
            now,
        )
        .await
        .unwrap()
}

async fn claim(
    storage: &SqliteClientStorage,
    run_id: &str,
    suffix: &str,
    now: i64,
) -> chatos_local_agent_protocol::LocalAgentRunClaim {
    let claim = storage
        .claim_next_run(
            &idempotency(&format!("claim-{suffix}")),
            "user-1",
            "worker",
            &format!("claim-token-{suffix}"),
            now,
            now + 10_000,
            &format!("claim-event-{suffix}"),
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(claim.run.run_id, run_id);
    claim
}

async fn finish(
    storage: &SqliteClientStorage,
    claim: chatos_local_agent_protocol::LocalAgentRunClaim,
    success: bool,
    markdown: &str,
    suffix: &str,
    now: i64,
) {
    storage
        .apply_transition(
            &idempotency(&format!("finish-{suffix}")),
            &RunTransition {
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                expected_status: LocalAgentRunStatus::ModelRunning,
                next_status: if success {
                    LocalAgentRunStatus::Succeeded
                } else {
                    LocalAgentRunStatus::Failed
                },
                next_model_attempt: 1,
                next_attempt_at_unix_ms: None,
                pending_tool_batch: None,
                tool_batch: None,
                checkpoint: None,
                clear_continuation_input: true,
                terminal_outcome: Some(json!({"content": markdown})),
                event_id: format!("finish-event-{suffix}"),
                event_type: if success {
                    "run_succeeded"
                } else {
                    "run_failed"
                }
                .into(),
                event_payload: json!({}),
                occurred_at_unix_ms: now,
            },
        )
        .await
        .unwrap();
}

async fn fixture() -> (SqliteClientStorage, LocalRequirementPlan) {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let mut conversation = conversation("project-chat");
    conversation.resource = Some(LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Project,
        resource_id: "project-1".into(),
    });
    storage
        .create_conversation(&idempotency("create-project"), &conversation, 1_000)
        .await
        .unwrap();
    let started = start_project_turn(&storage, "project-chat", "proposal", 2_000).await;
    let claim = claim(&storage, &started.run.run_id, "proposal", 3_000).await;
    // Submission/resumption is exercised by the Host tool integration tests.
    // Isolate version/confirmation guards using a valid resolved survey fixture.
    sqlx::query("INSERT INTO local_requirement_surveys(owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,source_task_id,title,questions_json,answers_json,status,version,created_at_unix_ms,updated_at_unix_ms,resolved_at_unix_ms) \
        VALUES('user-1','survey-1','project-1','project-chat',?,NULL,'Fictional finance proposal','[]','{}','resolved',2,2000,3000,3000)")
        .bind(&started.run.run_id).execute(&storage.pool).await.unwrap();
    finish(
        &storage,
        claim,
        true,
        "## Proposal v1\nFictional vouchers only. No real bookkeeping.",
        "proposal",
        4_000,
    )
    .await;
    let plan = storage
        .get_requirement_plan("user-1", "survey-1", None)
        .await
        .unwrap()
        .unwrap();
    (storage, plan)
}

fn confirmation(revision: u64) -> ConfirmRequirementPlanCommand {
    ConfirmRequirementPlanCommand {
        owner_user_id: "user-1".into(),
        survey_id: "survey-1".into(),
        expected_revision: revision,
        expected_markdown_sha256: None,
        expected_binding_version: None,
    }
}

#[tokio::test]
async fn committed_plan_tool_waits_for_confirmation_and_confirmation_resumes_the_same_run() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let mut project = conversation("plan-tool-chat");
    project.resource = Some(LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Project,
        resource_id: "project-1".into(),
    });
    storage
        .create_conversation(&idempotency("create-plan-tool-chat"), &project, 1_000)
        .await
        .unwrap();
    let started = start_project_turn(&storage, "plan-tool-chat", "plan-tool", 2_000).await;
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
         owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,\
         source_task_id,title,questions_json,answers_json,status,version,created_at_unix_ms,\
         updated_at_unix_ms,resolved_at_unix_ms) VALUES(\
         'user-1','survey-plan-tool','project-1','plan-tool-chat',?,NULL,\
         'Plan tool proposal','[]','{}','resolved',2,2000,2000,2000)",
    )
    .bind(&started.run.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();

    let model = claim(&storage, &started.run.run_id, "plan-tool", 3_000).await;
    let markdown =
        "## Confirm before dispatch\nCreate Tasks only after this revision is confirmed.";
    storage
        .apply_transition(
            &idempotency("request-plan-tool"),
            &RunTransition {
                run_id: model.run.run_id.clone(),
                claim_token: model.claim_token,
                expected_version: model.run.version,
                expected_status: LocalAgentRunStatus::ModelRunning,
                next_status: LocalAgentRunStatus::WaitingToolResult,
                next_model_attempt: model.run.model_attempt,
                next_attempt_at_unix_ms: None,
                pending_tool_batch: Some(json!({"batch_id": "plan-tool-batch"})),
                tool_batch: Some(LocalAgentToolBatch {
                    batch_id: "plan-tool-batch".into(),
                    calls: vec![LocalAgentToolCall {
                        call_id: "save-plan".into(),
                        tool_name: LOCAL_REQUIREMENT_PLAN_SAVE_TOOL_NAME.into(),
                        arguments: json!({"expected_revision": 0, "markdown": markdown}),
                        side_effecting: true,
                        requires_approval: false,
                    }],
                }),
                checkpoint: Some(json!({"response":{"response_output_items":[{
                    "type":"function_call",
                    "call_id":"save-plan",
                    "name":LOCAL_REQUIREMENT_PLAN_SAVE_TOOL_NAME,
                    "arguments":json!({"expected_revision":0,"markdown":markdown}).to_string()
                }]}})),
                clear_continuation_input: true,
                terminal_outcome: None,
                event_id: "plan-tool-requested".into(),
                event_type: "model_requested_tools".into(),
                event_payload: json!({}),
                occurred_at_unix_ms: 3_100,
            },
        )
        .await
        .unwrap();
    let tool = storage
        .claim_next_tool(
            &idempotency("claim-plan-save-tool"),
            "user-1",
            "tool-worker",
            "plan-tool-claim",
            3_200,
            13_200,
            "plan-tool-claimed",
            Some(&[LOCAL_REQUIREMENT_PLAN_SAVE_TOOL_NAME.into()]),
            &[],
            Some(LocalAgentToolExecutionRoute::Shared),
        )
        .await
        .unwrap()
        .unwrap();
    let plan = storage
        .save_requirement_plan(
            &idempotency("save-plan-tool"),
            &SaveRequirementPlanCommand {
                owner_user_id: "user-1".into(),
                survey_id: "survey-plan-tool".into(),
                source_run_id: started.run.run_id.clone(),
                expected_revision: 0,
                markdown: markdown.into(),
            },
            3_300,
        )
        .await
        .unwrap();
    let committed = storage
        .commit_tool(
            &idempotency("commit-plan-tool"),
            "user-1",
            &tool.invocation.invocation_id,
            &tool.claim_token,
            tool.invocation.version,
            &LocalAgentToolOutcome::Succeeded {
                output: json!({
                    "plan": plan,
                    "requires_user_confirmation": true,
                    "tasks_started": false
                }),
            },
            "plan-tool-completed",
            "plan-tool-batch-completed",
            3_400,
        )
        .await
        .unwrap();
    assert_eq!(committed.run.status, LocalAgentRunStatus::WaitingUser);
    assert!(committed.run.continuation_input.is_none());
    assert_eq!(
        committed
            .run
            .checkpoint
            .pointer("/response/response_output_items/0/call_id")
            .and_then(Value::as_str),
        Some("save-plan")
    );
    let waiting_events: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_agent_events \
         WHERE run_id = ? AND event_type = 'requirement_plan_waiting'",
    )
    .bind(&started.run.run_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(waiting_events, 1);
    let visible_status: String = sqlx::query_scalar(
        "SELECT json_extract(content_json, '$.status') \
         FROM local_conversation_messages WHERE message_id = 'survey-status:survey-plan-tool'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(visible_status, "plan_waiting");

    let confirmed = storage
        .confirm_requirement_plan(
            &idempotency("confirm-plan-tool"),
            &ConfirmRequirementPlanCommand {
                owner_user_id: "user-1".into(),
                survey_id: "survey-plan-tool".into(),
                expected_revision: 1,
                expected_markdown_sha256: None,
                expected_binding_version: None,
            },
            3_500,
        )
        .await
        .unwrap();
    assert_eq!(confirmed.confirmed_at_unix_ms, Some(3_500));
    let confirmed_status: String = sqlx::query_scalar(
        "SELECT json_extract(content_json, '$.status') \
         FROM local_conversation_messages WHERE message_id = 'survey-status:survey-plan-tool'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(confirmed_status, "plan_confirmed");
    let resumed = storage.get_run(&started.run.run_id).await.unwrap().unwrap();
    assert_eq!(resumed.status, LocalAgentRunStatus::ContinuationReady);
    let continuation = resumed.continuation_input.as_ref().unwrap();
    assert_eq!(continuation["type"], "tool_results");
    assert_eq!(continuation["invocations"][0]["call_id"], "save-plan");
    assert_eq!(continuation["invocations"][0]["status"], "succeeded");
    assert_eq!(
        continuation["guidance"][0]["role"], "system",
        "plan confirmation is workflow control, not a user message"
    );
    assert!(continuation["guidance"][0]["message"]
        .as_str()
        .unwrap()
        .contains("requirement_plan_confirmed"));
}

fn graph(turn_id: &str, suffix: &str) -> CreateTaskGraphCommand {
    CreateTaskGraphCommand {
        graph_id: format!("graph-{suffix}"),
        owner_user_id: "user-1".into(),
        source_entity_type: "conversation_turn".into(),
        source_entity_id: turn_id.into(),
        tasks: vec![LocalTaskSpec {
            task_id: format!("task-{suffix}"),
            title: "Check fictional voucher criteria".into(),
            profile_key: "task_execution".into(),
            model_config_ref: "model-1".into(),
            model_config_revision: "revision-1".into(),
            capability_policy_revision: "policy-1".into(),
            input: json!({"prompt": "Review fictional criteria without executing accounting",
                "expected_outputs": ["a checklist"], "acceptance_criteria": ["no real accounting operations"],
                "requirement_plan": {"snapshot": {"markdown": "forged body", "revision": 100, "confirmed_at_unix_ms": 1}}}),
            max_iterations: 8,
        }],
        dependencies: vec![],
    }
}

async fn activate_plan_first_policy(storage: &SqliteClientStorage) {
    sqlx::query(
        "INSERT INTO local_plugin_hook_bundles(owner_user_id,bundle_id,spec_json,created_at_unix_ms) \
         VALUES('user-1','workflow-policy-bundle',?,1)",
    )
    .bind(serde_json::to_string(&json!({
        "component_key": "lifecycle-hooks",
        "enabled": true,
        "task_policy": {
            "policy_id": "plan-first",
            "require_confirmed_plan_before_execution": true,
            "planning_task": {
                "requires_execution": true,
                "required_builtin_kinds": [
                    "CodeMaintainerRead",
                    "AskUser",
                    "RequirementSurveyRead",
                    "RequirementSurveyWrite"
                ]
            }
        }
    }))
    .unwrap())
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_plugin_hook_activations(owner_user_id,bundle_id,activated_at_unix_ms) \
         VALUES('user-1','workflow-policy-bundle',1)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
}

#[tokio::test]
async fn legacy_manifest_allows_execution_and_keeps_the_planning_template() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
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

    let mut execution = graph(&started.turn.turn_id, "execution");
    execution.tasks[0]
        .input
        .as_object_mut()
        .unwrap()
        .remove("requirement_plan");
    let mut connection = storage.pool.acquire().await.unwrap();
    crate::requirement_plan_store::freeze_for_graph(&mut connection, &mut execution, 3_000)
        .await
        .expect("legacy flag cannot require a plan for an independent execution");
    drop(connection);

    let mut incomplete = execution.clone();
    incomplete.graph_id = "graph-incomplete-planning".into();
    incomplete.tasks[0].task_id = "task-incomplete-planning".into();
    incomplete.tasks[0].input["task_kind"] = json!("planning");
    incomplete.tasks[0].input["tool_options"] = json!({
        "requires_execution": true,
        "enabled_builtin_kinds": ["CodeMaintainerRead"]
    });
    let error = storage
        .create_task_graph(&idempotency("incomplete-planning"), &incomplete, 3_100)
        .await
        .expect_err("planning capabilities are Host-enforced");
    assert!(
        error.to_string().contains("planning template requires"),
        "unexpected error: {error}"
    );

    let mut planning = incomplete;
    planning.graph_id = "graph-planning".into();
    planning.tasks[0].task_id = "task-planning".into();
    planning.tasks[0].input["tool_options"]["enabled_builtin_kinds"] = json!([
        "CodeMaintainerRead",
        "AskUser",
        "RequirementSurveyRead",
        "RequirementSurveyWrite"
    ]);
    let created = storage
        .create_task_graph(&idempotency("planning"), &planning, 3_200)
        .await
        .unwrap();
    assert_eq!(created.tasks[0].input["task_kind"], "planning");
    let head = sqlx::query(
        "SELECT state, source_task_id, plan_id, version \
         FROM local_requirement_workflow_heads WHERE owner_user_id='user-1' \
           AND project_resource_id='conversation:project-chat' \
           AND source_conversation_id='project-chat'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(head.get::<String, _>("state"), "planning");
    assert_eq!(head.get::<String, _>("source_task_id"), "task-planning");
    assert_eq!(head.get::<Option<String>, _>("plan_id"), None);
    let mut duplicate = planning.clone();
    duplicate.graph_id = "graph-duplicate-planning".into();
    duplicate.tasks[0].task_id = "task-duplicate-planning".into();
    let error = storage
        .create_task_graph(&idempotency("duplicate-planning"), &duplicate, 3_225)
        .await
        .expect_err("planning head must prevent a second Planning Task");
    assert!(error.to_string().contains("already owns planning"));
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
    assert_eq!(head.get::<i64, _>("version"), 2);
    assert_eq!(direct.source_survey_id, "plan-review:planning-run");
    assert_eq!(direct.project_resource_id, "conversation:project-chat");
    let review = storage
        .get_requirement_survey("user-1", "plan-review:planning-run")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(review.status, LocalRequirementSurveyStatus::Resolved);
    assert!(review.questions.is_empty());
    finish(
        &storage,
        planning_claim,
        true,
        markdown,
        "planning-run",
        3_600,
    )
    .await;
}

#[tokio::test]
async fn cancelled_planning_head_is_released_and_old_orphans_repair_on_the_next_turn() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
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
    let started = start_project_turn(&storage, "project-chat", "first-planning", 2_000).await;
    let coordinator = claim(&storage, &started.run.run_id, "first-planning", 2_100).await;
    let mut planning = graph(&started.turn.turn_id, "first-planning");
    planning.tasks[0]
        .input
        .as_object_mut()
        .unwrap()
        .remove("requirement_plan");
    planning.tasks[0].input["task_kind"] = json!("planning");
    planning.tasks[0].input["tool_options"] = json!({
        "requires_execution": true,
        "enabled_builtin_kinds": [
            "CodeMaintainerRead", "AskUser", "RequirementSurveyRead", "RequirementSurveyWrite"
        ],
    });
    let first = storage
        .create_task_graph(&idempotency("first-planning"), &planning, 2_200)
        .await
        .unwrap();
    finish(
        &storage,
        coordinator,
        true,
        "Planning Task handed off",
        "first-planning",
        2_250,
    )
    .await;
    let first_task = &first.tasks[0];
    storage
        .cancel_task(
            &idempotency("cancel-planning"),
            "user-1",
            &first_task.task_id,
            Some(first_task.version),
            "Planning Task cancelled",
            &[],
            "event-cancel-planning",
            2_300,
        )
        .await
        .unwrap();
    let head = sqlx::query_as::<_, (String, i64)>(
        "SELECT state,version FROM local_requirement_workflow_heads WHERE source_task_id = ?",
    )
    .bind(&first_task.task_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(head, ("abandoned".into(), 2));

    // Recreate a row an older Host could leave behind after the same cancellation.
    sqlx::query("UPDATE local_requirement_workflow_heads SET state = 'planning', version = 1 WHERE source_task_id = ?")
        .bind(&first_task.task_id).execute(&storage.pool).await.unwrap();
    let next = start_project_turn(&storage, "project-chat", "next-planning", 2_400).await;
    assert_eq!(
        next.run.input["requirement_plan_binding"]["state"],
        "abandoned"
    );
    assert!(next.run.input.get("requirement_plan").is_none());
    planning.graph_id = "graph-next-planning".into();
    planning.source_entity_id = next.turn.turn_id;
    planning.tasks[0].task_id = "task-next-planning".into();
    let replacement = storage
        .create_task_graph(&idempotency("next-planning"), &planning, 2_500)
        .await
        .unwrap();
    assert_eq!(replacement.tasks[0].input["task_kind"], "planning");
    let head = sqlx::query_as::<_, (String, i64)>(
        "SELECT state,version FROM local_requirement_workflow_heads WHERE source_task_id = ?",
    )
    .bind(&replacement.tasks[0].task_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(head, ("planning".into(), 3));
}

#[tokio::test]
async fn confirmed_replacement_plan_retires_old_replan_and_dispatches_execution() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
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
        "UPDATE local_agent_runs SET input_json = json_set(input_json, \
         '$.requirement_plan_binding', json('{\"state\":\"consumed\",\"source_survey_id\":\"old-consumed-survey\"}')) \
         WHERE run_id = ?",
    )
    .bind(main_run_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    let coordinator = claim(&storage, main_run_id, "initial-planning", 2_100).await;
    let mut planning = graph(&started.turn.turn_id, "blocked-planning");
    planning.tasks[0].input = json!({
        "task_kind": "planning",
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
         status,result_json,version,created_at_unix_ms,updated_at_unix_ms) \
         VALUES('report-blocked-planning',?,'report-batch','report-call',\
         'task_run_process_report_outcome','{}',0,'succeeded',?,2,2375,2375)",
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

    let mut execution_graph = graph(&started.turn.turn_id, "replacement-execution");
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

#[tokio::test]
async fn durable_investigation_cannot_bypass_database_read_only_enforcement() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let mut project = conversation("investigation-chat");
    project.resource = Some(LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Project,
        resource_id: "project-1".into(),
    });
    storage
        .create_conversation(&idempotency("create-investigation-chat"), &project, 1_000)
        .await
        .unwrap();
    let started = start_project_turn(&storage, "investigation-chat", "investigation", 2_000).await;
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id,run_id,batch_id,call_id,tool_name,execution_route,arguments_json,\
         side_effecting,requires_approval,approval_status,status,result_json,error_text,\
         version,created_at_unix_ms,updated_at_unix_ms) \
         VALUES('route-investigation',?,'batch-route','call-route',?,'shared',?,\
         0,0,'not_required','succeeded','{\"recorded\":true}',NULL,2,2100,2100)",
    )
    .bind(&started.run.run_id)
    .bind(chatos_local_agent_protocol::LOCAL_AGENT_DECIDE_TASK_ROUTE_TOOL_NAME)
    .bind(json!({"route":"durable_investigation","reason":"inspect evidence"}).to_string())
    .execute(&storage.pool)
    .await
    .unwrap();

    let mut valid = graph(&started.turn.turn_id, "read-only-investigation");
    valid.tasks[0]
        .input
        .as_object_mut()
        .unwrap()
        .remove("requirement_plan");
    valid.tasks[0].input["task_kind"] = json!("execution");
    valid.tasks[0].input["owned_paths"] = json!([]);
    valid.tasks[0].input["tool_options"] = json!({
        "requires_execution":false,
        "enabled_builtin_kinds":["CodeMaintainerRead", "AskUser"],
        "external_mcp_config_ids":[],
        "plugin_hints":[],
        "plugin_release_snapshots":[]
    });

    let mut writable = valid.clone();
    writable.graph_id = "graph-writable-investigation".into();
    writable.tasks[0].task_id = "task-writable-investigation".into();
    writable.tasks[0].input["tool_options"]["enabled_builtin_kinds"] =
        json!(["CodeMaintainerRead", "CodeMaintainerWrite"]);
    let error = storage
        .create_task_graph(&idempotency("writable-investigation"), &writable, 3_000)
        .await
        .expect_err("database must reject writable investigation capabilities");
    assert!(error.to_string().contains("project-read only"));

    let mut plugin_backed = valid.clone();
    plugin_backed.graph_id = "graph-plugin-investigation".into();
    plugin_backed.tasks[0].task_id = "task-plugin-investigation".into();
    plugin_backed.tasks[0].input["tool_options"]["plugin_hints"] = json!([{
        "plugin_key":"plugin-1",
        "component_key":"component-1"
    }]);
    let error = storage
        .create_task_graph(&idempotency("plugin-investigation"), &plugin_backed, 3_050)
        .await
        .expect_err("database must reject Plugin-backed investigation capabilities");
    assert!(error.to_string().contains("project-read only"));

    let mut multiple = valid.clone();
    multiple.graph_id = "graph-multiple-investigation".into();
    let mut second = multiple.tasks[0].clone();
    second.task_id = "task-second-investigation".into();
    multiple.tasks.push(second);
    let error = storage
        .create_task_graph(&idempotency("multiple-investigation"), &multiple, 3_100)
        .await
        .expect_err("database must reject multi-Task investigations");
    assert!(error.to_string().contains("exactly one Task"));

    let created = storage
        .create_task_graph(&idempotency("read-only-investigation"), &valid, 3_200)
        .await
        .expect("strictly read-only investigation");
    assert_eq!(created.tasks.len(), 1);
    assert!(created.tasks[0].input.get("requirement_plan").is_none());
}

#[tokio::test]
async fn confirmation_is_versioned_owner_scoped_and_resumes_the_source_workflow() {
    let (storage, plan) = fixture().await;
    assert_eq!(plan.revision, 1);
    assert!(plan.confirmed_at_unix_ms.is_none());
    assert_eq!(plan.source_run_id, "run-proposal");
    assert!(plan.markdown.contains("No real bookkeeping"));
    assert!(storage
        .get_requirement_plan("other-user", "survey-1", None)
        .await
        .unwrap()
        .is_none());
    assert!(storage
        .confirm_requirement_plan(&idempotency("stale-confirm"), &confirmation(2), 5_000)
        .await
        .is_err());
    let mut foreign = confirmation(1);
    foreign.owner_user_id = "other-user".into();
    assert!(storage
        .confirm_requirement_plan(&idempotency("foreign-confirm"), &foreign, 5_000)
        .await
        .is_err());
    let forged_reply = SaveRequirementPlanCommand {
        owner_user_id: "user-1".into(),
        survey_id: "survey-1".into(),
        source_run_id: "run-proposal".into(),
        expected_revision: 1,
        markdown: "not the source reply".into(),
    };
    assert!(storage
        .save_requirement_plan(&idempotency("forged-reply"), &forged_reply, 5_000)
        .await
        .is_err());
    let confirmed = storage
        .confirm_requirement_plan(&idempotency("confirm-1"), &confirmation(1), 5_000)
        .await
        .unwrap();
    assert_eq!(confirmed.confirmed_at_unix_ms, Some(5_000));
    let head = sqlx::query(
        "SELECT state, version, plan_id, plan_revision, markdown_sha256 \
         FROM local_requirement_workflow_heads WHERE owner_user_id='user-1' \
           AND project_resource_id='project-1' AND source_conversation_id='project-chat'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(head.get::<String, _>("state"), "confirmed_ready");
    assert_eq!(head.get::<i64, _>("version"), 2);
    assert_eq!(head.get::<String, _>("plan_id"), plan.plan_id);
    assert_eq!(head.get::<i64, _>("plan_revision"), 1);
    assert_eq!(head.get::<String, _>("markdown_sha256").len(), 64);
    let replay = storage
        .confirm_requirement_plan(&idempotency("confirm-1"), &confirmation(1), 6_000)
        .await
        .unwrap();
    assert_eq!(confirmed, replay);
    let counts: (i64, i64) = sqlx::query_as(
        "SELECT (SELECT COUNT(*) FROM local_tasks), (SELECT COUNT(*) FROM local_agent_runs)",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(
        counts,
        (0, 1),
        "confirmation resumes instead of duplicating work"
    );
    let resumed = storage.get_run("run-proposal").await.unwrap().unwrap();
    assert_eq!(resumed.status, LocalAgentRunStatus::ContinuationReady);
    assert_eq!(resumed.input["requirement_plan"]["revision"], 1);
    assert_eq!(
        resumed.continuation_input.as_ref().unwrap()["reason"],
        "requirement_plan_confirmed"
    );
}

#[tokio::test]
async fn exact_workflow_transition_is_cas_protected_and_replayable() {
    let (storage, plan) = fixture().await;
    sqlx::query(
        "INSERT INTO local_task_graphs(\
         graph_id,owner_user_id,source_entity_type,source_entity_id,created_at_unix_ms\
         ) VALUES('graph-revise-exact','user-1','conversation_turn','turn-proposal',4500)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_tasks(\
         task_id,graph_id,title,profile_key,model_config_ref,model_config_revision,\
         capability_policy_revision,input_json,max_iterations,status,active_run_id,version,\
         created_at_unix_ms,updated_at_unix_ms\
         ) VALUES(\
         'task-revise-exact','graph-revise-exact','Revise exact plan','task_execution',\
         'model-1','revision-1','policy-1','{\"task_kind\":\"planning\"}',8,\
         'succeeded',NULL,1,4500,4500)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE local_requirement_surveys SET source_task_id='task-revise-exact' \
         WHERE survey_id='survey-1'",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE local_requirement_workflow_heads SET \
         source_task_id='task-revise-exact', source_survey_id='survey-1' \
         WHERE owner_user_id='user-1' AND project_resource_id='project-1' \
           AND source_conversation_id='project-chat'",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    let head = sqlx::query(
        "SELECT markdown_sha256, version FROM local_requirement_workflow_heads \
         WHERE owner_user_id='user-1' AND project_resource_id='project-1' \
           AND source_conversation_id='project-chat'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    let transition = TransitionRequirementWorkflowCommand {
        owner_user_id: "user-1".into(),
        project_resource_id: "project-1".into(),
        source_conversation_id: "project-chat".into(),
        plan_id: plan.plan_id.clone(),
        expected_revision: plan.revision,
        expected_markdown_sha256: head.get("markdown_sha256"),
        expected_binding_version: head.get::<i64, _>("version") as u64,
        transition: RequirementWorkflowTransition::Planning,
        revision_instruction: Some("Change the target branch to release-next".into()),
    };
    let changed = storage
        .transition_requirement_workflow(&idempotency("revise-exact"), &transition, 5_000)
        .await
        .unwrap();
    assert_eq!(changed["state"], "planning");
    assert_eq!(changed["binding_version"], 2);
    let revised_task = sqlx::query(
        "SELECT input_json, status, version FROM local_tasks WHERE task_id='task-revise-exact'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    let revised_input: Value =
        serde_json::from_str(revised_task.get::<String, _>("input_json").as_str()).unwrap();
    assert_eq!(revised_task.get::<i64, _>("version"), 2);
    assert_eq!(revised_task.get::<String, _>("status"), "ready");
    assert_eq!(
        revised_input["requirement_plan_binding"]["source_survey_id"],
        "survey-1"
    );
    assert_eq!(
        revised_input["requirement_plan_binding"]["source_task_id"],
        "task-revise-exact"
    );
    assert_eq!(
        revised_input["requirement_plan_binding"]["plan_id"],
        plan.plan_id
    );
    assert_eq!(
        revised_input["requirement_plan_binding"]["revision"],
        plan.revision
    );
    assert_eq!(
        revised_input["requirement_plan_binding"]["markdown_sha256"],
        transition.expected_markdown_sha256
    );
    assert_eq!(
        revised_input["requirement_plan_binding"]["state"],
        "planning"
    );
    assert_eq!(
        revised_input["requirement_plan_binding"]["revision_instruction"],
        "Change the target branch to release-next"
    );
    let replay = storage
        .transition_requirement_workflow(&idempotency("revise-exact"), &transition, 6_000)
        .await
        .unwrap();
    assert_eq!(changed, replay);
    let replayed_version: i64 =
        sqlx::query_scalar("SELECT version FROM local_tasks WHERE task_id='task-revise-exact'")
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    assert_eq!(
        replayed_version, 2,
        "idempotent replay must not mutate the Task"
    );
    let restarted_run = storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-revise-exact",
            "run-revise-exact",
            "start-revise-exact",
            6_500,
        )
        .await
        .unwrap()
        .expect("restarted Planning Task Run");
    assert_eq!(restarted_run.owner_entity_id, "task-revise-exact");
    assert_eq!(
        restarted_run.input["requirement_plan_binding"]["source_survey_id"],
        "survey-1"
    );
    let revision_claim = claim(&storage, "run-revise-exact", "revise-exact", 6_600).await;
    let revised_plan = storage
        .save_requirement_plan(
            &idempotency("save-revised-exact-plan"),
            &SaveRequirementPlanCommand {
                owner_user_id: "user-1".into(),
                survey_id: "survey-1".into(),
                source_run_id: revision_claim.run.run_id,
                expected_revision: plan.revision,
                markdown: "## Proposal v2\nTarget release-next instead.".into(),
            },
            6_700,
        )
        .await
        .expect("the restarted Planning Task must revise the same plan stream");
    assert_eq!(revised_plan.plan_id, plan.plan_id);
    assert_eq!(revised_plan.revision, 2);
    assert_eq!(revised_plan.source_survey_id, "survey-1");
    let revised_head = sqlx::query(
        "SELECT state, source_task_id, source_survey_id, plan_revision, version \
         FROM local_requirement_workflow_heads WHERE owner_user_id='user-1' \
           AND project_resource_id='project-1' AND source_conversation_id='project-chat'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(revised_head.get::<String, _>("state"), "pending_draft");
    assert_eq!(
        revised_head.get::<String, _>("source_task_id"),
        "task-revise-exact"
    );
    assert_eq!(
        revised_head.get::<String, _>("source_survey_id"),
        "survey-1"
    );
    assert_eq!(revised_head.get::<i64, _>("plan_revision"), 2);
    assert_eq!(revised_head.get::<i64, _>("version"), 3);
    let planning_task_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_tasks WHERE graph_id='graph-revise-exact'")
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    assert_eq!(
        planning_task_count, 1,
        "revision must reuse the Planning Task"
    );
    let mut stale = transition;
    stale.transition = RequirementWorkflowTransition::Abandoned;
    assert!(storage
        .transition_requirement_workflow(&idempotency("stale-abandon"), &stale, 7_000)
        .await
        .is_err());
}

#[tokio::test]
async fn confirming_from_a_newer_turn_does_not_reopen_the_old_coordinator() {
    let (storage, _) = fixture().await;
    let newer = start_project_turn(&storage, "project-chat", "newer", 4_500).await;
    let confirmed = storage
        .confirm_requirement_plan(&idempotency("confirm-from-newer"), &confirmation(1), 5_000)
        .await
        .unwrap();
    assert_eq!(confirmed.confirmed_at_unix_ms, Some(5_000));
    let old = storage.get_run("run-proposal").await.unwrap().unwrap();
    assert_eq!(old.status, LocalAgentRunStatus::Succeeded);
    let current = storage.get_run(&newer.run.run_id).await.unwrap().unwrap();
    assert_eq!(current.status, LocalAgentRunStatus::Queued);
}

#[tokio::test]
async fn confirming_after_a_finished_status_turn_resumes_the_original_coordinator() {
    let (storage, _) = fixture().await;
    let newer = start_project_turn(&storage, "project-chat", "status-check", 4_500).await;
    let status_claim = claim(&storage, &newer.run.run_id, "status-check", 4_600).await;
    finish(&storage, status_claim, true, "The plan is waiting for confirmation", "status-check", 4_700)
        .await;

    let confirmed = storage
        .confirm_requirement_plan(&idempotency("confirm-after-status"), &confirmation(1), 5_000)
        .await
        .unwrap();
    assert_eq!(confirmed.confirmed_at_unix_ms, Some(5_000));
    let original = storage.get_run("run-proposal").await.unwrap().unwrap();
    assert_eq!(original.status, LocalAgentRunStatus::ContinuationReady);
    assert_eq!(original.input["requirement_plan"]["plan_id"], confirmed.plan_id);
    let status_run = storage.get_run(&newer.run.run_id).await.unwrap().unwrap();
    assert_eq!(status_run.status, LocalAgentRunStatus::Succeeded);
}

#[tokio::test]
async fn exact_confirmation_from_a_new_turn_authorizes_its_execution_graph() {
    let (storage, plan) = fixture().await;
    let newer = start_project_turn(&storage, "project-chat", "confirm-exact", 4_500).await;
    let binding = newer
        .run
        .input
        .get("requirement_plan_binding")
        .cloned()
        .expect("pending draft binding");
    assert_eq!(binding["state"], "pending_draft");
    let route_arguments = json!({
        "route": "resume_plan",
        "reason": "the current user explicitly confirms the exact draft",
        "workflow": {
            "relation": "confirm_exact",
            "plan_id": binding["plan_id"],
            "revision": binding["revision"],
            "markdown_sha256": binding["markdown_sha256"],
            "binding_version": binding["binding_version"],
            "current_user_quote": "confirm-exact"
        }
    });
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id,run_id,batch_id,call_id,tool_name,execution_route,arguments_json,\
         side_effecting,requires_approval,approval_status,status,result_json,error_text,\
         version,created_at_unix_ms,updated_at_unix_ms) \
         VALUES('route-confirm-exact',?,'batch-confirm-exact','call-confirm-exact',?,'shared',?,\
         0,0,'not_required','succeeded','{\"workflow_relation\":\"confirm_exact\"}',NULL,2,4600,4600)",
    )
    .bind(&newer.run.run_id)
    .bind(chatos_local_agent_protocol::LOCAL_AGENT_DECIDE_TASK_ROUTE_TOOL_NAME)
    .bind(route_arguments.to_string())
    .execute(&storage.pool)
    .await
    .unwrap();

    let stale_confirmation = ConfirmRequirementPlanCommand {
        owner_user_id: "user-1".into(),
        survey_id: "survey-1".into(),
        expected_revision: plan.revision,
        expected_markdown_sha256: binding["markdown_sha256"].as_str().map(str::to_string),
        expected_binding_version: binding["binding_version"]
            .as_u64()
            .map(|version| version + 1),
    };
    assert!(storage
        .confirm_requirement_plan(
            &idempotency("stale-confirm-exact-from-newer"),
            &stale_confirmation,
            4_900,
        )
        .await
        .is_err());
    let confirmed = storage
        .confirm_requirement_plan(
            &idempotency("confirm-exact-from-newer"),
            &ConfirmRequirementPlanCommand {
                owner_user_id: "user-1".into(),
                survey_id: "survey-1".into(),
                expected_revision: plan.revision,
                expected_markdown_sha256: binding["markdown_sha256"].as_str().map(str::to_string),
                expected_binding_version: binding["binding_version"].as_u64(),
            },
            5_000,
        )
        .await
        .unwrap();
    assert_eq!(confirmed.confirmed_at_unix_ms, Some(5_000));

    let created = storage
        .create_task_graph(
            &idempotency("execute-confirmed-from-newer"),
            &graph(&newer.turn.turn_id, "execute-confirmed-from-newer"),
            5_100,
        )
        .await
        .expect("the exact confirming Turn must be allowed to execute the confirmed draft");
    assert_eq!(
        created.tasks[0].input["requirement_plan"]["snapshot"]["plan_id"],
        plan.plan_id
    );
    let state: String = sqlx::query_scalar(
        "SELECT state FROM local_requirement_workflow_heads \
         WHERE owner_user_id='user-1' AND project_resource_id='project-1' \
           AND source_conversation_id='project-chat'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(state, "consumed");
}

#[tokio::test]
async fn exact_abandonment_prevents_the_old_draft_from_becoming_authority() {
    let (storage, plan) = fixture().await;
    let head = sqlx::query(
        "SELECT markdown_sha256, version FROM local_requirement_workflow_heads \
         WHERE owner_user_id='user-1' AND project_resource_id='project-1' \
           AND source_conversation_id='project-chat'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    storage
        .transition_requirement_workflow(
            &idempotency("abandon-exact"),
            &TransitionRequirementWorkflowCommand {
                owner_user_id: "user-1".into(),
                project_resource_id: "project-1".into(),
                source_conversation_id: "project-chat".into(),
                plan_id: plan.plan_id.clone(),
                expected_revision: plan.revision,
                expected_markdown_sha256: head.get("markdown_sha256"),
                expected_binding_version: head.get::<i64, _>("version") as u64,
                transition: RequirementWorkflowTransition::Abandoned,
                revision_instruction: None,
            },
            5_000,
        )
        .await
        .unwrap();
    let newer = start_project_turn(&storage, "project-chat", "after-abandon", 5_100).await;
    assert!(newer.run.input.get("requirement_plan").is_none());
    assert_eq!(
        newer.run.input["requirement_plan_binding"]["state"],
        "abandoned"
    );
    let lifecycle: String = sqlx::query_scalar(
        "SELECT lifecycle_status FROM local_requirement_plans \
         WHERE owner_user_id='user-1' AND plan_id=? AND revision=1",
    )
    .bind(&plan.plan_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(lifecycle, "abandoned");
}

#[tokio::test]
async fn unrelated_request_supersedes_the_draft_and_starts_one_new_planning_workflow() {
    let (storage, plan) = fixture().await;
    activate_plan_first_policy(&storage).await;
    let newer = start_project_turn(&storage, "project-chat", "unrelated-request", 4_500).await;
    let binding = newer.run.input["requirement_plan_binding"].clone();
    let route_arguments = json!({
        "route": "durable_task",
        "reason": "the current request is unrelated to the pending draft",
        "workflow": {
            "relation": "unrelated",
            "plan_id": binding["plan_id"],
            "revision": binding["revision"],
            "markdown_sha256": binding["markdown_sha256"],
            "binding_version": binding["binding_version"],
            "current_user_quote": "unrelated-request"
        }
    });
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id,run_id,batch_id,call_id,tool_name,execution_route,arguments_json,\
         side_effecting,requires_approval,approval_status,status,result_json,error_text,\
         version,created_at_unix_ms,updated_at_unix_ms) \
         VALUES('route-unrelated',?,'batch-unrelated','call-unrelated',?,'shared',?,\
         0,0,'not_required','succeeded','{\"recorded\":true}',NULL,2,4600,4600)",
    )
    .bind(&newer.run.run_id)
    .bind(chatos_local_agent_protocol::LOCAL_AGENT_DECIDE_TASK_ROUTE_TOOL_NAME)
    .bind(route_arguments.to_string())
    .execute(&storage.pool)
    .await
    .unwrap();
    storage
        .transition_requirement_workflow(
            &idempotency("supersede-unrelated"),
            &TransitionRequirementWorkflowCommand {
                owner_user_id: "user-1".into(),
                project_resource_id: "project-1".into(),
                source_conversation_id: "project-chat".into(),
                plan_id: plan.plan_id.clone(),
                expected_revision: plan.revision,
                expected_markdown_sha256: binding["markdown_sha256"].as_str().unwrap().into(),
                expected_binding_version: binding["binding_version"].as_u64().unwrap(),
                transition: RequirementWorkflowTransition::Superseded,
                revision_instruction: None,
            },
            4_700,
        )
        .await
        .unwrap();
    let mut planning = graph(&newer.turn.turn_id, "unrelated-planning");
    planning.tasks[0]
        .input
        .as_object_mut()
        .unwrap()
        .remove("requirement_plan");
    planning.tasks[0].input["task_kind"] = json!("planning");
    planning.tasks[0].input["tool_options"] = json!({
        "requires_execution": true,
        "enabled_builtin_kinds": [
            "CodeMaintainerRead",
            "AskUser",
            "RequirementSurveyRead",
            "RequirementSurveyWrite"
        ]
    });
    let created = storage
        .create_task_graph(&idempotency("unrelated-planning"), &planning, 4_800)
        .await
        .unwrap();
    assert_eq!(created.tasks.len(), 1);
    let head = sqlx::query(
        "SELECT state, plan_id, source_task_id FROM local_requirement_workflow_heads \
         WHERE owner_user_id='user-1' AND project_resource_id='project-1' \
           AND source_conversation_id='project-chat'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(head.get::<String, _>("state"), "planning");
    assert_eq!(head.get::<Option<String>, _>("plan_id"), None);
    assert_eq!(
        head.get::<String, _>("source_task_id"),
        "task-unrelated-planning"
    );
    let old_lifecycle: String = sqlx::query_scalar(
        "SELECT lifecycle_status FROM local_requirement_plans \
         WHERE owner_user_id='user-1' AND plan_id=? AND revision=1",
    )
    .bind(&plan.plan_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(old_lifecycle, "superseded");
}

#[tokio::test]
async fn confirming_a_plan_only_task_does_not_reopen_the_coordinator() {
    let (storage, _) = fixture().await;
    sqlx::query(
        "INSERT INTO local_task_graphs(graph_id,owner_user_id,source_entity_type,source_entity_id,created_at_unix_ms) \
         VALUES('graph-plan-only','user-1','conversation_turn','turn-proposal',4500)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_tasks(task_id,graph_id,title,profile_key,model_config_ref,model_config_revision,\
         capability_policy_revision,input_json,max_iterations,status,active_run_id,version,created_at_unix_ms,updated_at_unix_ms) \
         VALUES('task-plan-only','graph-plan-only','Plan only','task_execution','model-1','revision-1',\
         'policy-1','{\"task_kind\":\"planning\",\"after_plan_confirmation\":\"deliver_plan\"}',8,\
         'succeeded','run-proposal',1,4500,4500)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE local_agent_runs SET owner_entity_type='task', owner_entity_id='task-plan-only' \
         WHERE run_id='run-proposal'",
    )
    .execute(&storage.pool)
    .await
    .unwrap();

    let confirmed = storage
        .confirm_requirement_plan(&idempotency("confirm-plan-only"), &confirmation(1), 5_000)
        .await
        .unwrap();
    assert_eq!(confirmed.confirmed_at_unix_ms, Some(5_000));
    let coordinator = storage.get_run("run-proposal").await.unwrap().unwrap();
    assert_eq!(coordinator.status, LocalAgentRunStatus::Succeeded);
    let dispatch_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_agent_events WHERE event_type='requirement_plan_dispatch_scheduled'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(dispatch_count, 0);
}

#[tokio::test]
async fn unconfirmed_plan_rejects_graph_atomically_and_confirmed_body_is_program_frozen() {
    let (storage, plan) = fixture().await;
    assert!(storage
        .create_task_graph(
            &idempotency("blocked-graph"),
            &graph("turn-proposal", "blocked"),
            6_000
        )
        .await
        .is_err());
    let graph_count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM local_task_graphs")
        .fetch_one(&storage.pool)
        .await
        .unwrap();
    assert_eq!(graph_count, 0);
    storage
        .confirm_requirement_plan(&idempotency("confirm-1"), &confirmation(1), 8_000)
        .await
        .unwrap();
    let resumed = storage.get_run("run-proposal").await.unwrap().unwrap();
    assert_eq!(
        resumed.input["requirement_plan"]["confirmed_at_unix_ms"],
        8_000
    );
    let resumed_claim = claim(&storage, "run-proposal", "dispatch", 9_000).await;
    let created = storage
        .create_task_graph(
            &idempotency("valid-graph"),
            &graph("turn-proposal", "valid"),
            10_000,
        )
        .await
        .unwrap();
    assert_eq!(
        created.tasks[0].input["requirement_plan"]["snapshot"]["revision"],
        1
    );
    assert_eq!(
        created.tasks[0].input["requirement_plan"]["snapshot"]["markdown"],
        plan.markdown
    );
    assert_eq!(
        created.tasks[0].input["requirement_plan"]["snapshot"]["confirmed_at_unix_ms"],
        8_000
    );
    assert_eq!(
        created.tasks[0].input["requirement_plan"]["markdown_sha256"]
            .as_str()
            .unwrap()
            .len(),
        64
    );
    assert!(
        created.tasks[0].input["requirement_plan"]["task_scope"]["prompt"]
            .as_str()
            .unwrap()
            .contains("fictional")
    );
    assert_eq!(
        created.tasks[0].input["requirement_plan"]["task_scope"]["expected_outputs"],
        json!(["a checklist"])
    );
    let replay = storage
        .create_task_graph(
            &idempotency("valid-graph"),
            &graph("turn-proposal", "valid"),
            11_000,
        )
        .await
        .unwrap();
    assert_eq!(replay, created);

    finish(
        &storage,
        resumed_claim,
        true,
        "Task arranged",
        "dispatch",
        13_000,
    )
    .await;
    // The previous work has finished before the user makes the new request.
    sqlx::query("UPDATE local_tasks SET status = 'succeeded' WHERE graph_id = ?")
        .bind(&created.graph_id)
        .execute(&storage.pool)
        .await
        .unwrap();

    let unrelated = start_project_turn(&storage, "project-chat", "unrelated", 14_000).await;
    assert!(unrelated.run.input.get("requirement_plan").is_none());
    assert_eq!(
        unrelated.run.input["requirement_plan_binding"]["plan_id"],
        plan.plan_id
    );
    assert_eq!(
        unrelated.run.input["requirement_plan_binding"]["state"],
        "consumed"
    );
    let mut second = graph(&unrelated.turn.turn_id, "second-bound");
    let mut connection = storage.pool.acquire().await.unwrap();
    let error =
        crate::requirement_plan_store::freeze_for_graph(&mut connection, &mut second, 15_000)
            .await
            .expect_err("consumed plan must not authorize unrelated work");
    assert!(error.to_string().contains("already consumed"));
    drop(connection);

    record_independent_execution_route(&storage, &unrelated.run.run_id).await;
    let mut direct = graph(&unrelated.turn.turn_id, "direct-execution");
    direct.tasks[0].input.as_object_mut().unwrap().remove("requirement_plan");
    let created = storage
        .create_task_graph(&idempotency("direct-execution"), &direct, 15_200)
        .await
        .unwrap();
    assert!(created.tasks[0].input.get("requirement_plan").is_none());

    let binding_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_plan_execution_bindings WHERE plan_id = ?")
            .bind(&plan.plan_id)
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    assert_eq!(binding_count, 1);
}

async fn record_independent_execution_route(storage: &SqliteClientStorage, run_id: &str) {
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id,run_id,batch_id,call_id,tool_name,execution_route,arguments_json,\
         side_effecting,requires_approval,approval_status,status,result_json,error_text,\
         version,created_at_unix_ms,updated_at_unix_ms) \
         VALUES('route-direct-execution',?,'batch-route','call-route',?,'shared',?,\
         0,0,'not_required','succeeded','{}',NULL,2,15100,15100)",
    )
    .bind(run_id)
    .bind(chatos_local_agent_protocol::LOCAL_AGENT_DECIDE_TASK_ROUTE_TOOL_NAME)
    .bind(json!({
        "route": "durable_execution",
        "reason": "The user requested a separate execution Task"
    }).to_string())
    .execute(&storage.pool)
    .await
    .unwrap();
}

#[tokio::test]
async fn a_new_turn_binds_the_pending_draft_without_inheriting_execution_authority() {
    let (storage, plan) = fixture().await;

    let next = start_project_turn(&storage, "project-chat", "review-draft", 5_000).await;

    assert!(next.run.input.get("requirement_plan").is_none());
    assert_eq!(
        next.run.input["requirement_plan_binding"]["plan_id"],
        plan.plan_id
    );
    assert_eq!(
        next.run.input["requirement_plan_binding"]["revision"],
        plan.revision
    );
    assert_eq!(
        next.run.input["requirement_plan_binding"]["source_survey_id"],
        plan.source_survey_id
    );
    assert_eq!(
        next.run.input["requirement_plan_binding"]["state"],
        "pending_draft"
    );
    assert_eq!(
        next.run.input["requirement_plan_binding"]["context_authority"],
        "host_workflow_state_non_authorizing_candidate"
    );
}

#[tokio::test]
async fn independent_execution_preserves_the_unconfirmed_draft() {
    let (storage, plan) = fixture().await;
    let next = start_project_turn(&storage, "project-chat", "independent", 5_000).await;
    record_independent_execution_route(&storage, &next.run.run_id).await;
    let mut direct = graph(&next.turn.turn_id, "independent");
    direct.tasks[0].input.as_object_mut().unwrap().remove("requirement_plan");
    let created = storage
        .create_task_graph(&idempotency("independent"), &direct, 15_200)
        .await
        .unwrap();

    assert!(created.tasks[0].input.get("requirement_plan").is_none());
    let stored = storage
        .get_requirement_plan("user-1", &plan.source_survey_id, None)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(stored, plan);
    let state: String = sqlx::query_scalar(
        "SELECT state FROM local_requirement_workflow_heads WHERE plan_id = ?",
    )
    .bind(&plan.plan_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(state, "pending_draft");
}

#[tokio::test]
async fn prior_workflow_task_callback_is_compiled_into_the_next_task_context() {
    let (storage, _) = fixture().await;
    sqlx::query(
        "INSERT INTO local_task_graphs(\
         graph_id,owner_user_id,source_entity_type,source_entity_id,created_at_unix_ms) \
         VALUES('graph-planning-evidence','user-1','conversation_turn','turn-proposal',4100)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_agent_runs(\
         run_id,owner_user_id,owner_entity_type,owner_entity_id,profile_key,model_config_ref,\
         model_config_revision,capability_policy_revision,input_json,status,iteration,\
         max_iterations,version,terminal_outcome_json,created_at_unix_ms,updated_at_unix_ms) \
         VALUES('run-planning-evidence','user-1','task','task-planning-evidence',\
         'task_execution','model-1','revision-1','policy-1',\
         '{\"task_kind\":\"planning\"}','succeeded',1,8,1,?,4200,4300)",
    )
    .bind(
        json!({
            "content": "已核实 Git 状态：staged 0、tracked unstaged 0、untracked 7；目标分支为 1.0.5。",
            "task_acceptance": {
                "result_status": "succeeded",
                "status": "succeeded"
            }
        })
        .to_string(),
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_tasks(\
         task_id,graph_id,title,profile_key,model_config_ref,model_config_revision,\
         capability_policy_revision,input_json,max_iterations,status,active_run_id,version,\
         created_at_unix_ms,updated_at_unix_ms) VALUES(\
         'task-planning-evidence','graph-planning-evidence','核实 Git 状态','task_execution',\
         'model-1','revision-1','policy-1',?,8,'succeeded','run-planning-evidence',1,4200,4300)",
    )
    .bind(
        json!({
            "task_kind": "planning",
            "objective": "核实 Git 状态并生成执行方案",
            "acceptance_report_version": 1,
            "acceptance_criteria": ["核实 staged、unstaged、untracked 和目标分支"]
        })
        .to_string(),
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE local_requirement_workflow_heads SET source_task_id='task-planning-evidence' \
         WHERE owner_user_id='user-1' AND project_resource_id='project-1' \
           AND source_conversation_id='project-chat'",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    let mut connection = storage.pool.acquire().await.unwrap();
    let binding = crate::requirement_plan_store::latest_workflow_binding_for_scope(
        &mut connection,
        "user-1",
        "project-1",
        "project-chat",
    )
    .await
    .unwrap()
    .unwrap();
    drop(connection);
    assert!(binding["verified_task_evidence"]["result_summary"]
        .as_str()
        .unwrap()
        .contains("untracked 7"));
    storage
        .confirm_requirement_plan(
            &idempotency("confirm-with-evidence"),
            &confirmation(1),
            5_000,
        )
        .await
        .unwrap();
    let _resumed = claim(&storage, "run-proposal", "evidence-dispatch", 5_500).await;
    let mut command = graph("turn-proposal", "evidence-bound");
    command.tasks[0].input = json!({
        "prompt": "执行已确认方案。",
        "objective": "执行已确认方案",
        "context_summary": "当前用户已确认精确方案 revision 1。",
        "expected_outputs": ["完成执行"],
        "acceptance_criteria": ["按确认方案执行"]
    });

    let created = storage
        .create_task_graph(
            &idempotency("graph-with-workflow-evidence"),
            &command,
            6_000,
        )
        .await
        .unwrap();
    let input = &created.tasks[0].input;
    let summary = input["context_summary"].as_str().unwrap();
    assert!(summary.contains("Host 已核实的前序工作流证据"));
    assert!(summary.contains("staged 0、tracked unstaged 0、untracked 7"));
    assert!(summary.contains("目标分支为 1.0.5"));
    assert_eq!(
        input["workflow_evidence"][0]["source_task_id"],
        "task-planning-evidence"
    );
    assert_eq!(
        input["workflow_evidence"][0]["context_authority"],
        "host_verified_task_evidence"
    );
    assert_eq!(
        input["context_provenance"][0]["source_run_id"],
        "run-planning-evidence"
    );
    assert!(input["prompt"]
        .as_str()
        .unwrap()
        .contains("staged 0、tracked unstaged 0、untracked 7"));
}

#[tokio::test]
async fn current_survey_binding_fences_an_inherited_confirmed_plan() {
    let (storage, old_plan) = fixture().await;
    storage
        .confirm_requirement_plan(&idempotency("confirm-old"), &confirmation(1), 5_000)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
         owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,\
         source_task_id,title,questions_json,answers_json,status,version,created_at_unix_ms,\
         updated_at_unix_ms,resolved_at_unix_ms) VALUES(\
         'user-1','survey-current','project-1','project-chat','run-proposal',NULL,\
         'Current proposal','[]','{}','resolved',2,6000,6000,6000)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_plans(\
         owner_user_id,plan_id,revision,project_resource_id,source_conversation_id,\
         source_survey_id,source_run_id,title,markdown,created_at_unix_ms,confirmed_at_unix_ms,\
         consumed_at_unix_ms,workflow_id,lifecycle_status,markdown_sha256) VALUES(\
         'user-1','requirement-plan:survey-current',1,'project-1','project-chat',\
         'survey-current','run-proposal','Current proposal','## Current draft',6100,NULL,NULL,\
         'requirement-plan:survey-current','draft',NULL)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_plan_evidence(\
         owner_user_id,survey_id,plan_id,workflow_id,created_at_unix_ms) VALUES(\
         'user-1','survey-current','requirement-plan:survey-current',\
         'requirement-plan:survey-current',6100)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE local_agent_runs SET input_json = json_set(input_json,\
         '$.requirement_plan_binding',json_object('source_survey_id','survey-current'))\
         WHERE run_id='run-proposal'",
    )
    .execute(&storage.pool)
    .await
    .unwrap();

    let error = storage
        .create_task_graph(
            &idempotency("must-use-current-plan"),
            &graph("turn-proposal", "must-use-current-plan"),
            7_000,
        )
        .await
        .expect_err("an inherited confirmation must not bypass the current draft");
    assert!(error.to_string().contains("not confirmed"));
    let bindings: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_plan_execution_bindings WHERE plan_id = ?")
            .bind(old_plan.plan_id)
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    assert_eq!(bindings, 0);
}

#[tokio::test]
async fn a_newer_draft_fences_an_older_confirmed_binding() {
    let (storage, confirmed_source) = fixture().await;
    storage
        .confirm_requirement_plan(&idempotency("confirm-bound"), &confirmation(1), 8_000)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
        owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,\
        source_task_id,title,questions_json,answers_json,status,version,created_at_unix_ms,\
        updated_at_unix_ms,resolved_at_unix_ms) VALUES(\
        'user-1','survey-newer','project-1','project-chat','run-proposal',NULL,\
        'newer evidence','[]','{}','resolved',2,8500,8500,8500)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_plans(\
        owner_user_id,plan_id,revision,project_resource_id,source_conversation_id,\
        source_survey_id,source_run_id,title,markdown,created_at_unix_ms,confirmed_at_unix_ms,\
        consumed_at_unix_ms,workflow_id,lifecycle_status,markdown_sha256) VALUES(\
        'user-1','requirement-plan:newer',1,'project-1','project-chat','survey-newer',\
        'run-proposal','newer draft','do not execute this draft',9000,NULL,NULL,\
        'run-proposal','draft','unused')",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_plan_evidence(\
        owner_user_id,survey_id,plan_id,workflow_id,created_at_unix_ms) VALUES(\
        'user-1','survey-newer','requirement-plan:newer','run-proposal',9000)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE local_requirement_workflow_heads SET \
         workflow_id='run-proposal', plan_id='requirement-plan:newer', plan_revision=1, \
         markdown_sha256='unused', source_survey_id='survey-newer', \
         source_run_id='run-proposal', state='pending_draft', version=version+1, \
         updated_at_unix_ms=9000 \
         WHERE owner_user_id='user-1' AND project_resource_id='project-1' \
           AND source_conversation_id='project-chat'",
    )
    .execute(&storage.pool)
    .await
    .unwrap();

    let error = storage
        .create_task_graph(
            &idempotency("graph-with-newer-draft"),
            &graph("turn-proposal", "bound"),
            10_000,
        )
        .await
        .expect_err("new draft must fence the older confirmation");
    assert!(error.to_string().contains("workflow head changed"));
    let old_consumed: Option<i64> = sqlx::query_scalar(
        "SELECT consumed_at_unix_ms FROM local_requirement_plans \
         WHERE owner_user_id='user-1' AND plan_id=? AND revision=1",
    )
    .bind(confirmed_source.plan_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(old_consumed, None);
}

#[tokio::test]
async fn multiple_surveys_from_one_planning_run_share_one_plan_stream() {
    let (storage, original) = fixture().await;
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
        owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,\
        source_task_id,title,questions_json,answers_json,status,version,created_at_unix_ms,\
        updated_at_unix_ms,resolved_at_unix_ms) VALUES(\
        'user-1','survey-evidence-2','project-1','project-chat','run-proposal',NULL,\
        'second evidence','[]','{}','resolved',2,3500,3500,3500)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    let run = storage.get_run("run-proposal").await.unwrap().unwrap();
    let mut connection = storage.pool.acquire().await.unwrap();
    crate::requirement_plan_store::capture_source_reply(&mut connection, &run, 4_500)
        .await
        .unwrap();
    drop(connection);

    let evidence_plan = storage
        .get_requirement_plan("user-1", "survey-evidence-2", None)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(evidence_plan.plan_id, original.plan_id);
    let count: i64 = sqlx::query_scalar(
        "SELECT COUNT(DISTINCT plan_id) FROM local_requirement_plans WHERE source_run_id = 'run-proposal'",
    )
    .fetch_one(&storage.pool).await.unwrap();
    assert_eq!(count, 1);
}

#[tokio::test]
async fn explicit_save_from_sibling_survey_revises_the_canonical_plan() {
    let (storage, original) = fixture().await;
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
        owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,\
        source_task_id,title,questions_json,answers_json,status,version,created_at_unix_ms,\
        updated_at_unix_ms,resolved_at_unix_ms) VALUES(\
        'user-1','survey-sibling','project-1','project-chat','run-proposal',NULL,\
        'sibling evidence','[]','{}','resolved',2,4500,4500,4500)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    let revise = start_project_turn(&storage, "project-chat", "sibling-revise", 5_000).await;
    let _claim = claim(&storage, &revise.run.run_id, "sibling-revise", 5_500).await;
    let revised = storage
        .save_requirement_plan(
            &idempotency("save-sibling-revision"),
            &SaveRequirementPlanCommand {
                owner_user_id: "user-1".into(),
                survey_id: "survey-sibling".into(),
                source_run_id: revise.run.run_id,
                expected_revision: 1,
                markdown: "## Canonical revision 2\nUse all survey evidence.".into(),
            },
            6_000,
        )
        .await
        .unwrap();
    assert_eq!(revised.plan_id, original.plan_id);
    assert_eq!(revised.revision, 2);
    assert_eq!(
        storage
            .get_requirement_plan("user-1", "survey-1", None)
            .await
            .unwrap()
            .unwrap()
            .revision,
        2
    );
}

#[tokio::test]
async fn revision_change_requires_new_confirmation_and_old_task_retries_keep_v1() {
    let (storage, original) = fixture().await;
    storage
        .confirm_requirement_plan(&idempotency("confirm-1"), &confirmation(1), 5_000)
        .await
        .unwrap();
    let dispatch_claim = claim(&storage, "run-proposal", "dispatch-v1", 6_000).await;
    let created = storage
        .create_task_graph(
            &idempotency("graph-v1"),
            &graph("turn-proposal", "v1"),
            7_000,
        )
        .await
        .unwrap();
    finish(
        &storage,
        dispatch_claim,
        true,
        "Task arranged",
        "dispatch-v1",
        9_000,
    )
    .await;
    let task_run = storage
        .start_next_task_run_for_graph(
            "user-1",
            &created.graph_id,
            "run-task-v1",
            "task-start-v1",
            10_000,
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        task_run.input["requirement_plan"]["snapshot"]["markdown"],
        original.markdown
    );
    finish(
        &storage,
        claim(&storage, &task_run.run_id, "task-fail", 11_000).await,
        false,
        "simulated review failure",
        "task-fail",
        12_000,
    )
    .await;
    let revise = start_project_turn(&storage, "project-chat", "revise", 13_000).await;
    let revise_claim = claim(&storage, &revise.run.run_id, "revise", 14_000).await;
    let save = SaveRequirementPlanCommand {
        owner_user_id: "user-1".into(),
        survey_id: "survey-1".into(),
        source_run_id: revise.run.run_id.clone(),
        expected_revision: 1,
        markdown: "## Proposal v2\nFictional reconciliation checks. Still no real bookkeeping."
            .into(),
    };
    let v2 = storage
        .save_requirement_plan(&idempotency("save-2"), &save, 15_000)
        .await
        .unwrap();
    assert_eq!(v2.revision, 2);
    assert!(v2.confirmed_at_unix_ms.is_none());
    assert_eq!(
        storage
            .save_requirement_plan(&idempotency("save-2"), &save, 16_000)
            .await
            .unwrap(),
        v2
    );
    assert!(storage
        .confirm_requirement_plan(
            &idempotency("confirm-before-complete"),
            &confirmation(2),
            16_000
        )
        .await
        .is_err());
    assert!(storage
        .save_requirement_plan(&idempotency("stale-save"), &save, 16_000)
        .await
        .is_err());
    finish(
        &storage,
        revise_claim,
        true,
        &save.markdown,
        "revise",
        17_000,
    )
    .await;
    assert!(storage
        .confirm_requirement_plan(&idempotency("confirm-old"), &confirmation(1), 18_000)
        .await
        .is_err());
    storage
        .confirm_requirement_plan(&idempotency("confirm-2"), &confirmation(2), 19_000)
        .await
        .unwrap();
    assert!(storage
        .create_task_graph(
            &idempotency("stale-main-v1"),
            &graph("turn-proposal", "stale"),
            20_000
        )
        .await
        .is_err());
    let current = storage.get_run(&revise.run.run_id).await.unwrap().unwrap();
    assert_eq!(current.status, LocalAgentRunStatus::ContinuationReady);
    assert_eq!(current.input["requirement_plan"]["revision"], 2);
    let new = storage
        .create_task_graph(
            &idempotency("graph-v2"),
            &graph(&revise.turn.turn_id, "v2"),
            22_000,
        )
        .await
        .unwrap();
    assert_eq!(
        new.tasks[0].input["requirement_plan"]["snapshot"]["revision"],
        2
    );
    let old = storage
        .get_task_graph("user-1", &created.graph_id)
        .await
        .unwrap()
        .unwrap();
    let retried = storage
        .retry_task(
            &idempotency("retry-v1"),
            "user-1",
            &old.tasks[0].task_id,
            old.tasks[0].version,
            Some("review again"),
            23_000,
        )
        .await
        .unwrap();
    assert_eq!(
        retried.tasks[0].input["requirement_plan"]["snapshot"]["revision"],
        1
    );
    let retry_run = storage
        .start_next_task_run_for_graph(
            "user-1",
            &created.graph_id,
            "run-retry-v1",
            "retry-start-v1",
            24_000,
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        retry_run.input["requirement_plan"]["snapshot"]["markdown"],
        original.markdown
    );
    assert_eq!(
        retry_run.input["retry_instructions"],
        json!(["review again"])
    );
}

#[tokio::test]
async fn project_isolation_unbound_snapshots_and_bound_input_limit_are_enforced() {
    let (storage, _) = fixture().await;
    storage
        .confirm_requirement_plan(&idempotency("confirm-size-plan"), &confirmation(1), 4_500)
        .await
        .unwrap();
    let mut other = conversation("other-project-chat");
    other.resource = Some(LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Project,
        resource_id: "project-2".into(),
    });
    storage
        .create_conversation(&idempotency("create-other"), &other, 5_000)
        .await
        .unwrap();
    let started = start_project_turn(&storage, "other-project-chat", "other", 6_000).await;
    assert!(started.run.input.get("requirement_plan").is_none());
    assert!(storage
        .create_task_graph(
            &idempotency("forged-other"),
            &graph(&started.turn.turn_id, "other"),
            7_000
        )
        .await
        .is_err());
    let mut plain = graph(&started.turn.turn_id, "plain");
    plain.tasks[0]
        .input
        .as_object_mut()
        .unwrap()
        .remove("requirement_plan");
    assert!(storage
        .create_task_graph(&idempotency("plain-other"), &plain, 7_001)
        .await
        .is_ok());
    let mut unbound = graph("not-a-turn", "unbound");
    unbound.source_entity_type = "task".into();
    assert!(storage
        .create_task_graph(&idempotency("unbound-plan"), &unbound, 7_002)
        .await
        .is_err());
    let current = storage
        .get_conversation("user-1", "project-chat")
        .await
        .unwrap()
        .unwrap();
    let turn = turn("project-chat", current.conversation.version, "oversized");
    let mut record = run(&turn, 8_000);
    record.input = json!({"message": "x".repeat(chatos_local_agent_protocol::LOCAL_AGENT_MAX_INPUT_BYTES - 128)});
    assert!(
        serde_json::to_vec(&record.input).unwrap().len()
            < chatos_local_agent_protocol::LOCAL_AGENT_MAX_INPUT_BYTES
    );
    assert!(storage
        .start_conversation_turn(
            &idempotency("oversized-start"),
            &turn,
            &record,
            "oversized-event",
            8_000
        )
        .await
        .is_err());
    assert!(storage
        .get_run_for_owner("user-1", &record.run_id)
        .await
        .unwrap()
        .is_none());
    assert_eq!(
        storage
            .get_conversation("user-1", "project-chat")
            .await
            .unwrap()
            .unwrap()
            .conversation
            .version,
        current.conversation.version
    );
}
