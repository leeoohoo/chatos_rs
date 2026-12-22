-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

CREATE INDEX local_agent_runs_runnable ON local_agent_runs(status, next_attempt_at_unix_ms, created_at_unix_ms, run_id);

CREATE INDEX local_agent_runs_owner ON local_agent_runs(owner_user_id, owner_entity_type, owner_entity_id, updated_at_unix_ms);

CREATE INDEX local_agent_events_run_cursor ON local_agent_events(run_id, cursor);

CREATE INDEX local_agent_tool_invocations_claimable ON local_agent_tool_invocations(status, created_at_unix_ms, invocation_id);

CREATE INDEX local_agent_tool_invocations_batch ON local_agent_tool_invocations(run_id, batch_id, status, invocation_id);

CREATE INDEX local_task_graphs_source ON local_task_graphs(owner_user_id, source_entity_type, source_entity_id, created_at_unix_ms);

CREATE INDEX local_tasks_graph_status ON local_tasks(graph_id, status, task_id);

CREATE INDEX local_task_dependencies_prerequisite ON local_task_dependencies(graph_id, prerequisite_task_id, task_id);

CREATE INDEX local_plugin_installations_owner ON local_plugin_installations(owner_user_id, enabled, updated_at_unix_ms DESC, installation_id);

CREATE UNIQUE INDEX local_plugin_installations_component ON local_plugin_installations(owner_user_id, plugin_id, component_id);

CREATE INDEX local_conversations_owner ON local_conversations(owner_user_id, updated_at_unix_ms DESC, conversation_id);

CREATE UNIQUE INDEX local_conversation_turns_active ON local_conversation_turns(conversation_id) WHERE status = 'running';

CREATE INDEX local_conversation_turns_conversation ON local_conversation_turns(conversation_id, created_at_unix_ms, turn_id);

CREATE INDEX local_conversation_messages_turn ON local_conversation_messages(turn_id, ordinal);

CREATE INDEX local_conversation_attachments_message ON local_conversation_message_attachments(message_id, ordinal);

CREATE INDEX local_conversation_guidance_pending ON local_conversation_guidance(run_id, delivered_run_version, created_at_unix_ms, message_id);

CREATE INDEX local_memory_outbox_runnable ON local_memory_outbox(status, next_attempt_at_unix_ms, created_at_unix_ms, source_id, record_id);

CREATE INDEX local_memory_outbox_thread ON local_memory_outbox(tenant_id, source_id, thread_id, created_at_unix_ms, record_id);

CREATE INDEX local_memory_context_cache_thread ON local_memory_context_cache(tenant_id, source_id, thread_id, refreshed_at_unix_ms DESC);

CREATE INDEX local_agent_runs_owner_updated ON local_agent_runs(owner_user_id, updated_at_unix_ms DESC, run_id DESC);

CREATE INDEX local_agent_tool_invocations_approval ON local_agent_tool_invocations(approval_status, status, created_at_unix_ms, invocation_id);

CREATE INDEX local_plugin_installations_owner_updated ON local_plugin_installations(owner_user_id, updated_at_unix_ms DESC, installation_id DESC);

CREATE INDEX local_memory_outbox_tenant_runnable ON local_memory_outbox(tenant_id, status, next_attempt_at_unix_ms, created_at_unix_ms, source_id, record_id);

CREATE INDEX local_agent_runs_owner_runnable ON local_agent_runs(owner_user_id, status, next_attempt_at_unix_ms, created_at_unix_ms, run_id);

CREATE INDEX local_agent_tool_invocations_expired ON local_agent_tool_invocations(status, claim_until_unix_ms, run_id, invocation_id);

CREATE INDEX local_conversation_runtime_settings_model ON local_conversation_runtime_settings(owner_user_id, selected_model_config_ref, selected_model_config_revision);

CREATE INDEX local_notepad_notes_owner_updated ON local_notepad_notes(owner_user_id, updated_at_unix_ms DESC, note_id);

CREATE INDEX local_notepad_notes_owner_folder ON local_notepad_notes(owner_user_id, folder, updated_at_unix_ms DESC);

CREATE INDEX local_notepad_images_note ON local_notepad_images(owner_user_id, note_id, created_at_unix_ms);

CREATE INDEX local_remote_connections_owner_updated ON local_remote_connections(owner_user_id, updated_at_unix_ms DESC, connection_id);

CREATE INDEX local_agent_artifacts_owner_updated ON local_agent_artifacts(owner_user_id, updated_at_unix_ms DESC, artifact_id DESC);

CREATE INDEX local_requirement_surveys_project_status ON local_requirement_surveys(owner_user_id, project_resource_id, status, updated_at_unix_ms DESC, survey_id DESC);

CREATE INDEX local_requirement_surveys_run ON local_requirement_surveys(owner_user_id, source_run_id, status);

CREATE INDEX local_task_external_dependencies_prerequisite ON local_task_external_dependencies(prerequisite_task_id, task_id);

CREATE INDEX local_task_followup_reviews_run_state ON local_task_followup_reviews(main_chat_run_id, state);

CREATE INDEX local_agent_tool_invocations_route_claimable ON local_agent_tool_invocations(execution_route, status, created_at_unix_ms, invocation_id);

CREATE INDEX local_requirement_plans_project ON local_requirement_plans(owner_user_id, project_resource_id, created_at_unix_ms DESC, plan_id, revision DESC);

CREATE INDEX local_agent_command_receipts_retention ON local_agent_command_receipts(created_at_unix_ms DESC, command_id DESC);

CREATE INDEX local_memory_outbox_synced_retention ON local_memory_outbox(status, updated_at_unix_ms DESC, source_id, record_id);

CREATE INDEX local_agent_receipt_sizes_bytes ON local_agent_receipt_sizes(response_bytes);

CREATE INDEX local_agent_command_receipts_result ON local_agent_command_receipts(result_digest) WHERE result_digest IS NOT NULL;

CREATE INDEX local_plugin_hook_bundles_owner ON local_plugin_hook_bundles(owner_user_id, created_at_unix_ms, bundle_id);

CREATE INDEX local_hook_events_owner ON local_hook_events(owner_user_id, updated_at_unix_ms, event_id);

CREATE INDEX local_hook_invocations_event ON local_hook_invocations(event_id, status, bundle_id, hook_id);

CREATE INDEX local_hook_output_blobs_expiry ON local_hook_output_blobs(expires_at_unix_ms, blob_id);

CREATE INDEX local_hook_events_pending ON local_hook_events(owner_user_id, status, created_at_unix_ms, event_id);

CREATE INDEX local_hook_events_async_session ON local_hook_events(owner_user_id, (CASE WHEN (payload_json IS JSON) THEN payload_field(payload_json, '$.session_id') END), event_id);

CREATE INDEX local_hook_invocations_async_delivery ON local_hook_invocations(event_id, is_async, status, async_delivery_key, updated_at_unix_ms, invocation_id);

CREATE INDEX local_hook_invocations_plugin_history ON local_hook_invocations(owner_user_id, plugin_id, updated_at_unix_ms DESC, invocation_id DESC);

CREATE INDEX local_conversations_owner_resource ON local_conversations(owner_user_id, resource_kind, resource_id) WHERE resource_kind IS NOT NULL AND resource_id IS NOT NULL;

CREATE UNIQUE INDEX local_conversations_owner_project_resource ON local_conversations(owner_user_id, resource_id) WHERE resource_kind = 'project' AND resource_id IS NOT NULL;

CREATE INDEX local_plan_evidence_plan ON local_plan_evidence(owner_user_id, plan_id, workflow_id);

CREATE INDEX local_requirement_plans_workflow ON local_requirement_plans(owner_user_id, workflow_id, revision DESC);

CREATE INDEX local_requirement_workflow_heads_state ON local_requirement_workflow_heads(owner_user_id, state, updated_at_unix_ms DESC);

CREATE INDEX local_requirement_plans_confirmed_scope ON local_requirement_plans(owner_user_id, project_resource_id, source_conversation_id, confirmed_at_unix_ms DESC,plan_id, revision DESC) WHERE confirmed_at_unix_ms IS NOT NULL;

CREATE INDEX local_tasks_project_graph ON local_tasks(payload_field(input_json, '$.project_id'), graph_id) WHERE (input_json IS JSON);

CREATE INDEX local_task_review_history
        ON local_task_reviews(owner_user_id,project_id,task_id,id);

CREATE INDEX local_memory_quarantine_scope
     ON local_memory_quarantine(tenant_id,source_id);

CREATE INDEX local_project_graph_page ON local_project_graph_activity(
        owner_user_id, project_id, updated_at_unix_ms DESC, graph_id DESC
    );

CREATE VIEW local_project_graph_rollup(graph_id, project_id, owner_user_id, updated_at_unix_ms) AS
     SELECT t.graph_id, payload_field(t.input_json,'$.project_id'), g.owner_user_id, MAX(t.updated_at_unix_ms)
     FROM local_tasks t JOIN local_task_graphs g ON t.graph_id=g.graph_id
     WHERE CASE WHEN (t.input_json IS JSON) THEN payload_kind(t.input_json,'$.project_id')='string' END
     GROUP BY t.graph_id,g.owner_user_id,payload_field(t.input_json,'$.project_id');

CREATE FUNCTION handle_local_agent_step_memory_discard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM local_agent_step_memory WHERE run_id = NEW.run_id;
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_agent_step_memory_discard AFTER UPDATE OF version, claim_token, status ON local_agent_runs
FOR EACH ROW
WHEN (NEW.version <> OLD.version OR NEW.claim_token IS DISTINCT FROM OLD.claim_token OR NEW.status <> 'model_running') EXECUTE FUNCTION handle_local_agent_step_memory_discard();

CREATE FUNCTION handle_local_agent_command_receipts_dedupe() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO local_agent_command_tombstones(command_id, request_fingerprint, completed_at_unix_ms) VALUES(NEW.command_id, NEW.request_fingerprint, NEW.created_at_unix_ms);
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_agent_command_receipts_dedupe BEFORE INSERT ON local_agent_command_receipts
FOR EACH ROW EXECUTE FUNCTION handle_local_agent_command_receipts_dedupe();

CREATE FUNCTION handle_local_agent_receipt_sizes_insert() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE local_agent_receipt_cache_usage SET response_bytes = response_bytes + NEW.response_bytes, response_count = response_count + 1 WHERE singleton = 1;
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_agent_receipt_sizes_insert AFTER INSERT ON local_agent_receipt_sizes
FOR EACH ROW EXECUTE FUNCTION handle_local_agent_receipt_sizes_insert();

CREATE FUNCTION handle_local_agent_receipt_sizes_delete() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE local_agent_receipt_cache_usage SET response_bytes = response_bytes - OLD.response_bytes, response_count = response_count - 1 WHERE singleton = 1;
    RETURN OLD;
END;
$$;
CREATE TRIGGER local_agent_receipt_sizes_delete AFTER DELETE ON local_agent_receipt_sizes
FOR EACH ROW EXECUTE FUNCTION handle_local_agent_receipt_sizes_delete();

CREATE FUNCTION handle_local_agent_receipt_sizes_update() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE local_agent_receipt_cache_usage SET response_bytes = response_bytes - OLD.response_bytes + NEW.response_bytes WHERE singleton = 1;
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_agent_receipt_sizes_update AFTER UPDATE OF response_bytes ON local_agent_receipt_sizes
FOR EACH ROW EXECUTE FUNCTION handle_local_agent_receipt_sizes_update();

CREATE FUNCTION handle_local_agent_receipt_cache_rebudget() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM local_agent_command_receipts WHERE command_id IN (
            SELECT command_id FROM local_agent_receipt_sizes
            WHERE response_bytes > (
                SELECT budget_bytes FROM local_agent_receipt_cache_usage WHERE singleton = 1
            )
        );
        DELETE FROM local_agent_command_receipts WHERE command_id IN (
            SELECT command_id FROM (
                SELECT r.command_id, u.budget_bytes,
                    SUM(s.response_bytes) OVER (
                        ORDER BY r.created_at_unix_ms DESC, r.command_id DESC
                        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
                    ) AS retained_bytes
                FROM local_agent_receipt_cache_usage u
                CROSS JOIN local_agent_command_receipts r
                CROSS JOIN local_agent_receipt_sizes s
                WHERE u.singleton = 1 AND u.response_bytes > u.budget_bytes
                    AND s.command_id = r.command_id
            ) WHERE retained_bytes > budget_bytes
        );
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_agent_receipt_cache_rebudget AFTER UPDATE OF budget_bytes ON local_agent_receipt_cache_usage
FOR EACH ROW EXECUTE FUNCTION handle_local_agent_receipt_cache_rebudget();

CREATE FUNCTION handle_local_agent_receipt_results_immutable() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'receipt result is immutable';
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_agent_receipt_results_immutable BEFORE UPDATE ON local_agent_receipt_results
FOR EACH ROW EXECUTE FUNCTION handle_local_agent_receipt_results_immutable();

CREATE FUNCTION handle_local_agent_command_receipts_validate() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'invalid inline receipt or result reference';
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_agent_command_receipts_validate BEFORE INSERT ON local_agent_command_receipts
FOR EACH ROW
WHEN ((NEW.result_digest IS NULL AND octet_length(NEW.response_json) > 524288) OR (NEW.result_digest IS NOT NULL AND NEW.response_json != '')) EXECUTE FUNCTION handle_local_agent_command_receipts_validate();

CREATE FUNCTION handle_local_agent_command_receipts_validate_update() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'receipt reference is immutable or inline limit exceeded';
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_agent_command_receipts_validate_update BEFORE UPDATE OF response_json, result_digest ON local_agent_command_receipts
FOR EACH ROW
WHEN (NEW.result_digest IS DISTINCT FROM OLD.result_digest OR (NEW.result_digest IS NULL AND octet_length(NEW.response_json) > 524288) OR (NEW.result_digest IS NOT NULL AND NEW.response_json != '')) EXECUTE FUNCTION handle_local_agent_command_receipts_validate_update();

CREATE FUNCTION handle_local_agent_command_receipts_collect() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM local_agent_receipt_results WHERE result_digest = OLD.result_digest AND NOT EXISTS(SELECT 1 FROM local_agent_command_receipts WHERE result_digest = OLD.result_digest);
    RETURN OLD;
END;
$$;
CREATE TRIGGER local_agent_command_receipts_collect AFTER DELETE ON local_agent_command_receipts
FOR EACH ROW
WHEN (OLD.result_digest IS NOT NULL) EXECUTE FUNCTION handle_local_agent_command_receipts_collect();

CREATE FUNCTION handle_local_agent_command_receipts_prune() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO local_agent_receipt_sizes VALUES(NEW.command_id, CASE WHEN NEW.result_digest IS NULL THEN octet_length(NEW.response_json) ELSE (SELECT response_bytes FROM local_agent_receipt_results WHERE result_digest = NEW.result_digest) END); DELETE FROM local_agent_command_receipts WHERE created_at_unix_ms < (SELECT MAX(created_at_unix_ms) - 86400000 FROM local_agent_command_receipts); DELETE FROM local_agent_command_receipts WHERE command_id IN (SELECT r.command_id FROM local_agent_receipt_cache_usage u CROSS JOIN local_agent_command_receipts r WHERE u.singleton = 1 AND u.response_count > 5000 ORDER BY r.created_at_unix_ms DESC, r.command_id DESC OFFSET 5000);
        DELETE FROM local_agent_command_receipts WHERE command_id IN (
            SELECT command_id FROM local_agent_receipt_sizes
            WHERE response_bytes > (
                SELECT budget_bytes FROM local_agent_receipt_cache_usage WHERE singleton = 1
            )
        );
        DELETE FROM local_agent_command_receipts WHERE command_id IN (
            SELECT command_id FROM (
                SELECT r.command_id, u.budget_bytes,
                    SUM(s.response_bytes) OVER (
                        ORDER BY r.created_at_unix_ms DESC, r.command_id DESC
                        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
                    ) AS retained_bytes
                FROM local_agent_receipt_cache_usage u
                CROSS JOIN local_agent_command_receipts r
                CROSS JOIN local_agent_receipt_sizes s
                WHERE u.singleton = 1 AND u.response_bytes > u.budget_bytes
                    AND s.command_id = r.command_id
            ) WHERE retained_bytes > budget_bytes
        );
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_agent_command_receipts_prune AFTER INSERT ON local_agent_command_receipts
FOR EACH ROW EXECUTE FUNCTION handle_local_agent_command_receipts_prune();

CREATE FUNCTION handle_local_agent_command_receipts_resize() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO local_agent_receipt_sizes VALUES(NEW.command_id, CASE WHEN NEW.result_digest IS NULL THEN octet_length(NEW.response_json) ELSE (SELECT response_bytes FROM local_agent_receipt_results WHERE result_digest = NEW.result_digest) END) ON CONFLICT(command_id) DO UPDATE SET response_bytes = excluded.response_bytes;
        DELETE FROM local_agent_command_receipts WHERE command_id IN (
            SELECT command_id FROM local_agent_receipt_sizes
            WHERE response_bytes > (
                SELECT budget_bytes FROM local_agent_receipt_cache_usage WHERE singleton = 1
            )
        );
        DELETE FROM local_agent_command_receipts WHERE command_id IN (
            SELECT command_id FROM (
                SELECT r.command_id, u.budget_bytes,
                    SUM(s.response_bytes) OVER (
                        ORDER BY r.created_at_unix_ms DESC, r.command_id DESC
                        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
                    ) AS retained_bytes
                FROM local_agent_receipt_cache_usage u
                CROSS JOIN local_agent_command_receipts r
                CROSS JOIN local_agent_receipt_sizes s
                WHERE u.singleton = 1 AND u.response_bytes > u.budget_bytes
                    AND s.command_id = r.command_id
            ) WHERE retained_bytes > budget_bytes
        );
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_agent_command_receipts_resize AFTER UPDATE OF response_json ON local_agent_command_receipts
FOR EACH ROW EXECUTE FUNCTION handle_local_agent_command_receipts_resize();

CREATE FUNCTION handle_local_memory_outbox_activity_insert() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE local_memory_outbox_activity SET revision = revision + 1 WHERE singleton = 1;
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_memory_outbox_activity_insert AFTER INSERT ON local_memory_outbox
FOR EACH ROW
WHEN (NEW.status = 'pending') EXECUTE FUNCTION handle_local_memory_outbox_activity_insert();

CREATE FUNCTION handle_local_memory_outbox_activity_update() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE local_memory_outbox_activity SET revision = revision + 1 WHERE singleton = 1;
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_memory_outbox_activity_update AFTER UPDATE OF status, payload_json ON local_memory_outbox
FOR EACH ROW
WHEN (NEW.status = 'pending' AND (OLD.status <> 'pending' OR OLD.payload_json <> NEW.payload_json)) EXECUTE FUNCTION handle_local_memory_outbox_activity_update();

CREATE FUNCTION handle_local_agent_model_step_discard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM local_agent_model_steps WHERE run_id = NEW.run_id AND run_version <> NEW.version;
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_agent_model_step_discard AFTER UPDATE OF version ON local_agent_runs
FOR EACH ROW
WHEN (NEW.version <> OLD.version) EXECUTE FUNCTION handle_local_agent_model_step_discard();

CREATE FUNCTION handle_local_agent_tool_result_discard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM local_agent_tool_results WHERE invocation_id = NEW.invocation_id AND invocation_version <> NEW.version;
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_agent_tool_result_discard AFTER UPDATE OF version ON local_agent_tool_invocations
FOR EACH ROW
WHEN (NEW.version <> OLD.version) EXECUTE FUNCTION handle_local_agent_tool_result_discard();

CREATE FUNCTION handle_local_memory_outbox_prune() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM local_memory_outbox WHERE status='synced' AND (source_id,record_id) IN (
             SELECT source_id,record_id FROM local_memory_outbox WHERE status='synced'
             ORDER BY updated_at_unix_ms DESC,source_id,record_id OFFSET 999
         );
    RETURN NEW;
END;
$$;
CREATE TRIGGER local_memory_outbox_prune BEFORE UPDATE OF status ON local_memory_outbox
FOR EACH ROW
WHEN (NEW.status='synced' AND OLD.status<>'synced') EXECUTE FUNCTION handle_local_memory_outbox_prune();

CREATE FUNCTION handle_project_graph_owner() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE local_project_graph_activity SET owner_user_id=NEW.owner_user_id WHERE graph_id=NEW.graph_id;
    RETURN NEW;
END;
$$;
CREATE TRIGGER project_graph_owner AFTER UPDATE OF owner_user_id ON local_task_graphs
FOR EACH ROW
WHEN (OLD.owner_user_id<>NEW.owner_user_id) EXECUTE FUNCTION handle_project_graph_owner();

CREATE FUNCTION handle_project_graph_added() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO local_project_graph_activity
       SELECT NEW.graph_id, payload_field(NEW.input_json,'$.project_id'), owner_user_id, NEW.updated_at_unix_ms
       FROM local_task_graphs WHERE graph_id=NEW.graph_id
       ON CONFLICT(graph_id,project_id) DO UPDATE SET updated_at_unix_ms=excluded.updated_at_unix_ms
       WHERE excluded.updated_at_unix_ms > local_project_graph_activity.updated_at_unix_ms;
    RETURN NEW;
END;
$$;
CREATE TRIGGER project_graph_added AFTER INSERT ON local_tasks
FOR EACH ROW
WHEN (CASE WHEN (NEW.input_json IS JSON) THEN payload_kind(NEW.input_json,'$.project_id')='string' END) EXECUTE FUNCTION handle_project_graph_added();

CREATE FUNCTION handle_project_graph_removed() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM local_project_graph_activity
       WHERE graph_id=OLD.graph_id AND project_id=payload_field(OLD.input_json,'$.project_id');
       INSERT INTO local_project_graph_activity
       SELECT * FROM local_project_graph_rollup
       WHERE graph_id=OLD.graph_id AND project_id=payload_field(OLD.input_json,'$.project_id');
    RETURN OLD;
END;
$$;
CREATE TRIGGER project_graph_removed AFTER DELETE ON local_tasks
FOR EACH ROW
WHEN (CASE WHEN (OLD.input_json IS JSON) THEN payload_kind(OLD.input_json,'$.project_id')='string' END) EXECUTE FUNCTION handle_project_graph_removed();

CREATE FUNCTION handle_project_graph_changed() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM local_project_graph_activity
       WHERE graph_id=OLD.graph_id AND (OLD.graph_id<>NEW.graph_id OR OLD.input_json<>NEW.input_json
           OR NEW.updated_at_unix_ms<OLD.updated_at_unix_ms);
       INSERT INTO local_project_graph_activity
       SELECT * FROM local_project_graph_rollup
       WHERE graph_id=OLD.graph_id
         AND (OLD.graph_id<>NEW.graph_id OR OLD.input_json<>NEW.input_json
              OR NEW.updated_at_unix_ms<OLD.updated_at_unix_ms);
       INSERT INTO local_project_graph_activity
       SELECT NEW.graph_id, payload_field(NEW.input_json,'$.project_id'), owner_user_id, NEW.updated_at_unix_ms
       FROM local_task_graphs WHERE graph_id=NEW.graph_id
         AND CASE WHEN (NEW.input_json IS JSON) THEN payload_kind(NEW.input_json,'$.project_id')='string' END
       ON CONFLICT(graph_id,project_id) DO UPDATE SET updated_at_unix_ms=excluded.updated_at_unix_ms
       WHERE excluded.updated_at_unix_ms > local_project_graph_activity.updated_at_unix_ms;
    RETURN NEW;
END;
$$;
CREATE TRIGGER project_graph_changed AFTER UPDATE OF graph_id,input_json,updated_at_unix_ms ON local_tasks
FOR EACH ROW
WHEN (OLD.graph_id<>NEW.graph_id OR OLD.input_json<>NEW.input_json OR OLD.updated_at_unix_ms<>NEW.updated_at_unix_ms) EXECUTE FUNCTION handle_project_graph_changed();
