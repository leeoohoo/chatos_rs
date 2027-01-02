
-- Installed under the same schema lock for new and existing Host databases.
CREATE TABLE IF NOT EXISTS local_task_guidance (
    run_id TEXT NOT NULL REFERENCES local_agent_runs(run_id) ON DELETE CASCADE,
    guidance_id TEXT NOT NULL,
    insertion_order BIGINT GENERATED ALWAYS AS IDENTITY,
    previous_tool_order BIGINT NOT NULL,
    payload_json TEXT NOT NULL,
    delivered_run_version BIGINT,
    created_at_unix_ms BIGINT NOT NULL,
    delivered_at_unix_ms BIGINT,
    PRIMARY KEY (run_id, guidance_id)
);

-- Task level inbox for changes that predate the first claim, and source
-- corrections that must survive a subsequent attempt on the same task.
CREATE TABLE IF NOT EXISTS local_task_work_updates (
    task_id TEXT NOT NULL REFERENCES local_tasks(task_id) ON DELETE CASCADE,
    update_id TEXT NOT NULL,
    insertion_order BIGINT GENERATED ALWAYS AS IDENTITY,
    payload_json TEXT NOT NULL,
    created_at_unix_ms BIGINT NOT NULL,
    source_order BIGINT,
    queued BOOLEAN NOT NULL,
    PRIMARY KEY(task_id,update_id)
);
