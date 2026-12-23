use super::*;

pub(super) fn reconcile_todo_from_delivery(
    connection: &Connection,
    owner_user_id: &str,
    update: &TeamRunReconciliation,
) -> Result<(), String> {
    let (status, blocked_reason, result) = match update.status {
        LocalConversationTurnStatus::Running => return Ok(()),
        LocalConversationTurnStatus::Succeeded => ("completed", "", update.final_reply.as_str()),
        LocalConversationTurnStatus::Failed => (
            "blocked",
            "Local Agent Host 执行失败，请在运行详情中检查失败记录。",
            "",
        ),
        LocalConversationTurnStatus::Cancelled => (
            "blocked",
            "Local Agent Host 运行已取消；任务保留为阻塞，等待明确重试或取消。",
            "",
        ),
    };
    connection
        .execute(
            r#"
            UPDATE local_agent_todos
            SET status = $1, blocked_reason = $2, result = $3,
                updated_at_unix_ms = CASE
                  WHEN updated_at_unix_ms >= $4 THEN updated_at_unix_ms + 1
                  ELSE $4
                END
            WHERE owner_user_id = $5 AND status = 'in_progress'
              AND EXISTS (
                SELECT 1 FROM project_agent_deliveries delivery
                WHERE delivery.owner_user_id = local_agent_todos.owner_user_id
                  AND delivery.id = $6 AND delivery.trigger_kind = 'todo'
                  AND delivery.target_agent_id = local_agent_todos.agent_id
                  AND (delivery.deduplication_key = 'todo:' || local_agent_todos.id
                       OR delivery.deduplication_key LIKE
                          'todo:' || local_agent_todos.id || ':attempt:%')
              )
            "#,
            params![
                status,
                blocked_reason,
                result,
                update.updated_at_unix_ms,
                owner_user_id,
                update.delivery_id,
            ],
        )
        .map_err(|_| team_todo_store_error())?;
    Ok(())
}
