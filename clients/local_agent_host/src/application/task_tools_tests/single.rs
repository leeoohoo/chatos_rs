use super::*;

#[tokio::test]
async fn single_task_freezes_the_exact_source_user_message() {
    let runtime = runtime_with_parent().await;
    let executor = LocalTaskToolExecutor::new(runtime.clone(), "user-1").unwrap();
    let exact_source = runtime
        .get_run_for_host_worker("parent-run")
        .await
        .unwrap()
        .unwrap()
        .input["message"]
        .as_str()
        .unwrap()
        .to_string();
    let mut call = invocation(json!({
        "title": "Create document",
        "objective": "Create a document containing the requested checklist",
        "description": "The checklist contains three items.",
        "expected_outputs": ["A Word document"],
        "acceptance_criteria": ["The three requested checklist items are present"],
        "requires_execution": true,
        "enabled_builtin_kinds": []
    }));
    call.tool_name = CREATE_TASK_TOOL.into();

    assert!(matches!(
        executor.execute_tool(&call).await.unwrap(),
        LocalAgentToolOutcome::Succeeded { .. }
    ));
    let graph = runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        graph.tasks[0].input["source_user_message"],
        Value::String(exact_source)
    );
    assert_eq!(
        graph.tasks[0].input["description"],
        call.arguments["description"]
    );
    assert!(graph.tasks[0].input["prompt"].as_str().is_some_and(
        |prompt| prompt.contains("Task Description:\nThe checklist contains three items.")
    ));
    assert_eq!(graph.tasks[0].input["agent_id"], "jiguli");
    assert_eq!(graph.tasks[0].input["agent_name"], "叽咕狸");
    assert!(graph.tasks[0].input["project_id"].is_null());
}

#[tokio::test]
async fn single_task_inherits_the_real_agent_and_project_identity() {
    let runtime = runtime_with_parent().await;
    let mut parent = runtime
        .get_run_for_host_worker("parent-run")
        .await
        .expect("load parent")
        .expect("parent");
    parent.input["agent_execution_context"] = json!({
        "agent_id": "agent-1",
        "agent_name": "工程 Agent",
        "project_id": "project-1",
        "room_id": "room-ignored"
    });
    parent.input.as_object_mut().unwrap().remove("agent_id");
    parent.input.as_object_mut().unwrap().remove("agent_name");
    let mut call = invocation(json!({}));
    call.tool_name = CREATE_TASK_TOOL.into();
    let args: CreateTaskArgs = serde_json::from_value(json!({
        "requirements": [{"requirement_id":"R1","source_message_id":"message-1","source_quote":"plan this","interpreted_requirement":"Inspect the requested configuration","requires_change":false}],
        "title": "Inspect",
        "objective": "Inspect configuration",
        "context_summary": "Inspect only the supplied task context.",
        "expected_outputs": ["[R1] Report"],
        "acceptance_criteria": ["[R1] Source-backed"],
        "requires_execution": false,
        "enabled_builtin_kinds": ["CodeMaintainerRead"]
    }))
    .expect("task args");

    let command = create_single_graph(&call, &parent, args, 8).expect("task graph");
    let input = &command.tasks[0].input;

    assert_eq!(input["agent_id"], "agent-1");
    assert_eq!(input["agent_name"], "工程 Agent");
    assert_eq!(input["project_id"], "project-1");
    assert!(input.get("room_id").is_none());
    assert!(input.get("team_id").is_none());
}

#[tokio::test]
async fn task_creation_rejects_conflicting_explicit_agent_identity() {
    let runtime = runtime_with_parent().await;
    let mut parent = runtime
        .get_run_for_host_worker("parent-run")
        .await
        .expect("load parent")
        .expect("parent");
    parent.input["agent_execution_context"] = json!({
        "agent_id": "agent-1",
        "agent_name": "工程 Agent"
    });
    let mut call = invocation(json!({}));
    call.tool_name = CREATE_TASK_TOOL.into();
    let args: CreateTaskArgs = serde_json::from_value(json!({
        "requirements": [{"requirement_id":"R1","source_message_id":"message-1","source_quote":"plan this","interpreted_requirement":"Inspect the requested configuration","requires_change":false}],
        "title": "Inspect",
        "objective": "Inspect configuration",
        "context_summary": "Inspect only the supplied task context.",
        "expected_outputs": ["[R1] Report"],
        "acceptance_criteria": ["[R1] Source-backed"],
        "requires_execution": false,
        "enabled_builtin_kinds": ["CodeMaintainerRead"]
    }))
    .expect("task args");

    let error =
        create_single_graph(&call, &parent, args, 8).expect_err("conflicting identity must fail");
    assert_eq!(error, "Task source has conflicting agent_id values");
}

#[tokio::test]
async fn task_creation_requires_a_minimal_self_contained_context_package() {
    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
    let base = json!({
        "title": "Inspect",
        "objective": "Inspect the supplied evidence",
        "context_summary": "Use the attached brief to verify the requested scope.",
        "attachment_refs": ["local-attachment:brief-1"],
        "expected_outputs": ["Evidence-backed report"],
        "acceptance_criteria": ["The selected evidence is inspected"],
        "requires_execution": false,
        "enabled_builtin_kinds": ["CodeMaintainerRead"]
    });
    let invalid_contexts = [
        Value::String(String::new()),
        json!("Use data:image/png;base64,AAAA as the original image."),
        json!("Call the endpoint with Authorization: Bearer raw-secret-value."),
    ];
    for (index, context) in invalid_contexts.into_iter().enumerate() {
        let mut call = invocation(base.clone());
        call.tool_name = CREATE_TASK_TOOL.into();
        call.invocation_id = format!("invalid-context-{index}");
        call.arguments["context_summary"] = context;
        let error = preparation_error(executor.execute_tool(&call).await.unwrap());
        assert!(error.contains("context_summary"));
    }

    let mut unavailable = invocation(base.clone());
    unavailable.tool_name = CREATE_TASK_TOOL.into();
    unavailable.arguments["attachment_refs"] = json!(["local-attachment:missing"]);
    assert!(
        preparation_error(executor.execute_tool(&unavailable).await.unwrap())
            .contains("unavailable in the source conversation")
    );

    let mut call = invocation(base);
    call.tool_name = CREATE_TASK_TOOL.into();
    assert!(matches!(
        executor.execute_tool(&call).await.unwrap(),
        LocalAgentToolOutcome::Succeeded { .. }
    ));
    let graph = executor
        .runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        graph.tasks[0].input["attachments"][0]["authorized_local_ref"],
        "local-attachment:brief-1"
    );
}

#[tokio::test]
async fn single_task_defaults_without_model_written_acceptance_criteria() {
    let runtime = runtime_with_parent().await;
    let executor = LocalTaskToolExecutor::new(runtime.clone(), "user-1").unwrap();
    let mut call = invocation(json!({
        "objective": "Summarize the supplied configuration\nCover the three input options.",
        "expected_outputs": ["Configuration summary"]
    }));
    call.tool_name = CREATE_TASK_TOOL.into();
    let arguments = call.arguments.as_object_mut().unwrap();
    arguments.remove("context_summary");
    arguments.remove("attachment_refs");
    assert_eq!(arguments.len(), 3);

    assert!(matches!(
        executor.execute_tool(&call).await.unwrap(),
        LocalAgentToolOutcome::Succeeded { .. }
    ));
    let graph = runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .unwrap()
        .unwrap();
    let task = &graph.tasks[0];
    assert_eq!(task.title, "Summarize the supplied configuration");
    assert_eq!(task.input["tool_options"]["requires_execution"], false);
    assert_eq!(
        task.input["tool_options"]["enabled_builtin_kinds"],
        json!([])
    );
    assert_eq!(task.input["context_summary"], "");
    assert!(!task.input["prompt"]
        .as_str()
        .unwrap()
        .contains("Curated Context"));
}

#[tokio::test]
async fn single_writer_ownership_is_persisted_and_uses_shared_runtime_scope() {
    let runtime = runtime_with_parent().await;
    let executor = LocalTaskToolExecutor::new(runtime.clone(), "user-1").unwrap();
    let mut call = invocation(
        json!({"title": "Comment", "objective": "Add a source-backed comment only", "expected_outputs": ["Comment"],
        "acceptance_criteria": ["Runtime behavior unchanged"], "final_response_max_chars":400,
        "enabled_builtin_kinds": ["CodeMaintainerRead", "CodeMaintainerWrite"], "owned_paths": ["src/"]}),
    );
    call.tool_name = CREATE_TASK_TOOL.into();
    assert!(matches!(
        executor.execute_tool(&call).await.unwrap(),
        LocalAgentToolOutcome::Succeeded { .. }
    ));
    let graph = runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        graph.tasks[0].input["tool_options"]["requires_execution"],
        true
    );
    assert_eq!(
        chatos_local_agent_protocol::local_task_runtime_write_scope(
            &graph.tasks[0].input,
            &graph.tasks[0].task_id
        )
        .unwrap(),
        Some(vec!["src".into()])
    );
    let tools = task_model_tools();
    let create = tools
        .iter()
        .find(|tool| tool["name"] == CREATE_TASK_TOOL)
        .expect("create_task definition");
    let create_many = tools
        .iter()
        .find(|tool| tool["name"] == CREATE_TASKS_TOOL)
        .expect("create_tasks definition");
    assert_eq!(graph.tasks[0].input["acceptance_report_version"], 1);
    assert_eq!(
        graph.tasks[0].input["requirements"][0]["source_message_id"],
        "message-1"
    );
    assert_eq!(graph.tasks[0].input["final_response_max_chars"], 400);
    assert!(
        create["parameters"]["properties"]["requirements"]["items"]["properties"]
            .get("source_message_id")
            .is_none()
    );
    assert_eq!(
        create["parameters"]["properties"]["final_response_max_chars"],
        create_many["parameters"]["properties"]["tasks"]["items"]["properties"]
            ["final_response_max_chars"]
    );
    assert_eq!(
        create["parameters"]["properties"]["owned_paths"],
        create_many["parameters"]["properties"]["tasks"]["items"]["properties"]["owned_paths"]
    );
}

#[tokio::test]
async fn missing_required_policy_is_legacy_only_not_a_skill_enabled_run_fallback() {
    let runtime = runtime_with_parent().await;
    let executor = LocalTaskToolExecutor::new(runtime.clone(), "user-1").unwrap();
    let parent = executor.parent_run("parent-run").await.unwrap();
    assert!(executor.required_task_policy(&parent).await.is_ok());
    let bundle = json!({"schema_version": 1, "bundle_revision": "test-bundle",
        "documents": [{"skill_ref": "product-skill:test-policy", "name": "test-policy", "role": "policy",
            "description": "Minimal test policy", "instructions": "Use frozen policy",
            "instructions_sha256": "0".repeat(64), "resources": []}], "tool_skill_bindings": []});
    runtime
        .try_handle(envelope(
            "test-bundle".into(),
            HostCommand::PutCapabilityPolicySnapshot(PutCapabilityPolicySnapshotCommand {
                snapshot: LocalCapabilityPolicySnapshot {
                    owner_user_id: "user-1".into(),
                    profile_key: "skill_bundle_internal".into(),
                    capability_policy_revision: "policy-1".into(),
                    instructions: Some(bundle.to_string()),
                    prefixed_input_items: vec![],
                    tools: vec![],
                },
            }),
        ))
        .await
        .unwrap();
    assert!(executor
        .required_task_policy(&parent)
        .await
        .unwrap_err()
        .contains("policy is missing"));
    let mut call = invocation(
        json!({"title": "Inspect", "objective": "Inspect configuration", "expected_outputs": ["Report"],
        "acceptance_criteria": ["Source-backed"], "requires_execution": false, "enabled_builtin_kinds": ["CodeMaintainerRead"]}),
    );
    call.tool_name = CREATE_TASK_TOOL.into();
    assert!(
        preparation_error(executor.execute_tool(&call).await.unwrap())
            .contains("policy is missing")
    );
    assert!(runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .unwrap()
        .is_none());
}

#[tokio::test]
async fn cancel_preparation_rejections_preserve_old_task_until_valid_cancel() {
    let runtime =
        super::super::super::task_tool_scope_tests::runtime_with_project_conversations().await;
    let executor = LocalTaskToolExecutor::new(runtime.clone(), "user-1").unwrap();
    let mut create = invocation(
        json!({"requirements":[{"requirement_id":"R1","source_message_id":"message-turn-1","source_quote":"Inspect the bound project","interpreted_requirement":"Inspect the requested project configuration","requires_change":false}],"title": "Inspect", "objective": "Inspect configuration", "expected_outputs": ["Report"],
        "acceptance_criteria": ["Source-backed"], "requires_execution": false, "enabled_builtin_kinds": ["CodeMaintainerRead"]}),
    );
    create.tool_name = CREATE_TASK_TOOL.into();
    let LocalAgentToolOutcome::Succeeded { output } = executor.execute_tool(&create).await.unwrap()
    else {
        panic!("created task")
    };
    let id = output["id"].as_str().unwrap();
    let mut inspect = invocation(json!({"task_id": id}));
    inspect.invocation_id = "inspect-stored-capabilities".into();
    inspect.tool_name = GET_TASK_TOOL.into();
    let LocalAgentToolOutcome::Succeeded { output } =
        executor.execute_tool(&inspect).await.unwrap()
    else {
        panic!("read Task details")
    };
    assert_eq!(
        output["enabled_builtin_kinds"],
        json!(["CodeMaintainerRead"])
    );
    let original = runtime
        .get_task_for_conversation("user-1", "conversation-1", id)
        .await
        .unwrap()
        .unwrap();
    for (index, args) in [
        json!({"task_id": id, "reason": ""}),
        json!({"task_id": id, "reason": "stop", "replacement_task_ids": [id]}),
        json!({"task_id": id, "reason": "stop", "expected_version": 0}),
        json!({"task_id": "foreign", "reason": "stop"}),
    ]
    .into_iter()
    .enumerate()
    {
        let mut call = invocation(args);
        call.tool_name = CANCEL_TASK_TOOL.into();
        call.invocation_id = format!("invalid-cancel-{index}");
        assert!(!preparation_error(executor.execute_tool(&call).await.unwrap()).is_empty());
        assert_eq!(
            runtime
                .get_task_for_conversation("user-1", "conversation-1", id)
                .await
                .unwrap()
                .unwrap(),
            original
        );
    }
    let mut call = invocation(json!({"task_id": id, "reason": "latest user explicitly cancels"}));
    call.tool_name = CANCEL_TASK_TOOL.into();
    call.invocation_id = "valid-cancel".into();
    assert!(matches!(
        executor.execute_tool(&call).await.unwrap(),
        LocalAgentToolOutcome::Succeeded { .. }
    ));
    assert_eq!(
        runtime
            .get_task_for_conversation("user-1", "conversation-1", id)
            .await
            .unwrap()
            .unwrap()
            .status,
        LocalTaskStatus::Cancelled
    );
}

#[tokio::test]
async fn dispatch_error_after_committed_graph_remains_unknown_not_preparation_failure() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let remaining = Arc::new(AtomicUsize::new(usize::MAX));
    let clock_budget = remaining.clone();
    let runtime = Arc::new(LocalAgentRuntime::with_clock(
        Arc::new(PostgresClientStorage::connect_isolated().await.unwrap()),
        Arc::new(move || {
            if clock_budget.fetch_sub(1, Ordering::SeqCst) == 1 {
                Err(chatos_local_agent_runtime::LocalAgentRuntimeError::Clock(
                    "injected dispatch failure".into(),
                ))
            } else {
                Ok(1000)
            }
        }),
    ));
    let runtime = initialize_parent(runtime, None, None, "plan this").await;
    let executor = LocalTaskToolExecutor::new(runtime.clone(), "user-1").unwrap();
    // The first clock read creates the graph; the next begins Task Run dispatch.
    remaining.store(2, Ordering::SeqCst);
    let mut call = invocation(
        json!({"title": "Inspect", "objective": "Inspect configuration", "expected_outputs": ["Report"],
        "acceptance_criteria": ["Source-backed"], "requires_execution": false, "enabled_builtin_kinds": ["CodeMaintainerRead"]}),
    );
    call.tool_name = CREATE_TASK_TOOL.into();
    let error = executor
        .execute_tool(&call)
        .await
        .expect_err("possibly committed work must not return known no-effects failure");
    assert!(error.contains("injected dispatch failure"));
    let graph = runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(graph.tasks.len(), 1);
    assert!(graph.tasks[0].active_run_id.is_none());
}
