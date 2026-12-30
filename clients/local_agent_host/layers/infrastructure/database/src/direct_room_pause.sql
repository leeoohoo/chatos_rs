CREATE TABLE IF NOT EXISTS local_agent_direct_room_pauses (
    owner_user_id TEXT NOT NULL,
    room_id TEXT NOT NULL,
    PRIMARY KEY (owner_user_id, room_id)
);

-- Both the room and individual task cards wait for actual claims. A pending
-- tool batch can remain in waiting_tool_result for the entire pause.
CREATE OR REPLACE VIEW local_agent_draining_runs AS
    SELECT r.run_id, r.owner_user_id, r.owner_entity_type, r.owner_entity_id
    FROM local_agent_runs r
    WHERE r.status = 'model_running' OR EXISTS (
        SELECT FROM local_agent_tool_invocations i
        WHERE i.run_id = r.run_id AND i.status = 'running'
    );

-- Keep task ownership, write locks, pending calls and actual run statuses intact.
-- Only admission is suspended. Existing claims can still renew and commit.
CREATE OR REPLACE VIEW local_agent_held_tasks AS
    SELECT task_id FROM local_task_change_holds
    UNION ALL
    SELECT task_id FROM local_task_followup_reviews WHERE state = 'held'
    UNION ALL
    SELECT t.task_id FROM local_agent_direct_room_pauses p
    JOIN local_task_graphs g ON g.owner_user_id = p.owner_user_id
        AND g.source_entity_type = 'agent_direct_message'
    JOIN local_tasks t ON t.graph_id = g.graph_id
        AND payload_field(t.input_json, '$.agent_direct_room_id') = p.room_id
    WHERE NOT EXISTS (SELECT FROM local_direct_releases x WHERE x.task_id=t.task_id
        AND x.owner_user_id=p.owner_user_id AND x.room_id=p.room_id AND x.generation=p.generation);
