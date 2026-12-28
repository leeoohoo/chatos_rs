-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

SELECT jsonb_build_object(
  'active', (SELECT jsonb_agg(jsonb_build_object(
    'release_id', a.release_id, 'values', r.data->'values'))
    FROM config_active_releases a JOIN config_releases r ON r.id = a.release_id),
  'defaults', (SELECT jsonb_object_agg(key, data->'default_value') FROM config_definitions),
  'pending', (SELECT jsonb_agg(k) FROM config_drafts d,
    LATERAL jsonb_object_keys(d.data->'changes') AS keys(k))
);
