// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::tests::{invocation, runtime_with_parent};
use super::*;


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
            "acceptance_criteria":["Report cites source evidence", "plan this", "plan this and retain the site-wide blocked status", "plan this"],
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
        call.arguments["acceptance_criteria"]
    );
}


#[tokio::test]
async fn replay_keeps_the_prior_graphs_frozen_checklist() {
    let runtime = runtime_with_parent().await;
    let executor = LocalTaskToolExecutor::new(runtime.clone(), "user-1").unwrap();
    let mut call = invocation(json!({
        "objective":"Inspect configuration",
        "expected_outputs":["Configuration report"],
        "acceptance_criteria":["Report cites source evidence"]
    }));
    call.tool_name = CREATE_TASK_TOOL.into();
    let parent = executor.parent_run(&call.run_id).await.unwrap();
    let args = serde_json::from_value(call.arguments.clone()).unwrap();
    let mut legacy = create_single_graph(&call, &parent, args, parent.max_iterations).unwrap();
    legacy.tasks[0]
        .input
        .as_object_mut()
        .unwrap()
        .remove("acceptance_criteria_grounded");
    legacy.tasks[0].input["acceptance_criteria"] = call.arguments["acceptance_criteria"].clone();
    runtime
        .try_handle(envelope(
            format!("task-tool-create-{}", call.invocation_id),
            HostCommand::CreateTaskGraph(legacy),
        ))
        .await
        .unwrap();

    let LocalAgentToolOutcome::Succeeded { output } = executor.execute_tool(&call).await.unwrap()
    else {
        panic!("the original tool request must resume its existing graph");
    };
    assert_eq!(
        output["acceptance_criteria"],
        call.arguments["acceptance_criteria"]
    );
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
