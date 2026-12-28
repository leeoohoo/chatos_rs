ALTER TABLE project_agent_messages ADD COLUMN IF NOT EXISTS project_selection_json TEXT;
CREATE TABLE IF NOT EXISTS legacy_agent_group_bindings AS
SELECT owner_user_id,id,project_id,project_manager_agent_id,default_agent_id
FROM project_agent_rooms WHERE conversation_kind='project_team' AND project_id <> 'group:'||id;
UPDATE project_agent_deliveries d SET status='cancelled',last_error='群聊已取消项目绑定',
    completed_at_unix_ms=greatest(created_at_unix_ms,(extract(epoch from now())*1000)::bigint)
FROM legacy_agent_group_bindings b WHERE d.owner_user_id=b.owner_user_id AND d.room_id=b.id
    AND d.status IN ('pending','running');
UPDATE local_agent_todos t SET status='blocked',blocked_reason='群聊已取消项目绑定'
FROM legacy_agent_group_bindings b WHERE t.owner_user_id=b.owner_user_id AND t.team_room_id=b.id
    AND t.status IN ('pending','in_progress');
UPDATE project_agent_rooms SET project_id='group:'||id,default_agent_id=NULL,project_manager_agent_id=NULL
WHERE conversation_kind='project_team' AND project_id <> 'group:'||id;
