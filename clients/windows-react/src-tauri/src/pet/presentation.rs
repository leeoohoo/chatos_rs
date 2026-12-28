use super::*;

pub(super) async fn fetch_presentation(
    manager: &HostManager,
    owner_user_id: &str,
    preferences: &PetPreferencesFile,
    language: &str,
    now_unix_ms: i64,
) -> Result<PetPresentationProjection, String> {
    let active = list_runs(manager, owner_user_id, LocalAgentRunListScope::Active, None).await?;
    let task_display_statuses = task_display_statuses(manager, owner_user_id, &active).await;
    let cutoff = now_unix_ms.saturating_sub(RECENT_TERMINAL_MILLISECONDS);
    let terminal = list_runs(
        manager,
        owner_user_id,
        LocalAgentRunListScope::Terminal,
        Some(cutoff),
    )
    .await?;
    project_presentation(
        owner_user_id,
        active,
        terminal,
        &task_display_statuses,
        preferences,
        language,
        now_unix_ms,
    )
}

pub(super) async fn task_display_statuses(
    manager: &HostManager,
    owner_user_id: &str,
    runs: &[LocalAgentRunSummary],
) -> BTreeMap<String, String> {
    let mut unresolved = runs
        .iter()
        .filter(|run| run.owner_entity_type == "task")
        .map(|run| run.owner_entity_id.clone())
        .collect::<BTreeSet<_>>();
    if unresolved.is_empty() {
        return BTreeMap::new();
    }
    let Ok(result) = manager
        .execute(HostCommand::ListTaskGraphs(ListTaskGraphsCommand {
            project_id: None,
            owner_user_id: owner_user_id.to_owned(),
            scope: LocalTaskGraphListScope::Active,
            source_entity_type: None,
            source_entity_id: None,
            before_updated_at_unix_ms: None,
            before_graph_id: None,
            limit: 100,
        }))
        .await
    else {
        return BTreeMap::new();
    };
    let HostResult::TaskGraphs { page } = result else {
        return BTreeMap::new();
    };
    let mut statuses = BTreeMap::new();
    for summary in page.graphs {
        if unresolved.is_empty() {
            break;
        }
        let Ok(result) = manager
            .execute(HostCommand::GetTaskGraph(GetTaskGraphCommand {
                owner_user_id: owner_user_id.to_owned(),
                graph_id: summary.graph_id.clone(),
            }))
            .await
        else {
            continue;
        };
        let HostResult::TaskGraph { graph } = result else {
            continue;
        };
        if graph.owner_user_id != owner_user_id || graph.graph_id != summary.graph_id {
            continue;
        }
        for task in graph.tasks {
            if unresolved.remove(&task.task_id) {
                statuses.insert(
                    task.task_id.clone(),
                    crate::run_inspector::display_status(&task),
                );
            }
        }
    }
    statuses
}

pub(super) async fn list_runs(
    manager: &HostManager,
    owner_user_id: &str,
    scope: LocalAgentRunListScope,
    updated_after_unix_ms: Option<i64>,
) -> Result<Vec<LocalAgentRunSummary>, String> {
    let result = manager
        .execute(HostCommand::ListRuns(ListRunsCommand {
            owner_user_id: owner_user_id.to_owned(),
            scope,
            status: None,
            updated_after_unix_ms,
            before_updated_at_unix_ms: None,
            before_run_id: None,
            limit: 100,
        }))
        .await?;
    let HostResult::Runs { page } = result else {
        return Err("Local Agent Host 返回了错误的宠物活动列表。".into());
    };
    Ok(page.runs)
}

pub(super) fn project_presentation(
    owner_user_id: &str,
    active: Vec<LocalAgentRunSummary>,
    terminal: Vec<LocalAgentRunSummary>,
    task_display_statuses: &BTreeMap<String, String>,
    preferences: &PetPreferencesFile,
    language: &str,
    now_unix_ms: i64,
) -> Result<PetPresentationProjection, String> {
    let cutoff = now_unix_ms.saturating_sub(RECENT_TERMINAL_MILLISECONDS);
    let mut runs = BTreeMap::new();
    for run in active.into_iter().chain(terminal) {
        if run.owner_user_id != owner_user_id
            || run.updated_at_unix_ms < 0
            || run.created_at_unix_ms < 0
            || run.version == 0
        {
            return Err("Local Agent Host 返回了无效的宠物活动。".into());
        }
        if run.status.is_terminal() && run.updated_at_unix_ms < cutoff {
            continue;
        }
        runs.entry(run.run_id.clone()).or_insert(run);
    }
    let mut activities = runs
        .into_values()
        .map(|run| {
            let display_status = (run.owner_entity_type == "task")
                .then(|| task_display_statuses.get(&run.owner_entity_id))
                .flatten()
                .map(String::as_str);
            project_activity(run, display_status)
        })
        .filter(|activity| preferences.show_process || activity.kind != "working")
        .filter(|activity| preferences.show_completions || activity.kind != "succeeded")
        .collect::<Vec<_>>();
    activities.sort_by(|left, right| {
        activity_priority(right.kind)
            .cmp(&activity_priority(left.kind))
            .then_with(|| right.updated_at_unix_ms.cmp(&left.updated_at_unix_ms))
    });
    let active_work_count = activities
        .iter()
        .filter(|activity| activity.kind == "working")
        .count()
        .try_into()
        .unwrap_or(u32::MAX);
    let attention_count = activities
        .iter()
        .filter(|activity| matches!(activity.kind, "waiting_for_user" | "reviewing" | "failed"))
        .count()
        .try_into()
        .unwrap_or(u32::MAX);
    let primary_activity = activities.into_iter().next();
    let animation_state = primary_activity
        .as_ref()
        .map(|activity| animation_state(activity.kind))
        .unwrap_or("idle");
    Ok(PetPresentationProjection {
        language: language.to_owned(),
        animation_state,
        primary_activity,
        active_work_count,
        attention_count,
    })
}

pub(super) fn project_activity(
    run: LocalAgentRunSummary,
    task_display_status: Option<&str>,
) -> PetActivityProjection {
    let task_gate = match task_display_status {
        Some("reviewing_followup") => Some("reviewing_followup"),
        Some("waiting_confirmation") => Some("waiting_confirmation"),
        _ => None,
    };
    let kind = match run.status {
        LocalAgentRunStatus::WaitingUser => "waiting_for_user",
        LocalAgentRunStatus::Paused | LocalAgentRunStatus::NeedsReview => "reviewing",
        LocalAgentRunStatus::Succeeded => "succeeded",
        LocalAgentRunStatus::Failed => "failed",
        LocalAgentRunStatus::Cancelled => "cancelled",
        _ => "working",
    };
    let detail_code = task_gate.or(match run.status {
        LocalAgentRunStatus::WaitingUser => Some("waiting_user"),
        LocalAgentRunStatus::WaitingToolResult => Some("waiting_tool"),
        LocalAgentRunStatus::RetryScheduled => Some("retry_scheduled"),
        LocalAgentRunStatus::Paused | LocalAgentRunStatus::NeedsReview => Some("needs_review"),
        _ => None,
    });
    PetActivityProjection {
        run_id: run.run_id,
        requirement_action: None,
        source: if run.profile_key == "main_chat" {
            "chat"
        } else {
            "task_execution"
        },
        kind,
        detail_code,
        updated_at_unix_ms: run.updated_at_unix_ms,
    }
}

pub(super) fn activity_priority(kind: &str) -> u8 {
    match kind {
        "waiting_for_user" => 5,
        "failed" => 4,
        "succeeded" => 3,
        "reviewing" => 2,
        "working" => 1,
        _ => 0,
    }
}

pub(super) fn animation_state(kind: &str) -> &'static str {
    match kind {
        "working" => "running",
        "reviewing" => "review",
        "waiting_for_user" => "waiting",
        "succeeded" => "succeeded",
        "failed" => "failed",
        _ => "idle",
    }
}

pub(super) fn idle_presentation(language: &str) -> PetPresentationProjection {
    PetPresentationProjection {
        language: language.to_owned(),
        animation_state: "idle",
        primary_activity: None,
        active_work_count: 0,
        attention_count: 0,
    }
}

pub(super) fn default_position(
    window: &tauri::WebviewWindow,
    logical_size: u16,
) -> Result<PhysicalPosition<i32>, String> {
    let monitor = window
        .primary_monitor()
        .map_err(|_| "无法读取主屏幕信息。".to_owned())?
        .ok_or_else(|| "没有可用的主屏幕。".to_owned())?;
    let area = monitor.work_area();
    let physical_size = (f64::from(logical_size) * monitor.scale_factor()).round() as i32;
    let width = i32::try_from(area.size.width).map_err(|_| "主屏幕尺寸无效。".to_owned())?;
    let height = i32::try_from(area.size.height).map_err(|_| "主屏幕尺寸无效。".to_owned())?;
    Ok(PhysicalPosition::new(
        area.position.x + width - physical_size - 30,
        area.position.y + height - physical_size - 48,
    ))
}
