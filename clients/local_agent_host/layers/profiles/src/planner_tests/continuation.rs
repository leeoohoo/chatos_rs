use super::*;

#[test]
fn raw_file_output_sends_one_copy_of_numbered_source_to_the_model() {
    let checkpoint = json!({"response": {"request_input_items": [], "response_output_items": []}});
    let result = json!({
        "path": "example.txt",
        "content": "first\nsecond",
        "numbered_lines": [{"line": 1, "text": "first"}, {"line": 2, "text": "second"}],
        "sha256": "version-1",
    });
    for (source, deduplicated) in [
        (result.clone(), true),
        (
            {
                let mut source = result.clone();
                source["numbered_lines"][1]["text"] = json!("different");
                source
            },
            false,
        ),
        (
            {
                let mut source = result.clone();
                source["content"] = json!("first\r\nsecond");
                source
            },
            false,
        ),
    ] {
        let continuation = json!({
            "type": "tool_results",
            "invocations": [{
                "call_id": "call-read", "tool_name": "read_file_raw",
                "status": "succeeded", "result": source,
            }]
        });
        let claim = claim(checkpoint.clone(), Some(continuation));
        let (items, _) = durable_step_input(&claim, "message").unwrap();
        let output: Value = serde_json::from_str(items[0]["output"].as_str().unwrap()).unwrap();
        assert_eq!(output["numbered_lines"], source["numbered_lines"]);
        assert_eq!(output["sha256"], source["sha256"]);
        assert_eq!(output.get("content").is_none(), deduplicated);
        assert_eq!(
            claim.run.continuation_input.unwrap()["invocations"][0]["result"],
            source
        );
    }
}

#[test]
fn task_update_keeps_agent_advice_separate_from_the_actual_sender() {
    for sender in [Some("human"), Some("agent"), None] {
        let source =
            sender.map(|kind| json!({"sender_kind":kind,"content":"出问题就修，继续上线"}));
        let mut update = claim(
            Value::Null,
            Some(json!({
                "type":"guidance","guidance":[{"role":"agent","message":"Check staging first",
                    "source":source,"message_id":"private-routing-id"}]
            })),
        );
        update.run.owner_entity_type = "task".into();
        update.run.profile_key = TASK_EXECUTION_PROFILE_KEY.into();
        update.run.input = json!({"prompt":"上线"});
        let (items, _) = durable_step_input(&update, "prompt").unwrap();
        let advice = &items[1];
        assert_eq!(advice["role"], "assistant");
        assert!(message_has_json_type(advice, "task_context_update"));
        assert!(advice.to_string().contains("Check staging first"));
        assert!(!advice.to_string().contains("private-routing-id"));
        if let Some(kind) = sender {
            assert_eq!(items.len(), 3);
            assert_eq!(
                items[2]["role"],
                if kind == "human" { "user" } else { "assistant" }
            );
            assert!(items[2].to_string().contains("出问题就修，继续上线"));
            assert!(!items[2].to_string().contains("Check staging first"));
        } else {
            assert_eq!(items.len(), 2);
        }
    }
}

#[test]
fn an_agent_forwarding_the_exact_message_does_not_duplicate_the_turn() {
    let guidance = json!({"guidance":[{"role":"agent","message":"继续",
        "source":{"sender_kind":"human","content":"继续"}}]});
    let current = claim(Value::Null, Some(guidance));
    let (items, _) = durable_step_input(&current, "message").unwrap();
    assert_eq!(items.len(), 2);
    assert_eq!(items[1]["role"], "user");
    assert!(message_has_json_type(&items[1], "task_source_message"));
}

#[tokio::test]
async fn compacted_direct_task_restores_request_once_before_pending_correction() {
    let planner = ControlPlaneLocalAiStepPlanner::task_execution(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    );
    let mut current = claim(
        json!({"response":{"request_input_items":[{"type":"compaction","encrypted_content":"opaque"}],
            "response_output_items":[]}}),
        Some(
            json!({"type":"guidance","guidance":[{"role":"agent","message":"Check the build",
            "source":{"sender_kind":"human","content":"先别上线"}}]}),
        ),
    );
    current.run.profile_key = TASK_EXECUTION_PROFILE_KEY.into();
    current.run.owner_entity_type = "task".into();
    current.run.input = json!({
        "agent_direct_message_id":"original", "agent_direct_room_id":"room",
        "prompt":"Build and release", "source_sender_kind":"human", "source_user_message":"上线吧",
        "tool_options":{"requires_execution":false,"enabled_builtin_kinds":[],"plugin_hints":[]}
    });
    for _ in 0..2 {
        let request = planner.prepare_ai_step(&current).await.unwrap().request;
        let users: Vec<_> = request
            .current_input_items
            .iter()
            .filter(|item| item["role"] == "user")
            .collect();
        assert_eq!(users.len(), 2);
        assert!(users[0].to_string().contains("上线吧"));
        assert!(users[1].to_string().contains("先别上线"));
        current.run.checkpoint["response"]["request_input_items"] =
            Value::Array(request.current_input_items);
        current.run.continuation_input = None;
    }
}

#[test]
fn compacted_retry_appends_only_task_guidance_received_after_compaction() {
    let mut retry = claim(
        json!({"retry_input_items":[{"role":"user","content":"previous"}], "retry_guidance_count":1}),
        Some(json!({"type":"tool_results", "guidance":[
            {"message":"previous"}, {"message":"new evidence"}
        ]})),
    );
    retry.run.owner_entity_type = "task".into();
    retry.run.model_attempt = 2;
    let (items, _) = durable_step_input(&retry, "prompt").unwrap();
    assert_eq!(items.len(), 2);
    assert_eq!(items[1]["role"], "user");
    assert!(items[1].to_string().contains("new evidence"));
}

#[test]
fn retry_guidance_and_attachments_remain_durable() {
    let mut retry = claim(Value::Null, None);
    retry.run.model_attempt = 2;
    assert_eq!(
        durable_step_input(&retry, "message").expect("retry").1,
        "model_retry"
    );

    let guidance = Some(json!({
        "type": "guidance",
        "guidance": [{"message_id": "message-2", "message": "inspect tests", "attachments": []}]
    }));
    let (items, reason) =
        durable_step_input(&claim(Value::Null, guidance), "message").expect("guidance");
    assert_eq!(reason, "initial_request_with_guidance");
    assert_eq!(items.len(), 2);

    let mut attachment = claim(Value::Null, None);
    attachment.run.input = json!({
        "message": "",
        "attachments": [{
            "attachment_id": "attachment-1",
            "display_name": "brief.pdf",
            "media_type": "application/pdf",
            "byte_size": 42,
            "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "authorized_local_ref": "local-attachment:authority-1",
            "metadata": {"must_not_be_forwarded": true}
        }]
    });
    let (items, _) = durable_step_input(&attachment, "message").expect("attachment");
    let manifest = items[0]["content"][0]["text"].as_str().expect("manifest");
    assert!(manifest.contains("local-attachment:authority-1"));
    assert!(!manifest.contains("must_not_be_forwarded"));
}

#[test]
fn recovered_tool_results_keep_program_guidance_after_outputs() {
    let checkpoint = json!({"response": {
        "request_input_items": [{"role":"user", "content":"start"}],
        "response_output_items": [{
            "type":"function_call", "name":"wait_for_task_completion",
            "call_id":"call-wait", "arguments":"{}"
        }]
    }});
    let continuation = json!({
        "type":"tool_results",
        "invocations":[{
            "call_id":"call-wait", "tool_name":"wait_for_task_completion",
            "status":"succeeded", "result":{"status":"failed"}, "error":null
        }],
        "guidance":[{
            "role":"system", "message":"{\"type\":\"task_graph_recovery\"}",
            "attachments":[]
        }]
    });
    let (items, reason) = durable_step_input(&claim(checkpoint, Some(continuation)), "message")
        .expect("recovered tool continuation");

    assert_eq!(reason, "tool_results_with_guidance");
    assert_eq!(items[2]["type"], "function_call_output");
    assert_eq!(items[2]["call_id"], "call-wait");
    assert_eq!(items[3]["role"], "system");
    assert_eq!(items[3]["content"], "{\"type\":\"task_graph_recovery\"}");
}

#[tokio::test]
async fn recovery_guidance_survives_durable_tool_history_in_the_final_model_input() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    );
    let recovery =
        json!({"type":"task_graph_recovery","graph_id":"graph-1","recovery_generation":1});
    let mut current = claim(
        json!({"response":{
            "request_input_items":[{"role":"user","content":"finish this"}],
            "response_output_items":[{"type":"function_call","name":"wait_for_task_completion",
                "call_id":"wait","arguments":"{}"}]
        }}),
        Some(json!({
            "type":"tool_results",
            "invocations":[{"call_id":"wait","tool_name":"wait_for_task_completion",
                "status":"succeeded","result":{"accepted":true}}],
            "guidance":[
                {"role":"system","message":recovery.to_string(),"attachments":[]},
                {"message":"Keep the existing files","attachments":[]}
            ]
        })),
    );
    current.run.input["task_graph_recovery"] = recovery;
    current.run.input["ui_message_metadata"] = json!({"prompt_language":"zh-CN"});
    let request = planner.prepare_ai_step(&current).await.unwrap().request;
    let input = build_contextual_input(
        None,
        None,
        &request.prefixed_input_items,
        &request.current_input_items,
        request.model_request.input,
        None,
    )
    .await
    .unwrap();
    let items = input.as_array().unwrap();
    assert_eq!(items[2]["type"], "function_call_output");
    assert_eq!(items.last().unwrap()["content"], "Keep the existing files");
    assert_eq!(
        items
            .iter()
            .filter(|item| item["role"] == "system"
                && item["content"]
                    .as_str()
                    .is_some_and(|s| s.contains("接续原来的委托")))
            .count(),
        1
    );
}

#[test]
fn ask_user_resume_becomes_function_call_output_instead_of_a_new_user_message() {
    let checkpoint = json!({
        "response": {
            "request_input_items": [{"role": "user", "content": "build it"}],
            "response_output_items": [{
                "type": "function_call",
                "name": "ask_user_prompt_choices",
                "call_id": "ask-call-1",
                "arguments": "{}"
            }]
        }
    });
    let continuation = json!({
        "type": "resume",
        "reason": "ask_user_submitted",
        "input": {
            "source": "ask_user",
            "tool_call_id": "ask-call-1",
            "values": {},
            "selection": "local"
        }
    });
    let (items, reason) = durable_step_input(&claim(checkpoint, Some(continuation)), "message")
        .expect("Ask User continuation");
    assert_eq!(reason, "user_resume");
    let output = items.last().expect("function output");
    assert_eq!(output["type"], "function_call_output");
    assert_eq!(output["call_id"], "ask-call-1");
    assert!(output["output"]
        .as_str()
        .is_some_and(|value| value.contains("\"selection\":\"local\"")));
}

#[test]
fn workflow_control_resume_is_not_presented_as_user_input() {
    let checkpoint = json!({
        "response": {
            "request_input_items": [{"role": "user", "content": "give me a plan"}],
            "response_output_items": []
        }
    });
    let continuation = json!({
        "type": "resume",
        "reason": "requirement_plan_confirmed",
        "input": {
            "control_event": {"type": "requirement_plan_confirmed"},
            "requirement_plan": {"plan_id": "plan-1", "revision": 1}
        }
    });
    let (items, reason) = durable_step_input(&claim(checkpoint, Some(continuation)), "message")
        .expect("workflow continuation");
    assert_eq!(reason, "workflow_resume");
    let item = items.last().expect("control input");
    assert_eq!(item["role"], "system");
    assert!(item.to_string().contains("requirement_plan_confirmed"));
}

#[test]
fn survey_answers_resume_the_matching_tool_call_for_main_chat_and_task() {
    for profile in [MAIN_CHAT_PROFILE_KEY, TASK_EXECUTION_PROFILE_KEY] {
        let checkpoint = json!({"response": {
            "request_input_items": [{"role": "user", "content": "help define the project"}],
            "response_output_items": [{"type": "function_call", "name": "requirement_survey_create",
                "call_id": "survey-call-1", "arguments": "{}"}]
        }});
        let continuation = json!({"type": "requirement_survey_resolved", "survey_id": "survey-1",
            "answers": {"scope": "prototype", "editable": true}});
        let mut run_claim = claim(checkpoint, Some(continuation));
        run_claim.run.profile_key = profile.into();
        let (items, reason) = durable_step_input(&run_claim, "message").unwrap();
        assert_eq!(reason, "requirement_survey_resolved");
        let output = items.last().unwrap();
        assert_eq!(output["type"], "function_call_output");
        assert_eq!(output["call_id"], "survey-call-1");
        let value: Value = serde_json::from_str(output["output"].as_str().unwrap()).unwrap();
        assert_eq!(value["answers"]["scope"], "prototype");
        assert_eq!(value["answers"]["editable"], true);
        assert_eq!(items.len(), 3);
    }
    assert!(requirement_survey_output_item(&[], &json!({"answers": {}})).is_err());
    assert!(requirement_survey_output_item(
        &[json!({"type": "function_call",
        "name": "requirement_survey_create", "call_id": "call-1"})],
        &json!({})
    )
    .is_err());
}

#[test]
fn main_chat_reuses_skill_results_across_compaction_without_stopping_project_work() {
    let mut history = vec![json!({"role":"user","content":"inspect the project"})];
    let tools = [
        "agent_skill_activate",
        "agent_skill_read_resource",
        "list_tasks",
        "tool_result_query",
        "create_task",
    ]
    .map(|name| json!({"type":"function","name":name}))
    .to_vec();
    let activate = json!({"activated":true,"skill_ref":"inspect","instructions_sha256":"v1","instructions":"long guide","bundle_revision":"rev"});
    let page = json!({"skill_ref":"inspect","relative_path":"guide.md","sha256":"abc","offset":0,"returned_chars":10,"content":"first page"});
    let args = json!({"skill_ref":"inspect"});
    let read = json!({"skill_ref":"inspect","relative_path":"guide.md"});
    let mut next_page = page.clone();
    next_page["offset"] = json!(10);
    next_page["content"] = json!("other page");
    for (index, (name, arguments, result, expected_source)) in [
        ("agent_skill_activate", args.clone(), activate.clone(), None),
        (
            "agent_skill_read_resource",
            read.clone(),
            page.clone(),
            None,
        ),
        ("agent_skill_activate", args, activate, Some("call-0")),
        ("agent_skill_read_resource", read, page, Some("call-1")),
        (
            "agent_skill_read_resource",
            json!({"skill_ref":"inspect","relative_path":"guide.md","offset":10}),
            next_page,
            None,
        ),
    ]
    .into_iter()
    .enumerate()
    {
        let id = format!("call-{index}");
        let mut response = vec![
            json!({"type":"function_call","name":name,"call_id":id,"arguments":arguments.to_string()}),
        ];
        if index == 2 {
            response.insert(0, json!({"type":"compaction","encrypted_content":"opaque"}));
        }
        let mut claim = claim(
            json!({"response":{"request_input_items":history,"response_output_items":response}}),
            Some(
                json!({"type":"tool_results","invocations":[{"call_id":id,"tool_name":name,"arguments":arguments,"status":"succeeded","result":result}]}),
            ),
        );
        let (mut items, _) = durable_step_input(&claim, "message").unwrap();
        let mut available = tools.clone();
        discovery::prepare(&claim, &mut items, &mut available);
        let output = items.last().unwrap()["output"].as_str().unwrap();
        let markers = items
            .iter()
            .filter(|i| i["_meta"]["main_chat_discovery"].is_object())
            .collect::<Vec<_>>();
        assert_eq!(markers.len(), 1);
        assert!(markers[0]["content"].as_str().unwrap().contains("call-0"));
        if let Some(source) = expected_source {
            assert_eq!(
                serde_json::from_str::<Value>(output).unwrap()["source_call_id"],
                source
            );
            assert!(!available.iter().any(|t| t["name"] == name));
            assert!(available.iter().any(|t| t["name"] == "create_task"));
            assert!(available.iter().any(|t| t["name"] == "tool_result_query"));
            claim.run.model_attempt = 2;
            claim.run.checkpoint["retry_input_items"] = json!(items);
            let mut retry = items.clone();
            let mut retry_tools = tools.clone();
            discovery::prepare(&claim, &mut retry, &mut retry_tools);
            assert_eq!(retry, items);
            assert_eq!(retry_tools, available);
        } else {
            assert_eq!(serde_json::from_str::<Value>(output).unwrap(), result);
            assert_eq!(available, tools);
        }
        assert_eq!(
            claim.run.continuation_input.unwrap()["invocations"][0]["result"],
            result
        );
        history = items;
    }
}

#[test]
fn only_unchanged_empty_searches_are_paused_and_new_guidance_resets_them() {
    let mut history = vec![];
    for (index, (result, guidance, paused)) in [
        (json!([]), json!([]), false),
        (json!([]), json!([]), true),
        (json!([]), json!([{"message":"new user direction"}]), false),
        (json!([{"status":"running"}]), json!([]), false),
        (json!([]), json!([]), false),
        (json!([{"status":"running"}]), json!([]), false),
        (json!([]), json!([]), false),
    ]
    .into_iter()
    .enumerate()
    {
        let id = format!("search-{index}");
        let claim = claim(
            json!({"response":{"request_input_items":history,"response_output_items":[]}}),
            Some(
                json!({"type":"tool_results","guidance":guidance,"invocations":[{"call_id":id,"tool_name":"list_tasks","arguments":{},"status":"succeeded","result":result}]}),
            ),
        );
        let (mut items, _) = durable_step_input(&claim, "message").unwrap();
        let mut tools = vec![json!({"name":"list_tasks"})];
        discovery::prepare(&claim, &mut items, &mut tools);
        assert_eq!(tools.is_empty(), paused);
        history = items;
    }
}
