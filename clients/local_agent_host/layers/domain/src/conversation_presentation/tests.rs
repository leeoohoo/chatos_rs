// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use serde_json::json;

fn fixture() -> LocalConversationHistoryPage {
    let envelope: Value = serde_json::from_str(include_str!(
        "../../../../../contracts/local-agent/v53/fixtures/conversation-presentation-success.json"
    ))
    .unwrap();
    serde_json::from_value(envelope["result"]["page"].clone()).unwrap()
}

#[test]
fn swift_reference_projection_matches_and_preserves_raw_audit_records() {
    let mut page = fixture();
    let expected = page.visible_replies.take().unwrap();
    page.messages.reverse();
    let raw = page.clone();
    project_history(&mut page);
    assert_eq!(page.visible_replies.take().unwrap(), expected);
    assert_eq!(page, raw);
}

#[test]
fn equal_generations_and_present_null_callback_keys_are_independent() {
    let mut page = fixture();
    let mut tied = page.messages[3].clone();
    tied.message_id = "tied".into();
    let mut callback = tied.clone();
    callback.message_id = "independent".into();
    callback.metadata["task_runner_async"] = Value::Null;
    callback.ordinal = 20;
    page.messages = vec![tied, page.messages[3].clone(), callback];
    project_history(&mut page);
    let replies = page.visible_replies.unwrap();
    assert_eq!(
        replies
            .iter()
            .map(|r| r.message_id.as_str())
            .collect::<Vec<_>>(),
        ["tied", "latest-main", "independent"]
    );
    assert_eq!(replies[2].replacement_key, None);
}

#[test]
fn mixed_transcripts_use_time_then_local_ordinal_without_comparing_memory_ordinals() {
    let mut page = fixture();
    page.messages[2].metadata["ui_history_local_ordinal"] = Value::Null;
    page.messages[3].metadata["ui_history_local_ordinal"] = json!("23");
    project_history(&mut page);
    let replies = page.visible_replies.unwrap();
    assert_eq!(replies[0].message_id, "latest-main");
    assert_eq!(replies[1].message_id, "callback");
}

#[test]
fn display_text_uses_safe_fields_and_legacy_task_fallbacks() {
    assert_eq!(
        display_text(&json!({"survey_id":"hidden","answers":["private"]})),
        ""
    );
    assert_eq!(
        display_text(&json!({"type":"task_graph_terminal","tasks":[
            {"title":"Build","status":"done"},{"title":"Check","terminal_outcome":{"report":"OK"}}
        ]})),
        "### Build\n\nBuild: done\n\n### Check\n\nOK"
    );
    assert_eq!(
        display_text(&json!({"type":"task_graph_terminal","delivery_text":" ",
        "summary":{"content":["one",null,"two"]},"tasks":[]})),
        "one\ntwo"
    );
}

#[test]
fn group_delivery_recovers_complete_markdown_only_from_the_matching_visible_run() {
    let mut page = fixture();
    let mut callback = page.messages[3].clone();
    callback.message_id = "report".into();
    callback.metadata = json!({"graph_id":"g","task_runner_async":{
        "task_id":"t","run_id":"r","event":"task.completed"
    }});
    let full = format!(
        "|服务|结果|\n|---|---|\n|SSO|{}|\n|末行|通过|",
        "详".repeat(17_000)
    );
    callback.content = json!(full);
    let preview = crate::task_callback_display::truncate_chars(&full, 420);
    let summary = format!("全部 1 个任务均已完成。\n\n- 构建 [已完成]：{preview}");
    let mut group = callback.clone();
    group.message_id = "task-graph:g:1".into();
    group.metadata = json!({"graph_id":"g"});
    group.content = json!({"type":"task_graph_terminal","summary":summary,"delivery_text":null,
        "tasks":[{"task_id":"t","run_id":"r","status":"succeeded","display_status":"completed",
        "title":"构建","summary":preview,"terminal_outcome":{"reasoning":"hidden"}}]});
    let mut previous = callback.clone();
    previous.message_id = "old".into();
    previous.metadata["task_runner_async"]["run_id"] = json!("old");
    previous.content = json!("wrong run");
    page.messages = vec![group, callback, previous];
    let raw = page.messages.clone();
    project_history(&mut page);
    let text = |page: &LocalConversationHistoryPage| {
        page.visible_replies
            .as_ref()
            .unwrap()
            .iter()
            .find(|r| r.message_id == "task-graph:g:1")
            .unwrap()
            .text
            .clone()
            .unwrap()
    };
    let expanded = text(&page);
    assert!(expanded.ends_with(&full));
    assert!(!expanded.contains("wrong run") && !expanded.contains("hidden"));
    assert_eq!(page.messages, raw);
    page.messages[0].content["delivery_text"] = json!("explicit delivery");
    project_history(&mut page);
    assert_eq!(text(&page), "explicit delivery");
    page.messages[0].content["delivery_text"] = json!(summary);
    page.messages[1].metadata["graph_id"] = json!("different");
    project_history(&mut page);
    assert_eq!(text(&page), summary);
}
