-- List only compact metadata. Windowing happens after grouping the evidence
-- for a plan, and before applying the cursor, so counts include the older pages.
WITH scoped AS (
    SELECT s.survey_id, s.project_resource_id, s.source_conversation_id, s.source_task_id,
           s.status AS survey_status, s.removed_at_unix_ms, r.status AS survey_run,
           CASE WHEN r.profile_key = 'task_execution' AND r.owner_entity_type = 'conversation_turn'
                THEN payload_field(r.input_json, '$.team_executor_context.team_id') END AS team_id,
           COALESCE(p.title, s.title) AS title, p.plan_id, p.revision,
           p.source_survey_id AS plan_survey_id, p.confirmed_at_unix_ms,
           h.version AS binding_version, h.markdown_sha256, h.state,
           GREATEST(s.updated_at_unix_ms, p.created_at_unix_ms, p.confirmed_at_unix_ms,
                    h.updated_at_unix_ms) AS updated_at_unix_ms,
           pr.status AS plan_run, pr.profile_key AS plan_profile,
           pr.owner_entity_type AS plan_source, t.status AS task_status, t.active_run_id,
           payload_field(t.input_json, '$.task_kind') AS task_kind,
           payload_field(t.input_json, '$.after_plan_confirmation') AS after_confirm,
           cr.status AS coordinator_status,
           EXISTS (SELECT 1 FROM local_conversation_turns other
                   WHERE other.conversation_id = p.source_conversation_id
                     AND other.turn_id <> ct.turn_id AND other.status = 'running') AS busy,
           EXISTS (SELECT 1 FROM local_agent_tool_invocations i
                   WHERE i.run_id = s.source_run_id AND i.tool_name = 'requirement_survey_create'
                     AND 'local-survey-' || i.invocation_id = s.survey_id AND i.status = 'succeeded'
                     AND payload_field(i.result_json, '$.run_state') = 'continuation_ready') AS collects,
           EXISTS (SELECT 1 FROM local_agent_events e WHERE e.run_id = p.source_run_id
                   AND e.event_type = 'requirement_plan_waiting'
                   AND payload_field(e.payload_json, '$.survey_id') = p.source_survey_id
                   AND payload_field(e.payload_json, '$.revision') = p.revision::text) AS waiting_for_plan,
           EXISTS (SELECT 1 FROM local_agent_events e WHERE e.run_id = cr.run_id
                   AND e.event_id = 'requirement-plan-dispatch:' || p.plan_id || ':' || p.revision) AS resumed
    FROM local_requirement_surveys s
    JOIN local_agent_runs r ON r.run_id = s.source_run_id AND r.owner_user_id = s.owner_user_id
    LEFT JOIN local_plan_evidence ev ON ev.survey_id = s.survey_id AND ev.owner_user_id = s.owner_user_id
    LEFT JOIN LATERAL (
        SELECT plan_id, revision, source_survey_id, source_conversation_id, title, created_at_unix_ms,
               confirmed_at_unix_ms, source_run_id
        FROM local_requirement_plans
        WHERE owner_user_id = s.owner_user_id AND plan_id = ev.plan_id
          AND project_resource_id = s.project_resource_id
        ORDER BY revision DESC LIMIT 1
    ) p ON true
    LEFT JOIN local_requirement_workflow_heads h ON h.owner_user_id = s.owner_user_id
        AND h.project_resource_id = s.project_resource_id AND h.source_conversation_id = p.source_conversation_id
        AND h.plan_id = p.plan_id AND h.plan_revision = p.revision
    LEFT JOIN local_agent_runs pr ON pr.run_id = p.source_run_id AND pr.owner_user_id = s.owner_user_id
    LEFT JOIN local_tasks t ON pr.owner_entity_type = 'task' AND t.task_id = pr.owner_entity_id
    LEFT JOIN local_task_graphs g ON g.graph_id = t.graph_id AND g.owner_user_id = s.owner_user_id
        AND g.source_entity_type = 'conversation_turn'
    LEFT JOIN local_conversation_turns ct ON ct.turn_id = CASE WHEN pr.owner_entity_type = 'task'
        THEN g.source_entity_id ELSE pr.owner_entity_id END AND ct.conversation_id = p.source_conversation_id
    LEFT JOIN local_agent_runs cr ON cr.run_id = ct.run_id AND cr.owner_user_id = s.owner_user_id
    WHERE s.owner_user_id = $1
      AND ($2::text IS NULL OR s.project_resource_id = $2)
      AND ($3::text IS NULL OR s.source_conversation_id = $3)
      AND ($4::text IS NULL OR s.source_task_id = $4)
      AND ($5::text IS NULL OR s.survey_id = $5)
      AND ($11::text IS NULL OR s.source_run_id = $11 OR p.source_run_id = $11 OR cr.run_id = $11)
), classified AS (
    SELECT *, CASE
        WHEN survey_status = 'expired' THEN 'expired'
        WHEN survey_status = 'open' AND (survey_run = 'cancelled'
          OR (NOT collects AND survey_run IN ('failed','succeeded'))) THEN 'expired'
        WHEN survey_status = 'open' THEN CASE WHEN collects THEN 'collect' ELSE 'answer' END
        WHEN confirmed_at_unix_ms IS NOT NULL THEN 'confirmed'
        WHEN state = 'planning' THEN CASE WHEN task_status IN ('failed','cancelled') OR
          (plan_profile = 'main_chat' AND plan_run IN ('failed','cancelled')) THEN 'failed' ELSE 'revising' END
        WHEN plan_id IS NOT NULL AND state IS DISTINCT FROM 'pending_draft' THEN 'history'
        WHEN plan_id IS NOT NULL AND coordinator_status IN ('cancelled','needs_review','paused') THEN 'attention'
        WHEN plan_id IS NOT NULL AND coordinator_status IN ('waiting_user','succeeded','failed')
          AND (plan_run = 'succeeded' OR (plan_profile = 'main_chat' AND plan_run = 'waiting_user' AND waiting_for_plan))
          THEN 'review'
        WHEN plan_id IS NULL AND collects THEN 'collected'
        WHEN COALESCE(plan_run, survey_run) IN ('failed','cancelled') THEN COALESCE(plan_run, survey_run)
        WHEN COALESCE(plan_run, survey_run) IN ('needs_review','paused','waiting_user') THEN 'attention'
        WHEN plan_id IS NULL AND survey_run = 'succeeded' THEN 'submitted'
        ELSE 'processing'
    END AS phase
    FROM scoped
), ranked AS (
    SELECT *, phase IN ('answer','collect','review') AS pending,
        row_number() OVER (PARTITION BY plan_id, CASE WHEN plan_id IS NULL THEN survey_id END
            ORDER BY (survey_id = plan_survey_id) DESC, updated_at_unix_ms DESC, survey_id DESC) AS rn
    FROM classified
    WHERE removed_at_unix_ms IS NULL OR $5 IS NOT NULL OR $12::boolean OR phase IN ('answer','collect','review','revising','processing')
), visible AS (
    SELECT * FROM ranked WHERE rn = 1 AND (NOT $6::boolean OR pending)
), page AS (
    SELECT survey_id, project_resource_id, source_conversation_id, source_task_id, team_id,
           title, phase, pending, updated_at_unix_ms, plan_id, plan_survey_id, revision,
           binding_version, markdown_sha256, resumed,
           CASE WHEN phase = 'review' THEN CASE
              WHEN plan_source = 'task' AND after_confirm = 'deliver_plan' THEN 'deliver_plan'
              WHEN busy THEN 'busy'
              WHEN plan_source = 'task' AND after_confirm = 'execute_plan' THEN 'execute_plan'
              ELSE 'continue' END END AS confirmation_effect,
           COALESCE(phase = 'review' AND NOT busy AND (
                (plan_source = 'task' AND task_kind = 'planning' AND active_run_id IS NULL AND task_status IN ('failed','succeeded','cancelled'))
                OR (plan_profile = 'main_chat' AND plan_run = 'waiting_user' AND waiting_for_plan)
           ), false) AS can_revise
    FROM visible
    WHERE $7::boolean IS NULL OR (pending, updated_at_unix_ms, survey_id) < ($7,$8::bigint,$9::text)
    ORDER BY pending DESC, updated_at_unix_ms DESC, survey_id DESC LIMIT $10
)
SELECT (SELECT count(*) FROM visible WHERE pending),
       COALESCE(jsonb_agg(to_jsonb(page) ORDER BY pending DESC, updated_at_unix_ms DESC, survey_id DESC), '[]')::text
FROM page
