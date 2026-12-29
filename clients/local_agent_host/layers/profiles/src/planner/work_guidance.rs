// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::{json, Value};

// Share the exact same product guidance with the macOS communication lanes.
// Keep project names, task reports and user text out of instruction templates.
macro_rules! prompt {
    ($name:literal, $lang:literal) => {
        include_str!(concat!(
            "../../../../../macos/Sources/ChatOSCore/AgentPrompts/",
            $lang,
            "/Shared/",
            $name,
            ".md"
        ))
    };
}

pub(super) fn attach(
    input: &Value,
    coordinator: bool,
    prefix: &mut Vec<Value>,
    current: &mut Vec<Value>,
) {
    let item = super::message_item(
        "system",
        Value::String(guidance(input, coordinator).to_string()),
    );
    // Durable Responses history already includes the initial prefix. A fresh graph
    // report arrives later, so place its instructions alongside that exact report.
    // Keep tool output pairs intact and later human corrections in their original order.
    if coordinator {
        if let Some(recovery) = input
            .get("task_graph_recovery")
            .filter(|v| v["type"] == "task_graph_recovery")
        {
            let report = super::message_item("system", Value::String(recovery.to_string()));
            if let Some(index) = current.iter().rposition(|value| value == &report) {
                if index == 0 || current[index - 1] != item {
                    current.insert(index, item);
                }
                return;
            }
        }
    }
    super::reassert_after_latest_compaction(current, &item, "work_guidance");
    prefix.push(item);
}

fn chinese(input: &Value) -> bool {
    input
        .get("prompt_language")
        .or_else(|| input.pointer("/ui_message_metadata/prompt_language"))
        .and_then(Value::as_str)
        == Some("zh-CN")
}

pub(super) fn project_docker(input: &Value) -> &'static str {
    if chinese(input) {
        prompt!("Project.Docker", "zh-CN")
    } else {
        prompt!("Project.Docker", "en-US")
    }
}

fn guidance(input: &Value, coordinator: bool) -> Value {
    let chinese = chinese(input);
    let mut parts = vec![if chinese {
        prompt!("Autonomy", "zh-CN")
    } else {
        prompt!("Autonomy", "en-US")
    }];
    if coordinator {
        parts.push(if chinese {
            prompt!("Delegation", "zh-CN")
        } else {
            prompt!("Delegation", "en-US")
        });
        if input
            .pointer("/task_graph_recovery/type")
            .and_then(Value::as_str)
            == Some("task_graph_recovery")
        {
            parts.push(if chinese {
                prompt!("Recovery", "zh-CN")
            } else {
                prompt!("Recovery", "en-US")
            });
        }
    }
    json!({"type":"work_guidance", "guidance":parts.join("\n")})
}

#[test]
fn language_and_recovery_are_run_scoped() {
    let mut input = json!({"message":"中文问题"});
    assert!(guidance(&input, true)["guidance"]
        .as_str()
        .unwrap()
        .contains("When delegating"));
    input["ui_message_metadata"] = json!({"prompt_language":"zh-CN"});
    input["task_graph_recovery"] = json!({"type":"task_graph_recovery"});
    assert!(guidance(&input, true)["guidance"]
        .as_str()
        .unwrap()
        .contains("接续"));
    assert!(!guidance(&input, false)["guidance"]
        .as_str()
        .unwrap()
        .contains("接续"));
    assert!(guidance(&input, false)["guidance"]
        .as_str()
        .unwrap()
        .contains("用户"));
}

#[test]
fn project_cleanup_uses_the_selected_language() {
    let english = project_docker(&json!({}));
    let chinese = project_docker(&json!({"prompt_language":"zh-CN"}));
    assert!(english.contains("compound commands"));
    assert!(chinese.contains("组合命令"));
    for text in [english, chinese] {
        for command in [
            "docker rm -f",
            "docker logs -f",
            "docker events",
            "docker stats --no-stream",
            "docker build -t",
            "docker volume create",
            "docker exec -d",
            "process_list",
            "get_recent_logs",
            "close_stdin=true",
            "docker compose --dry-run",
            "--build-arg",
            "docker cp",
            "docker run -d",
            "byte_offset",
            "docker network rm",
            "docker compose -p",
            "docker volume rm",
            "docker image rm",
            "--remove-orphans",
            "--subnet",
        ] {
            assert!(text.contains(command));
        }
    }
}
