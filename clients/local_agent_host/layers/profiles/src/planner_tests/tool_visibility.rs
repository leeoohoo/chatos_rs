use super::*;

#[test]
fn task_tools_are_filtered_to_the_declared_minimum_capabilities() {
    let tools = vec![
        json!({"name": "read_file"}),
        json!({"name": "project_read"}),
        json!({"name": "project_git_snapshot"}),
        json!({"name": "project_git_diff"}),
        json!({"name": "commit_edit_session"}),
        json!({"name": "project_write"}),
        json!({"name": "execute_command"}),
        json!({"name": "terminal_exec"}),
        json!({"name": "requirement_survey_create"}),
        json!({"name": "notepad_read_note"}),
        json!({"name": "capability_search"}),
        json!({"name": "task_run_process_record_process"}),
    ];
    let input = json!({"tool_options": {
        "requires_execution": false,
        "enabled_builtin_kinds": ["CodeMaintainerRead"],
        "plugin_hints": []
    }});
    let filtered = task_scoped_tools(tools, &input).expect("filter Task tools");
    let names = filtered.iter().filter_map(tool_name).collect::<Vec<_>>();
    assert_eq!(
        names,
        vec![
            "read_file",
            "project_read",
            "project_git_snapshot",
            "project_git_diff",
            "capability_search",
            "task_run_process_record_process"
        ]
    );
}

#[test]
fn team_executor_tools_require_the_normalized_team_execution_context() {
    let tools = [
        "todo_get_context",
        "todo_progress_append",
        "todo_complete",
        "todo_block",
        "team_asset_list",
        "team_asset_get",
        "task_run_process_record_process",
    ]
    .map(|name| json!({"name": name}))
    .to_vec();
    let base = json!({
        "tool_options": {
            "requires_execution": true,
            "enabled_builtin_kinds": ["CodeMaintainerRead"],
            "plugin_hints": []
        },
        "agent_execution_context": {"schema_version": 2}
    });
    assert_eq!(
        task_scoped_tools(tools.clone(), &base)
            .expect("filter ordinary Task")
            .iter()
            .filter_map(tool_name)
            .collect::<Vec<_>>(),
        vec!["task_run_process_record_process"]
    );

    let mut executor = base;
    executor["team_executor_context"] = json!({"delivery_id": "delivery-1"});
    assert_eq!(
        task_scoped_tools(tools, &executor)
            .expect("filter team Executor")
            .iter()
            .filter_map(tool_name)
            .collect::<Vec<_>>(),
        vec![
            "todo_get_context",
            "todo_progress_append",
            "todo_complete",
            "todo_block",
            "team_asset_list",
            "team_asset_get",
        ]
    );
}

#[test]
fn plugin_tasks_cannot_use_notepad_as_a_writable_fallback() {
    let tools = [
        "notepad_list_folders",
        "notepad_list_notes",
        "notepad_read_note",
        "notepad_create_note",
        "notepad_update_note",
        "capability_invoke",
    ]
    .map(|name| json!({"name": name}))
    .to_vec();
    let input = json!({"tool_options": {
        "requires_execution": true,
        "enabled_builtin_kinds": ["Notepad"],
        "plugin_hints": [{"plugin_key": "solution-studio", "component_key": "solution-authoring-mcp"}]
    }});

    let filtered = task_scoped_tools(tools, &input).expect("filter Plugin Task tools");
    assert_eq!(
        filtered.iter().filter_map(tool_name).collect::<Vec<_>>(),
        vec![
            "notepad_list_folders",
            "notepad_list_notes",
            "notepad_read_note",
            "capability_invoke",
        ]
    );
}

#[test]
fn unified_skill_controls_follow_effective_task_capabilities() {
    let tools = [
        "capability_search",
        "capability_describe",
        "capability_invoke",
        "agent_skill_activate",
        "agent_skill_read_resource",
    ]
    .map(|name| json!({"name": name}))
    .to_vec();
    for (execution, kinds, plugins, external, expected) in [
        (false, json!([]), json!([]), json!([]), false),
        (false, json!(["Notepad"]), json!([]), json!([]), false),
        (
            false,
            json!(["CodeMaintainerRead"]),
            json!([]),
            json!([]),
            true,
        ),
        (
            false,
            json!(["CodeMaintainerWrite", "TerminalController"]),
            json!([]),
            json!([]),
            false,
        ),
        (
            true,
            json!(["CodeMaintainerWrite"]),
            json!([]),
            json!([]),
            true,
        ),
        (
            true,
            json!(["TerminalController"]),
            json!([]),
            json!([]),
            true,
        ),
        (
            false,
            json!([]),
            json!([{"plugin_key": "plugin-1", "component_key": "plugin-1-mcp"}]),
            json!([]),
            true,
        ),
        (false, json!([]), json!([]), json!(["mcp-1"]), true),
    ] {
        let filtered = task_scoped_tools(
            tools.clone(),
            &json!({"tool_options": {
                "requires_execution": execution, "enabled_builtin_kinds": kinds,
                "plugin_hints": plugins, "external_mcp_config_ids": external
            }}),
        )
        .expect("filter unified controls");
        assert_eq!(filtered, if expected { tools.clone() } else { vec![] });
    }
}

#[test]
fn ask_user_tools_are_available_only_when_the_required_capability_is_frozen() {
    let tools = vec![
        json!({"name": "ask_user_prompt_key_values"}),
        json!({"name": "ask_user_prompt_choices"}),
        json!({"name": "ask_user_prompt_mixed_form"}),
    ];
    let disabled = json!({"tool_options": {
        "requires_execution": false,
        "enabled_builtin_kinds": [],
        "plugin_hints": []
    }});
    assert!(task_scoped_tools(tools.clone(), &disabled)
        .expect("filter disabled Ask User")
        .is_empty());
    let enabled = json!({"tool_options": {
        "requires_execution": false,
        "enabled_builtin_kinds": ["AskUser"],
        "plugin_hints": []
    }});
    assert_eq!(
        task_scoped_tools(tools.clone(), &enabled).expect("filter enabled Ask User"),
        tools
    );
}

#[test]
fn windows_task_tools_follow_the_same_declared_capability_scope() {
    let tools = vec![
        json!({"name": "project_list"}),
        json!({"name": "project_read"}),
        json!({"name": "project_search"}),
        json!({"name": "project_write"}),
        json!({"name": "terminal_exec"}),
        json!({"name": "capability_search"}),
    ];
    let input = json!({"tool_options": {
        "requires_execution": true,
        "enabled_builtin_kinds": ["CodeMaintainerWrite", "CodeMaintainerRead"],
        "plugin_hints": []
    }});
    let filtered = task_scoped_tools(tools, &input).expect("filter Windows Task tools");
    assert_eq!(
        filtered.iter().filter_map(tool_name).collect::<Vec<_>>(),
        vec![
            "project_list",
            "project_read",
            "project_search",
            "project_write",
            "capability_search"
        ]
    );
}

#[test]
fn remote_connection_tools_require_both_selection_and_a_program_bound_connection() {
    let tools = vec![json!({"name": "remote_connection_controller_run_command"})];
    let input = json!({"tool_options": {
        "requires_execution": true,
        "enabled_builtin_kinds": ["RemoteConnectionController"],
        "plugin_hints": []
    }});
    assert!(task_scoped_tools(tools.clone(), &input)
        .expect("filter unbound remote tools")
        .is_empty());

    let mut bound = input;
    bound["remote_connection_id"] = json!("connection-1");
    assert_eq!(
        task_scoped_tools(tools.clone(), &bound).expect("filter bound remote tools"),
        tools
    );
}

#[test]
fn remote_transfer_permissions_distinguish_metadata_staging_and_database_writes() {
    let tools = vec![
        json!({"name": "remote_connection_controller_stat_file"}),
        json!({"name": "remote_connection_controller_download_to_staging"}),
        json!({"name": "remote_connection_controller_import_staged_file"}),
    ];
    let mut input = json!({
        "remote_connection_id": "server", "project_id": "project",
        "tool_options": {
            "requires_execution": false, "enabled_builtin_kinds": ["RemoteConnectionController"],
            "plugin_hints": []
        }
    });
    let check = |input: &Value, count: usize| {
        assert_eq!(
            task_scoped_tools(tools.clone(), input).expect("filter remote tools"),
            tools[..count]
        );
    };
    check(&input, 1);
    input["tool_options"]["requires_execution"] = json!(true);
    check(&input, 2);
    input["tool_options"]["enabled_builtin_kinds"] = json!([
        "RemoteConnectionController",
        "TerminalController",
        "CodeMaintainerWrite"
    ]);
    check(&input, 3);
    input["owned_paths"] = json!(["docs"]);
    check(&input, 2);
}

#[test]
fn task_attachment_tool_is_available_only_when_the_source_task_carries_attachments() {
    let tools = vec![
        json!({"name": "local_attachment_read"}),
        json!({"name": "task_run_process_record_process"}),
    ];
    let base = json!({"tool_options": {
        "requires_execution": false,
        "enabled_builtin_kinds": [],
        "plugin_hints": []
    }});
    let mut without_image = task_scoped_tools(tools.clone(), &base).unwrap();
    configure_attachment_tools(&mut without_image);
    assert_eq!(
        without_image
            .iter()
            .filter_map(tool_name)
            .collect::<Vec<_>>(),
        vec!["task_run_process_record_process"]
    );

    let mut with_attachment = base;
    with_attachment["attachments"] = json!([{
        "attachment_id": "attachment-1",
        "authorized_local_ref": "local-attachment:brief-1"
    }]);
    let mut with_image = task_scoped_tools(tools, &with_attachment).unwrap();
    configure_attachment_tools(&mut with_image);
    assert_eq!(
        with_image.iter().filter_map(tool_name).collect::<Vec<_>>(),
        vec![
            "local_attachment_read",
            "task_run_process_record_process",
            "read_image"
        ]
    );
    let image_tool = with_image
        .iter()
        .find(|tool| tool_name(tool) == Some("read_image"))
        .unwrap();
    assert_eq!(
        image_tool["parameters"]["required"],
        json!(["authorized_local_ref", "prompt"])
    );
}

#[test]
fn task_without_tool_options_is_rejected() {
    let tools = vec![
        json!({"name": "read_file"}),
        json!({"name": "execute_command"}),
    ];
    assert!(task_scoped_tools(tools, &json!({"prompt": "missing scope"})).is_err());
}

#[test]
fn delegated_task_keeps_the_same_optional_report_fields() {
    let tools = vec![
        json!({"name":"task_run_process_report_outcome","parameters":{"required":["result_status"]}}),
    ];
    let input = json!({"agent_direct_room_id":"r","acceptance_report_version":1,
        "tool_options":{"requires_execution":true,"enabled_builtin_kinds":["TerminalController"],"plugin_hints":[]}});
    let filtered = task_scoped_tools(tools, &input).unwrap();
    assert_eq!(
        filtered[0]["parameters"]["required"],
        json!(["result_status"])
    );
}

#[test]
fn direct_terminal_transports_follow_the_task_scope() {
    let tools = vec![json!({"name":"execute_command","parameters":{"properties":{
        "command":{},"use_bound_ssh":{},"use_project_git":{},"git_push_branch":{}
    }}})];
    let mut input = json!({"project_id":"p","agent_direct_room_id":"r","tool_options":{
        "requires_execution":true, "enabled_builtin_kinds":["TerminalController","CodeMaintainerRead"],"plugin_hints":[]}});
    let unpinned = task_scoped_tools(tools.clone(), &input).unwrap();
    assert_eq!(
        unpinned[0]["parameters"]["properties"],
        json!({"command":{}})
    );
    input["project_git_origin_sha256"] = json!("a".repeat(64));
    let read = task_scoped_tools(tools.clone(), &input).unwrap();
    assert_eq!(
        read[0]["parameters"]["properties"],
        json!({"command":{},"use_project_git":{}})
    );
    input["tool_options"]["enabled_builtin_kinds"] = json!([
        "TerminalController",
        "CodeMaintainerRead",
        "CodeMaintainerWrite",
        "RemoteConnectionController"
    ]);
    let unbound = task_scoped_tools(tools.clone(), &input).unwrap();
    assert!(unbound[0]
        .pointer("/parameters/properties/use_bound_ssh")
        .is_none());
    input["remote_connection_id"] = json!("server");
    let bound = task_scoped_tools(tools.clone(), &input).unwrap();
    assert_eq!(bound, tools);
}

#[test]
fn only_delegated_terminal_tasks_can_register_persistent_services() {
    let tools = vec![json!({"name":"execute_command","parameters":{"properties":{
        "command":{"type":"string"}, "service_name":{"type":"string"}
    }}})];
    let mut input = json!({"tool_options":{"requires_execution":true,
        "enabled_builtin_kinds":["TerminalController"],"plugin_hints":[]}});
    let ordinary = task_scoped_tools(tools.clone(), &input).unwrap();
    assert!(ordinary[0]
        .pointer("/parameters/properties/service_name")
        .is_none());
    input["agent_direct_room_id"] = json!("r");
    let delegated = task_scoped_tools(tools, &input).unwrap();
    assert!(delegated[0]
        .pointer("/parameters/properties/service_name")
        .is_some());
}
