use super::*;
use chatos_client_storage::PostgresClientStorage;
use chatos_local_agent_protocol::{
    CreateRunCommand, HostCommand, LocalAgentToolStatus, LocalCapabilityPolicySnapshot,
    LocalModelConfigSnapshot, LocalPluginHookBundleSpec, LocalPluginHookDefinition,
    LocalPluginPlanningTaskTemplate, LocalPluginTaskPolicy, LocalTaskStatus,
    PutCapabilityPolicySnapshotCommand, PutModelConfigSnapshotCommand, PutPluginHookBundleCommand,
    SetActivePluginHookBundlesCommand,
};

pub(super) async fn runtime_with_parent() -> Arc<LocalAgentRuntime> {
    runtime_with_parent_requirement_plan(None).await
}

pub(super) async fn runtime_with_parent_requirement_plan(
    requirement_plan: Option<Value>,
) -> Arc<LocalAgentRuntime> {
    runtime_with_parent_workflow(requirement_plan, None).await
}

async fn runtime_with_parent_workflow(
    requirement_plan: Option<Value>,
    requirement_plan_binding: Option<Value>,
) -> Arc<LocalAgentRuntime> {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage));
    initialize_parent(
        runtime,
        requirement_plan,
        requirement_plan_binding,
        "plan this",
    )
    .await
}

async fn initialize_parent(
    runtime: Arc<LocalAgentRuntime>,
    requirement_plan: Option<Value>,
    requirement_plan_binding: Option<Value>,
    message: &str,
) -> Arc<LocalAgentRuntime> {
    runtime.initialize("user-1").await.expect("initialize");
    let mut input = json!({
        "agent_id": "jiguli",
        "agent_name": "叽咕狸",
        "conversation_id": "conversation-1",
        "turn_id": "turn-1",
        "message_id": "message-1",
        "message": message,
        "runtime_settings": {
            "remote_connection_id": "connection-1",
            "reasoning_enabled": false
        },
        "attachments": [{
            "attachment_id": "attachment-1",
            "display_name": "brief.txt",
            "media_type": "text/plain",
            "byte_size": 12,
            "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "authorized_local_ref": "local-attachment:brief-1",
            "metadata": {}
        }]
    });
    if let Some(plan) = requirement_plan {
        input["requirement_plan"] = plan;
    }
    if let Some(binding) = requirement_plan_binding {
        input["requirement_plan_binding"] = binding;
    }
    runtime
        .try_handle(envelope(
            "create-parent".to_string(),
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "parent-run".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation".to_string(),
                owner_entity_id: "conversation-1".to_string(),
                profile_key: "main_chat".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input,
                max_iterations: 8,
            }),
        ))
        .await
        .expect("create parent");
    runtime
}

async fn install_plan_first_policy(runtime: &LocalAgentRuntime, activate: bool) {
    let bundle = LocalPluginHookBundleSpec {
        bundle_id: "workflow-policy-bundle".into(),
        owner_user_id: "user-1".into(),
        plugin_id: "workflow-policy-fixture".into(),
        release_id: "release-1".into(),
        component_key: "lifecycle-hooks".into(),
        artifact_sha256: "a".repeat(64),
        content_sha256: "b".repeat(64),
        normalized_hook_sha256: "c".repeat(64),
        command_sha256: "d".repeat(64),
        permission_snapshot_sha256: "e".repeat(64),
        runner_policy_version: 1,
        installation_root: "/tmp/workflow-policy-fixture".into(),
        permissions: Vec::new(),
        task_policy: Some(LocalPluginTaskPolicy {
            policy_id: "plan-first".into(),
            require_main_chat_task_route: true,
            planning_task: LocalPluginPlanningTaskTemplate {
                required_builtin_kinds: vec![
                    "CodeMaintainerRead".into(),
                    "AskUser".into(),
                    "RequirementSurveyRead".into(),
                    "RequirementSurveyWrite".into(),
                ],
                requires_execution: true,
            },
        }),
        hooks: vec![LocalPluginHookDefinition {
            hook_id: "workflow-policy-session".into(),
            event: "SessionStart".into(),
            matcher: None,
            command: "node workflow-policy.js".into(),
            is_async: false,
            timeout_ms: 1_000,
            additional_context_limit: 4_096,
        }],
        enabled: true,
        trusted_at_unix_ms: 1,
    };
    runtime
        .try_handle(envelope(
            "put-workflow-policy".into(),
            HostCommand::PutPluginHookBundle(PutPluginHookBundleCommand { bundle }),
        ))
        .await
        .unwrap();
    if activate {
        runtime
            .try_handle(envelope(
                "activate-workflow-policy".into(),
                HostCommand::SetActivePluginHookBundles(SetActivePluginHookBundlesCommand {
                    owner_user_id: "user-1".into(),
                    bundle_ids: vec!["workflow-policy-bundle".into()],
                }),
            ))
            .await
            .unwrap();
    }
}

pub(super) fn invocation(mut arguments: Value) -> LocalAgentToolInvocationRecord {
    if arguments.get("tasks").is_some() || arguments.get("objective").is_some() {
        arguments
            .as_object_mut()
            .expect("task arguments object")
            .entry("requirements")
            .or_insert_with(|| {
                json!([{
                    "requirement_id": "R1",
                    "source_quote": "plan this",
                    "interpreted_requirement": "Complete the requested test work",
                    "requires_change": false
                }])
            });
    }
    if let Some(tasks) = arguments.get_mut("tasks").and_then(Value::as_array_mut) {
        for task in tasks {
            if let Some(task) = task.as_object_mut() {
                task.entry("context_summary").or_insert_with(|| {
                    json!(
                        "No additional prior conversation context is required for this test Task."
                    )
                });
                task.entry("attachment_refs").or_insert_with(|| json!([]));
                add_requirement_markers(task.get_mut("expected_outputs"));
                add_requirement_markers(task.get_mut("acceptance_criteria"));
            }
        }
    } else if arguments.get("objective").is_some() {
        let arguments = arguments.as_object_mut().expect("task arguments object");
        arguments.entry("context_summary").or_insert_with(|| {
            json!("No additional prior conversation context is required for this test Task.")
        });
        arguments
            .entry("attachment_refs")
            .or_insert_with(|| json!([]));
        add_requirement_markers(arguments.get_mut("expected_outputs"));
        add_requirement_markers(arguments.get_mut("acceptance_criteria"));
    }
    LocalAgentToolInvocationRecord {
        invocation_id: "invocation-1".to_string(),
        run_id: "parent-run".to_string(),
        batch_id: "batch-1".to_string(),
        call_id: "call-1".to_string(),
        tool_name: CREATE_TASKS_TOOL.to_string(),
        execution_route: chatos_local_agent_protocol::LocalAgentToolExecutionRoute::Shared,
        arguments,
        side_effecting: true,
        requires_approval: false,
        approval_status: chatos_local_agent_protocol::LocalAgentToolApprovalStatus::NotRequired,
        approval_decided_by: None,
        approval_reason: None,
        approval_decided_at_unix_ms: None,
        status: LocalAgentToolStatus::Running,
        result: None,
        error: None,
        version: 2,
        claim_token: Some("claim-1".to_string()),
        claim_until_unix_ms: Some(i64::MAX),
        created_at_unix_ms: 1_000,
        updated_at_unix_ms: 1_000,
    }
}

fn add_requirement_markers(value: Option<&mut Value>) {
    for entry in value.and_then(Value::as_array_mut).into_iter().flatten() {
        if let Some(text) = entry.as_str().filter(|text| !text.contains("[R1]")) {
            *entry = json!(format!("[R1] {text}"));
        }
    }
}

#[tokio::test]
async fn legacy_plugin_policy_does_not_force_routing_or_planning_capabilities() {
    let runtime = runtime_with_parent().await;
    install_plan_first_policy(&runtime, true).await;
    let executor = LocalTaskToolExecutor::new(runtime.clone(), "user-1").unwrap();
    let mut call = invocation(json!({
        "task_kind": "planning",
        "title": "Prepare a proposal",
        "objective": "Inspect the project and outline the requested work",
        "expected_outputs": ["Evidence-backed proposal"],
        "acceptance_criteria": ["The proposal covers the requested behavior"],
        "requires_execution": false,
        "enabled_builtin_kinds": ["CodeMaintainerRead"]
    }));
    call.tool_name = CREATE_TASK_TOOL.into();
    let result = executor.execute_tool(&call).await.unwrap();
    assert!(
        matches!(result, LocalAgentToolOutcome::Succeeded { .. }),
        "{result:?}"
    );
    let graph = runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .unwrap()
        .unwrap();
    let task = &graph.tasks[0].input;
    assert_eq!(task["task_kind"], "planning");
    assert_eq!(task["after_plan_confirmation"], "deliver_plan");
    assert_eq!(task["tool_options"]["requires_execution"], false);
    assert_eq!(
        task["tool_options"]["enabled_builtin_kinds"],
        json!(["CodeMaintainerRead"])
    );
}

#[tokio::test]
async fn legacy_git_evidence_does_not_require_a_tool_at_dispatch() {
    let runtime = runtime_with_parent().await;
    install_plan_first_policy(&runtime, true).await;
    let executor = LocalTaskToolExecutor::new(runtime.clone(), "user-1").unwrap();
    let mut call = invocation(json!({
        "title":"Inspect current changes",
        "objective":"Determine what changed in the working tree and index",
        "expected_outputs":["Change report"],
        "acceptance_criteria":["All current changes are supported by native evidence"],
        "requires_execution":false,
        "git_evidence":"snapshot_and_all_current_diffs"
    }));
    call.tool_name = CREATE_TASK_TOOL.into();
    let result = executor.execute_tool(&call).await.unwrap();
    assert!(
        matches!(result, LocalAgentToolOutcome::Succeeded { .. }),
        "{result:?}"
    );
    let graph = runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        graph.tasks[0].input["git_evidence"],
        "snapshot_and_all_current_diffs"
    );
    assert_eq!(
        graph.tasks[0].input["tool_options"]["enabled_builtin_kinds"],
        json!([])
    );
    assert_eq!(
        graph.tasks[0].input["acceptance_criteria"],
        call.arguments["acceptance_criteria"]
    );
    assert!(graph.tasks[0].input.get("required_evidence").is_none());
}

#[tokio::test]
async fn legacy_git_evidence_does_not_add_task_capabilities() {
    let runtime = runtime_with_parent().await;
    let executor = LocalTaskToolExecutor::new(runtime.clone(), "user-1").unwrap();
    let call = invocation(json!({
        "graph_goal":"Finish and deliver the change",
        "decomposition_rationale":"Delivery depends on implementation",
        "final_delivery_ref":"deliver",
        "tasks":[
            {
                "client_ref":"finish",
                "title":"Implement",
                "objective":"Finish the requested code change",
                "context_summary":"Work in the existing project",
                "expected_outputs":["Code change"],
                "acceptance_criteria":["Code is updated"],
                "requires_execution":true,
                "enabled_builtin_kinds":["CodeMaintainerWrite","CodeMaintainerRead"],
                "git_evidence":"snapshot_and_all_current_diffs"
            },
            {
                "client_ref":"deliver",
                "title":"Deliver",
                "objective":"Inspect and report the final changes",
                "context_summary":"Review the changes made by the implementation Task",
                "expected_outputs":["Delivery report"],
                "acceptance_criteria":["Report includes the final Git changes"],
                "requires_execution":true,
                "enabled_builtin_kinds":["TerminalController"],
                "git_evidence":"snapshot_and_all_current_diffs",
                "prerequisite_refs":["finish"]
            }
        ]
    }));
    let result = executor.execute_tool(&call).await.unwrap();
    assert!(
        matches!(result, LocalAgentToolOutcome::Succeeded { .. }),
        "{result:?}"
    );
    let graph = runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        graph.tasks[0].input["tool_options"]["enabled_builtin_kinds"],
        json!(["CodeMaintainerWrite", "CodeMaintainerRead"])
    );
    assert_eq!(
        graph.tasks[1].input["tool_options"]["enabled_builtin_kinds"],
        json!(["TerminalController"])
    );
}

#[tokio::test]
async fn explicit_plan_reference_overrides_the_turn_default() {
    let plan = json!({"plan_id":"plan-1", "revision":7, "confirmed_at_unix_ms":1000});
    let runtime = runtime_with_parent_requirement_plan(Some(plan)).await;
    let turn = runtime
        .get_run_for_host_worker("parent-run")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(confirmed_plan_reference(&turn, false, None).unwrap(), None);
    let exact = ConfirmedPlanRef {
        plan_id: "plan-1".into(),
        revision: 7,
    };
    let historical = ConfirmedPlanRef {
        revision: 6,
        ..exact.clone()
    };
    assert_eq!(
        confirmed_plan_reference(&turn, false, Some(historical.clone())).unwrap(),
        Some(historical.clone())
    );
    assert_eq!(
        confirmed_plan_reference(&turn, false, Some(exact.clone())).unwrap(),
        Some(exact.clone())
    );
    assert_eq!(
        confirmed_plan_reference(&turn, true, None).unwrap(),
        Some(exact.clone())
    );

    let mut resumed = turn;
    resumed.input["requirement_plan_binding"] = json!({"confirmed_for_this_run":true});
    assert_eq!(
        confirmed_plan_reference(&resumed, false, None).unwrap(),
        Some(exact)
    );
    assert_eq!(
        confirmed_plan_reference(&resumed, false, Some(historical.clone())).unwrap(),
        Some(historical.clone())
    );

    let task = |reference: &str| {
        json!({
            "client_ref": reference, "title": "Check proposal", "objective": "Verify the proposal",
            "expected_outputs": ["Review notes"], "requires_execution": false, "enabled_builtin_kinds": []
        })
    };
    let mut historical_task = task("historical");
    historical_task["confirmed_plan_ref"] = json!(historical);
    let call = invocation(json!({
        "graph_goal": "Review two revisions", "decomposition_rationale": "Separate revisions",
        "tasks": [historical_task, task("default")]
    }));
    let mut args: CreateTasksArgs = serde_json::from_value(call.arguments.clone()).unwrap();
    args.confirmed_plan_ref = confirmed_plan_reference(&resumed, false, None).unwrap();
    let batch = create_batch_graph(&call, &resumed, args, 8).unwrap();
    assert_eq!(
        batch.command.tasks[0].input["confirmed_plan_ref"]["revision"],
        6
    );
    assert_eq!(
        batch.command.tasks[1].input["confirmed_plan_ref"]["revision"],
        7
    );
}

#[tokio::test]
async fn installed_but_inactive_plugin_task_policy_does_not_change_task_creation() {
    let runtime = runtime_with_parent().await;
    install_plan_first_policy(&runtime, false).await;
    let executor = LocalTaskToolExecutor::new(runtime, "user-1").unwrap();
    let mut call = invocation(json!({
        "title": "Inspect",
        "objective": "Inspect the requested behavior",
        "expected_outputs": ["Inspection report"],
        "acceptance_criteria": ["Report cites observed evidence"],
        "requires_execution": false,
        "enabled_builtin_kinds": ["CodeMaintainerRead"]
    }));
    call.tool_name = CREATE_TASK_TOOL.into();
    assert!(matches!(
        executor.execute_tool(&call).await.unwrap(),
        LocalAgentToolOutcome::Succeeded { .. }
    ));
}

#[tokio::test]
async fn invalid_single_contracts_and_capabilities_fail_before_write_and_can_be_repaired() {
    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
    let valid = json!({"title": "Inspect", "objective": "Read configuration", "expected_outputs": ["Configuration report"],
        "acceptance_criteria": ["Report cites source evidence"], "requires_execution": false, "enabled_builtin_kinds": ["CodeMaintainerRead"]});
    let mut empty = valid.clone();
    empty["expected_outputs"] = json!([]);
    let mut unknown = valid.clone();
    unknown["enabled_builtin_kinds"] = json!(["ImaginaryCapability"]);
    let mut unsafe_write = valid.clone();
    unsafe_write["enabled_builtin_kinds"] = json!(["CodeMaintainerWrite"]);
    let mut typo = valid.clone();
    typo["acceptence_criteria"] = json!(["typo"]);
    let mut forged = valid.clone();
    forged["plugin_release_snapshots"] = json!([]);
    let mut invalid_path = valid.clone();
    invalid_path["owned_paths"] = json!(["../outside"]);
    for arguments in [empty, unknown, unsafe_write, typo, forged, invalid_path] {
        let mut call = invocation(arguments);
        call.tool_name = CREATE_TASK_TOOL.into();
        assert!(!preparation_error(executor.execute_tool(&call).await.unwrap()).is_empty());
        assert!(executor
            .runtime
            .task_graph_by_id("user-1", "local-task-graph-invocation-1")
            .await
            .unwrap()
            .is_none());
    }
    let mut call = invocation(valid);
    call.tool_name = CREATE_TASK_TOOL.into();
    assert!(matches!(
        executor.execute_tool(&call).await.unwrap(),
        LocalAgentToolOutcome::Succeeded { .. }
    ));
}

#[tokio::test]
async fn optional_notepad_uses_selected_capabilities_without_a_quote() {
    let executor = LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").unwrap();
    let mut call = invocation(json!({
        "objective": "Record the requested note",
        "expected_outputs": ["Saved note"],
        "enabled_builtin_kinds": ["Notepad"]
    }));
    call.tool_name = CREATE_TASK_TOOL.into();
    assert!(matches!(
        executor.execute_tool(&call).await.unwrap(),
        LocalAgentToolOutcome::Succeeded { .. }
    ));
}

#[test]
fn project_inspection_task_prompt_does_not_append_a_fixed_checklist() {
    let prompt = task_prompt(
        "zh-CN",
        "检查当前项目",
        "给出项目概览",
        Some("无需额外历史信息；以当前项目源码与测试作为依据。"),
        &["项目检查报告".to_string()],
        &["报告引用源码与测试证据".to_string()],
        &Value::Null,
    )
    .expect("task prompt");

    assert_eq!(prompt, concat!(
        "任务目标：\n检查当前项目\n\n任务说明：\n给出项目概览",
        "\n\n精选上下文（最小且自包含的来源上下文）：\n无需额外历史信息；以当前项目源码与测试作为依据。",
        "\n\n预期输出:\n- 项目检查报告\n\n\n验收标准:\n- 报告引用源码与测试证据\n"
    ));
}

#[tokio::test]
async fn task_tool_inherits_the_chat_model_even_with_a_legacy_override() {
    let runtime = runtime_with_parent().await;
    runtime
        .try_handle(envelope(
            "publish-model-2".to_string(),
            HostCommand::PutModelConfigSnapshot(PutModelConfigSnapshotCommand {
                snapshot: LocalModelConfigSnapshot {
                    owner_user_id: "user-1".to_string(),
                    model_config_ref: "model-2".to_string(),
                    model_config_revision: "revision-2".to_string(),
                    model_capability_revision: "capability-v1".to_string(),
                    context_window_tokens: 200_000,
                    output_reserve_tokens: 30_000,
                    protocol_overhead_estimator_id: "responses-json-v1".to_string(),
                    tokenizer_id: Some("o200k_base".to_string()),
                    credential_ref: "keychain:model/model-2".to_string(),
                    base_url: "https://api.example.test/v1".to_string(),
                    model: "example-model".to_string(),
                    provider: "openai".to_string(),
                    supports_responses: true,
                    supports_images: Some(true),
                    instructions: None,
                    temperature: None,
                    max_output_tokens: None,
                    thinking_level: None,
                    include_prompt_cache_retention: false,
                    request_body_limit_bytes: None,
                    max_transient_retries: None,
                    responses_compaction_threshold: Some(170_000),
                    output_format: None,
                },
            }),
        ))
        .await
        .expect("publish model snapshot");
    let executor = LocalTaskToolExecutor::new(runtime, "user-1").expect("executor");
    let mut invocation = invocation(json!({
        "title": "Task",
        "objective": "Do work",
        "expected_outputs": ["Completed work"],
        "acceptance_criteria": ["Work is complete"],
        "default_model_config_id": "model-2",
        "thinking_level": "high",
        "requires_execution": false,
        "enabled_builtin_kinds": []
    }));
    invocation.tool_name = CREATE_TASK_TOOL.to_string();

    let LocalAgentToolOutcome::Succeeded { output } = executor
        .execute_tool(&invocation)
        .await
        .expect("create task with the chat model")
    else {
        panic!("expected success")
    };
    let task_id = output["id"].as_str().expect("task id");
    let graph = executor
        .runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .expect("load graph")
        .expect("graph");
    let task = graph
        .tasks
        .iter()
        .find(|task| task.task_id == task_id)
        .expect("task");
    assert_eq!(task.model_config_ref, "model-1");
    assert_eq!(task.model_config_revision, "revision-1");
    assert_eq!(
        task.input["runtime_settings"],
        json!({
            "selected_thinking_level": "high",
            "reasoning_enabled": true
        })
    );
}

#[tokio::test]
async fn task_tool_inherits_the_chat_model_with_an_empty_legacy_allowlist() {
    let runtime = runtime_with_parent().await;
    runtime
        .try_handle(envelope(
            "publish-required-task-model-policy".to_string(),
            HostCommand::PutCapabilityPolicySnapshot(PutCapabilityPolicySnapshotCommand {
                snapshot: LocalCapabilityPolicySnapshot {
                    owner_user_id: "user-1".to_string(),
                    profile_key: "task_policy_internal".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    instructions: Some(
                        json!({
                            "allowed_model_config_ids": []
                        })
                        .to_string(),
                    ),
                    prefixed_input_items: Vec::new(),
                    tools: Vec::new(),
                },
            }),
        ))
        .await
        .expect("publish required Task model policy");
    let executor = LocalTaskToolExecutor::new(runtime, "user-1").expect("executor");
    let mut invocation = invocation(json!({
        "title": "Task",
        "objective": "Do work",
        "expected_outputs": ["Completed work"],
        "acceptance_criteria": ["Work is complete"],
        "requires_execution": false,
        "enabled_builtin_kinds": []
    }));
    invocation.tool_name = CREATE_TASK_TOOL.to_string();

    let LocalAgentToolOutcome::Succeeded { output } = executor
        .execute_tool(&invocation)
        .await
        .expect("create Task with the chat model")
    else {
        panic!("expected success")
    };
    let task_id = output["id"].as_str().expect("task id");
    let graph = executor
        .runtime
        .task_graph_by_id("user-1", "local-task-graph-invocation-1")
        .await
        .expect("load graph")
        .expect("graph");
    let task = graph
        .tasks
        .iter()
        .find(|task| task.task_id == task_id)
        .expect("task");
    assert_eq!(task.model_config_ref, "model-1");
    assert_eq!(task.model_config_revision, "revision-1");
}

#[test]
fn task_thinking_override_normalizes_disabled_aliases_and_rejects_unknown_levels() {
    assert_eq!(
        task_runtime_settings(Some("disabled")).expect("disabled override"),
        json!({
            "selected_thinking_level": "none",
            "reasoning_enabled": false
        })
    );
    assert!(task_runtime_settings(Some("extreme")).is_err());
    assert_eq!(
        task_runtime_settings(None).expect("default thinking"),
        Value::Null
    );
}

#[tokio::test]
async fn task_tool_rejects_an_empty_execution_prompt() {
    let executor =
        LocalTaskToolExecutor::new(runtime_with_parent().await, "user-1").expect("executor");
    let mut invocation = invocation(json!({
        "title": "Task",
        "objective": "   ",
        "expected_outputs": ["Completed work"],
        "acceptance_criteria": ["Work is complete"],
        "requires_execution": false,
        "enabled_builtin_kinds": []
    }));
    invocation.tool_name = CREATE_TASK_TOOL.to_string();
    let error = executor
        .execute_tool(&invocation)
        .await
        .expect("empty objective rejection precedes mutation");
    let error = preparation_error(error);
    assert!(error.contains("objective cannot be empty"));
}

#[tokio::test]
async fn task_tool_rejects_a_non_main_chat_parent() {
    let runtime = runtime_with_parent().await;
    runtime
        .try_handle(envelope(
            "create-task-parent".to_string(),
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "task-parent-run".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "task".to_string(),
                owner_entity_id: "task-1".to_string(),
                profile_key: "task_execution".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({"prompt": "do the work"}),
                max_iterations: 8,
            }),
        ))
        .await
        .expect("create task parent");
    let executor = LocalTaskToolExecutor::new(runtime, "user-1").expect("executor");
    let mut invocation = invocation(json!({
        "title": "Nested Task",
        "objective": "Create work from another Task",
        "requires_execution": false,
        "enabled_builtin_kinds": []
    }));
    invocation.run_id = "task-parent-run".to_string();
    invocation.tool_name = CREATE_TASK_TOOL.to_string();

    let error = executor
        .execute_tool(&invocation)
        .await
        .expect_err("Task execution must not create nested Tasks");

    assert!(error.contains("active local Main Chat"));
}

#[path = "task_tools_tests/batch.rs"]
mod batch;
#[path = "task_tools_tests/plugins.rs"]
mod plugins;
#[path = "task_tools_tests/single.rs"]
mod single;
