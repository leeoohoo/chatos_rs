const TASK_OUTCOME_REPORT_TOOL: &str = "task_run_process_report_outcome";
const INLINE_PREREQUISITE_RESULT_MAX_CHARS: usize = 160_000;

const PROPAGATE_BLOCKED_SQL: &str = r#"UPDATE local_tasks
SET status = 'blocked',
    version = version + 1,
    updated_at_unix_ms = $1
WHERE status IN ('pending', 'ready')
  AND graph_id IN (
    SELECT graph_id
    FROM local_task_graphs
    WHERE owner_user_id = (
      SELECT owner_user_id FROM local_task_graphs WHERE graph_id = $2
    )
  )
  AND (
    EXISTS (
      SELECT 1
      FROM local_task_dependencies d
      JOIN local_tasks prerequisite
        ON prerequisite.task_id = d.prerequisite_task_id
       AND prerequisite.graph_id = d.graph_id
      WHERE d.graph_id = local_tasks.graph_id
        AND d.task_id = local_tasks.task_id
        AND (
          prerequisite.status IN ('failed', 'cancelled', 'blocked')
        )
    )
    OR EXISTS (
      SELECT 1
      FROM local_task_external_dependencies d
      JOIN local_tasks prerequisite ON prerequisite.task_id = d.prerequisite_task_id
      WHERE d.task_id = local_tasks.task_id
        AND (
          prerequisite.status IN ('failed', 'cancelled', 'blocked')
        )
    )
  )
"#;

const UNLOCK_SATISFIED_SQL: &str = r#"UPDATE local_tasks
SET status = 'ready',
    version = version + 1,
    updated_at_unix_ms = $1
WHERE status = 'pending'
  AND graph_id IN (
    SELECT graph_id
    FROM local_task_graphs
    WHERE owner_user_id = (
      SELECT owner_user_id FROM local_task_graphs WHERE graph_id = $2
    )
  )
  AND NOT EXISTS (
    SELECT 1
    FROM local_task_dependencies d
    JOIN local_tasks prerequisite
      ON prerequisite.task_id = d.prerequisite_task_id
     AND prerequisite.graph_id = d.graph_id
    WHERE d.graph_id = local_tasks.graph_id
      AND d.task_id = local_tasks.task_id
      AND (
        prerequisite.status <> 'succeeded'
      )
  )
  AND NOT EXISTS (
    SELECT 1
    FROM local_task_external_dependencies d
    JOIN local_tasks prerequisite ON prerequisite.task_id = d.prerequisite_task_id
    WHERE d.task_id = local_tasks.task_id
      AND (
        prerequisite.status <> 'succeeded'
      )
  )
"#;
