// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::Value;

pub fn callback_content_with_status(
    _title: &str,
    objective: &str,
    event: &str,
    terminal_outcome: Option<&Value>,
    english: bool,
    display_status: &str,
) -> String {
    if event == "task.completed" {
        return terminal_outcome
            .and_then(|outcome| full_delivery_detail(outcome, english))
            .or_else(|| sanitize_visible_detail(objective, english))
            .unwrap_or_else(|| completion_receipt(english));
    }
    let detail = user_visible_callback_detail(objective, event, terminal_outcome, english)
        .map(|(_, detail)| detail);
    let headline = if english {
        match event {
            "task.run.started" => "I've started working on it.".to_string(),
            "task.failed" if display_status == "evidence_incomplete" => {
                "I completed part of this, but couldn't verify everything yet.".to_string()
            }
            "task.failed" if display_status == "acceptance_failed" => {
                "The result didn't meet all the requirements.".to_string()
            }
            "task.failed" => "I couldn't complete this.".to_string(),
            "task.blocked" => "I can't continue yet.".to_string(),
            "task.cancelled" => "I've stopped working on it.".to_string(),
            _ => "I'm continuing to work on it.".to_string(),
        }
    } else {
        match event {
            "task.run.started" => "我已经开始处理了。".to_string(),
            "task.failed" if display_status == "evidence_incomplete" => {
                "我完成了一部分，但还有内容未核验。".to_string()
            }
            "task.failed" if display_status == "acceptance_failed" => {
                "结果未达到全部要求。".to_string()
            }
            "task.failed" => "我这次没有处理完成。".to_string(),
            "task.blocked" => "我暂时还无法继续处理。".to_string(),
            "task.cancelled" => "我已经停下来了。".to_string(),
            _ => "我还在继续处理。".to_string(),
        }
    };
    if matches!(event, "task.run.started" | "task.cancelled") {
        return headline;
    }
    let Some(detail) = detail else {
        return headline;
    };
    format!("{headline}\n\n{detail}")
}

pub fn user_visible_callback_detail(
    objective: &str,
    event: &str,
    terminal_outcome: Option<&Value>,
    english: bool,
) -> Option<(&'static str, String)> {
    if event == "task.completed" {
        return terminal_outcome
            .and_then(|outcome| full_delivery_detail(outcome, english))
            .map(|detail| ("delivery", detail))
            .or_else(|| {
                sanitize_visible_detail(objective, english).map(|detail| ("task_objective", detail))
            })
            .or_else(|| Some(("completion_receipt", completion_receipt(english))));
    }
    if matches!(event, "task.run.started" | "task.cancelled") {
        return None;
    }
    if terminal_outcome
        .and_then(|value| value.get("reason_code"))
        .and_then(Value::as_str)
        == Some("execution_interrupted")
        && !english
    {
        return Some(("error", "任务执行意外中断，无法确认当前步骤的结果。请先检查执行记录，再决定是否重试，避免重复操作。".into()));
    }
    terminal_outcome
        .and_then(visible_detail_with_source)
        .and_then(|(source, detail)| {
            sanitize_visible_detail(&detail, english).map(|detail| (source, detail))
        })
}

fn completion_receipt(english: bool) -> String {
    if english {
        "I've finished working on it.".to_string()
    } else {
        "我已经处理完了。".to_string()
    }
}

fn visible_detail_with_source(value: &Value) -> Option<(&'static str, String)> {
    let object = value.as_object()?;
    for key in [
        "result_summary",
        "content",
        "answer",
        "text",
        "error",
        "message",
        "reason",
    ] {
        if let Some(detail) = object
            .get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
        {
            return Some((key, detail.to_string()));
        }
    }
    object
        .get("report")
        .and_then(|report| {
            report
                .as_str()
                .or_else(|| report.get("content").and_then(Value::as_str))
        })
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(|detail| ("report", detail.to_string()))
}

// Deliver only the model's user-facing output, never the whole outcome/checkpoint.
// Unlike a lifecycle preview this retains Markdown, code and the complete report.
pub fn full_delivery_detail(value: &Value, english: bool) -> Option<String> {
    let object = value.as_object()?;
    let detail = ["report", "content", "answer", "text", "output"]
        .iter()
        .filter_map(|key| object.get(*key).and_then(Value::as_str))
        .chain(value.pointer("/report/content").and_then(Value::as_str))
        .chain(object.get("result_summary").and_then(Value::as_str))
        .find(|text| !text.trim().is_empty())?;
    let lines = detail
        .lines()
        .filter_map(|line| {
            let trimmed = line.trim();
            let lower = trimmed.to_ascii_lowercase();
            if callback_detail_line_is_internal(&lower)
                || lower.starts_with("[task outcome")
                || lower.starts_with("[tool boundary")
                || lower.starts_with("reasoning:")
                || lower.starts_with("tool_calls:")
                || lower.contains("invocation_id")
                || lower.contains("claim_token")
                || line_exposes_secret(trimmed)
            {
                return None;
            }
            let safe = if line
                .split_whitespace()
                .any(|token| looks_like_uuid(token.trim_matches(['`', ',', '.', ';', ':'])))
            {
                strip_internal_identifiers(line)
            } else {
                line.to_string()
            };
            Some(replace_internal_terms(&safe, english))
        })
        .collect::<Vec<_>>()
        .join("\n");
    let detail = lines.trim();
    (!detail.is_empty()).then(|| detail.to_string())
}

pub fn progress_callback_content_with_status(
    title: &str,
    event: &str,
    english: bool,
    display_status: &str,
) -> String {
    let title = sanitize_visible_detail(title, english)
        .map(|value| truncate_chars(&value.replace('\n', " "), 180))
        .unwrap_or_else(|| if english { "Task" } else { "任务" }.to_string());
    let state = match (english, event) {
        (true, "task.run.started") => "Started",
        (true, "task.completed") => "Completed",
        (true, "task.failed") if display_status == "evidence_incomplete" => {
            "Partially complete; not fully verified"
        }
        (true, "task.failed") if display_status == "acceptance_failed" => "Requirements not met",
        (true, "task.failed") if display_status == "execution_failed" => "Execution failed",
        (true, "task.failed") => "Not completed",
        (true, "task.blocked") => "Blocked — attention required",
        (true, "task.cancelled") => "Cancelled",
        (false, "task.run.started") => "已开始",
        (false, "task.completed") => "已完成",
        (false, "task.failed") if display_status == "evidence_incomplete" => "部分完成，尚未核验",
        (false, "task.failed") if display_status == "acceptance_failed" => "未通过验收",
        (false, "task.failed") if display_status == "execution_failed" => "执行失败",
        (false, "task.failed") => "未完成",
        (false, "task.blocked") => "阻塞，需要处理",
        (false, "task.cancelled") => "已取消",
        _ => "…",
    };
    if english {
        format!("{state}: {title}")
    } else {
        format!("{state}：{title}")
    }
}

pub fn sanitize_visible_detail(value: &str, english: bool) -> Option<String> {
    sanitize_visible_text(value, english)
}

fn sanitize_visible_text(value: &str, english: bool) -> Option<String> {
    let mut in_code_fence = false;
    let mut lines = Vec::new();
    for raw_line in value.lines() {
        let trimmed = raw_line.trim();
        if trimmed.starts_with("```") {
            in_code_fence = !in_code_fence;
            continue;
        }
        if in_code_fence || trimmed.is_empty() {
            continue;
        }
        let normalized = trimmed.to_ascii_lowercase();
        if callback_detail_line_is_internal(&normalized)
            || normalized.starts_with("[task outcome")
            || normalized.starts_with("[tool boundary")
            || normalized.starts_with("reasoning:")
            || normalized.starts_with("tool_calls:")
            || normalized.contains("invocation_id")
            || normalized.contains("claim_token")
        {
            continue;
        }
        // Model output often explains authentication code using identifiers such as
        // `access_token` or placeholders such as `Authorization: Bearer ...`. Those are
        // safe documentation, not credentials. Drop only lines that contain an assigned,
        // non-placeholder secret so one example cannot replace an otherwise successful
        // task callback with a misleading request-failed message.
        if line_exposes_secret(trimmed) {
            continue;
        }
        if lines.last().is_some_and(|line: &String| line == trimmed) {
            continue;
        }
        let line = replace_internal_terms(&strip_internal_identifiers(trimmed), english);
        let line = normalize_detail_spacing(&line);
        if !line.is_empty() {
            lines.push(line);
        }
    }
    let detail = lines.join("\n");
    (!detail.is_empty()).then_some(detail)
}

fn callback_detail_line_is_internal(line: &str) -> bool {
    [
        "requirement_id",
        "document_id",
        "work_item_id",
        "task_id",
        "run_id",
        "source_run_id",
        "source_turn_id",
        "source_user_message_id",
        "conversation_turn_id",
        "project_id",
        "parent_task_id",
        "tool_call_id",
        "model_config_id",
        "internal_trace",
        "trace=",
    ]
    .iter()
    .any(|key| line.contains(key))
}

fn line_exposes_secret(value: &str) -> bool {
    let lower = value.to_ascii_lowercase();
    if lower.contains("postgres://") {
        return true;
    }
    if bearer_secret_value(value, &lower) {
        return true;
    }
    if assigned_secret_value(value, &lower, "authorization", true) {
        return true;
    }
    [
        "x-api-key",
        "api_key",
        "api key",
        "password",
        "database_url",
        "access_token",
    ]
    .iter()
    .any(|key| assigned_secret_value(value, &lower, key, false))
}

fn assigned_secret_value(value: &str, lower: &str, key: &str, bearer_value: bool) -> bool {
    let mut offset = 0;
    while let Some(relative_index) = lower[offset..].find(key) {
        let key_end = offset + relative_index + key.len();
        let suffix = value[key_end..].trim_start_matches(|character: char| {
            character.is_whitespace() || matches!(character, '`' | '"' | '\'' | ']' | ')')
        });
        let Some(delimiter) = suffix.chars().next() else {
            return false;
        };
        if matches!(delimiter, ':' | '=') {
            let mut candidate = suffix[delimiter.len_utf8()..].trim_start();
            if bearer_value {
                let candidate_lower = candidate.to_ascii_lowercase();
                if let Some(remainder) = candidate_lower.strip_prefix("bearer") {
                    let bearer_bytes = candidate.len() - remainder.len();
                    candidate = candidate[bearer_bytes..].trim_start();
                }
            }
            if !secret_value_is_placeholder(candidate) {
                return true;
            }
        }
        offset = key_end;
    }
    false
}

fn bearer_secret_value(value: &str, lower: &str) -> bool {
    let mut offset = 0;
    while let Some(relative_index) = lower[offset..].find("bearer ") {
        let value_start = offset + relative_index + "bearer ".len();
        if !secret_value_is_placeholder(&value[value_start..]) {
            return true;
        }
        offset = value_start;
    }
    false
}

fn secret_value_is_placeholder(value: &str) -> bool {
    let token = value
        .split_whitespace()
        .next()
        .unwrap_or_default()
        .trim_matches(['`', '"', '\'', ',', ';']);
    if token.is_empty()
        || token
            .chars()
            .all(|character| matches!(character, '.' | '…' | '*'))
    {
        return true;
    }
    let normalized = token
        .trim_matches(['<', '>', '{', '}', '[', ']', '$'])
        .to_ascii_lowercase();
    matches!(
        normalized.as_str(),
        "token"
            | "access_token"
            | "api_key"
            | "apikey"
            | "password"
            | "secret"
            | "redacted"
            | "masked"
            | "placeholder"
    )
}

fn strip_internal_identifiers(value: &str) -> String {
    value
        .split_whitespace()
        .filter(|token| !looks_like_uuid(token.trim_matches(['`', ',', '.', ';', ':'])))
        .collect::<Vec<_>>()
        .join(" ")
}

fn looks_like_uuid(value: &str) -> bool {
    let parts = value.split('-').collect::<Vec<_>>();
    matches!(parts.as_slice(), [a, b, c, d, e]
        if (6..=8).contains(&a.len())
            && b.len() == 4 && c.len() == 4 && d.len() == 4
            && (10..=12).contains(&e.len())
            && parts.iter().all(|part| part.chars().all(|ch| ch.is_ascii_hexdigit())))
}

fn replace_internal_terms(value: &str, english: bool) -> String {
    let replacements = if english {
        [
            ("technical_overview", "technical overview"),
            ("implementation_plan", "implementation plan"),
            ("get_project_dependency_graph()", "project dependency check"),
            ("ready=true", "dependency graph is ready"),
        ]
    } else {
        [
            ("technical_overview", "技术概览"),
            ("implementation_plan", "实施计划"),
            ("get_project_dependency_graph()", "项目依赖关系检查"),
            ("ready=true", "依赖关系已就绪"),
        ]
    };
    replacements
        .into_iter()
        .fold(value.to_string(), |current, (from, to)| {
            current.replace(from, to)
        })
}

fn normalize_detail_spacing(value: &str) -> String {
    let mut normalized = value.replace('`', "").replace("-  ", "- ");
    while normalized.contains("  ") {
        normalized = normalized.replace("  ", " ");
    }
    normalized.trim().to_string()
}

pub fn truncate_chars(value: &str, max_chars: usize) -> String {
    let mut chars = value.chars();
    let prefix = chars.by_ref().take(max_chars).collect::<String>();
    if chars.next().is_some() {
        format!("{prefix}…")
    } else {
        prefix
    }
}

pub fn contains_cjk(value: &Value) -> bool {
    match value {
        Value::String(value) => value.chars().any(|character| {
            ('\u{3400}'..='\u{4dbf}').contains(&character)
                || ('\u{4e00}'..='\u{9fff}').contains(&character)
        }),
        Value::Array(values) => values.iter().any(contains_cjk),
        Value::Object(values) => values.values().any(contains_cjk),
        _ => false,
    }
}

pub fn callback_prefers_english(source_message: &Value, title: &str, objective: &str) -> bool {
    !contains_cjk(source_message)
        && !contains_cjk(&Value::String(title.to_string()))
        && !contains_cjk(&Value::String(objective.to_string()))
}
