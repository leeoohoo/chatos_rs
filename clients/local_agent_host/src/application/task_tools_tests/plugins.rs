use super::*;

#[tokio::test]
async fn plugin_search_pages_only_selectable_frozen_pairs_and_dispatches_the_result() {
    let runtime = runtime_with_parent().await;
    let choices: Vec<_> = (0..7)
        .map(|i| {
            json!({
                "title": format!("Browser {i} {}", "a".repeat(500)),
                "properties": {
                    "plugin_key":{"const":format!("browser-{i}")},
                    "component_key":{"const":"browser-cdp-mcp"}
                }
            })
        })
        .collect();
    let releases: Vec<_> = (1..8)
        .map(|i| {
            json!({
                "plugin_key":format!("browser-{i}"), "component_key":"browser-cdp-mcp",
                "plugin_id":"local-id", "release_id":"private-release", "version":"1.0",
                "artifact_sha256":"a".repeat(64)
            })
        })
        .collect();
    let picker = json!({"name":"create_task","type":"function","parameters":{"properties":{
        "plugin_hints":{"type":"array","items":{"oneOf":choices}}
    }}});
    for (profile, instructions, tools) in [
        ("main_chat", None, vec![picker]),
        (
            "task_policy_internal",
            Some(json!({"plugin_release_snapshots": releases}).to_string()),
            vec![],
        ),
    ] {
        runtime
            .try_handle(envelope(
                format!("publish-{profile}"),
                HostCommand::PutCapabilityPolicySnapshot(PutCapabilityPolicySnapshotCommand {
                    snapshot: LocalCapabilityPolicySnapshot {
                        owner_user_id: "user-1".into(),
                        profile_key: profile.into(),
                        capability_policy_revision: "policy-1".into(),
                        instructions,
                        tools,
                        prefixed_input_items: vec![],
                    },
                }),
            ))
            .await
            .unwrap();
    }
    let executor = LocalTaskToolExecutor::new(runtime, "user-1").unwrap();
    let mut search = invocation(json!({"query":"联网搜索"}));
    search.tool_name = SEARCH_TASK_PLUGINS_TOOL_NAME.into();
    search.side_effecting = false;
    let LocalAgentToolOutcome::Succeeded { output } = executor.execute_tool(&search).await.unwrap()
    else {
        panic!("catalog search failed")
    };
    assert_eq!(output["matches"].as_array().unwrap().len(), 4);
    assert_eq!(output["next_offset"], 4);
    assert_eq!(output["matches"][0]["plugin_key"], "browser-1");
    assert!(!output.to_string().contains("private-release"));
    assert_eq!(output["matches"][0]["summary"].as_str().unwrap().len(), 160);
    search.arguments["offset"] = output["next_offset"].clone();
    let LocalAgentToolOutcome::Succeeded { output } = executor.execute_tool(&search).await.unwrap()
    else {
        panic!("next page failed")
    };
    assert_eq!(output["matches"].as_array().unwrap().len(), 2);
    assert_eq!(output["matches"][1]["plugin_key"], "browser-6");
    assert!(output["next_offset"].is_null());
    let selected = &output["matches"][1];
    let mut create = invocation(json!({
        "title": "Web", "objective": "Read a web page", "expected_outputs": ["Summary"],
        "acceptance_criteria": ["Page checked"], "requires_execution": true,
        "enabled_builtin_kinds": [], "plugin_hints": [{
            "plugin_key":selected["plugin_key"], "component_key":selected["component_key"]
        }]
    }));
    create.tool_name = CREATE_TASK_TOOL.into();
    let result = executor.execute_tool(&create).await.unwrap();
    assert!(
        matches!(result, LocalAgentToolOutcome::Succeeded { .. }),
        "{result:?}"
    );
}

#[tokio::test]
async fn batch_tool_creates_an_idempotent_local_dag() {
    let executor =
        LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").expect("executor");
    let mut invocation = invocation(json!({
        "graph_goal": "Inspect and implement the requested change",
        "decomposition_rationale": "Investigation must establish the implementation input before mutation begins.",
        "final_delivery_ref": "implement",
        "tasks": [
            {
                "client_ref": "research",
                "title": "Research",
                "objective": "Inspect the code",
                "description": "Trace the existing behavior through its entry points and configuration.\nHand the implementation Task the relevant paths and observed behavior.",
                "context_summary": "No prior attachment is needed; inspect the current project source and configuration.",
                "attachment_refs": [],
                "expected_outputs": ["Code inspection findings"],
                "acceptance_criteria": ["Relevant source paths are identified"],
                "requires_execution": false,
                "enabled_builtin_kinds": ["CodeMaintainerRead"]
            },
            {
                "client_ref": "implement",
                "title": "Implement",
                "objective": "Apply the change",
                "description": "Use the source trace and the implementation brief to update the affected path. Return the code changes with the focused validation results.",
                "context_summary": "Use the attached implementation brief to establish the expected behavior before changing code.",
                "attachment_refs": ["local-attachment:brief-1"],
                "expected_outputs": ["Implemented code change"],
                "acceptance_criteria": ["The requested behavior is implemented and verified"],
                "default_model_config_id": "old-model-id",
                "prerequisite_refs": ["research"],
                "requires_execution": true,
                "enabled_builtin_kinds": ["CodeMaintainerWrite"]
            }
        ]
    }));
    invocation.arguments["tasks"][0]
        .as_object_mut()
        .unwrap()
        .remove("attachment_refs");
    invocation.arguments["tasks"][0]["requirement_refs"] = json!(["R1"]);
    let mut legacy = invocation.clone();
    legacy.arguments["tasks"][0]["requirement_refs"] = json!(["missing"]);
    let error = preparation_error(executor.execute_tool(&legacy).await.unwrap());
    assert!(
        error.contains("unknown requirement_ref: missing"),
        "{error}"
    );

    let first = executor
        .execute_tool(&invocation)
        .await
        .expect("create graph");
    let replay = executor
        .execute_tool(&invocation)
        .await
        .expect("replay graph");
    let LocalAgentToolOutcome::Succeeded { output } = first else {
        panic!("expected success")
    };
    let LocalAgentToolOutcome::Succeeded {
        output: replay_output,
    } = replay
    else {
        panic!("expected replay success")
    };
    assert_eq!(output["created_tasks"].as_array().map(Vec::len), Some(2));
    assert_eq!(output["dependency_edges"].as_array().map(Vec::len), Some(1));
    assert_eq!(
        output["auto_started_runs"].as_array().map(Vec::len),
        Some(1)
    );
    assert_eq!(
        output["auto_started_runs"][0]["task_id"],
        output["created_tasks"][0]["task_id"]
    );
    assert_eq!(replay_output["auto_started_runs"], json!([]));
    assert_eq!(replay_output["created_tasks"], output["created_tasks"]);
    assert_eq!(
        replay_output["dependency_edges"],
        output["dependency_edges"]
    );
    let graph = executor
        .runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .expect("load task graph")
        .expect("task graph");
    assert_eq!(graph.graph_id, "local-task-graph-invocation-1");
    assert_eq!(graph.tasks[0].input["requirement_refs"], json!(["R1"]));
    assert_eq!(graph.tasks[1].input["requirement_refs"], json!([]));
    for task in &graph.tasks {
        assert_eq!(task.model_config_ref, "model-1");
        assert_eq!(task.model_config_revision, "revision-1");
    }
    assert_eq!(graph.tasks[0].status, LocalTaskStatus::Ready);
    assert_eq!(graph.tasks[0].max_iterations, 8);
    assert!(graph.tasks[0].active_run_id.is_some());
    assert_eq!(graph.tasks[1].status, LocalTaskStatus::Pending);
    assert_eq!(graph.dependencies.len(), 1);
    assert_eq!(
        graph.tasks[1].input["tool_options"]["enabled_builtin_kinds"],
        json!(["CodeMaintainerWrite", "CodeMaintainerRead"])
    );
    assert_eq!(
        graph.tasks[1].input["source_conversation_id"],
        "conversation-1"
    );
    assert_eq!(graph.tasks[1].input["source_turn_id"], "turn-1");
    assert!(graph
        .tasks
        .iter()
        .all(|task| task.input["agent_id"] == "jiguli"));
    assert!(graph
        .tasks
        .iter()
        .all(|task| task.input["agent_name"] == "叽咕狸"));
    assert!(graph
        .tasks
        .iter()
        .all(|task| task.input["project_id"].is_null()));
    assert!(graph
        .tasks
        .iter()
        .all(|task| task.input["source_user_message"] == "plan this"));
    assert_eq!(graph.tasks[1].input["remote_connection_id"], "connection-1");
    assert!(graph.tasks.iter().all(|task| {
        task.input["graph_notification_policy"] == "progress_summary"
            && task.input["notification_milestone"] == false
    }));
    assert_eq!(graph.tasks[0].input["attachments"], json!([]));
    assert_eq!(
        graph.tasks[1].input["attachments"][0]["authorized_local_ref"],
        "local-attachment:brief-1"
    );
    assert!(graph.tasks[1].input["prompt"]
        .as_str()
        .is_some_and(|prompt| prompt.contains("attached implementation brief")));
    assert!(graph.tasks[0].input["prompt"]
        .as_str()
        .is_some_and(|prompt| prompt.starts_with("Task Objective:\nInspect the code")));
    assert!(graph.tasks[0].input["prompt"]
        .as_str()
        .is_some_and(|prompt| !prompt.contains("Project Inspection Evidence Contract")));
    for task in &graph.tasks {
        let original = invocation.arguments["tasks"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["client_ref"] == task.input["client_ref"])
            .unwrap();
        for field in ["objective", "description", "expected_outputs"] {
            assert_eq!(task.input[field], original[field]);
        }
        let description = original["description"].as_str().unwrap();
        assert!(task.input["prompt"]
            .as_str()
            .is_some_and(|prompt| prompt.contains(description)));
    }
}

#[tokio::test]
async fn task_creation_automatically_freezes_required_policy_capabilities() {
    let runtime = runtime_with_parent().await;
    runtime
        .try_handle(envelope(
            "publish-required-task-policy".to_string(),
            HostCommand::PutCapabilityPolicySnapshot(PutCapabilityPolicySnapshotCommand {
                snapshot: LocalCapabilityPolicySnapshot {
                    owner_user_id: "user-1".to_string(),
                    profile_key: "task_policy_internal".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    instructions: Some(
                        json!({
                            "max_iterations": 600,
                            "enabled_builtin_kinds": ["Notepad"],
                            "external_mcp_config_ids": ["required-mcp"],
                            "plugin_components": [{
                                "plugin_key": "required-plugin",
                                "component_key": "required-component",
                                "reason": "required by Local Agent capability policy"
                            }],
                            "plugin_release_snapshots": [{
                                "plugin_key": "required-plugin",
                                "component_key": "required-component",
                                "plugin_id": "plugin-id-1",
                                "release_id": "release-1",
                                "version": "1.2.3",
                                "artifact_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
                            }]
                        })
                        .to_string(),
                    ),
                    prefixed_input_items: Vec::new(),
                    tools: Vec::new(),
                },
            }),
        ))
        .await
        .expect("publish required Task policy");
    let executor = LocalTaskToolExecutor::new(runtime, "user-1").expect("executor");
    let mut invocation = invocation(json!({
        "title": "Task",
        "objective": "Use the required capabilities",
        "expected_outputs": ["Capability result"],
        "acceptance_criteria": ["Required capabilities are frozen on the Task"],
        "requires_execution": false,
        "enabled_builtin_kinds": []
    }));
    invocation.tool_name = CREATE_TASK_TOOL.to_string();

    executor
        .execute_tool(&invocation)
        .await
        .expect("create Task with required policy");
    let graph = executor
        .runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .expect("load graph")
        .expect("graph");
    let options = &graph.tasks[0].input["tool_options"];
    assert_eq!(graph.tasks[0].max_iterations, 600);
    assert_eq!(options["enabled_builtin_kinds"], json!(["Notepad"]));
    assert_eq!(options["external_mcp_config_ids"], json!(["required-mcp"]));
    assert_eq!(
        options["plugin_hints"],
        json!([{
            "plugin_key": "required-plugin",
            "component_key": "required-component",
            "reason": "required by Local Agent capability policy"
        }])
    );
    assert_eq!(
        options["plugin_release_snapshots"],
        json!([{
            "plugin_key": "required-plugin",
            "component_key": "required-component",
            "plugin_id": "plugin-id-1",
            "release_id": "release-1",
            "version": "1.2.3",
            "artifact_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        }])
    );
}

#[tokio::test]
async fn composer_selected_plugin_is_mandatory_and_complementary_plugins_are_additive() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage));
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .try_handle(envelope(
            "create-explicit-plugin-parent".to_string(),
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "parent-run".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation".to_string(),
                owner_entity_id: "conversation-1".to_string(),
                profile_key: "main_chat".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({
                    "agent_id": "jiguli",
                    "agent_name": "叽咕狸",
                    "conversation_id": "conversation-1",
                    "turn_id": "turn-1",
                    "message_id": "message-1",
                    "message": "帮我整理成正式文档",
                    "explicit_capability_selection": {
                        "kind": "plugin",
                        "plugin_key": "document-plugin",
                        "component_key": "document-mcp",
                        "display_name": "Document"
                    }
                }),
                max_iterations: 8,
            }),
        ))
        .await
        .expect("create parent");
    runtime
        .try_handle(envelope(
            "publish-explicit-plugin-policy".to_string(),
            HostCommand::PutCapabilityPolicySnapshot(PutCapabilityPolicySnapshotCommand {
                snapshot: LocalCapabilityPolicySnapshot {
                    owner_user_id: "user-1".to_string(),
                    profile_key: "task_policy_internal".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    instructions: Some(
                        json!({
                            "plugin_release_snapshots": [
                                {
                                    "plugin_key": "document-plugin",
                                    "component_key": "document-mcp",
                                    "plugin_id": "document-id",
                                    "release_id": "document-release",
                                    "version": "1.0.0",
                                    "artifact_sha256": "a".repeat(64)
                                },
                                {
                                    "plugin_key": "other-plugin",
                                    "component_key": "other-mcp",
                                    "plugin_id": "other-id",
                                    "release_id": "other-release",
                                    "version": "1.0.0",
                                    "artifact_sha256": "b".repeat(64)
                                }
                            ]
                        })
                        .to_string(),
                    ),
                    prefixed_input_items: Vec::new(),
                    tools: Vec::new(),
                },
            }),
        ))
        .await
        .expect("publish Plugin catalog");
    let executor = LocalTaskToolExecutor::new(runtime, "user-1").expect("executor");
    let base = json!({
        "requirements": [{"requirement_id":"R1","source_message_id":"message-1","source_quote":"帮我整理成正式文档","interpreted_requirement":"Create and persist the requested formal document","requires_change":true}],
        "title": "Document Task",
        "objective": "Create the requested document",
        "expected_outputs": ["Document artifact"],
        "acceptance_criteria": ["The Document Plugin persisted the artifact"],
        "requires_execution": true,
        "enabled_builtin_kinds": []
    });
    let mut complementary = base;
    complementary["plugin_hints"] = json!([{
        "plugin_key": "other-plugin",
        "component_key": "other-mcp",
        "reason": "complementary work requires another Plugin"
    }]);
    let mut call = invocation(complementary);
    call.tool_name = CREATE_TASK_TOOL.to_string();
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
        graph.tasks[0].input["tool_options"]["plugin_hints"],
        json!([
            {
                "plugin_key": "other-plugin",
                "component_key": "other-mcp",
                "reason": "complementary work requires another Plugin"
            },
            {
                "plugin_key": "document-plugin",
                "component_key": "document-mcp",
                "reason": "selected explicitly in Main Chat"
            }
        ])
    );
    assert_eq!(
        graph.tasks[0].input["tool_options"]["plugin_release_snapshots"],
        json!([
            {
                "plugin_key": "document-plugin",
                "component_key": "document-mcp",
                "plugin_id": "document-id",
                "release_id": "document-release",
                "version": "1.0.0",
                "artifact_sha256": "a".repeat(64)
            },
            {
                "plugin_key": "other-plugin",
                "component_key": "other-mcp",
                "plugin_id": "other-id",
                "release_id": "other-release",
                "version": "1.0.0",
                "artifact_sha256": "b".repeat(64)
            }
        ])
    );
}

#[tokio::test]
async fn task_creation_rejects_plugin_outside_the_frozen_release_catalog() {
    let runtime = runtime_with_parent().await;
    runtime
        .try_handle(envelope(
            "publish-plugin-release-catalog".to_string(),
            HostCommand::PutCapabilityPolicySnapshot(PutCapabilityPolicySnapshotCommand {
                snapshot: LocalCapabilityPolicySnapshot {
                    owner_user_id: "user-1".to_string(),
                    profile_key: "task_policy_internal".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    instructions: Some(
                        json!({
                            "plugin_release_snapshots": [{
                                "plugin_key": "allowed-plugin",
                                "component_key": "allowed-mcp",
                                "plugin_id": "plugin-id-1",
                                "release_id": "release-1",
                                "version": "1.0.0",
                                "artifact_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
                            }]
                        })
                        .to_string(),
                    ),
                    prefixed_input_items: Vec::new(),
                    tools: Vec::new(),
                },
            }),
        ))
        .await
        .expect("publish Plugin Release catalog");
    let executor = LocalTaskToolExecutor::new(runtime, "user-1").expect("executor");
    let mut invocation = invocation(json!({
        "title": "Task",
        "objective": "Use an unadvertised Plugin",
        "expected_outputs": ["Plugin result"],
        "acceptance_criteria": ["The result exists"],
        "requires_execution": true,
        "enabled_builtin_kinds": [],
        "plugin_hints": [{"plugin_key": "other-plugin", "component_key": "other-mcp", "reason": "needed"}]
    }));
    invocation.tool_name = CREATE_TASK_TOOL.to_string();

    let error = executor
        .execute_tool(&invocation)
        .await
        .expect("unfrozen Plugin rejection is known before mutation");
    let error = preparation_error(error);
    assert!(error.contains("not frozen in the current capability policy"));
}
