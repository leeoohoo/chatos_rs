use super::*;
use std::fs;

fn store() -> (tempfile::TempDir, AgentProfileStore) {
    let directory = tempfile::tempdir().unwrap();
    let store = AgentProfileStore::new(directory.path().to_path_buf()).unwrap();
    (directory, store)
}

fn insert(connection: &Connection, owner: &str, id: &str, name: &str, status: &str) {
    connection
        .execute(
            r#"
        INSERT INTO local_agent_profiles (
            owner_user_id, id, name, description, role_prompt, model_config_id,
            thinking_level, profession_key, default_plugin_ids_json, default_skill_ids_json,
            heartbeat_enabled, heartbeat_interval_seconds, heartbeat_prompt,
            last_heartbeat_at_unix_ms, next_heartbeat_at_unix_ms, avatar_data,
            status, created_at_unix_ms, updated_at_unix_ms
        ) VALUES (?1, ?2, ?3, '说明', '内部角色提示', 'model-1', 'high', 'general_member',
                  '[]', '["agent.staff.hire","agent.staff.terminate","local.project.list"]',
                  1, 900, '检查未读消息', 100, 200, X'89504E47', ?4, 10, 20)
        "#,
            params![owner, id, name, status],
        )
        .unwrap();
}

#[test]
fn lists_only_active_owner_profiles_in_macos_order() {
    let (_directory, store) = store();
    let connection = Connection::open(store.database()).unwrap();
    insert(&connection, "alice", "b", "乙", "active");
    insert(&connection, "alice", "a", "甲", "active");
    insert(&connection, "alice", "archived", "丙", "archived");
    insert(&connection, "bob", "foreign", "零", "active");

    let profiles = store.list_active("alice").unwrap();
    assert_eq!(
        profiles
            .iter()
            .map(|profile| profile.id.as_str())
            .collect::<Vec<_>>(),
        vec!["b", "a"]
    );
    assert!(profiles[0].can_manage_staff);
    assert!(profiles[0].can_access_local_projects);
    assert!(profiles[0].has_avatar);
}

#[test]
fn projection_does_not_serialize_prompt_permissions_or_avatar_bytes() {
    let (_directory, store) = store();
    let connection = Connection::open(store.database()).unwrap();
    insert(&connection, "alice", "agent", "Agent", "active");

    let value = serde_json::to_value(&store.list_active("alice").unwrap()[0]).unwrap();
    assert!(value.get("rolePrompt").is_none());
    assert!(value.get("defaultSkillIds").is_none());
    assert!(value.get("avatarData").is_none());
    assert_eq!(value["hasAvatar"], true);
}

#[test]
fn editor_projection_returns_private_prompts_only_for_the_requested_owner_profile() {
    let (_directory, store) = store();
    let connection = Connection::open(store.database()).unwrap();
    insert(&connection, "alice", "agent", "Agent", "active");
    insert(&connection, "bob", "agent", "Foreign", "active");

    let editor = store.load_editor("alice", "agent").unwrap();
    assert_eq!(editor.profile.name, "Agent");
    assert_eq!(editor.role_prompt, "内部角色提示");
    assert_eq!(editor.heartbeat_prompt, "检查未读消息");
    assert!(store.load_editor("alice", "missing").is_err());
}

#[test]
fn malformed_profile_fails_closed_instead_of_becoming_partial_ui() {
    let (_directory, store) = store();
    let connection = Connection::open(store.database()).unwrap();
    insert(&connection, "alice", "agent", "Agent", "active");
    connection.execute(
        "UPDATE local_agent_profiles SET default_skill_ids_json = '[\"duplicate\",\"duplicate\"]' WHERE owner_user_id = 'alice'",
        [],
    ).unwrap();

    assert_eq!(store.list_active("alice").unwrap_err(), store_error());
}

#[test]
fn creates_and_updates_profiles_with_macos_permission_and_heartbeat_rules() {
    let (_directory, store) = store();
    let created = store
        .save("alice", mutation(), ResolvedAgentAvatar::Preserve)
        .unwrap();
    assert!(created.can_manage_staff);
    assert!(created.can_access_local_projects);
    assert!(created.next_heartbeat_at_unix_ms.is_some());

    let connection = Connection::open(store.database()).unwrap();
    connection.execute(
        "UPDATE local_agent_profiles SET default_skill_ids_json = '[\"custom.skill\",\"builtin.project-steward\"]' WHERE owner_user_id = 'alice' AND id = ?1",
        params![created.id],
    ).unwrap();
    let mut update = mutation();
    update.agent_id = Some(created.id.clone());
    update.expected_updated_at_unix_ms = Some(created.updated_at_unix_ms);
    update.can_manage_staff = false;
    update.can_access_local_projects = true;
    update.heartbeat_interval_seconds = 300;
    let saved = store
        .save("alice", update, ResolvedAgentAvatar::Preserve)
        .unwrap();
    assert!(!saved.can_manage_staff);
    assert!(saved.can_access_local_projects);

    let skills: String = connection.query_row(
        "SELECT default_skill_ids_json FROM local_agent_profiles WHERE owner_user_id = 'alice' AND id = ?1",
        params![created.id],
        |row| row.get(0),
    ).unwrap();
    assert_eq!(skills, r#"["custom.skill","local.project.list"]"#);
    assert_ne!(
        saved.next_heartbeat_at_unix_ms,
        created.next_heartbeat_at_unix_ms
    );
}

#[test]
fn rejects_stale_profile_updates() {
    let (_directory, store) = store();
    let created = store
        .save("alice", mutation(), ResolvedAgentAvatar::Preserve)
        .unwrap();
    let mut update = mutation();
    update.agent_id = Some(created.id);
    update.expected_updated_at_unix_ms = Some(created.updated_at_unix_ms.saturating_sub(1));
    assert_eq!(
        store
            .save("alice", update, ResolvedAgentAvatar::Preserve)
            .unwrap_err(),
        "Agent 状态已经变化，请刷新后重试。"
    );
}

#[test]
fn bundled_profession_catalog_matches_the_macos_contract() {
    let payload: SkillCatalogPayload = serde_json::from_str(SKILL_CATALOG).unwrap();
    assert_eq!(payload.professions.len(), 33);
    assert_eq!(payload.professions.first().unwrap().key, "project_manager");
    assert_eq!(payload.professions.last().unwrap().key, "general_member");
}

#[test]
fn avatar_replacement_is_normalized_and_removal_is_explicit() {
    let (_directory, store) = store();
    let source = image::RgbImage::from_pixel(400, 200, image::Rgb([20, 40, 60]));
    let mut encoded = Cursor::new(Vec::new());
    image::DynamicImage::ImageRgb8(source)
        .write_to(&mut encoded, image::ImageFormat::Jpeg)
        .unwrap();
    let avatar = normalize_avatar(encoded.into_inner()).unwrap();
    let created = store
        .save(
            "alice",
            mutation(),
            ResolvedAgentAvatar::Replace(avatar.clone()),
        )
        .unwrap();
    assert!(created.has_avatar);

    let connection = Connection::open(store.database()).unwrap();
    let stored: Vec<u8> = connection
        .query_row(
            "SELECT avatar_data FROM local_agent_profiles WHERE owner_user_id = 'alice' AND id = ?1",
            params![created.id],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(stored, avatar);
    assert_eq!(image::load_from_memory(&stored).unwrap().width(), 256);

    let mut preserve = mutation();
    preserve.agent_id = Some(created.id.clone());
    preserve.expected_updated_at_unix_ms = Some(created.updated_at_unix_ms);
    let preserved = store
        .save("alice", preserve, ResolvedAgentAvatar::Preserve)
        .unwrap();
    assert!(preserved.has_avatar);
    assert!(preserved.updated_at_unix_ms > created.updated_at_unix_ms);

    let mut update = mutation();
    update.agent_id = Some(created.id);
    update.expected_updated_at_unix_ms = Some(preserved.updated_at_unix_ms);
    let removed = store
        .save("alice", update, ResolvedAgentAvatar::Remove)
        .unwrap();
    assert!(!removed.has_avatar);
}

#[test]
fn avatar_preview_is_owner_revision_and_session_scoped() {
    let (_directory, store) = store();
    let source = image::RgbImage::from_pixel(12, 18, image::Rgb([70, 80, 90]));
    let mut encoded = Cursor::new(Vec::new());
    image::DynamicImage::ImageRgb8(source)
        .write_to(&mut encoded, image::ImageFormat::Png)
        .unwrap();
    let avatar = normalize_avatar(encoded.into_inner()).unwrap();
    let alice = store
        .save(
            "alice",
            mutation(),
            ResolvedAgentAvatar::Replace(avatar.clone()),
        )
        .unwrap();
    let connection = Connection::open(store.database()).unwrap();
    insert(&connection, "bob", &alice.id, "Foreign", "active");

    let session = store.activate_preview_session("alice", 7).unwrap();
    let path = format!("/{session}/{}/{}", alice.id, alice.updated_at_unix_ms);
    assert_eq!(store.protocol_body(&path).unwrap(), avatar);
    assert_eq!(
        store
            .protocol_body(&format!(
                "/{session}/{}/{}",
                alice.id,
                alice.updated_at_unix_ms.saturating_add(1)
            ))
            .unwrap_err(),
        http::StatusCode::NOT_FOUND
    );

    store.reset();
    assert_eq!(
        store.protocol_body(&path).unwrap_err(),
        http::StatusCode::UNAUTHORIZED
    );
}

#[cfg(unix)]
#[test]
fn confined_connector_directory_rejects_symlinked_roots() {
    use std::os::unix::fs::symlink;

    let directory = tempfile::tempdir().unwrap();
    let actual = directory.path().join("actual");
    fs::create_dir(&actual).unwrap();
    let linked_root = directory.path().join("linked-root");
    symlink(&actual, &linked_root).unwrap();
    assert!(confined_connector_directory(&linked_root).is_err());

    let root = directory.path().join("root");
    fs::create_dir(&root).unwrap();
    let target = root.join("target");
    fs::create_dir(&target).unwrap();
    symlink(&target, root.join("NativeConnector")).unwrap();
    assert!(confined_connector_directory(&root).is_err());
}

#[test]
fn confined_connector_directory_rejects_non_directory_paths() {
    let directory = tempfile::tempdir().unwrap();
    let file = directory.path().join("not-a-directory");
    fs::write(&file, b"file").unwrap();
    assert!(connector_storage::reject_link_or_non_directory(&file).is_err());
}

fn mutation() -> AgentProfileMutationInput {
    AgentProfileMutationInput {
        agent_id: None,
        expected_updated_at_unix_ms: None,
        name: "Agent".into(),
        description: "说明".into(),
        role_prompt: "负责完成分配的工作".into(),
        model_config_id: "model-1".into(),
        thinking_level: Some("high".into()),
        profession_key: "general_member".into(),
        can_manage_staff: true,
        can_access_local_projects: true,
        heartbeat_enabled: true,
        heartbeat_interval_seconds: 900,
        heartbeat_prompt: "检查未读消息".into(),
        avatar: AgentAvatarMutationInput::Preserve,
    }
}

#[test]
fn review_renaming_existing_agent_preserves_plugin_ids() {
    let (_directory, store) = store();
    let created = store
        .save("alice", mutation(), ResolvedAgentAvatar::Preserve)
        .unwrap();
    let connection = Connection::open(store.database()).unwrap();
    let expected = r#"["document"]"#;
    connection.execute(
        "UPDATE local_agent_profiles SET default_plugin_ids_json = ?1 WHERE owner_user_id = 'alice' AND id = ?2",
        params![expected, created.id],
    ).unwrap();
    let mut update = mutation();
    update.agent_id = Some(created.id.clone());
    update.expected_updated_at_unix_ms = Some(created.updated_at_unix_ms);
    update.name = "仅重命名".to_string();
    store
        .save("alice", update, ResolvedAgentAvatar::Preserve)
        .unwrap();
    let plugins: String = connection.query_row(
        "SELECT default_plugin_ids_json FROM local_agent_profiles WHERE owner_user_id = 'alice' AND id = ?1",
        params![created.id],
        |row| row.get(0),
    ).unwrap();
    assert_eq!(plugins, expected);
}

#[test]
fn v11_profile_survives_upgrade_rename_and_reopen() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    let database = confined_connector_directory(root)
        .unwrap()
        .join(DATABASE_FILENAME);
    let legacy = Connection::open(&database).unwrap();
    legacy
        .execute_batch(connector_storage::agent_migrations::V11)
        .unwrap();
    legacy
        .execute(
            r#"UPDATE local_agent_profiles SET default_plugin_ids_json = '["document"]',
           default_skill_ids_json = '["custom.skill"]' WHERE owner_user_id = 'fixture-owner'"#,
            [],
        )
        .unwrap();
    drop(legacy);

    let owner = "fixture-owner";
    let store = AgentProfileStore::new(root.to_path_buf()).unwrap();
    let editor = store.load_editor(owner, "fixture-agent").unwrap();
    let profile = editor.profile;
    assert_eq!(profile.thinking_level.as_deref(), Some("medium"));
    assert_eq!(profile.heartbeat_interval_seconds, 900);
    assert!(!profile.heartbeat_enabled && !profile.has_avatar);
    assert!(!profile.can_manage_staff && !profile.can_access_local_projects);
    assert_eq!(editor.role_prompt, "Preserve this role.");
    assert_eq!(profile.updated_at_unix_ms, 100);
    assert!(store.list_active("other").unwrap().is_empty());
    let mut update = mutation();
    update.agent_id = Some(profile.id);
    update.expected_updated_at_unix_ms = Some(profile.updated_at_unix_ms);
    update.name = "Renamed".into();
    update.description = profile.description;
    update.role_prompt = editor.role_prompt;
    update.model_config_id = profile.model_config_id;
    update.thinking_level = profile.thinking_level;
    update.can_manage_staff = false;
    update.can_access_local_projects = false;
    update.heartbeat_enabled = false;
    update.heartbeat_prompt = editor.heartbeat_prompt;
    let saved = store
        .save(owner, update, ResolvedAgentAvatar::Preserve)
        .unwrap();
    drop(store);
    let reopened = AgentProfileStore::new(root.to_path_buf()).unwrap();
    let profiles = reopened.list_active(owner).unwrap();
    assert_eq!(profiles.len(), 1);
    assert_eq!(profiles[0].name, "Renamed");
    assert_eq!(profiles[0].updated_at_unix_ms, saved.updated_at_unix_ms);
    let persisted: (String, String) = Connection::open(database).unwrap().query_row(
        "SELECT default_plugin_ids_json, default_skill_ids_json FROM local_agent_profiles WHERE owner_user_id = ?1 AND id = 'fixture-agent'",
        [owner], |row| Ok((row.get(0)?, row.get(1)?))
    ).unwrap();
    assert_eq!(
        persisted,
        (r#"["document"]"#.into(), r#"["custom.skill"]"#.into())
    );
}
