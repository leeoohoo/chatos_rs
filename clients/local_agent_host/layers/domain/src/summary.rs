// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::task_callback_display::{truncate_chars, user_visible_callback_detail};
use super::TaskDeliveryInput;
use chatos_local_agent_protocol::LocalTaskGraphStatus;
use chatos_local_agent_protocol::{LocalAgentRunRecord, LocalAgentRunStatus, LocalTaskStatus};
use serde_json::json;
use serde_json::Value;

// This is a presentation classification. Task status remains the scheduling truth.
pub fn task_display_status(
    task_status: &str,
    run_status: Option<&str>,
    terminal_outcome: Option<&Value>,
) -> &'static str {
    match task_status {
        "succeeded" => {
            let report = terminal_outcome.and_then(|outcome| outcome.get("task_acceptance"));
            let result_status = report.and_then(|report| {
                report
                    .get("result_status")
                    .or_else(|| report.get("status"))
                    .and_then(Value::as_str)
            });
            if result_status == Some("blocked") {
                return "result_blocked";
            }
            let checks = report
                .and_then(|report| report.get("acceptance_checks"))
                .and_then(Value::as_array);
            match checks {
                Some(checks)
                    if checks.iter().any(|check| {
                        check.get("status").and_then(Value::as_str) == Some("failed")
                    }) =>
                {
                    "acceptance_failed"
                }
                Some(checks)
                    if checks.iter().any(|check| {
                        check.get("status").and_then(Value::as_str) == Some("not_verified")
                    }) =>
                {
                    "evidence_incomplete"
                }
                // Match the Swift presentation order: an aggregate failure can mean
                // missing evidence, not necessarily a rejected acceptance check.
                _ if result_status == Some("failed") => "acceptance_failed",
                _ => "completed",
            }
        }
        "blocked" => "blocked",
        "cancelled" => "cancelled",
        "failed" if run_status == Some("failed") => "execution_failed",
        "failed" if run_status == Some("succeeded") => {
            let report = terminal_outcome.and_then(|outcome| outcome.get("task_acceptance"));
            let checks = report
                .filter(|report| {
                    report.get("status").and_then(Value::as_str) == Some("failed")
                        && report
                            .get("reason")
                            .and_then(Value::as_str)
                            .is_some_and(|reason| !reason.trim().is_empty())
                })
                .and_then(|report| report.get("acceptance_checks"))
                .and_then(Value::as_array)
                .filter(|checks| !checks.is_empty());
            match checks {
                Some(checks)
                    if checks.iter().any(|check| {
                        check.get("status").and_then(Value::as_str) == Some("failed")
                    }) =>
                {
                    "acceptance_failed"
                }
                Some(checks)
                    if checks.iter().any(|check| {
                        check.get("status").and_then(Value::as_str) == Some("not_verified")
                    }) =>
                {
                    "evidence_incomplete"
                }
                _ => "failed",
            }
        }
        "failed" => "failed",
        _ => "running",
    }
}

pub fn graph_delivery_text(status: LocalTaskGraphStatus, tasks: &[Value], english: bool) -> String {
    let mut text = graph_summary_text(status, tasks, english);
    for task in tasks {
        if let Some(delivery) = task["delivery"].as_str() {
            text.push_str(&format!(
                "\n\n### {}\n\n{delivery}",
                task["title"].as_str().unwrap_or("Task")
            ));
        }
    }
    text
}

pub fn graph_summary_text(status: LocalTaskGraphStatus, tasks: &[Value], english: bool) -> String {
    let count = |wanted: &str| {
        tasks
            .iter()
            .filter(|task| task.get("status").and_then(Value::as_str) == Some(wanted))
            .count()
    };
    let succeeded = count("succeeded");
    let failed = count("failed");
    let blocked = count("blocked");
    let cancelled = count("cancelled");
    let result_blocked = tasks
        .iter()
        .any(|task| task.get("display_status").and_then(Value::as_str) == Some("result_blocked"));
    let evidence_incomplete = tasks.iter().any(|task| {
        task.get("display_status").and_then(Value::as_str) == Some("evidence_incomplete")
    });
    let acceptance_failed = tasks.iter().any(|task| {
        task.get("display_status").and_then(Value::as_str) == Some("acceptance_failed")
    });
    let headline = if english {
        match status {
            LocalTaskGraphStatus::Succeeded if result_blocked => {
                "All tasks finished, but at least one delivery is blocked.".to_string()
            }
            LocalTaskGraphStatus::Succeeded if acceptance_failed => {
                "All tasks finished; acceptance found unmet requirements.".to_string()
            }
            LocalTaskGraphStatus::Succeeded if evidence_incomplete => {
                "All tasks finished; some acceptance evidence is still incomplete.".to_string()
            }
            LocalTaskGraphStatus::Succeeded => {
                format!("All {succeeded} tasks completed successfully.")
            }
            LocalTaskGraphStatus::Failed if result_blocked => {
                "The work stopped because a prerequisite delivery was blocked; dependent tasks did not start.".to_string()
            }
            LocalTaskGraphStatus::Failed if evidence_incomplete => {
                "The work has partial results; some items still need verification.".to_string()
            }
            LocalTaskGraphStatus::Failed if succeeded > 0 => format!(
                "The work finished with partial results: {succeeded} succeeded, {failed} failed, and {blocked} blocked."
            ),
            LocalTaskGraphStatus::Failed => format!(
                "I couldn't complete this work: {failed} failed and {blocked} blocked."
            ),
            LocalTaskGraphStatus::Cancelled => format!(
                "The work was stopped: {succeeded} succeeded and {cancelled} cancelled."
            ),
            LocalTaskGraphStatus::Pending | LocalTaskGraphStatus::Running => {
                "The work is still in progress.".to_string()
            }
        }
    } else {
        match status {
            LocalTaskGraphStatus::Succeeded if result_blocked => {
                "全部任务均已执行结束，但至少一项交付仍处于阻塞状态。".to_string()
            }
            LocalTaskGraphStatus::Succeeded if acceptance_failed => {
                "全部任务均已执行完成，但验收发现了未满足的要求。".to_string()
            }
            LocalTaskGraphStatus::Succeeded if evidence_incomplete => {
                "全部任务均已执行完成，但仍有验收证据不完整。".to_string()
            }
            LocalTaskGraphStatus::Succeeded => format!("全部 {succeeded} 个任务均已完成。"),
            LocalTaskGraphStatus::Failed if result_blocked => {
                "任务组因前置任务交付阻塞而停止，依赖任务没有启动。".to_string()
            }
            LocalTaskGraphStatus::Failed if evidence_incomplete => {
                "这组工作已有部分结果，但还有内容未核验。".to_string()
            }
            LocalTaskGraphStatus::Failed if succeeded > 0 => format!(
                "任务组已结束，但只有部分完成：{succeeded} 个成功，{failed} 个失败，{blocked} 个阻塞。"
            ),
            LocalTaskGraphStatus::Failed => {
                format!("任务组未能完成：{failed} 个失败，{blocked} 个阻塞。")
            }
            LocalTaskGraphStatus::Cancelled => {
                format!("任务组已停止：{succeeded} 个成功，{cancelled} 个取消。")
            }
            LocalTaskGraphStatus::Pending | LocalTaskGraphStatus::Running => {
                "任务组仍在处理中。".to_string()
            }
        }
    };
    let lines = tasks.iter().filter_map(|task| {
        let title = task.get("title").and_then(Value::as_str)?.trim();
        let status = task
            .get("display_status")
            .and_then(Value::as_str)
            .or_else(|| task.get("status").and_then(Value::as_str))
            .unwrap_or_default();
        let label = localized_task_status(status, english);
        let detail = task
            .get("summary")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty());
        Some(match detail {
            Some(detail) if english => format!("- {title} [{label}]: {detail}"),
            Some(detail) => format!("- {title} [{label}]：{detail}"),
            None => format!("- {title} [{label}]"),
        })
    });
    let details = lines.collect::<Vec<_>>().join("\n");
    truncate_chars(
        &if details.is_empty() {
            headline
        } else {
            format!("{headline}\n\n{details}")
        },
        16_000,
    )
}

fn localized_task_status(status: &str, english: bool) -> &'static str {
    match (english, status) {
        (true, "completed") => "completed",
        (true, "execution_failed") => "execution failed",
        (true, "acceptance_failed") => "requirements not met",
        (true, "evidence_incomplete") => "partially complete; not fully verified",
        (true, "result_blocked") => "execution ended; delivery blocked",
        (true, "dependency_blocked") => "not started; prerequisite not satisfied",
        (false, "completed") => "已完成",
        (false, "execution_failed") => "执行失败",
        (false, "acceptance_failed") => "未通过验收",
        (false, "evidence_incomplete") => "部分完成，尚未核验",
        (false, "result_blocked") => "执行结束，交付阻塞",
        (false, "dependency_blocked") => "未启动，前置任务未满足",
        (true, "succeeded") => "succeeded",
        (true, "failed") => "failed",
        (true, "blocked") => "blocked",
        (true, "cancelled") => "cancelled",
        (false, "succeeded") => "成功",
        (false, "failed") => "失败",
        (false, "blocked") => "阻塞",
        (false, "cancelled") => "取消",
        _ => "unknown",
    }
}

pub struct TaskSummary<'a> {
    pub task_id: &'a str,
    pub title: &'a str,
    pub status: LocalTaskStatus,
    pub has_prerequisites: bool,
    pub delivery: TaskDeliveryInput<'a>,
    pub run_id: Option<&'a str>,
    pub run: Option<&'a LocalAgentRunRecord>,
    pub reported_detail: Option<&'a Value>,
    pub review_detail: Option<&'a Value>,
}

impl TaskSummary<'_> {
    pub fn render(self, english: bool) -> Result<Value, String> {
        let Self {
            task_id,
            title,
            status,
            has_prerequisites,
            delivery,
            run_id,
            run,
            reported_detail,
            review_detail,
        } = self;
        let event = match status {
            LocalTaskStatus::Succeeded => "task.completed",
            LocalTaskStatus::Failed => "task.failed",
            LocalTaskStatus::Blocked => "task.blocked",
            LocalTaskStatus::Cancelled => "task.cancelled",
            LocalTaskStatus::Pending | LocalTaskStatus::Ready | LocalTaskStatus::Running => {
                return Err(format!(
                    "Task Graph summary contains active Task: {task_id}"
                ))
            }
        };
        let terminal_outcome =
            if run.is_some_and(|run| run.status == LocalAgentRunStatus::NeedsReview) {
                run.and_then(|run| run.terminal_outcome.as_ref())
                    .or(reported_detail)
                    .or(review_detail)
            } else if matches!(status, LocalTaskStatus::Failed | LocalTaskStatus::Blocked) {
                reported_detail.or_else(|| run.and_then(|run| run.terminal_outcome.as_ref()))
            } else {
                run.and_then(|run| run.terminal_outcome.as_ref())
            };
        let summary =
            user_visible_callback_detail(delivery.objective, event, terminal_outcome, english)
                .map(|(_, detail)| truncate_chars(&detail, 420));
        let display_status =
            if status == LocalTaskStatus::Blocked && run.is_none() && has_prerequisites {
                "dependency_blocked"
            } else {
                task_display_status(
                    status.as_str(),
                    run.map(|run| run.status.as_str()),
                    run.and_then(|run| run.terminal_outcome.as_ref()),
                )
            };
        Ok(json!({
            "task_id": task_id,
            "run_id": run_id,
            "title": title,
            "status": status,
            "display_status": display_status,
            "summary": summary,
            "blocker": reported_detail.and_then(|detail| detail.get("blocker")),
            // Keep the legacy field sanitized for older clients that expand graph payloads.
            "terminal_outcome": summary,
            "final_delivery": delivery.final_delivery,
            // Full reports are delivered separately. Preserve the field for old clients.
            "delivery": null,
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn progress_delivery_without_synthesis_includes_all_full_reports_in_one_text() {
        let first = format!("# 第一份\n{}\nFIRST_REPORT_END", "财务依据\n".repeat(2000));
        let second = "# 第二份\n完整独立结论\nSECOND_REPORT_END";
        let text = super::graph_delivery_text(
            LocalTaskGraphStatus::Succeeded,
            &[
                json!({"title": "流程", "status": "succeeded", "summary": "简述", "delivery": first}),
                json!({"title": "权限", "status": "succeeded", "summary": "简述", "delivery": second}),
            ],
            false,
        );
        assert!(text.contains("全部 2 个任务均已完成"));
        assert!(text.contains(&first));
        assert!(text.contains(second));
    }
}
