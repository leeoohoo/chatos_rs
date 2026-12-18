use super::*;

#[tauri::command]
pub(crate) async fn load_agent_profile_editor(
    owner_user_id: String,
    agent_id: String,
    authentication: State<'_, AuthenticationManager>,
    store: State<'_, AgentProfileStore>,
) -> Result<AgentProfileEditorData, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    let store = store.inner().clone();
    let query_store = store.clone();
    let owner = owner_user_id.clone();
    let mut editor =
        tauri::async_runtime::spawn_blocking(move || query_store.load_editor(&owner, &agent_id))
            .await
            .map_err(|_| "Agent 编辑资料读取任务异常退出。".to_owned())??;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    let preview_session = store.activate_preview_session(&owner_user_id, generation)?;
    editor.profile = store.present_profile(editor.profile, &preview_session);
    Ok(editor)
}

#[tauri::command]
pub(crate) async fn save_agent_profile(
    owner_user_id: String,
    input: AgentProfileMutationInput,
    authentication: State<'_, AuthenticationManager>,
    store: State<'_, AgentProfileStore>,
    media_studio: State<'_, MediaStudioManager>,
) -> Result<AgentProfileSummary, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    let models = authentication
        .model_catalog_for_owner(&owner_user_id)
        .await
        .map_err(|error| error.message)?;
    let selected = models
        .iter()
        .find(|model| {
            model.id == input.model_config_id.trim() && model.enabled && model.has_api_key
        })
        .ok_or_else(|| "所选 Agent 模型不可用，请刷新后重试。".to_owned())?;
    let option = model_option_from_gateway(selected);
    let thinking = normalized_optional(input.thinking_level.as_deref());
    if thinking.as_deref().is_some_and(|level| {
        level != "auto"
            && (!option.supports_reasoning || !option.thinking_levels.contains(&level.to_owned()))
    }) {
        return Err("Agent 思考等级无效，请重新选择。".into());
    }
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    let avatar_cleanup = match &input.avatar {
        AgentAvatarMutationInput::Staged {
            presentation_id, ..
        } => Some(presentation_id.clone()),
        _ => None,
    };
    let media = media_studio.inner().clone();
    let avatar_owner = owner_user_id.clone();
    let avatar_input = input.avatar.clone();
    let avatar = tauri::async_runtime::spawn_blocking(move || {
        resolve_avatar_mutation(&media, &avatar_owner, generation, &avatar_input)
    })
    .await
    .map_err(|_| "头像处理任务异常退出。".to_owned())??;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    let store = store.inner().clone();
    let save_store = store.clone();
    let owner = owner_user_id.clone();
    let saved =
        tauri::async_runtime::spawn_blocking(move || save_store.save(&owner, input, avatar))
            .await
            .map_err(|_| "Agent 保存任务异常退出。".to_owned())??;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    if let Some(presentation_id) = avatar_cleanup {
        let _ = media_studio.discard_agent_avatar_presentation(
            &owner_user_id,
            generation,
            &presentation_id,
        );
    }
    let preview_session = store.activate_preview_session(&owner_user_id, generation)?;
    Ok(store.present_profile(saved, &preview_session))
}

pub(super) fn map_profile(row: &rusqlite::Row<'_>) -> rusqlite::Result<AgentProfileSummary> {
    let id: String = row.get(0)?;
    let name: String = row.get(1)?;
    let description: String = row.get(2)?;
    let role_prompt: String = row.get(3)?;
    let model_config_id: String = row.get(4)?;
    let thinking_level: Option<String> = row.get(5)?;
    let profession_key: String = row.get(6)?;
    let plugin_ids = parse_identifiers(row.get::<_, String>(7)?)?;
    let skill_ids = parse_identifiers(row.get::<_, String>(8)?)?;
    let heartbeat_enabled = integer_bool(row.get(9)?)?;
    let heartbeat_interval_seconds: i64 = row.get(10)?;
    let heartbeat_prompt: String = row.get(11)?;
    let last_heartbeat_at_unix_ms: Option<i64> = row.get(12)?;
    let next_heartbeat_at_unix_ms: Option<i64> = row.get(13)?;
    let avatar_bytes: Option<i64> = row.get(14)?;
    let created_at_unix_ms: i64 = row.get(15)?;
    let updated_at_unix_ms: i64 = row.get(16)?;

    validate_agent_identifier(&id)?;
    validate_text(&name, 120, false)?;
    validate_text(&description, 2_000, true)?;
    validate_text(&role_prompt, 32_000, false)?;
    validate_identifier(&model_config_id)?;
    if thinking_level.as_deref().is_some_and(|value| {
        !matches!(
            value,
            "auto" | "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
        )
    }) {
        return Err(invalid_row());
    }
    if !PROFESSION_KEYS.contains(&profession_key.as_str()) {
        return Err(invalid_row());
    }
    if plugin_ids.len() > 100 || skill_ids.len() > 100 {
        return Err(invalid_row());
    }
    validate_text(&heartbeat_prompt, 8_000, true)?;
    if !(60..=86_400).contains(&heartbeat_interval_seconds)
        || last_heartbeat_at_unix_ms.is_some_and(|value| value < 0)
        || next_heartbeat_at_unix_ms.is_some_and(|value| value < 0)
        || avatar_bytes.is_some_and(|value| !(1..=MAXIMUM_AVATAR_BYTES).contains(&value))
        || created_at_unix_ms < 0
        || updated_at_unix_ms < created_at_unix_ms
    {
        return Err(invalid_row());
    }

    let has_legacy_permission = skill_ids
        .iter()
        .any(|value| value == LEGACY_PROJECT_STEWARD);
    let can_manage_staff = has_legacy_permission
        || (skill_ids.iter().any(|value| value == STAFF_HIRE)
            && skill_ids.iter().any(|value| value == STAFF_TERMINATE));
    let can_access_local_projects =
        has_legacy_permission || skill_ids.iter().any(|value| value == LOCAL_PROJECT_LIST);

    Ok(AgentProfileSummary {
        id,
        name,
        description,
        model_config_id,
        thinking_level,
        profession_key,
        heartbeat_enabled,
        heartbeat_interval_seconds,
        last_heartbeat_at_unix_ms,
        next_heartbeat_at_unix_ms,
        can_manage_staff,
        can_access_local_projects,
        has_avatar: avatar_bytes.is_some(),
        avatar_preview_url: None,
        created_at_unix_ms,
        updated_at_unix_ms,
    })
}
