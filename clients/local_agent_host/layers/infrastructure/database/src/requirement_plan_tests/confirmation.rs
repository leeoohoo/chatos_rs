// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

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
    finish(
        &storage,
        status_claim,
        true,
        "The plan is waiting for confirmation",
        "status-check",
        4_700,
    )
    .await;

    let confirmed = storage
        .confirm_requirement_plan(
            &idempotency("confirm-after-status"),
            &confirmation(1),
            5_000,
        )
        .await
        .unwrap();
    assert_eq!(confirmed.confirmed_at_unix_ms, Some(5_000));
    let original = storage.get_run("run-proposal").await.unwrap().unwrap();
    assert_eq!(original.status, LocalAgentRunStatus::ContinuationReady);
    assert_eq!(
        original.input["requirement_plan"]["plan_id"],
        confirmed.plan_id
    );
    let status_run = storage.get_run(&newer.run.run_id).await.unwrap().unwrap();
    assert_eq!(status_run.status, LocalAgentRunStatus::Succeeded);
}

#[tokio::test]
async fn a_later_turn_can_select_the_exact_confirmed_plan() {
    let (storage, plan) = fixture().await;
    let status_turn = start_project_turn(&storage, "project-chat", "check-status", 4_500).await;
    storage
        .confirm_requirement_plan(&idempotency("confirm-while-busy"), &confirmation(1), 5_000)
        .await
        .unwrap();
    let status = claim(&storage, &status_turn.run.run_id, "status", 5_100).await;
    finish(
        &storage,
        status,
        true,
        "The draft was confirmed",
        "status",
        5_200,
    )
    .await;
    let next = start_project_turn(&storage, "project-chat", "use-confirmed", 6_000).await;
    assert_eq!(next.run.input["requirement_plan"]["plan_id"], plan.plan_id);
    let created = storage
        .create_task_graph(
            &idempotency("execute-exact-confirmed"),
            &plan_graph(&next.turn.turn_id, "execute-exact", &plan),
            6_100,
        )
        .await
        .unwrap();
    assert_eq!(
        created.tasks[0].input["requirement_plan"]["snapshot"]["plan_id"],
        plan.plan_id
    );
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
         WHERE owner_user_id='user-1' AND plan_id=$1 AND revision=1",
    )
    .bind(&plan.plan_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(lifecycle, "abandoned");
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

    let inbox = storage
        .list_requirement_items(&inbox::query())
        .await
        .unwrap();
    assert_eq!(
        inbox.items[0].confirmation_effect.as_deref(),
        Some("deliver_plan")
    );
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
