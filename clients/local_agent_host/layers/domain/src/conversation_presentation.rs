// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Main Chat presentation. Keep raw generations and task payloads available for
//! audit, companion clients and native actions. Only this projection is coalesced.
use chatos_local_agent_protocol::{
    LocalConversationHistoryPage, LocalConversationMessageRecord as Message,
    LocalConversationMessageRole, LocalConversationReply as Reply,
};
use serde_json::Value;
use std::collections::HashMap;

pub fn project_history(page: &mut LocalConversationHistoryPage) {
    let mut by_turn: HashMap<&str, Vec<&Message>> = HashMap::new();
    for message in &page.messages {
        if message.role == LocalConversationMessageRole::Assistant {
            by_turn.entry(&message.turn_id).or_default().push(message);
        }
    }
    let mut replies = Vec::new();
    for turn in &page.turns {
        let Some(mut messages) = by_turn.remove(turn.turn_id.as_str()) else {
            continue;
        };
        // Follow the macOS order of operations. A graph generation excluded in
        // the first pass must never suppress another reply in the second pass.
        retain_latest(&mut messages, graph_id);
        retain_latest(&mut messages, main_run_id);
        let all_local = messages
            .iter()
            .all(|message| local_ordinal(message).is_some());
        messages.sort_by_cached_key(|message| {
            let ordinal = local_ordinal(message).unwrap_or(u64::MAX);
            (
                if all_local { ordinal } else { 0 },
                message.created_at_unix_ms,
                ordinal,
                message.ordinal,
            )
        });
        // Index only visible, user-facing reports in this turn. A retried task
        // can have several runs and graph generations with the same task ID.
        let reports = messages
            .iter()
            .filter_map(|message| {
                let callback = &message.metadata["task_runner_async"];
                if callback["event"] != "task.completed" {
                    return None;
                }
                let key = (
                    trimmed(&message.metadata["graph_id"])?,
                    trimmed(&callback["task_id"])?,
                    trimmed(&callback["run_id"])?,
                );
                Some((key, trimmed(&message.content)?))
            })
            .collect::<HashMap<_, _>>();
        for message in messages {
            append_replies(message, &reports, &mut replies);
        }
    }
    page.visible_replies = Some(replies);
}

fn retain_latest<'a>(messages: &mut Vec<&'a Message>, key: fn(&'a Message) -> Option<&'a str>) {
    let mut latest = HashMap::<&str, u64>::new();
    for &message in messages.iter() {
        if let Some(id) = key(message) {
            let ordinal = latest.entry(id).or_default();
            *ordinal = (*ordinal).max(message.ordinal);
        }
    }
    messages.retain(|message| key(message).is_none_or(|id| latest[id] == message.ordinal));
}

fn local_ordinal(message: &Message) -> Option<u64> {
    match message.metadata.get("ui_history_local_ordinal") {
        None => Some(message.ordinal),
        Some(value) => value.as_str()?.parse().ok(),
    }
}

fn trimmed(value: &Value) -> Option<&str> {
    value.as_str().map(str::trim).filter(|s| !s.is_empty())
}

fn graph_id(message: &Message) -> Option<&str> {
    if message.content["type"] != "task_graph_terminal" {
        return None;
    }
    trimmed(&message.metadata["graph_id"]).or_else(|| trimmed(&message.content["graph_id"]))
}

fn main_run_id(message: &Message) -> Option<&str> {
    // Key presence, even JSON null, distinguishes an independent task callback.
    if message.metadata.get("task_runner_async").is_some() {
        return None;
    }
    trimmed(&message.metadata["run_id"])
}

fn revision(value: &Value) -> Option<u64> {
    let number = value.as_f64()?;
    ((0.0..2_f64.powi(64)).contains(&number) && number.fract() == 0.0).then_some(number as u64)
}

type TaskReports<'a> = HashMap<(&'a str, &'a str, &'a str), &'a str>;

/// The stored summary deliberately limits each preview to 420 characters
/// and the whole group to 16k. Expand from the already sanitized callbacks,
/// never from raw outcomes, and keep Markdown blocks on their own lines.
fn expanded_delivery(
    message: &Message,
    summary: &str,
    tasks: &[Value],
    reports: &TaskReports<'_>,
) -> Option<String> {
    let graph = graph_id(message)?;
    if trimmed(&message.content["summary"]) != Some(summary) {
        return None;
    }
    let headline = summary.split_once("\n\n")?.0;
    let english = !super::task_callback_display::contains_cjk(&Value::String(headline.to_owned()));
    let mut output = headline.to_owned();
    let mut expanded = summary.chars().count() == 16_001 && summary.ends_with('…');
    for task in tasks {
        let title = trimmed(&task["title"])?;
        let status = trimmed(&task["display_status"]).or_else(|| trimmed(&task["status"]))?;
        let label = super::summary::localized_task_status(status, english);
        output.push_str(&format!("\n\n### {title} [{label}]"));
        let preview = trimmed(&task["summary"]);
        let report = trimmed(&task["run_id"]).and_then(|run| {
            reports
                .get(&(graph, trimmed(&task["task_id"])?, run))
                .copied()
        });
        if let Some(text) = report.or(preview) {
            expanded |= report.is_some() && (report != preview || text.contains('\n'));
            output.push_str("\n\n");
            output.push_str(text);
        }
    }
    expanded.then_some(output)
}

fn append_replies(message: &Message, reports: &TaskReports<'_>, replies: &mut Vec<Reply>) {
    let content = &message.content;
    let id = &message.message_id;
    let plan = if message.metadata["kind"] == "requirement_survey_status"
        && content["type"] == "requirement_survey_status"
    {
        revision(&content["plan_revision"])
    } else {
        None
    };
    let replacement_key = graph_id(message)
        .map(|graph| format!("graph:{graph}"))
        .or_else(|| plan.map(|_| format!("plan-review:{id}")))
        .or_else(|| main_run_id(message).map(|run| format!("run:{run}")));
    let callback = trimmed(&message.metadata["task_runner_async"]["task_id"]).is_some();
    let mut reply = Reply {
        message_id: id.clone(),
        display_id: id.clone(),
        replacement_key,
        text: None,
        task_index: None,
        expects_task_graph: callback || content["type"] == "task_graph_terminal",
    };
    if let Some(tasks) = content["tasks"]
        .as_array()
        .filter(|_| !callback && content["type"] == "task_graph_terminal")
    {
        if let Some(summary) =
            trimmed(&content["delivery_text"]).or_else(|| trimmed(&content["summary"]))
        {
            reply.text = Some(
                expanded_delivery(message, summary, tasks, reports)
                    .unwrap_or_else(|| summary.to_owned()),
            );
            replies.push(reply);
            return;
        }
        let start = replies.len();
        for (index, task) in tasks.iter().enumerate() {
            let Some(task_id) = trimmed(&task["task_id"]) else {
                continue;
            };
            let body = display_text(&task["terminal_outcome"]);
            let text = if body.trim().is_empty() {
                trimmed(&task["title"]).unwrap_or(task_id)
            } else {
                body.trim()
            };
            replies.push(Reply {
                display_id: format!("{id}::{task_id}"),
                text: Some(text.to_owned()),
                task_index: Some(index),
                ..reply.clone()
            });
        }
        if start != replies.len() {
            return;
        }
    } else if !callback {
        if let Some(version) = plan {
            reply.display_id = format!("{id}:{version}");
        }
    }
    if !content.is_string() {
        reply.text = Some(display_text(content));
    }
    replies.push(reply);
}

// Never stringify whole objects. They can contain internal IDs, tool inputs
// or survey answers that do not belong in the user-facing transcript.
fn display_text(value: &Value) -> String {
    match value {
        Value::Null => String::new(),
        Value::Bool(flag) => flag.to_string(),
        Value::Number(n) => n.as_f64().map(|n| format!("{n:?}")).unwrap_or_default(),
        Value::String(text) => text.clone(),
        Value::Array(values) => values
            .iter()
            .map(display_text)
            .filter(|text| !text.is_empty())
            .collect::<Vec<_>>()
            .join("\n"),
        Value::Object(_) => {
            if value["type"] == "requirement_survey_status" {
                if let Some(title) = trimmed(&value["survey_title"]) {
                    return survey_text(value, title);
                }
            }
            if value["type"] == "task_graph_terminal" {
                if let Some(delivery) = trimmed(&value["delivery_text"]) {
                    return delivery.to_owned();
                }
                let summary = display_text(&value["summary"]);
                if !summary.trim().is_empty() {
                    return summary.trim().to_owned();
                }
                if let Some(tasks) = value["tasks"].as_array() {
                    return task_text(tasks);
                }
            }
            for key in ["text", "content", "report", "answer", "error", "message"] {
                let text = display_text(&value[key]);
                if !text.trim().is_empty() {
                    return text.trim().to_owned();
                }
            }
            String::new()
        }
    }
}

fn task_text(tasks: &[Value]) -> String {
    let mut items = Vec::new();
    for task in tasks.iter().filter(|task| task.is_object()) {
        let title = display_text(&task["title"]);
        let mut body = display_text(&task["terminal_outcome"]);
        if body.is_empty() {
            let status = display_text(&task["status"]);
            body = [title.as_str(), &status]
                .into_iter()
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(": ");
        }
        items.push((title, body));
    }
    let single = items.len() == 1;
    items
        .into_iter()
        .map(|(title, body)| {
            if single || title.is_empty() {
                body
            } else {
                format!("### {title}\n\n{body}")
            }
        })
        .filter(|text| !text.is_empty())
        .collect::<Vec<_>>()
        .join("\n\n")
}

fn survey_text(value: &Value, title: &str) -> String {
    let version = revision(&value["plan_revision"])
        .map(|n| format!("第 {n} 版"))
        .unwrap_or_default();
    match value["status"].as_str() {
        Some("plan_waiting") => format!("方案{version}待你确认：{title}。请打开需求调研审阅并确认。"),
        Some("plan_confirmed") => format!("方案{version}已确认：{title}。"),
        Some("resolved") => format!("需求调研已提交：{title}。将根据你的回答整理需求与后续方案。"),
        Some("cancelled") => format!("需求调研已取消：{title}。本轮不再等待填写。"),
        _ => format!("已发起需求调研：{title}。请在左侧“需求调研”填写并提交，帮助我了解你的目标和想法；提交后整理需求与后续方案。"),
    }
}

#[cfg(test)]
mod tests;
