-- Retain the previous binding only for historical message provenance.
CREATE TABLE IF NOT EXISTS local_legacy_group_bindings (
    owner_user_id TEXT NOT NULL, room_id TEXT NOT NULL, project_id TEXT NOT NULL,
    manager_id TEXT, default_agent_id TEXT, PRIMARY KEY(owner_user_id,room_id)
);
INSERT INTO local_legacy_group_bindings
SELECT owner_user_id,id,project_id,project_manager_agent_id,default_agent_id
FROM project_agent_rooms WHERE conversation_kind='project_team' AND project_id <> 'group:'||id
ON CONFLICT DO NOTHING;
-- Preserve all transcripts, attempts and completed results. Work queued by the
-- former manager must never resume under a different project scope.
UPDATE project_agent_deliveries d SET status='cancelled',last_error='群聊已取消项目绑定',
    completed_at_unix_ms=greatest(created_at_unix_ms,(extract(epoch from now())*1000)::bigint)
FROM local_legacy_group_bindings b WHERE d.owner_user_id=b.owner_user_id AND d.room_id=b.room_id
    AND d.status IN ('pending','running');
UPDATE local_agent_todos t SET status='blocked',blocked_reason='群聊已取消项目绑定'
FROM local_legacy_group_bindings b WHERE t.owner_user_id=b.owner_user_id AND t.team_room_id=b.room_id
    AND t.status IN ('pending','in_progress');
UPDATE project_agent_rooms SET project_id='group:'||id,default_agent_id=NULL,project_manager_agent_id=NULL
WHERE conversation_kind='project_team' AND project_id <> 'group:'||id;
