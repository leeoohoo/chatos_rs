// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::tests::{invocation, runtime_with_parent, runtime_with_parent_requirement_plan};
use super::*;

#[tokio::test]
async fn requirement_quote_must_come_from_the_authoritative_user_message() {
    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
    let mut call = invocation(json!({
        "requirements": [{
            "requirement_id":"R1",
            "source_quote":"invented words",
            "interpreted_requirement":"Return an observable configuration report",
            "requires_change":false
        }],
        "title":"Inspect",
        "objective":"Read configuration",
        "expected_outputs":["[R1] Configuration report"],
        "acceptance_criteria":["[R1] Report cites source evidence"],
        "requires_execution":false,
        "enabled_builtin_kinds":["CodeMaintainerRead"]
    }));
    call.tool_name = CREATE_TASK_TOOL.into();
    let error = preparation_error(executor.execute_tool(&call).await.unwrap());
    assert!(error.contains("exact excerpt"), "{error}");
}

#[tokio::test]
async fn model_supplied_source_message_id_is_ignored_and_rebound() {
    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
    let call = LocalAgentToolInvocationRecord {
        tool_name: CREATE_TASK_TOOL.into(),
        arguments: json!({
            "requirements": [{
                "requirement_id":"R1",
                "source_message_id":"forged-message",
                "source_quote":"plan this",
                "interpreted_requirement":"Return an observable configuration report",
                "requires_change":false
            }],
            "title":"Inspect",
            "objective":"Read configuration",
            "expected_outputs":["Configuration report"],
            "acceptance_criteria":["Report cites source evidence"],
            "requires_execution":false,
            "enabled_builtin_kinds":["CodeMaintainerRead"]
        }),
        ..invocation(json!({}))
    };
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
        graph.tasks[0].input["requirements"][0]["source_message_id"],
        "message-1"
    );
    assert_eq!(graph.tasks[0].input["requirement_refs"], json!(["R1"]));
    assert_eq!(
        graph.tasks[0].input["expected_outputs"],
        json!(["Configuration report"])
    );
    assert_eq!(
        graph.tasks[0].input["acceptance_criteria"],
        json!(["Report cites source evidence"])
    );
}

#[tokio::test]
async fn every_change_requirement_needs_an_implementation_owner() {
    let base = json!({
        "requirements": [
            {"requirement_id":"R1","source_quote":"plan this","interpreted_requirement":"Remove the obsolete menu entry","requires_change":true},
            {"requirement_id":"R2","source_quote":"plan this","interpreted_requirement":"Repair the business initialization behavior","requires_change":true}
        ],
        "graph_goal":"Implement and verify both requested changes",
        "decomposition_rationale":"Implementation and independent verification have different responsibilities",
        "tasks":[
            {"client_ref":"implementation","title":"Implement","objective":"Make the requested changes","expected_outputs":["[R1] Menu change"],"acceptance_criteria":["[R1] Obsolete entry is absent"],"requires_execution":true,"enabled_builtin_kinds":["CodeMaintainerWrite"]},
            {"client_ref":"verification","title":"Verify","objective":"Verify both outcomes","expected_outputs":["[R1][R2] Verification report"],"acceptance_criteria":["[R1][R2] Both outcomes are checked"],"requires_execution":false,"enabled_builtin_kinds":["CodeMaintainerRead"]}
        ]
    });
    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
    let mut call = invocation(base);
    let error = preparation_error(executor.execute_tool(&call).await.unwrap());
    assert!(
        error.contains("R2") && error.contains("read-only verification"),
        "{error}"
    );

    call.arguments["tasks"][0]["acceptance_criteria"] =
        json!(["[R1][R2] Both requested behaviors are implemented"]);
    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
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
    assert_eq!(graph.tasks.len(), 2);
    for task in graph.tasks {
        assert_eq!(task.input["requirement_refs"], json!(["R1", "R2"]));
    }
}

#[tokio::test]
async fn terminal_or_project_scoped_plugin_is_not_project_write_authority() {
    let base = json!({
        "requirements": [{
            "requirement_id":"R1",
            "source_quote":"plan this",
            "interpreted_requirement":"Modify the project implementation",
            "requires_change":true
        }],
        "title":"Modify",
        "objective":"Modify the project implementation",
        "expected_outputs":["[R1] Updated implementation"],
        "acceptance_criteria":["[R1] Requested behavior is implemented"],
        "requires_execution":true,
        "enabled_builtin_kinds":["TerminalController"]
    });
    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
    let mut terminal_call = invocation(base.clone());
    terminal_call.tool_name = CREATE_TASK_TOOL.into();
    assert!(
        preparation_error(executor.execute_tool(&terminal_call).await.unwrap())
            .contains("write capability")
    );

    let mut plugin_only = base;
    plugin_only["enabled_builtin_kinds"] = json!([]);
    plugin_only["plugin_hints"] = json!([{
        "plugin_key":"example-plugin",
        "component_key":"example-component",
        "reason":"Use the selected project tool"
    }]);
    let runtime = runtime_with_parent().await;
    runtime
        .try_handle(envelope(
            "publish-plugin-catalog".into(),
            HostCommand::PutCapabilityPolicySnapshot(
                chatos_local_agent_protocol::PutCapabilityPolicySnapshotCommand {
                    snapshot: chatos_local_agent_protocol::LocalCapabilityPolicySnapshot {
                        owner_user_id: "user-1".into(),
                        profile_key: "task_policy_internal".into(),
                        capability_policy_revision: "policy-1".into(),
                        instructions: Some(
                            json!({
                                "plugin_release_snapshots": [{
                                    "plugin_key":"example-plugin",
                                    "component_key":"example-component",
                                    "plugin_id":"example-plugin-id",
                                    "release_id":"example-release",
                                    "version":"1.0.0",
                                    "artifact_sha256":"a".repeat(64)
                                }]
                            })
                            .to_string(),
                        ),
                        prefixed_input_items: Vec::new(),
                        tools: Vec::new(),
                    },
                },
            ),
        ))
        .await
        .unwrap();
    let executor = LocalTaskToolExecutor::new(runtime, "user-1").unwrap();
    let mut plugin_call = invocation(plugin_only.clone());
    plugin_call.tool_name = CREATE_TASK_TOOL.into();
    assert!(matches!(
        executor.execute_tool(&plugin_call).await.unwrap(),
        LocalAgentToolOutcome::Succeeded { .. }
    ));

    plugin_only["owned_paths"] = json!(["src"]);
    let runtime = runtime_with_parent().await;
    runtime
        .try_handle(envelope(
            "publish-project-plugin-catalog".into(),
            HostCommand::PutCapabilityPolicySnapshot(
                chatos_local_agent_protocol::PutCapabilityPolicySnapshotCommand {
                    snapshot: chatos_local_agent_protocol::LocalCapabilityPolicySnapshot {
                        owner_user_id: "user-1".into(),
                        profile_key: "task_policy_internal".into(),
                        capability_policy_revision: "policy-1".into(),
                        instructions: Some(
                            json!({"plugin_release_snapshots": [{
                                "plugin_key":"example-plugin", "component_key":"example-component",
                                "plugin_id":"example-plugin-id", "release_id":"example-release",
                                "version":"1.0.0", "artifact_sha256":"a".repeat(64)
                            }]})
                            .to_string(),
                        ),
                        prefixed_input_items: Vec::new(),
                        tools: Vec::new(),
                    },
                },
            ),
        ))
        .await
        .unwrap();
    let executor = LocalTaskToolExecutor::new(runtime, "user-1").unwrap();
    let mut plugin_call = invocation(plugin_only);
    plugin_call.tool_name = CREATE_TASK_TOOL.into();
    let error = preparation_error(executor.execute_tool(&plugin_call).await.unwrap());
    assert!(error.contains("write capability"), "{error}");
}

#[tokio::test]
async fn notepad_execution_owns_a_change_requirement() {
    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
    let mut call = invocation(json!({
        "requirements": [{
            "requirement_id":"R1", "source_quote":"plan this",
            "interpreted_requirement":"Persist the requested note", "requires_change":true
        }],
        "title":"Write note", "objective":"Persist the requested note",
        "expected_outputs":["[R1] Saved note"],
        "acceptance_criteria":["[R1] Note can be read back"],
        "requires_execution":true, "enabled_builtin_kinds":["Notepad"],
        "notepad_user_request_quote":"plan this"
    }));
    call.tool_name = CREATE_TASK_TOOL.into();
    assert!(matches!(
        executor.execute_tool(&call).await.unwrap(),
        LocalAgentToolOutcome::Succeeded { .. }
    ));
}

#[tokio::test]
async fn confirmed_requirement_plan_is_an_authoritative_quote_source() {
    for (confirmed_at, selected) in [(Some(42), false), (Some(42), true), (None, true)] {
        let runtime = runtime_with_parent_requirement_plan(Some(json!({
            "plan_id":"plan-1", "revision":1,
            "markdown":"## Approved plan\nImplement the frozen workflow.",
            "confirmed_at_unix_ms":confirmed_at
        })))
        .await;
        let executor = LocalTaskToolExecutor::new(runtime, "user-1").unwrap();
        let mut call = invocation(json!({
            "requirements": [{
                "requirement_id":"R1", "source_quote":"Implement the frozen workflow.",
                "interpreted_requirement":"Implement the frozen workflow", "requires_change":true
            }],
            "title":"Implement", "objective":"Implement the frozen workflow",
            "expected_outputs":["[R1] Updated workflow"],
            "acceptance_criteria":["[R1] Frozen workflow is implemented"],
            "requires_execution":true, "enabled_builtin_kinds":["CodeMaintainerWrite"]
        }));
        call.tool_name = CREATE_TASK_TOOL.into();
        if selected {
            call.arguments["use_confirmed_plan"] = json!(true);
        }
        let expected = match (confirmed_at, selected) {
            (Some(_), true) => "requires its source conversation",
            (None, true) => "No confirmed plan",
            _ => "exact excerpt",
        };
        let error = preparation_error(executor.execute_tool(&call).await.unwrap());
        assert!(error.contains(expected), "{error}");
    }
}

#[tokio::test]
async fn verification_contract_requires_a_valid_executable_check_graph() {
    let base = json!({
        "requirements":[{"requirement_id":"R1","source_quote":"plan this","interpreted_requirement":"Run the project-defined checks for the frozen artifact","requires_change":false}],
        "title":"Verify",
        "objective":"Verify the frozen artifact",
        "expected_outputs":["[R1] Complete verification report"],
        "acceptance_criteria":["[R1] Every project-defined check is reported"],
        "requires_execution":true,
        "enabled_builtin_kinds":["TerminalController"],
        "verification_contract":{
            "subject_identity":"artifact:abc123",
            "workflow_entry":"./scripts/verify",
            "checks":[
                {"check_id":"compile","depends_on":[]},
                {"check_id":"smoke","depends_on":["compile"]}
            ],
            "require_full_rerun":true
        }
    });
    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
    let mut unknown_dependency = base.clone();
    unknown_dependency["verification_contract"]["checks"][1]["depends_on"] = json!(["missing"]);
    let mut call = invocation(unknown_dependency);
    call.tool_name = CREATE_TASK_TOOL.into();
    assert!(
        preparation_error(executor.execute_tool(&call).await.unwrap())
            .contains("unknown verification dependency")
    );

    let mut cycle = base.clone();
    cycle["verification_contract"]["checks"][0]["depends_on"] = json!(["smoke"]);
    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
    let mut call = invocation(cycle);
    call.tool_name = CREATE_TASK_TOOL.into();
    assert!(preparation_error(executor.execute_tool(&call).await.unwrap()).contains("cycle"));

    let mut read_only = base.clone();
    read_only["requires_execution"] = json!(false);
    read_only["enabled_builtin_kinds"] = json!(["CodeMaintainerRead"]);
    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
    let mut call = invocation(read_only);
    call.tool_name = CREATE_TASK_TOOL.into();
    assert!(
        preparation_error(executor.execute_tool(&call).await.unwrap())
            .contains("requires_execution=true")
    );

    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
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
        graph.tasks[0].input["verification_contract"]["subject_identity"],
        "artifact:abc123"
    );
    assert_eq!(
        graph.tasks[0].input["verification_contract"]["checks"][1]["depends_on"][0],
        "compile"
    );
}
