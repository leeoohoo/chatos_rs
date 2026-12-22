// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn unconfirmed_plan_rejects_graph_atomically_and_confirmed_body_is_program_frozen() {
    let (storage, plan) = fixture().await;
    assert!(storage
        .create_task_graph(
            &idempotency("blocked-graph"),
            &plan_graph("turn-proposal", "blocked", &plan),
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
            &plan_graph("turn-proposal", "valid", &plan),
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
            &plan_graph("turn-proposal", "valid", &plan),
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
    sqlx::query("UPDATE local_tasks SET status = 'succeeded' WHERE graph_id = $1")
        .bind(&created.graph_id)
        .execute(&storage.pool)
        .await
        .unwrap();

    let unrelated = start_project_turn(&storage, "project-chat", "unrelated", 14_000).await;
    assert_eq!(
        unrelated.run.input["requirement_plan"]["revision"],
        plan.revision
    );
    assert_eq!(
        unrelated.run.input["requirement_plan_binding"]["plan_id"],
        plan.plan_id
    );
    assert_eq!(
        unrelated.run.input["requirement_plan_binding"]["state"],
        "consumed"
    );
    let second = storage
        .create_task_graph(
            &idempotency("second-bound"),
            &plan_graph(&unrelated.turn.turn_id, "second-bound", &plan),
            15_000,
        )
        .await
        .unwrap();
    assert_eq!(
        second.tasks[0].input["requirement_plan"]["snapshot"]["revision"],
        plan.revision
    );

    let mut direct = graph(&unrelated.turn.turn_id, "direct-execution");
    direct.tasks[0]
        .input
        .as_object_mut()
        .unwrap()
        .remove("requirement_plan");
    let created = storage
        .create_task_graph(&idempotency("direct-execution"), &direct, 15_200)
        .await
        .unwrap();
    assert!(created.tasks[0].input.get("requirement_plan").is_none());

    let binding_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_plan_execution_bindings WHERE plan_id = $1")
            .bind(&plan.plan_id)
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    assert_eq!(binding_count, 2);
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
    let mut direct = graph(&next.turn.turn_id, "independent");
    direct.tasks[0]
        .input
        .as_object_mut()
        .unwrap()
        .remove("requirement_plan");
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
    let state: String =
        sqlx::query_scalar("SELECT state FROM local_requirement_workflow_heads WHERE plan_id = $1")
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
         '{\"task_kind\":\"planning\"}','succeeded',1,8,1,$1,4200,4300)",
    )
    .bind(
        json!({
            "content": "已核实 Git 状态：staged 0、tracked unstaged 0、untracked 7；目标分支为 1.0.5。\n`git diff` 验证 `src/task.rs` 的改动。",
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
         capability_policy_revision,input_json,max_iterations,status,terminal_run_id,version,\
         created_at_unix_ms,updated_at_unix_ms) VALUES(\
         'task-planning-evidence','graph-planning-evidence','核实 Git 状态','task_execution',\
         'model-1','revision-1','policy-1',$1,8,'succeeded','run-planning-evidence',1,4200,4300)",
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
        "confirmed_plan_ref": {"plan_id":"requirement-plan:survey-1","revision":1},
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
    assert!(summary.contains("`git diff` 验证 `src/task.rs` 的改动。"));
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
async fn an_explicit_confirmed_revision_does_not_depend_on_the_current_survey() {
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
        "UPDATE local_agent_runs SET input_json = jsonb_set(input_json::jsonb, '{requirement_plan_binding}',jsonb_build_object('source_survey_id','survey-current'))::text \
         WHERE run_id='run-proposal'",
    )
    .execute(&storage.pool)
    .await
    .unwrap();

    let created = storage
        .create_task_graph(
            &idempotency("use-historical-plan"),
            &plan_graph("turn-proposal", "historical-plan", &old_plan),
            7_000,
        )
        .await
        .unwrap();
    assert_eq!(
        created.tasks[0].input["requirement_plan"]["snapshot"]["markdown"],
        old_plan.markdown
    );
    let bindings: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_plan_execution_bindings WHERE plan_id = $1")
            .bind(old_plan.plan_id)
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    assert_eq!(bindings, 1);
}
