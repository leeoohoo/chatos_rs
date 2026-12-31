-- A model may repeat a delegation with a new call ID before receiving the reply.
-- Keep both call identities attached to the one recoverable dispatch.
CREATE TABLE IF NOT EXISTS local_agent_task_calls (
    owner_user_id TEXT NOT NULL,
    call_key TEXT NOT NULL,
    delivery_id TEXT NOT NULL,
    signature TEXT NOT NULL,
    graph_id TEXT NOT NULL,
    PRIMARY KEY (owner_user_id, call_key),
    FOREIGN KEY (owner_user_id, graph_id)
        REFERENCES local_agent_direct_task_dispatches(owner_user_id, graph_id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS local_agent_task_call_lookup
    ON local_agent_task_calls(owner_user_id, delivery_id, signature);

CREATE INDEX IF NOT EXISTS project_agent_deliveries_root
    ON project_agent_deliveries(owner_user_id, root_message_id, target_agent_id);
CREATE INDEX IF NOT EXISTS project_agent_messages_root_agent
    ON project_agent_messages(owner_user_id, root_message_id, sender_id) WHERE sender_kind = 'agent';
