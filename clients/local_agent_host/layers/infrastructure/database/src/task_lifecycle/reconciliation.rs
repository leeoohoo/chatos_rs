pub(super) async fn reconcile_task_after_run(
    connection: &mut PgConnection,
    run: &LocalAgentRunRecord,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    if run.owner_entity_type != "task"
        || (!run.status.is_terminal() && run.status != LocalAgentRunStatus::NeedsReview)
    {
        return Ok(());
    }
    let reported_outcome = if run.status == LocalAgentRunStatus::Succeeded {
        reported_task_outcome(connection, &run.run_id).await?
    } else {
        None
    };
    // Keep the final text available to the Agent, but never unlock dependents
    // from a plain reply, an invalid report or an unverified success.
    let missing_evidence = run.status == LocalAgentRunStatus::Succeeded
        && chatos_local_agent_protocol::requires_task_outcome(&run.input)
        && reported_outcome.as_ref().is_none_or(|report| {
            report.result_status == "succeeded"
                && (report.reason.trim().is_empty()
                    || report
                        .final_response
                        .as_deref()
                        .is_none_or(|s| s.trim().is_empty())
                    || report.blocker.as_ref().is_some_and(|blocker| {
                        blocker.get("classification").and_then(Value::as_str)
                            != Some("handled_locally")
                    }))
        });
    let result_status = if missing_evidence {
        Some("blocked")
    } else {
        reported_outcome
            .as_ref()
            .map(|outcome| outcome.result_status.as_str())
    };
    let Some(task_status) =
        chatos_local_agent_domain::terminal_task_status(run.status, result_status)
    else {
        return Ok(());
    };
    let updated = sqlx::query(
        "UPDATE local_tasks SET status = $1, terminal_run_id = $2, active_run_id = NULL, version = version + 1, \
         updated_at_unix_ms = $3 WHERE task_id = $4 AND status IN ('ready','running') \
         AND active_run_id = $5",
    )
    .bind(task_status.as_str())
    .bind(&run.run_id)
    .bind(now_unix_ms)
    .bind(&run.owner_entity_id)
    .bind(&run.run_id)
    .execute(&mut *connection)
    .await
    .db()?;
    if updated.rows_affected() != 1 {
        return Err(ClientStorageError::Conflict(format!(
            "task run ownership changed: {}",
            run.owner_entity_id
        )));
    }
    if run.status == LocalAgentRunStatus::Cancelled {
        super::requirement_plan_store::release_cancelled_planning_head(
            connection,
            &run.owner_entity_id,
            now_unix_ms,
        )
        .await?;
    }
    let graph_id: String =
        sqlx::query_scalar("SELECT graph_id FROM local_tasks WHERE task_id = $1")
            .bind(&run.owner_entity_id)
            .fetch_one(&mut *connection)
            .await
            .db()?;
    if task_status == chatos_local_agent_protocol::LocalTaskStatus::Succeeded {
        // Only direct dependents can become eligible on a success. Recheck all
        // their internal and external prerequisites with the normal unlock rule.
        let sql = format!(
            "{UNLOCK_SATISFIED_SQL} AND task_id IN (\
               SELECT task_id FROM local_task_dependencies WHERE graph_id = $3 AND prerequisite_task_id = $4 \
               UNION SELECT task_id FROM local_task_external_dependencies WHERE prerequisite_task_id = $5)"
        );
        sqlx::query(sqlx::AssertSqlSafe(sql))
            .bind(now_unix_ms)
            .bind(&graph_id)
            .bind(&graph_id)
            .bind(&run.owner_entity_id)
            .bind(&run.owner_entity_id)
            .execute(&mut *connection)
            .await
            .db()?;
    } else {
        propagate_blocked(connection, &graph_id, now_unix_ms).await?;
    }
    PostgresClientStorage::insert_event(
        connection,
        &format!("task-reconciled:{}:{}", run.run_id, run.version),
        &run.run_id,
        "task_state_reconciled",
        &serde_json::json!({
            "graph_id": graph_id,
            "task_id": run.owner_entity_id,
            "status": task_status,
            "result_status": result_status,
            "missing_outcome_evidence": missing_evidence
        }),
        now_unix_ms,
    )
    .await
    .db()?;
    Ok(())
}

pub(super) async fn reported_task_outcome(
    connection: &mut PgConnection,
    run_id: &str,
) -> Result<Option<ReportedTaskOutcome>, ClientStorageError> {
    let stored: Option<String> = sqlx::query_scalar(
        "SELECT CASE
           WHEN COALESCE(payload_field(result_json, '$.result_status'),
                         payload_field(result_json, '$.status')) IS NOT NULL THEN result_json
           ELSE arguments_json END
         FROM local_agent_tool_invocations
         WHERE run_id = $1 AND tool_name = $2 AND status = 'succeeded'
           AND payload_field(result_json, '$.reported') IN ('true','1')
         ORDER BY insertion_order DESC LIMIT 1",
    )
    .bind(run_id)
    .bind(TASK_OUTCOME_REPORT_TOOL)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    let Some(stored) = stored else {
        return Ok(None);
    };
    let value: Value = serde_json::from_str(&stored)?;
    let result_status = value
        .get("result_status")
        .or_else(|| value.get("status"))
        .and_then(Value::as_str)
        .filter(|status| matches!(*status, "succeeded" | "failed" | "blocked"))
        .ok_or_else(|| {
            ClientStorageError::InvalidState(
                "stored Task outcome report has an invalid result_status".to_string(),
            )
        })?;
    let reason = value
        .get("reason")
        .and_then(Value::as_str)
        .unwrap_or_default();
    Ok(Some(ReportedTaskOutcome {
        result_status: result_status.to_string(),
        reason: reason.to_string(),
        blocker: value
            .get("blocker")
            .filter(|value| !value.is_null())
            .cloned(),
        final_response: value
            .get("final_response")
            .and_then(Value::as_str)
            .map(str::to_owned),
        report: value,
    }))
}

pub(super) async fn propagate_blocked(
    connection: &mut PgConnection,
    graph_id: &str,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    loop {
        let updated = sqlx::query(PROPAGATE_BLOCKED_SQL)
            .bind(now_unix_ms)
            .bind(graph_id)
            .execute(&mut *connection)
            .await
            .db()?;
        if updated.rows_affected() == 0 {
            return Ok(());
        }
    }
}

pub(super) async fn unlock_satisfied(
    connection: &mut PgConnection,
    graph_id: &str,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    sqlx::query(UNLOCK_SATISFIED_SQL)
        .bind(now_unix_ms)
        .bind(graph_id)
        .execute(&mut *connection)
        .await
        .db()?;
    Ok(())
}
