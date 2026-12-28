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

#[path = "requirement_plan_tests/inbox.rs"]
mod inbox;

async fn start_project_turn(
    storage: &PostgresClientStorage,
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
    storage: &PostgresClientStorage,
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
    storage: &PostgresClientStorage,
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

async fn fixture() -> (PostgresClientStorage, LocalRequirementPlan) {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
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
        VALUES('user-1','survey-1','project-1','project-chat',$1,NULL,'Fictional finance proposal','[]','{}','resolved',2,2000,3000,3000)")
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
    assert!(storage
        .get_requirement_plan("user-1", "survey-1", None)
        .await
        .unwrap()
        .is_none());
    let plan = storage
        .save_requirement_plan(
            &idempotency("publish-fixture-proposal"),
            &SaveRequirementPlanCommand {
                owner_user_id: "user-1".into(),
                survey_id: "survey-1".into(),
                source_run_id: started.run.run_id,
                expected_revision: 0,
                markdown: "## Proposal v1\nFictional vouchers only. No real bookkeeping.".into(),
            },
            4_100,
        )
        .await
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
async fn removing_a_plan_review_keeps_its_plan_and_frees_a_slot_in_the_list() {
    let (storage, plan) = fixture().await;
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
         owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,\
         title,questions_json,answers_json,status,version,created_at_unix_ms,updated_at_unix_ms) \
         SELECT owner_user_id,'older-survey',project_resource_id,source_conversation_id,source_run_id,\
         'Older review','[]','{}','resolved',1,1000,1000 FROM local_requirement_surveys \
         WHERE owner_user_id = 'user-1' AND survey_id = 'survey-1'",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    storage
        .remove_requirement_survey(
            &idempotency("remove-plan-review"),
            "user-1",
            "survey-1",
            5_000,
            "plan-review-removed",
        )
        .await
        .unwrap();

    let listed = storage
        .list_requirement_surveys("user-1", Some("project-1"), None, None, false, 1)
        .await
        .unwrap();
    assert_eq!(listed[0].survey_id, "older-survey");
    assert_eq!(
        storage
            .get_requirement_plan("user-1", "survey-1", None)
            .await
            .unwrap(),
        Some(plan)
    );
    assert!(storage
        .confirm_requirement_plan(
            &idempotency("confirm-removed-plan"),
            &confirmation(1),
            6_000
        )
        .await
        .is_ok());
}

async fn waiting_review() -> (PostgresClientStorage, LocalRequirementPlan) {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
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
         'user-1','survey-plan-tool','project-1','plan-tool-chat',$1,NULL,\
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
         WHERE run_id = $1 AND event_type = 'requirement_plan_waiting'",
    )
    .bind(&started.run.run_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(waiting_events, 1);
    let visible_status: String = sqlx::query_scalar(
        "SELECT payload_field(content_json, '$.status') \
         FROM local_conversation_messages WHERE message_id = 'survey-status:survey-plan-tool'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(visible_status, "plan_waiting");
    (storage, plan)
}

#[tokio::test]
async fn committed_plan_tool_waits_for_confirmation_and_confirmation_resumes_the_same_run() {
    let (storage, plan) = waiting_review().await;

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
        "SELECT payload_field(content_json, '$.status') \
         FROM local_conversation_messages WHERE message_id = 'survey-status:survey-plan-tool'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(confirmed_status, "plan_confirmed");
    let resumed = storage.get_run(&plan.source_run_id).await.unwrap().unwrap();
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
                "expected_outputs": ["a checklist"], "acceptance_criteria": ["no real accounting operations"]}),
            max_iterations: 8,
        }],
        dependencies: vec![],
    }
}

fn plan_graph(turn_id: &str, suffix: &str, plan: &LocalRequirementPlan) -> CreateTaskGraphCommand {
    let mut graph = graph(turn_id, suffix);
    graph.tasks[0].input["confirmed_plan_ref"] = json!({
        "plan_id": plan.plan_id,
        "revision": plan.revision,
    });
    graph
}

async fn activate_plan_first_policy(storage: &PostgresClientStorage) {
    sqlx::query(
        "INSERT INTO local_plugin_hook_bundles(owner_user_id,bundle_id,spec_json,created_at_unix_ms) \
         VALUES('user-1','workflow-policy-bundle',$1,1)",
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
async fn project_isolation_unbound_snapshots_and_bound_input_limit_are_enforced() {
    let (storage, plan) = fixture().await;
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
    assert!(started
        .run
        .input
        .get("recent_confirmed_plan_refs")
        .is_none());
    let error = storage
        .create_task_graph(
            &idempotency("reference-other-project-plan"),
            &plan_graph(&started.turn.turn_id, "cross-project", &plan),
            6_100,
        )
        .await
        .unwrap_err();
    assert!(error
        .to_string()
        .contains("unavailable in the source conversation or project"));
    let mut forged = graph(&started.turn.turn_id, "other");
    forged.tasks[0].input["requirement_plan"] = json!({"snapshot":{"markdown":"forged"}});
    assert!(storage
        .create_task_graph(&idempotency("forged-other"), &forged, 7_000)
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
    unbound.tasks[0].input["requirement_plan"] = json!({"snapshot":{"markdown":"forged"}});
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

#[path = "requirement_plan_tests/binding.rs"]
mod binding;
#[path = "requirement_plan_tests/confirmation.rs"]
mod confirmation;
#[path = "requirement_plan_tests/publication.rs"]
mod publication;
#[path = "requirement_plan_tests/revisions.rs"]
mod revisions;
