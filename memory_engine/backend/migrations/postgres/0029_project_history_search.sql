CREATE FUNCTION engine_project_history_text(record_data jsonb)
RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT COALESCE(record_data->>'content', '') || ' ' || COALESCE((
        SELECT string_agg(attachment->>'display_name', ' ' ORDER BY position)
        FROM jsonb_array_elements(CASE
            WHEN record_data->>'role' = 'user'
                 AND jsonb_typeof(record_data #> '{metadata,ui_attachments}') = 'array'
            THEN record_data #> '{metadata,ui_attachments}' ELSE '[]'::jsonb END)
             WITH ORDINALITY AS entries(attachment, position)
    ), '');
$$;

CREATE INDEX engine_records_project_history_order_idx
    ON engine_records(tenant_id, source_id, project_partition_key, created_at DESC, id DESC)
    WHERE recall_eligible AND record_type = 'message' AND role IN ('user', 'assistant')
      AND project_partition_key LIKE 'project:%';

CREATE INDEX engine_records_project_history_trgm_idx
    ON engine_records USING gin (engine_project_history_text(data) gin_trgm_ops)
    WHERE recall_eligible AND record_type = 'message' AND role IN ('user', 'assistant')
      AND project_partition_key LIKE 'project:%';
