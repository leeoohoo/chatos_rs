// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

/// Records the user's intended follow-up action separately from the gate state.
/// A replacement stays held until its replacement graph is durably created.
pub(crate) const SCHEMA_V44: &[&str] = &[
    "ALTER TABLE local_task_followup_reviews ADD COLUMN decision_action TEXT \
       CHECK(decision_action IS NULL OR decision_action IN ('continue','cancel','clarify','replace'))",
];

/// Carries the managed Responses compaction threshold with the immutable model
/// snapshot so every resumed Run uses the same request policy.
pub(crate) const SCHEMA_V45: &[&str] = &[
    "ALTER TABLE local_model_config_snapshots ADD COLUMN responses_compaction_threshold INTEGER \
       CHECK(responses_compaction_threshold IS NULL OR \
         responses_compaction_threshold BETWEEN 2048 AND 2000000)",
];

/// Non-secret routing for program-owned conversation records. Task callbacks and
/// terminal cards are enqueued in the same transaction as their local display
/// projection, then Memory Engine becomes their authoritative transcript source.
pub(crate) const SCHEMA_V46: &[&str] = &["CREATE TABLE local_memory_projection_config (\
       owner_user_id TEXT PRIMARY KEY NOT NULL,\
       source_id TEXT NOT NULL,\
       updated_at_unix_ms INTEGER NOT NULL\
     )"];

/// Durable revision increments in the same transaction that publishes new
/// Memory outbox work. The process-local watcher is notified only after that
/// transaction commits successfully.
pub(crate) const SCHEMA_V47: &[&str] = &[
    "CREATE TABLE local_memory_outbox_activity (\
       singleton INTEGER PRIMARY KEY NOT NULL CHECK(singleton = 1),\
       revision INTEGER NOT NULL CHECK(revision >= 0)\
     )",
    "INSERT INTO local_memory_outbox_activity(singleton, revision) VALUES(1, 0)",
    "CREATE TRIGGER local_memory_outbox_activity_insert AFTER INSERT ON local_memory_outbox \
       WHEN NEW.status = 'pending' BEGIN \
         UPDATE local_memory_outbox_activity SET revision = revision + 1 WHERE singleton = 1; \
       END",
    "CREATE TRIGGER local_memory_outbox_activity_update \
       AFTER UPDATE OF status, payload_json ON local_memory_outbox \
       WHEN NEW.status = 'pending' AND (\
         OLD.status <> 'pending' OR OLD.payload_json <> NEW.payload_json\
       ) BEGIN \
         UPDATE local_memory_outbox_activity SET revision = revision + 1 WHERE singleton = 1; \
       END",
];

/// Replaces incomplete model snapshots with the full immutable capability
/// contract required for hard request budgeting. Old snapshots cannot be
/// upgraded by guessing values from a model name, so they are discarded and
/// must be republished by the authenticated control plane.
pub(crate) const SCHEMA_V48: &[&str] = &[
    "ALTER TABLE local_model_config_snapshots ADD COLUMN model_capability_revision TEXT",
    "ALTER TABLE local_model_config_snapshots ADD COLUMN context_window_tokens INTEGER",
    "ALTER TABLE local_model_config_snapshots ADD COLUMN output_reserve_tokens INTEGER",
    "ALTER TABLE local_model_config_snapshots ADD COLUMN protocol_overhead_estimator_id TEXT",
    "ALTER TABLE local_model_config_snapshots ADD COLUMN tokenizer_id TEXT",
    // Runtime settings reference the immutable model snapshot with an immediate foreign key.
    // Both caches are republished by the authenticated control plane, so discard dependants
    // before invalidating the incomplete snapshots they reference.
    "DELETE FROM local_conversation_runtime_settings",
    "DELETE FROM local_model_config_snapshots",
];

/// Checkpoints may use the v1 compressed BLOB. Bump the schema gate so an
/// older binary cannot silently interpret those bytes as model history.
pub(crate) const SCHEMA_V49: &[&str] = &[];

/// A native Agent can have one direct conversation plus one conversation per
/// project team. They intentionally share the same Agent-bound Contact
/// resource so transcript identity remains stable, while project resources
/// keep their one-conversation invariant.
pub(crate) const SCHEMA_V50: &[&str] = &[
    "DROP INDEX IF EXISTS local_conversations_owner_resource",
    "CREATE INDEX IF NOT EXISTS local_conversations_owner_resource ON local_conversations(\
       owner_user_id, resource_kind, resource_id\
     ) WHERE resource_kind IS NOT NULL AND resource_id IS NOT NULL",
    "CREATE UNIQUE INDEX IF NOT EXISTS local_conversations_owner_project_resource ON local_conversations(\
       owner_user_id, resource_id\
     ) WHERE resource_kind = 'project' AND resource_id IS NOT NULL",
];

/// A confirmed proposal is consumed by its first Task Graph. Historical Tasks keep
/// their frozen snapshot, while unrelated future work no longer inherits it.
pub(crate) const SCHEMA_V51: &[&str] = &[
    "ALTER TABLE local_requirement_plans ADD COLUMN consumed_at_unix_ms INTEGER",
    "UPDATE local_requirement_plans SET consumed_at_unix_ms = (\
       SELECT MIN(task.created_at_unix_ms) FROM local_tasks task \
       WHERE json_extract(task.input_json, '$.requirement_plan.snapshot.plan_id') = \
             local_requirement_plans.plan_id \
         AND json_extract(task.input_json, '$.requirement_plan.snapshot.revision') = \
             local_requirement_plans.revision\
     ) WHERE EXISTS (\
       SELECT 1 FROM local_tasks task \
       WHERE json_extract(task.input_json, '$.requirement_plan.snapshot.plan_id') = \
             local_requirement_plans.plan_id \
         AND json_extract(task.input_json, '$.requirement_plan.snapshot.revision') = \
             local_requirement_plans.revision\
     )",
];

/// `decide_task_route` is implemented by the shared Rust Task executor. Version 31's
/// route backfill predated that tool and left existing calls platform-owned, while the
/// native worker correctly refused to execute Host-reserved Task tools. Repair every
/// historical row so pending Main Chat Runs can resume without user intervention.
pub(crate) const SCHEMA_V52: &[&str] = &[
    "UPDATE local_agent_tool_invocations SET execution_route = 'shared' \
       WHERE tool_name = 'decide_task_route' AND execution_route <> 'shared'",
];

/// A plan is a workflow-owned revision stream. Surveys are evidence attached to that
/// stream; they are not plan identities. Execution authorization is recorded against
/// the exact confirmed revision selected by the coordinating Main Chat Run.
pub(crate) const SCHEMA_V53: &[&str] = &[
    "ALTER TABLE local_requirement_plans ADD COLUMN workflow_id TEXT",
    "ALTER TABLE local_requirement_plans ADD COLUMN lifecycle_status TEXT NOT NULL DEFAULT 'draft'",
    "ALTER TABLE local_requirement_plans ADD COLUMN markdown_sha256 TEXT",
    "UPDATE local_requirement_plans SET workflow_id = plan_id",
    "UPDATE local_requirement_plans SET lifecycle_status = CASE \
       WHEN confirmed_at_unix_ms IS NOT NULL THEN 'confirmed' ELSE 'draft' END",
    "CREATE TABLE local_plan_evidence (\
       owner_user_id TEXT NOT NULL, survey_id TEXT NOT NULL, plan_id TEXT NOT NULL,\
       workflow_id TEXT NOT NULL, created_at_unix_ms INTEGER NOT NULL,\
       PRIMARY KEY(owner_user_id, survey_id),\
       FOREIGN KEY(owner_user_id, survey_id) REFERENCES local_requirement_surveys(owner_user_id, survey_id) ON DELETE CASCADE)",
    "INSERT INTO local_plan_evidence(owner_user_id, survey_id, plan_id, workflow_id, created_at_unix_ms) \
       SELECT owner_user_id, source_survey_id, MIN(plan_id), MIN(plan_id), MIN(created_at_unix_ms) \
       FROM local_requirement_plans GROUP BY owner_user_id, source_survey_id",
    "UPDATE local_plan_evidence SET plan_id = (\
       SELECT candidate.plan_id FROM local_requirement_plans candidate \
       JOIN local_requirement_surveys survey \
         ON survey.owner_user_id = candidate.owner_user_id \
        AND survey.survey_id = candidate.source_survey_id \
       WHERE candidate.owner_user_id = local_plan_evidence.owner_user_id \
         AND survey.source_run_id = (SELECT source_run_id FROM local_requirement_surveys \
           WHERE owner_user_id = local_plan_evidence.owner_user_id \
             AND survey_id = local_plan_evidence.survey_id) \
       ORDER BY (candidate.confirmed_at_unix_ms IS NOT NULL) DESC, \
                candidate.created_at_unix_ms, candidate.plan_id LIMIT 1)",
    "UPDATE local_plan_evidence SET workflow_id = plan_id",
    "UPDATE local_requirement_plans SET workflow_id = (\
       SELECT evidence.plan_id FROM local_plan_evidence evidence \
       WHERE evidence.owner_user_id = local_requirement_plans.owner_user_id \
         AND evidence.survey_id = local_requirement_plans.source_survey_id)",
    "UPDATE local_requirement_plans SET lifecycle_status = 'superseded' \
       WHERE plan_id <> workflow_id",
    "CREATE INDEX local_plan_evidence_plan ON local_plan_evidence(\
       owner_user_id, plan_id, workflow_id)",
    "CREATE TABLE local_plan_execution_bindings (\
       graph_id TEXT PRIMARY KEY NOT NULL, owner_user_id TEXT NOT NULL,\
       source_run_id TEXT NOT NULL, plan_id TEXT NOT NULL, revision INTEGER NOT NULL,\
       confirmed_at_unix_ms INTEGER NOT NULL, markdown_sha256 TEXT NOT NULL,\
       created_at_unix_ms INTEGER NOT NULL)",
    "CREATE INDEX local_requirement_plans_workflow ON local_requirement_plans(\
       owner_user_id, workflow_id, revision DESC)",
];

/// The latest plan row is historical evidence, not the current workflow state.
/// Keep one CAS-protected head per owner/project/conversation so drafts and
/// terminal fences cannot accidentally fall back to an older confirmation.
pub(crate) const SCHEMA_V54: &[&str] = &[
    "CREATE TABLE local_requirement_workflow_heads(\
       owner_user_id TEXT NOT NULL, project_resource_id TEXT NOT NULL,\
       source_conversation_id TEXT NOT NULL, workflow_id TEXT NOT NULL,\
       plan_id TEXT, plan_revision INTEGER, markdown_sha256 TEXT,\
       source_task_id TEXT, source_run_id TEXT, source_survey_id TEXT,\
       state TEXT NOT NULL CHECK(state IN (\
         'planning','pending_draft','confirmed_ready','consumed','abandoned','superseded'\
       )), version INTEGER NOT NULL CHECK(version > 0),\
       updated_at_unix_ms INTEGER NOT NULL,\
       PRIMARY KEY(owner_user_id, project_resource_id, source_conversation_id))",
    "INSERT INTO local_requirement_workflow_heads(\
       owner_user_id, project_resource_id, source_conversation_id, workflow_id, \
       plan_id, plan_revision, markdown_sha256, source_task_id, source_run_id, \
       source_survey_id, state, version, updated_at_unix_ms) \
     SELECT plan.owner_user_id, plan.project_resource_id, plan.source_conversation_id, \
       COALESCE(plan.workflow_id, plan.plan_id), plan.plan_id, plan.revision, \
       plan.markdown_sha256, survey.source_task_id, plan.source_run_id, \
       plan.source_survey_id, \
       CASE WHEN plan.consumed_at_unix_ms IS NOT NULL THEN 'consumed' \
            WHEN plan.lifecycle_status = 'draft' THEN 'pending_draft' \
            WHEN plan.lifecycle_status = 'confirmed' THEN 'confirmed_ready' \
            ELSE 'superseded' END, \
       1, plan.created_at_unix_ms \
     FROM local_requirement_plans plan \
     LEFT JOIN local_requirement_surveys survey \
       ON survey.owner_user_id = plan.owner_user_id \
      AND survey.survey_id = plan.source_survey_id \
     WHERE plan.rowid = (\
       SELECT candidate.rowid FROM local_requirement_plans candidate \
       WHERE candidate.owner_user_id = plan.owner_user_id \
         AND candidate.project_resource_id = plan.project_resource_id \
         AND candidate.source_conversation_id = plan.source_conversation_id \
       ORDER BY candidate.created_at_unix_ms DESC, candidate.revision DESC, \
                candidate.plan_id DESC LIMIT 1)",
    "CREATE INDEX local_requirement_workflow_heads_state ON local_requirement_workflow_heads(\
       owner_user_id, state, updated_at_unix_ms DESC)",
];

pub(crate) const SCHEMA_V55: &[&str] = &["CREATE TABLE local_project_history_backfill (\
        owner_user_id TEXT NOT NULL, source_id TEXT NOT NULL,\
        PRIMARY KEY(owner_user_id, source_id)\
     )"];

pub(crate) const SCHEMA_V56: &[&str] =
    &["ALTER TABLE local_requirement_surveys ADD COLUMN removed_at_unix_ms INTEGER"];

pub(crate) const SCHEMA_V57: &[&str] = &[
    "CREATE TABLE IF NOT EXISTS local_agent_model_steps (\
       run_id TEXT PRIMARY KEY NOT NULL REFERENCES local_agent_runs(run_id) ON DELETE CASCADE, \
       run_version INTEGER NOT NULL, attempt_limit INTEGER NOT NULL CHECK(attempt_limit > 0), \
       dispatched INTEGER NOT NULL CHECK(dispatched IN (0, 1)), \
       step_json TEXT, memory_json TEXT NOT NULL DEFAULT '[]'\
     )",
    "CREATE TRIGGER IF NOT EXISTS local_agent_model_step_discard AFTER UPDATE OF version ON local_agent_runs \
     WHEN NEW.version <> OLD.version BEGIN \
       DELETE FROM local_agent_model_steps \
       WHERE run_id = NEW.run_id AND run_version <> NEW.version; \
     END",
    "CREATE TABLE IF NOT EXISTS local_agent_tool_results (\
       invocation_id TEXT PRIMARY KEY NOT NULL REFERENCES local_agent_tool_invocations(invocation_id) ON DELETE CASCADE, \
       invocation_version INTEGER NOT NULL, outcome_json TEXT NOT NULL\
     )",
    "CREATE TRIGGER IF NOT EXISTS local_agent_tool_result_discard AFTER UPDATE OF version ON local_agent_tool_invocations \
     WHEN NEW.version <> OLD.version BEGIN \
       DELETE FROM local_agent_tool_results \
       WHERE invocation_id = NEW.invocation_id AND invocation_version <> NEW.version; \
     END",
];

pub(crate) const SCHEMA_V58: &[&str] = &[r#"UPDATE local_tasks AS task
       SET terminal_run_id = (
         SELECT event.run_id FROM local_agent_runs run
         JOIN local_agent_events event ON event.run_id = run.run_id
         WHERE run.owner_entity_type = 'task' AND run.owner_entity_id = task.task_id
           AND event.event_type IN ('task_state_reconciled', 'task_cancelled')
           AND json_extract(event.payload_json, '$.task_id') = task.task_id
           AND json_extract(event.payload_json, '$.status') = task.status
         ORDER BY event.cursor DESC LIMIT 1
       )
       WHERE task.active_run_id IS NULL AND task.terminal_run_id IS NULL
         AND task.status IN ('succeeded','failed','cancelled','blocked')"#];

pub(crate) const SCHEMA_V59: &[&str] = &[
    // An older Host queued graph recovery against the existing, closed turn.
    // Restore that turn's recorded terminal state without reopening it.
    r#"UPDATE local_agent_runs AS run
       SET status = (SELECT turn.status FROM local_conversation_turns turn WHERE turn.run_id = run.run_id),
           version = version + 1, continuation_input_json = NULL,
           next_attempt_at_unix_ms = NULL, claim_token = NULL, claim_until_unix_ms = NULL
       WHERE json_extract(run.input_json, '$.task_graph_recovery.type') = 'task_graph_recovery'
         AND run.status IN ('queued','model_ready','continuation_ready','retry_scheduled')
         AND EXISTS (SELECT 1 FROM local_conversation_turns turn
                     WHERE turn.run_id = run.run_id AND turn.status IN ('succeeded','failed','cancelled'))"#,
    r#"UPDATE local_agent_runs
       SET continuation_input_json = CASE
           WHEN json_extract(continuation_input_json, '$.type') = 'task_graph_recovery' THEN NULL
           WHEN json_type(continuation_input_json, '$.guidance') = 'array'
             THEN json_set(continuation_input_json, '$.guidance', json((
               SELECT json_group_array(CASE WHEN item.type IN ('array','object') THEN json(item.value) ELSE item.value END)
               FROM json_each(continuation_input_json, '$.guidance') item
               WHERE CASE WHEN item.type <> 'object' THEN NULL
                          WHEN json_valid(json_extract(item.value, '$.message'))
                          THEN json_extract(json_extract(item.value, '$.message'), '$.type')
                          END IS NOT 'task_graph_recovery'
             )))
           ELSE continuation_input_json END,
           input_json = json_remove(input_json, '$.task_graph_recovery')
       WHERE json_extract(input_json, '$.task_graph_recovery.type') = 'task_graph_recovery'"#,
];

pub(crate) const SCHEMA_V60: &[&str] = &[
    "ALTER TABLE local_plan_execution_bindings RENAME TO local_plan_execution_bindings_v59",
    "CREATE TABLE local_plan_execution_bindings (\
       graph_id TEXT NOT NULL, owner_user_id TEXT NOT NULL, source_run_id TEXT NOT NULL,\
       plan_id TEXT NOT NULL, revision INTEGER NOT NULL, confirmed_at_unix_ms INTEGER NOT NULL,\
       markdown_sha256 TEXT NOT NULL, created_at_unix_ms INTEGER NOT NULL,\
       PRIMARY KEY(graph_id, plan_id, revision))",
    "INSERT INTO local_plan_execution_bindings (graph_id, owner_user_id, source_run_id, plan_id,\
       revision, confirmed_at_unix_ms, markdown_sha256, created_at_unix_ms)\
       SELECT graph_id, owner_user_id, source_run_id, plan_id, revision, confirmed_at_unix_ms,\
         markdown_sha256, created_at_unix_ms FROM local_plan_execution_bindings_v59",
    "DROP TABLE local_plan_execution_bindings_v59",
    "CREATE INDEX IF NOT EXISTS local_requirement_plans_confirmed_scope ON local_requirement_plans(\
       owner_user_id, project_resource_id, source_conversation_id, confirmed_at_unix_ms DESC,\
       plan_id, revision DESC) WHERE confirmed_at_unix_ms IS NOT NULL",
];

// Leave non-JSON legacy rows out of the index. Mutable execution state is
// intentionally excluded so progress updates do not churn the project key.
pub(crate) const SCHEMA_V61: &[&str] = &[
    "CREATE INDEX IF NOT EXISTS local_tasks_project_graph \
       ON local_tasks(json_extract(input_json, '$.project_id'), graph_id) WHERE json_valid(input_json)",
];
