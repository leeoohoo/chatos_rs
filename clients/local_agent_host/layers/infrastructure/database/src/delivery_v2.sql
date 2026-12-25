-- Installed under the schema lock before any scheduler can claim work.
CREATE TABLE IF NOT EXISTS local_agent_direct_room_pauses (
    owner_user_id TEXT NOT NULL, room_id TEXT NOT NULL, PRIMARY KEY(owner_user_id,room_id)
);
ALTER TABLE local_agent_direct_room_pauses ADD COLUMN generation BIGINT GENERATED ALWAYS AS IDENTITY;

CREATE TABLE local_direct_releases (
    owner_user_id TEXT NOT NULL, room_id TEXT NOT NULL, generation BIGINT NOT NULL,
    task_id TEXT PRIMARY KEY REFERENCES local_tasks(task_id) ON DELETE CASCADE,
    FOREIGN KEY(owner_user_id,room_id) REFERENCES local_agent_direct_room_pauses ON DELETE CASCADE
);

CREATE TABLE local_task_change_holds (
    task_id TEXT PRIMARY KEY REFERENCES local_tasks(task_id) ON DELETE CASCADE,
    reason TEXT NOT NULL CHECK(reason IN ('revision','selection')),
    room_id TEXT
);

-- Keep the user's note once in the existing append-only review stream.
CREATE TABLE local_task_changes (
    owner_user_id TEXT NOT NULL,
    operation_id TEXT NOT NULL,
    task_id TEXT NOT NULL REFERENCES local_tasks(task_id) ON DELETE CASCADE,
    review_id BIGINT REFERENCES local_task_reviews(id) ON DELETE CASCADE,
    fingerprint TEXT NOT NULL,
    requirement_version BIGINT NOT NULL,
    state TEXT NOT NULL CHECK(state IN ('recorded','queued','applied','cancelled','superseded')),
    run_id TEXT,
    receipt TEXT NOT NULL,
    created_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id,operation_id)
);
CREATE INDEX local_task_changes_target ON local_task_changes(task_id,requirement_version DESC);
CREATE INDEX local_task_reviews_target ON local_task_reviews(task_id,id DESC);
CREATE INDEX local_tasks_delivery_project ON local_tasks(payload_field(input_json,'$.project_id'),task_id);
CREATE INDEX local_tasks_direct_room ON local_tasks(payload_field(input_json,'$.agent_direct_room_id'),task_id);

-- A deterministic identity also works for old graphs without a backfill.
-- The fallback deliberately keeps unanchored legacy targets separate.
CREATE VIEW local_delivery_origins AS
SELECT t.task_id,g.owner_user_id,g.source_entity_type,
       payload_field(t.input_json,'$.project_id') AS project_id,
       payload_field(t.input_json,'$.agent_direct_room_id') AS room_id,
       payload_field(t.input_json,'$.source_conversation_id') AS conversation_id,
       CASE WHEN g.source_entity_type='agent_direct_message' THEN g.source_entity_id
            ELSE u.user_message_id END AS source_message_id,
       md5(json_build_array(g.owner_user_id,payload_field(t.input_json,'$.project_id'),
           payload_field(t.input_json,'$.agent_direct_room_id'),g.source_entity_type,
           CASE WHEN g.source_entity_type='agent_direct_message' THEN g.source_entity_id
                ELSE COALESCE(u.user_message_id,t.task_id) END)::text) AS request_id
FROM local_tasks t JOIN local_task_graphs g ON g.graph_id=t.graph_id
LEFT JOIN local_conversation_turns u ON g.source_entity_type='conversation_turn'
 AND u.turn_id=g.source_entity_id AND u.conversation_id=payload_field(t.input_json,'$.source_conversation_id');
INSERT INTO client_schema VALUES (2);

CREATE TABLE local_delivery_generations (
    owner_user_id TEXT NOT NULL, project_id TEXT NOT NULL, generation BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id,project_id)
);
CREATE FUNCTION bump_delivery_generation() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE account text;
        old_project text;
        new_project text;
BEGIN
    IF TG_TABLE_NAME='local_tasks' THEN
        SELECT owner_user_id INTO account FROM local_task_graphs
            WHERE graph_id=CASE WHEN TG_OP='DELETE' THEN OLD.graph_id ELSE NEW.graph_id END;
        -- Cascades can already have removed the graph. Its own trigger covers that case.
        IF account IS NULL THEN RETURN NULL; END IF;
        IF TG_OP <> 'INSERT' THEN old_project := payload_field(OLD.input_json,'$.project_id'); END IF;
        IF TG_OP <> 'DELETE' THEN new_project := payload_field(NEW.input_json,'$.project_id'); END IF;
    ELSIF TG_TABLE_NAME='local_task_changes' THEN
        account := NEW.owner_user_id;
        SELECT payload_field(input_json,'$.project_id') INTO new_project FROM local_tasks
            WHERE task_id=NEW.task_id;
    ELSE
        account := NEW.owner_user_id;
        new_project := NEW.project_id;
    END IF;
    INSERT INTO local_delivery_generations(owner_user_id,project_id,generation)
        SELECT DISTINCT account,p,1 FROM unnest(ARRAY[old_project,new_project]) p WHERE p IS NOT NULL
        ON CONFLICT(owner_user_id,project_id) DO UPDATE SET generation = local_delivery_generations.generation+1;
    RETURN NULL;
END $$;
CREATE FUNCTION invalidate_graph_deliveries() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE local_delivery_generations SET generation=generation+1
      WHERE owner_user_id=OLD.owner_user_id AND project_id IN
        (SELECT payload_field(input_json,'$.project_id') FROM local_tasks WHERE graph_id=OLD.graph_id);
    RETURN OLD;
END $$;
CREATE TRIGGER graph_delivery_generation BEFORE DELETE ON local_task_graphs
    FOR EACH ROW EXECUTE FUNCTION invalidate_graph_deliveries();
CREATE TRIGGER task_delivery_generation AFTER INSERT OR UPDATE OR DELETE ON local_tasks
    FOR EACH ROW EXECUTE FUNCTION bump_delivery_generation();
CREATE TRIGGER review_delivery_generation AFTER INSERT ON local_task_reviews
    FOR EACH ROW EXECUTE FUNCTION bump_delivery_generation();
CREATE TRIGGER change_delivery_generation AFTER INSERT OR UPDATE OF state ON local_task_changes
    FOR EACH ROW EXECUTE FUNCTION bump_delivery_generation();
