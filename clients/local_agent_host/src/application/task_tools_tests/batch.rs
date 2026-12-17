use super::*;

#[tokio::test]
async fn batch_tool_reuses_the_active_plan_for_the_same_source_turn() {
    let executor =
        LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").expect("executor");
    let arguments = json!({
        "graph_goal": "Inspect two independent areas",
        "decomposition_rationale": "The two inspections have distinct outputs and can run independently.",
        "tasks": [
            {
                "client_ref": "research",
                "title": "Research",
                "objective": "Inspect the code",
                "expected_outputs": ["Code findings"],
                "acceptance_criteria": ["Relevant source is cited"],
                "requires_execution": false,
                "enabled_builtin_kinds": ["CodeMaintainerRead"]
            },
            {
                "client_ref": "tests",
                "title": "Inspect tests",
                "objective": "Inspect the test coverage",
                "expected_outputs": ["Test coverage findings"],
                "acceptance_criteria": ["Relevant tests are cited"],
                "requires_execution": false,
                "enabled_builtin_kinds": ["CodeMaintainerRead"]
            }
        ]
    });
    let first = executor
        .execute_tool(&invocation(arguments.clone()))
        .await
        .expect("create initial graph");
    let LocalAgentToolOutcome::Succeeded { output: first } = first else {
        panic!("expected success")
    };

    let mut retry = invocation(arguments);
    retry.invocation_id = "invocation-retried-by-model".to_string();
    retry.call_id = "call-retried-by-model".to_string();
    let LocalAgentToolOutcome::Succeeded { output: reused } = executor
        .execute_tool(&retry)
        .await
        .expect("reuse source-turn graph")
    else {
        panic!("expected success")
    };

    assert_eq!(
        reused["created_tasks"][0]["task_id"],
        first["created_tasks"][0]["task_id"]
    );
    assert_eq!(
        reused["created_tasks"][0]["title"],
        first["created_tasks"][0]["title"]
    );
    assert!(reused["created_tasks"][0].get("client_ref").is_none());
    assert_eq!(reused["dependency_edges"], json!([]));
    assert_eq!(reused["idempotent_reused"], true);
}

#[tokio::test]
async fn batch_tool_preserves_context_edges_and_reduces_transitive_hard_edges() {
    let executor =
        LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").expect("executor");
    let invocation = invocation(json!({
        "graph_goal": "Inspect, implement, and review the change",
        "decomposition_rationale": "Implementation consumes research and review independently verifies the implementation.",
        "tasks": [
            {
                "client_ref": "research",
                "title": "Research",
                "objective": "Inspect the code",
                "expected_outputs": ["Research findings"],
                "acceptance_criteria": ["Implementation constraints are identified"],
                "requires_execution": false,
                "enabled_builtin_kinds": ["CodeMaintainerRead"]
            },
            {
                "client_ref": "implement",
                "title": "Implement",
                "objective": "Apply the change",
                "expected_outputs": ["Code change"],
                "acceptance_criteria": ["Change matches the research constraints"],
                "prerequisite_refs": ["research"],
                "requires_execution": true,
                "enabled_builtin_kinds": ["CodeMaintainerWrite"]
            },
            {
                "client_ref": "review",
                "title": "Review",
                "objective": "Review the implementation",
                "expected_outputs": ["Review report"],
                "acceptance_criteria": ["Implementation is independently checked"],
                "input_payload": "retain this input",
                "prerequisite_refs": ["research", "implement"],
                "context_refs": ["research"],
                "requires_execution": false,
                "enabled_builtin_kinds": ["CodeMaintainerRead"]
            }
        ]
    }));

    let LocalAgentToolOutcome::Succeeded { output } = executor
        .execute_tool(&invocation)
        .await
        .expect("create graph")
    else {
        panic!("expected success")
    };
    assert_eq!(
        output["removed_redundant_edges"],
        json!([{"dependent_id": "review", "prerequisite_id": "research"}])
    );
    let graph = executor
        .runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .expect("load task graph")
        .expect("task graph");
    assert_eq!(graph.dependencies.len(), 2);
    assert!(graph.dependencies.iter().any(|edge| {
        edge.prerequisite_task_id == graph.tasks[0].task_id
            && edge.task_id == graph.tasks[1].task_id
    }));
    assert!(graph.dependencies.iter().any(|edge| {
        edge.prerequisite_task_id == graph.tasks[1].task_id
            && edge.task_id == graph.tasks[2].task_id
    }));
    assert_eq!(
        graph.tasks[2].input["input_payload"],
        json!({
            "input": "retain this input",
            "execution_client_ref": "review",
            "dependency_context_refs": ["research"]
        })
    );
}

#[test]
fn task_model_definitions_are_host_owned_and_closed() {
    let tools = task_model_tools();
    let names = tools
        .iter()
        .map(|tool| tool["name"].as_str().expect("tool name"))
        .collect::<Vec<_>>();
    assert_eq!(names, TASK_TOOL_NAMES);
    assert!(tools
        .iter()
        .all(|tool| tool["parameters"]["additionalProperties"] == false));
    let create = tools
        .iter()
        .find(|tool| tool["name"] == CREATE_TASK_TOOL)
        .expect("create_task definition");
    let create_many = tools
        .iter()
        .find(|tool| tool["name"] == CREATE_TASKS_TOOL)
        .expect("create_tasks definition");
    assert!(!names.contains(&DECIDE_TASK_ROUTE_TOOL));
    let single_properties = &create["parameters"]["properties"];
    let graph_properties = &create_many["parameters"]["properties"];
    let graph_task_properties = &graph_properties["tasks"]["items"]["properties"];
    for properties in [single_properties, graph_properties] {
        assert_eq!(properties["use_confirmed_plan"]["type"], "boolean");
    }
    for properties in [single_properties, graph_properties, graph_task_properties] {
        assert_eq!(
            properties["confirmed_plan_ref"]["required"],
            json!(["plan_id", "revision"])
        );
    }
    for properties in [single_properties, graph_task_properties] {
        assert!(properties.get("input_payload").is_none());
        assert!(properties.get("priority").is_none());
        assert!(properties.get("external_mcp_config_ids").is_none());
        let schedule = &properties["schedule"]["properties"];
        assert_eq!(schedule.as_object().unwrap().len(), 1);
        assert_eq!(schedule["run_at"]["type"], "string");
    }
    assert_eq!(
        create_many["parameters"]["properties"]["tasks"]["maxItems"],
        50
    );
    assert_eq!(
        create_many["parameters"]["properties"]["tasks"]["minItems"],
        2
    );
    let single_description = &create["parameters"]["properties"]["description"];
    let batch_description =
        &create_many["parameters"]["properties"]["tasks"]["items"]["properties"]["description"];
    assert_eq!(single_description, batch_description);
    assert!(single_description["description"]
        .as_str()
        .is_some_and(|guidance| guidance.contains("scope and boundaries")));
    assert_eq!(
        create["parameters"]["properties"]["verification_contract"],
        create_many["parameters"]["properties"]["tasks"]["items"]["properties"]
            ["verification_contract"]
    );
    assert_eq!(
        create["parameters"]["properties"]["verification_contract"]["properties"]["checks"]
            ["maxItems"],
        50
    );
    assert_eq!(
        create_many["parameters"]["properties"]["tasks"]["items"]["additionalProperties"],
        false
    );
    assert_eq!(
        create_many["parameters"]["required"],
        json!([
            "requirements",
            "graph_goal",
            "decomposition_rationale",
            "tasks"
        ])
    );
    assert_eq!(
        create_many["parameters"]["properties"]["tasks"]["items"]["required"],
        json!([
            "client_ref",
            "title",
            "objective",
            "context_summary",
            "expected_outputs",
            "requires_execution",
            "enabled_builtin_kinds"
        ])
    );
    assert_eq!(
        create_many["parameters"]["properties"]["tasks"]["items"]["properties"]["context_refs"]
            ["uniqueItems"],
        true
    );
    let batch_items = &create_many["parameters"]["properties"]["tasks"]["items"];
    assert!(batch_items["properties"].get("requirement_refs").is_some());
    assert!(create_many["description"]
        .as_str()
        .expect("create graph description")
        .contains("independent Tasks must not wait"));
    assert!(
        create_many["parameters"]["properties"]["tasks"]["items"]["properties"]
            ["prerequisite_refs"]["description"]
            .as_str()
            .expect("hard prerequisite description")
            .contains("Each prerequisite must complete")
    );
    assert!(
        create_many["parameters"]["properties"]["tasks"]["items"]["properties"]["context_refs"]
            ["description"]
            .as_str()
            .expect("context reference description")
            .contains("never delay scheduling")
    );
    assert_eq!(
        create_many["parameters"]["properties"]["notification_policy"]["default"],
        "progress_summary"
    );
    assert_eq!(
        create_many["parameters"]["properties"]["tasks"]["items"]["properties"]
            ["notification_milestone"]["type"],
        "boolean"
    );
    assert_eq!(
        create["parameters"]["properties"]["thinking_level"]["enum"],
        json!(["none", "auto", "minimal", "low", "medium", "high", "xhigh", "max"])
    );
    assert_eq!(
        create_many["parameters"]["properties"]["tasks"]["items"]["properties"]["thinking_level"]
            ["type"],
        "string"
    );
    assert!(create["description"]
        .as_str()
        .expect("create task description")
        .contains("splitting would not enable useful concurrency"));
    for supersedes in [
        &create["parameters"]["properties"]["supersedes_task_ids"],
        &create_many["parameters"]["properties"]["supersedes_task_ids"],
    ] {
        let description = supersedes["description"]
            .as_str()
            .expect("supersedes_task_ids description");
        assert!(description.contains("Do not call cancel_task first"));
        assert!(description.contains("atomically cancels"));
        assert!(description.contains("records the replacement chain"));
    }
    assert!(names.iter().all(|name| !name.starts_with("notepad_")));
    assert_eq!(
        create["parameters"]["required"],
        json!(["requirements", "objective", "expected_outputs"])
    );
}

#[tokio::test]
async fn batch_tool_rejects_a_single_task_disguised_as_a_graph() {
    let executor =
        LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").expect("executor");
    let invocation = invocation(json!({
        "graph_goal": "One output",
        "decomposition_rationale": "No real decomposition",
        "tasks": [{
            "client_ref": "only",
            "title": "Only Task",
            "objective": "Do one thing",
            "expected_outputs": ["One result"],
            "acceptance_criteria": ["The result exists"],
            "requires_execution": false,
            "enabled_builtin_kinds": []
        }]
    }));

    let error = executor
        .execute_tool(&invocation)
        .await
        .expect("graph size rejection is known before mutation");
    let error = preparation_error(error);
    assert!(error.contains("tasks must contain 2..=50 items"));
}

#[tokio::test]
async fn batch_tool_rejects_parallel_writers_with_overlapping_owned_paths() {
    let executor =
        LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").expect("executor");
    let invocation = invocation(json!({
        "graph_goal": "Implement two platform changes",
        "decomposition_rationale": "The platform changes are intended to run independently.",
        "tasks": [
            {
                "client_ref": "shared",
                "title": "Edit shared clients code",
                "objective": "Change shared client code",
                "expected_outputs": ["Shared code changes"],
                "acceptance_criteria": ["Shared change is verified"],
                "requires_execution": true,
                "enabled_builtin_kinds": ["CodeMaintainerWrite"],
                "owned_paths": ["clients/"]
            },
            {
                "client_ref": "mac",
                "title": "Edit macOS client",
                "objective": "Change macOS client code",
                "expected_outputs": ["macOS code changes"],
                "acceptance_criteria": ["macOS change is verified"],
                "requires_execution": true,
                "enabled_builtin_kinds": ["CodeMaintainerWrite"],
                "owned_paths": ["clients/macos"]
            }
        ]
    }));

    let outcome = executor
        .execute_tool(&invocation)
        .await
        .expect("pure validation rejection has a known result");
    let LocalAgentToolOutcome::Failed { error, detail } = outcome else {
        panic!("overlapping parallel writers must fail without requiring review");
    };
    assert!(error.contains("overlapping owned_paths"));
    assert!(error.contains("add a prerequisite"));
    assert_eq!(detail["side_effects_started"], false);
    assert!(executor
        .runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .unwrap()
        .is_none());
}
