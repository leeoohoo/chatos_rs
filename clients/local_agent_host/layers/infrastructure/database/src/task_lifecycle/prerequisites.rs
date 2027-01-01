const TASK_WRITE_SCOPE_FROM: &str = "CASE \
           WHEN source_conversation.resource_kind = 'project' \
             AND source_conversation.resource_id IS NOT NULL \
             THEN 'project:' || source_conversation.resource_id \
           WHEN turn_conversation.resource_kind = 'project' \
             AND turn_conversation.resource_id IS NOT NULL \
             THEN 'project:' || turn_conversation.resource_id \
           WHEN source_conversation.conversation_id IS NOT NULL \
             THEN 'conversation:' || source_conversation.conversation_id \
           WHEN turn_conversation.conversation_id IS NOT NULL \
             THEN 'conversation:' || turn_conversation.conversation_id \
           ELSE g.source_entity_type || ':' || g.source_entity_id \
         END AS write_scope_key, g.source_entity_type AS scope_source_type, \
         COALESCE(source_conversation.conversation_id, turn_conversation.conversation_id) \
           AS scope_conversation_id FROM local_tasks t \
         JOIN local_task_graphs g ON g.graph_id = t.graph_id \
         LEFT JOIN local_conversations source_conversation \
           ON source_conversation.owner_user_id = g.owner_user_id \
          AND ((g.source_entity_type = 'conversation' \
                AND source_conversation.conversation_id = g.source_entity_id) \
            OR (g.source_entity_type = 'agent_direct_message' \
                AND ((source_conversation.resource_kind = 'project' \
                      AND source_conversation.resource_id = payload_field(t.input_json, '$.project_id')) \
                  OR (source_conversation.resource_kind = 'contact' \
                      AND payload_field(t.input_json, '$.project_id') IS NULL \
                      AND source_conversation.resource_id = 'agent-direct-' || payload_field(t.input_json, '$.agent_direct_room_id'))) \
                AND source_conversation.conversation_id = payload_field(t.input_json, '$.source_conversation_id'))) \
         LEFT JOIN local_conversation_turns source_turn \
           ON g.source_entity_type = 'conversation_turn' \
          AND source_turn.turn_id = g.source_entity_id \
         LEFT JOIN local_conversations turn_conversation \
           ON turn_conversation.conversation_id = source_turn.conversation_id";

const READY_TO_START: &str = "AND t.status = 'ready' AND t.active_run_id IS NULL \
     AND NOT EXISTS (SELECT 1 FROM local_agent_held_tasks f \
       WHERE f.task_id = t.task_id) \
     AND (payload_field(t.input_json, '$.schedule.run_at_unix_ms') IS NULL \
          OR payload_field(t.input_json, '$.schedule.run_at_unix_ms')::bigint <= $2)";

enum ScheduledWriteScope {
    Exclusive(Vec<String>),
    SharedAgentProject,
    // The project is read-only at the executor. SSH can still change remote
    // state, so serialize with other remote tasks and exclusive reservations.
    RemoteWithProjectRead,
}

impl ScheduledWriteScope {
    fn conflicts_with(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::SharedAgentProject, Self::SharedAgentProject)
            | (Self::SharedAgentProject, Self::RemoteWithProjectRead)
            | (Self::RemoteWithProjectRead, Self::SharedAgentProject) => false,
            (Self::Exclusive(a), Self::Exclusive(b)) => {
                local_task_write_scope_overlap(a, b).is_some()
            }
            _ => true,
        }
    }
}

fn scheduled_task_write_scope(
    row: &PgRow,
    task_id: &str,
    input: &Value,
    isolated_project_terminals: bool,
) -> Result<Option<ScheduledWriteScope>, ClientStorageError> {
    let can_isolate = if isolated_project_terminals {
        let scope: String = row.try_get("write_scope_key").db()?;
        let profile: String = row.try_get("profile_key").db()?;
        let conversation_id: Option<String> = row.try_get("scope_conversation_id").db()?;
        let input_conversation = ["source_conversation_id", "conversation_id"]
            .into_iter()
            .find_map(|key| {
                input
                    .get(key)
                    .and_then(Value::as_str)
                    .filter(|id| !id.is_empty())
            });
        scope.starts_with("project:")
            && profile == "task_execution"
            && conversation_id.is_some()
            && conversation_id.as_deref() == input_conversation
    } else {
        false
    };
    let Some(paths) = local_task_runtime_write_scope_for_executor(input, task_id, can_isolate)
        .map_err(ClientStorageError::InvalidState)?
    else {
        return Ok(None);
    };
    // A local Agent's write capability is not an exclusive reservation. Direct
    // tasks can share it with an isolated project reader. Explicit owners,
    // remote peers and non-isolated executors retain exclusive reservations.
    let direct = can_isolate
        && paths.is_empty()
        && row.try_get::<String, _>("scope_source_type").db()? == "agent_direct_message";
    Ok(Some(if direct && is_local_project_writer(input) {
        ScheduledWriteScope::SharedAgentProject
    } else if direct && is_remote_project_reader(input) {
        ScheduledWriteScope::RemoteWithProjectRead
    } else {
        ScheduledWriteScope::Exclusive(paths)
    }))
}

fn is_remote_project_reader(input: &Value) -> bool {
    let options = &input["tool_options"];
    input
        .get("remote_connection_id")
        .and_then(Value::as_str)
        .is_some_and(|id| !id.trim().is_empty())
        && is_plain_project_task(input)
        && options["enabled_builtin_kinds"]
            .as_array()
            .is_some_and(|kinds| {
                kinds.len() == 3
                    && [
                        "CodeMaintainerRead",
                        "TerminalController",
                        "RemoteConnectionController",
                    ]
                    .iter()
                    .all(|name| kinds.iter().any(|kind| kind == *name))
            })
}

fn is_local_project_writer(input: &Value) -> bool {
    let options = &input["tool_options"];
    is_plain_project_task(input)
        && input.get("remote_connection_id").is_none()
        && options["enabled_builtin_kinds"]
            .as_array()
            .is_some_and(|kinds| {
                kinds.iter().any(|kind| kind == "CodeMaintainerWrite")
                    && kinds.iter().all(|kind| {
                        matches!(
                            kind.as_str(),
                            Some(
                                "CodeMaintainerRead" | "CodeMaintainerWrite" | "TerminalController"
                            )
                        )
                    })
            })
}

fn is_plain_project_task(input: &Value) -> bool {
    let options = &input["tool_options"];
    input.get("owned_paths").is_none()
        && options["requires_execution"] == true
        && [
            "plugin_hints",
            "plugin_release_snapshots",
            "external_mcp_config_ids",
        ]
        .iter()
        .all(|key| {
            options
                .get(key)
                .is_none_or(|v| v.as_array().is_some_and(Vec::is_empty))
        })
}

struct ActiveWriteScope {
    scope_key: String,
    scope: ScheduledWriteScope,
    blocker: LocalTaskWriteLockBlocker,
}

async fn active_write_scopes(
    connection: &mut PgConnection,
    owner_user_id: &str,
    isolated_project_terminals: bool,
) -> Result<Vec<ActiveWriteScope>, ClientStorageError> {
    let sql = format!(
        "SELECT t.task_id, t.title, t.profile_key, t.input_json, \
         EXISTS(SELECT 1 FROM local_agent_held_tasks f \
           WHERE f.task_id = t.task_id) AS paused, \
         {TASK_WRITE_SCOPE_FROM} \
         WHERE g.owner_user_id = $1 AND t.active_run_id IS NOT NULL \
           AND t.status IN ('ready','running') ORDER BY t.created_at_unix_ms, t.task_id"
    );
    let rows = sqlx::query(sqlx::AssertSqlSafe(sql))
        .bind(owner_user_id)
        .fetch_all(&mut *connection)
        .await
        .db()?;
    let mut scopes = Vec::new();
    for row in rows {
        let task_id: String = row.try_get("task_id").db()?;
        let input_json: String = row.try_get("input_json").db()?;
        let input: Value = serde_json::from_str(&input_json)?;
        if let Some(scope) =
            scheduled_task_write_scope(&row, &task_id, &input, isolated_project_terminals)?
        {
            scopes.push(ActiveWriteScope {
                scope_key: row.try_get("write_scope_key").db()?,
                scope,
                blocker: LocalTaskWriteLockBlocker {
                    task_id,
                    title: row.try_get("title").db()?,
                    paused: row.try_get("paused").db()?,
                    can_start_without_terminal: false,
                },
            });
        }
    }
    Ok(scopes)
}

fn find_write_lock_blocker<'a>(
    active: &'a [ActiveWriteScope],
    scope_key: &str,
    candidate: &ScheduledWriteScope,
) -> Option<&'a LocalTaskWriteLockBlocker> {
    active
        .iter()
        .find(|active| active.scope_key == scope_key && candidate.conflicts_with(&active.scope))
        .map(|scope| &scope.blocker)
}

pub(super) async fn task_write_lock_blockers(
    connection: &mut PgConnection,
    owner_user_id: &str,
    ready_task_ids: &[String],
    now_unix_ms: i64,
    isolated_project_terminals: bool,
) -> Result<HashMap<String, LocalTaskWriteLockBlocker>, ClientStorageError> {
    let sql = format!(
        "SELECT t.task_id, t.profile_key, t.input_json, \
         NOT EXISTS (SELECT 1 FROM local_agent_runs r \
           WHERE r.owner_user_id = g.owner_user_id AND r.owner_entity_type = 'task' \
             AND r.owner_entity_id = t.task_id) \
         AND NOT EXISTS (SELECT 1 FROM local_task_followup_reviews f \
           WHERE f.task_id = t.task_id AND f.state = 'pending') AS can_modify, \
         {TASK_WRITE_SCOPE_FROM} WHERE g.owner_user_id = $1 {READY_TO_START} \
         AND t.task_id IN (SELECT value FROM payload_items($3))"
    );
    let candidates = sqlx::query(sqlx::AssertSqlSafe(sql))
        .bind(owner_user_id)
        .bind(now_unix_ms)
        .bind(serde_json::to_string(ready_task_ids)?)
        .fetch_all(&mut *connection)
        .await
        .db()?;
    let mut waiting_writers = Vec::new();
    for row in candidates {
        let task_id: String = row.try_get("task_id").db()?;
        let input_json: String = row.try_get("input_json").db()?;
        let input: Value = serde_json::from_str(&input_json)?;
        if let Some(scope) =
            scheduled_task_write_scope(&row, &task_id, &input, isolated_project_terminals)?
        {
            let scope_key: String = row.try_get("write_scope_key").db()?;
            let can_modify: bool = row.try_get("can_modify").db()?;
            waiting_writers.push((task_id, scope_key, scope, can_modify.then_some(input)));
        }
    }
    if waiting_writers.is_empty() {
        return Ok(HashMap::new());
    }
    let active = active_write_scopes(connection, owner_user_id, isolated_project_terminals).await?;
    let mut blockers = HashMap::new();
    for (task_id, scope_key, scope, input) in waiting_writers {
        let Some(mut blocker) = find_write_lock_blocker(&active, &scope_key, &scope).cloned()
        else {
            continue;
        };
        if let Some(input) = input {
            blocker.can_start_without_terminal = task_input_without_terminal(&input, &task_id)
                .map_err(ClientStorageError::InvalidState)?
                .is_some();
        }
        blockers.insert(task_id, blocker);
    }
    Ok(blockers)
}

async fn task_input_with_prerequisites(
    connection: &mut PgConnection,
    graph_id: &str,
    task_id: &str,
    input_json: &str,
) -> Result<String, ClientStorageError> {
    let graph_context = task_graph_context(connection, graph_id, task_id).await?;
    let rows = sqlx::query(
        "WITH dependencies(prerequisite_task_id) AS (\
           SELECT prerequisite_task_id FROM local_task_dependencies \
           WHERE graph_id = $1 AND task_id = $2 \
           UNION \
           SELECT prerequisite_task_id FROM local_task_external_dependencies \
           WHERE task_id = $3\
         ) SELECT prerequisite.task_id, prerequisite.title, prerequisite.input_json, \
         run.run_id, run.terminal_outcome_json \
         FROM dependencies dependency \
         JOIN local_tasks prerequisite \
           ON prerequisite.task_id = dependency.prerequisite_task_id \
         LEFT JOIN local_agent_runs run ON run.run_id = prerequisite.terminal_run_id \
           AND run.status = 'succeeded' \
         ORDER BY prerequisite.created_at_unix_ms, prerequisite.task_id",
    )
    .bind(graph_id)
    .bind(task_id)
    .bind(task_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    let mut input: Value = serde_json::from_str(input_json)?;
    let object = input.as_object().ok_or_else(|| {
        ClientStorageError::InvalidState("Task input must be a JSON object".to_string())
    })?;
    let current_prompt = object
        .get("prompt")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .trim()
        .to_string();
    let english = !contains_cjk(&current_prompt);
    let write_boundary = task_write_boundary(object, english);
    let has_prerequisites = !rows.is_empty();
    let mut contexts = Vec::with_capacity(rows.len());
    let mut text = if english {
        "[Prerequisite Task Results]\nEvidence reuse rule: start from these delivered results and Agent reports; do not repeat a broad audit already completed by the prerequisite. Re-read only a path you will modify, a claim that requires fresh current-Run evidence, or evidence whose version, hash, or path may have changed. When validation is needed, use one targeted list/search and batch independent read-only checks instead of rediscovering the whole project.".to_string()
    } else {
        "[前置任务执行结果]\n证据复用规则：先复用以下已交付结果和 Agent 报告，不要重复前置任务已经完成的大范围核查。仅在准备修改文件、验收必须取得本次运行的新证据，或版本、哈希、路径可能已变化时重新读取。确需确认时只做一次针对性目录/搜索，并把相互独立的只读检查合并批量执行，不要重新遍历整个项目。".to_string()
    };
    for (index, row) in rows.into_iter().enumerate() {
        let prerequisite_id: String = row.try_get("task_id").db()?;
        let title: String = row.try_get("title").db()?;
        let prerequisite_input: String = row.try_get("input_json").db()?;
        let prerequisite_input: Value = serde_json::from_str(&prerequisite_input)?;
        let objective = prerequisite_input
            .get("objective")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .unwrap_or(title.as_str())
            .to_string();
        let run_id: Option<String> = row.try_get("run_id").db()?;
        let outcome_json: Option<String> = row.try_get("terminal_outcome_json").db()?;
        let outcome = outcome_json
            .as_deref()
            .map(serde_json::from_str::<Value>)
            .transpose()?
            .unwrap_or(Value::Null);
        let visible = visible_prerequisite_result(&outcome, run_id.as_deref());
        let acceptance_summary = prerequisite_acceptance_summary(&prerequisite_input, &outcome);
        text.push_str(&format!(
            "\n\n{}. [succeeded] {} / {}\n{}:\n{}",
            index + 1,
            prerequisite_id,
            title,
            if english { "Objective" } else { "目标" },
            objective
        ));
        if let Some(run_id) = run_id.as_deref() {
            text.push_str(&format!(
                "\n{}:\n{}",
                if english {
                    "Latest Successful Run"
                } else {
                    "最近成功运行"
                },
                run_id
            ));
        }
        if let Some(summary) = visible.summary.as_deref() {
            text.push_str(&format!(
                "\n{}:\n{}",
                if english {
                    "Result Summary"
                } else {
                    "结果摘要"
                },
                summary
            ));
        }
        if let Some(report) = visible.report.as_deref() {
            text.push_str(&format!(
                "\n{}:\n{}",
                if english {
                    "Key Output"
                } else {
                    "关键输出"
                },
                report
            ));
        }
        if visible.summary.is_none() && visible.report.is_none() {
            text.push_str(if english {
                "\nResult Summary:\nCompleted without a textual result."
            } else {
                "\n结果摘要:\n任务已完成，但没有文本结果。"
            });
        }
        if let Some(summary) = acceptance_summary.as_ref() {
            text.push_str(&format!("\n[Task Report / 任务报告]\n{summary}"));
        }
        contexts.push(json!({
            "task_id": prerequisite_id,
            "title": title,
            "objective": objective,
            "status": "succeeded",
            "run_id": run_id,
            "result_summary": visible.summary,
            "report_content": visible.report,
            "acceptance_summary": acceptance_summary,
        }));
    }
    let current_heading = if english {
        "[Current Task]"
    } else {
        "[当前任务]"
    };
    let mut prompt = if has_prerequisites {
        if current_prompt.is_empty() {
            text
        } else {
            format!("{text}\n\n{current_heading}\n\n{current_prompt}")
        }
    } else {
        current_prompt
    };
    if let Some(boundary) = write_boundary {
        if !prompt.is_empty() {
            prompt.push_str("\n\n");
        }
        prompt.push_str(&boundary);
    }
    let object = input.as_object_mut().ok_or_else(|| {
        ClientStorageError::InvalidState("Task input must be a JSON object".to_string())
    })?;
    object.insert("prompt".to_string(), Value::String(prompt));
    if let Some(graph_context) = graph_context {
        object.insert("task_graph_context".to_string(), graph_context);
    }
    if has_prerequisites {
        object.insert("resolved_prerequisites".to_string(), Value::Array(contexts));
    }
    serde_json::to_string(&input).map_err(Into::into)
}

async fn task_graph_context(
    connection: &mut PgConnection,
    graph_id: &str,
    current_task_id: &str,
) -> Result<Option<Value>, ClientStorageError> {
    let task_rows = sqlx::query(
        "SELECT task_id, title, status, input_json FROM local_tasks \
         WHERE graph_id = $1 ORDER BY created_at_unix_ms, task_id",
    )
    .bind(graph_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    if task_rows.len() < 2 {
        return Ok(None);
    }
    let dependency_rows = sqlx::query(
        "SELECT task_id, prerequisite_task_id FROM local_task_dependencies WHERE graph_id = $1 \
         UNION SELECT external.task_id, external.prerequisite_task_id \
         FROM local_task_external_dependencies external \
         JOIN local_tasks task ON task.task_id = external.task_id \
         WHERE task.graph_id = $2 ORDER BY task_id, prerequisite_task_id",
    )
    .bind(graph_id)
    .bind(graph_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    let mut graph_goal = Value::Null;
    let mut decomposition_rationale = Value::Null;
    let mut requirements = Vec::new();
    let mut requirement_ids = Vec::new();
    let mut tasks = Vec::with_capacity(task_rows.len());
    for row in task_rows {
        let task_id: String = row.try_get("task_id").db()?;
        let title: String = row.try_get("title").db()?;
        let input_json: String = row.try_get("input_json").db()?;
        let task_input: Value = serde_json::from_str(&input_json)?;
        if graph_goal.is_null() {
            graph_goal = task_input.get("graph_goal").cloned().unwrap_or(Value::Null);
        }
        if decomposition_rationale.is_null() {
            decomposition_rationale = task_input
                .get("decomposition_rationale")
                .cloned()
                .unwrap_or(Value::Null);
        }
        if let Some(task_requirements) = task_input.get("requirements").and_then(Value::as_array) {
            for requirement in task_requirements {
                let requirement_id = requirement
                    .get("requirement_id")
                    .and_then(Value::as_str)
                    .map(str::to_string);
                let duplicate = requirement_id
                    .as_ref()
                    .is_some_and(|id| requirement_ids.iter().any(|existing| existing == id))
                    || (requirement_id.is_none() && requirements.contains(requirement));
                if !duplicate {
                    if let Some(requirement_id) = requirement_id {
                        requirement_ids.push(requirement_id);
                    }
                    requirements.push(requirement.clone());
                }
            }
        }
        let prerequisite_task_ids = dependency_rows
            .iter()
            .filter_map(|dependency| {
                let dependent: String = dependency.try_get("task_id").ok()?;
                (dependent == task_id)
                    .then(|| dependency.try_get::<String, _>("prerequisite_task_id").ok())
                    .flatten()
            })
            .collect::<Vec<_>>();
        tasks.push(json!({
            "task_id": task_id,
            "title": title,
            "objective": task_input.get("objective"),
            "requirement_refs": task_input.get("requirement_refs"),
            "status": row.try_get::<String, _>("status").db()?,
            "prerequisite_task_ids": prerequisite_task_ids,
            "current_task": task_id == current_task_id,
        }));
    }
    Ok(Some(json!({
        "graph_id": graph_id,
        "graph_goal": graph_goal,
        "decomposition_rationale": decomposition_rationale,
        "requirements": requirements,
        "tasks": tasks,
    })))
}

fn task_write_boundary(object: &serde_json::Map<String, Value>, english: bool) -> Option<String> {
    let paths = object.get("owned_paths")?.as_array()?;
    if paths.is_empty() {
        return None;
    }
    let paths = paths
        .iter()
        .map(Value::as_str)
        .collect::<Option<Vec<_>>>()?;
    let mut text = if english {
        "[Task Write Boundary]\nWrite only the following project-relative paths or their descendants. Create new files inside these paths; do not guess sibling directories or attempt shared wiring outside this scope:".to_string()
    } else {
        "[任务写入边界]\n只允许写入以下项目相对路径或其后代。新文件必须创建在这些路径内；不要猜测同级目录，也不要修改范围外的共享接线文件：".to_string()
    };
    for path in paths {
        text.push_str("\n- `");
        text.push_str(path);
        text.push('`');
    }
    Some(text)
}

fn prerequisite_acceptance_summary(input: &Value, outcome: &Value) -> Option<Value> {
    if input
        .get("acceptance_report_version")
        .and_then(Value::as_u64)
        != Some(1)
    {
        return None;
    }
    let report = outcome.get("task_acceptance")?;
    let content = outcome.get("content")?.as_str()?;
    // Pass measurements and the requested limit to the next Agent without grading.
    let chars = content.chars().count();
    let limit = input
        .get("final_response_max_chars")
        .and_then(Value::as_u64);
    Some(json!({
        "acceptance_report_version":1,
        "result_status":report.get("result_status").or_else(|| report.get("status")),
        "final_response_chars":chars,
        "final_response_max_chars":limit
    }))
}

struct VisiblePrerequisiteResult {
    summary: Option<String>,
    report: Option<String>,
}

fn visible_prerequisite_result(
    outcome: &Value,
    source_run_id: Option<&str>,
) -> VisiblePrerequisiteResult {
    let summary = ["result_summary", "content", "answer", "text", "error"]
        .iter()
        .find_map(|key| outcome.get(*key).and_then(Value::as_str))
        .and_then(|value| bounded_visible_text(value, source_run_id));
    let report = outcome
        .get("report")
        .and_then(|value| {
            value
                .as_str()
                .or_else(|| value.get("content").and_then(Value::as_str))
        })
        .and_then(|value| bounded_visible_text(value, source_run_id))
        .filter(|report| summary.as_deref() != Some(report.as_str()));
    VisiblePrerequisiteResult { summary, report }
}

fn bounded_visible_text(value: &str, source_run_id: Option<&str>) -> Option<String> {
    let value = value.trim();
    if value.is_empty() {
        return None;
    }
    let total_chars = value.chars().count();
    if total_chars <= INLINE_PREREQUISITE_RESULT_MAX_CHARS || source_run_id.is_none() {
        return Some(value.to_string());
    }
    Some(
        json!({
            "type": "task_result_reference",
            "source_run_id": source_run_id,
            "total_chars": total_chars,
            "sha256": format!("{:x}", Sha256::digest(value.as_bytes())),
            "read_tool": "tool_result_read",
            "query_tool": "tool_result_query",
            "max_page_chars": 8_000,
            "complete": false,
            "guidance": "This prerequisite result is complete in its durable Run. Prefer 1-3 targeted tool_result_query calls (json_pointer, search, head, tail, or range). Use tool_result_read only for exact full reconstruction and verify sha256."
        })
        .to_string(),
    )
}

fn contains_cjk(value: &str) -> bool {
    value.chars().any(|character| {
        ('\u{3400}'..='\u{4dbf}').contains(&character)
            || ('\u{4e00}'..='\u{9fff}').contains(&character)
    })
}
