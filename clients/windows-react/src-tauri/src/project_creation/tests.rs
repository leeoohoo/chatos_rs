use super::*;

fn pending(root: &Path) -> PendingSelection {
    PendingSelection {
        owner_user_id: "alice".into(),
        presentation_id: "presentation-1".into(),
        canonical_root: fs::canonicalize(root).unwrap(),
        created_at: Instant::now(),
        saving: false,
    }
}

#[test]
fn catalog_matches_the_macos_project_type_keys() {
    assert_eq!(PROJECT_TYPES.len(), 27);
    assert_eq!(PROJECT_TYPES[0].key, LEGACY_PROJECT_TYPE);
    let keys = PROJECT_TYPES
        .iter()
        .map(|value| value.key)
        .collect::<std::collections::HashSet<_>>();
    assert_eq!(keys.len(), PROJECT_TYPES.len());
    assert!(validate_project_type("desktop_application").is_ok());
    assert!(validate_project_type("invented").is_err());

    let macos_catalog: Value = serde_json::from_str(include_str!(
        "../../../../macos/Sources/ChatOSCore/AgentSkills/Catalog/ChatOSSkillCatalog.json"
    ))
    .unwrap();
    let macos_types = macos_catalog["projectTypes"].as_array().unwrap();
    let windows_projection = PROJECT_TYPES
        .iter()
        .map(|value| {
            (
                value.key,
                value.label,
                value.description,
                value.category_key,
                value.category_label,
            )
        })
        .collect::<Vec<_>>();
    let macos_projection = macos_types
        .iter()
        .map(|value| {
            (
                value["key"].as_str().unwrap(),
                value["label"].as_str().unwrap(),
                value["description"].as_str().unwrap(),
                value["category_key"].as_str().unwrap(),
                value["category_label"].as_str().unwrap(),
            )
        })
        .collect::<Vec<_>>();
    assert_eq!(windows_projection, macos_projection);
}

#[test]
fn selection_tokens_are_owner_and_presentation_scoped() {
    let directory = tempfile::tempdir().unwrap();
    let manager = ProjectCreationManager::default();
    let selected = manager
        .stage("alice", "sheet-1", directory.path().into(), "repo".into())
        .unwrap();
    assert!(manager
        .begin_save("bob", "sheet-1", &selected.selection_id)
        .is_err());
    assert!(manager
        .begin_save("alice", "sheet-2", &selected.selection_id)
        .is_err());
    let accepted = manager
        .begin_save("alice", "sheet-1", &selected.selection_id)
        .unwrap();
    assert_eq!(accepted.canonical_root, directory.path());
    assert!(manager
        .begin_save("alice", "sheet-1", &selected.selection_id)
        .is_err());
    manager.finish_save(&selected.selection_id, false);
    assert!(manager
        .begin_save("alice", "sheet-1", &selected.selection_id)
        .is_ok());
}

#[test]
fn a_closed_sheet_rejects_a_late_native_picker_result() {
    let directory = tempfile::tempdir().unwrap();
    let manager = ProjectCreationManager::default();
    manager.discard("alice", "sheet-closed");
    assert!(manager
        .stage(
            "alice",
            "sheet-closed",
            directory.path().into(),
            "repo".into(),
        )
        .is_err());
}

#[test]
fn project_commit_persists_registry_and_grant_without_exposing_path() {
    let app_data = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    connector_state::ensure_owner_state(app_data.path(), "alice").unwrap();
    let created = create_project_transaction(
        app_data.path(),
        "alice",
        &pending(root.path()),
        "Local",
        "Description",
        LEGACY_PROJECT_TYPE,
    )
    .unwrap();
    assert_eq!(created.name, "Local");
    let state = connector_state::read_owner_state(app_data.path(), "alice").unwrap();
    let grants = workspace_grants(&state).unwrap();
    assert_eq!(grants.len(), 1);
    assert_eq!(
        Path::new(&grants[0].absolute_root),
        fs::canonicalize(root.path()).unwrap()
    );
    let database = app_data.path().join("NativeConnector/Projects.sqlite3");
    let connection = open_project_registry(&database).unwrap();
    let row = connection
        .query_row(
            "SELECT name, workspace_id, relative_root, status FROM local_project_records \
             WHERE owner_user_id = 'alice' AND id = ?1",
            params![created.id],
            |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, String>(3)?,
                ))
            },
        )
        .unwrap();
    assert_eq!(row.0, "Local");
    assert_eq!(row.1, grants[0].id);
    assert_eq!(row.2, "");
    assert_eq!(row.3, "active");
    assert!(load_journals(
        &journal_directory(&connector_directory(app_data.path()).unwrap()).unwrap()
    )
    .unwrap()
    .is_empty());
}

#[test]
fn journal_loading_rejects_too_many_entries_before_parsing_contents() {
    let directory = tempfile::tempdir().unwrap();
    for index in 0..=MAXIMUM_JOURNALS {
        fs::write(directory.path().join(format!("{index}.json")), b"{}").unwrap();
    }
    assert!(load_journals(directory.path()).is_err());
}

#[test]
fn active_and_archived_projects_block_duplicate_roots_but_removed_projects_do_not() {
    for status in ["active", "archived", "removed"] {
        let app_data = tempfile::tempdir().unwrap();
        let root = tempfile::tempdir().unwrap();
        connector_state::ensure_owner_state(app_data.path(), "alice").unwrap();
        let first = create_project_transaction(
            app_data.path(),
            "alice",
            &pending(root.path()),
            "First",
            "",
            LEGACY_PROJECT_TYPE,
        )
        .unwrap();
        let database = app_data.path().join("NativeConnector/Projects.sqlite3");
        let connection = open_project_registry(&database).unwrap();
        connection.execute(
            "UPDATE local_project_records SET status = ?1 WHERE owner_user_id = 'alice' AND id = ?2",
            params![status, first.id],
        ).unwrap();
        let second = create_project_transaction(
            app_data.path(),
            "alice",
            &pending(root.path()),
            "Second",
            "",
            LEGACY_PROJECT_TYPE,
        );
        assert_eq!(second.is_ok(), status == "removed", "status {status}");
    }
}

#[test]
fn journal_recovery_completes_a_registry_only_commit_even_if_root_is_offline() {
    let app_data = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    connector_state::ensure_owner_state(app_data.path(), "alice").unwrap();
    let state = connector_state::read_owner_state(app_data.path(), "alice").unwrap();
    let workspace =
        select_workspace_grant(&state, "alice", &fs::canonicalize(root.path()).unwrap()).unwrap();
    let journal = CreationJournal {
        schema_version: JOURNAL_SCHEMA_VERSION,
        owner_user_id: "alice".into(),
        workspace: workspace.clone(),
        project: JournalProject {
            id: "recovered-project".into(),
            name: "Recovered".into(),
            description: "".into(),
            project_type_key: LEGACY_PROJECT_TYPE.into(),
            created_at_unix_ms: 1,
        },
    };
    let connector = connector_directory(app_data.path()).unwrap();
    let journal_path = persist_journal(&connector, &journal).unwrap();
    let mut connection = open_project_registry(&connector.join("Projects.sqlite3")).unwrap();
    insert_journal_project(&mut connection, &journal).unwrap();
    drop(root);
    recover_project_creations(app_data.path(), "alice").unwrap();
    recover_project_creations(app_data.path(), "alice").unwrap();
    assert!(!journal_path.exists());
    let restored = connector_state::read_owner_state(app_data.path(), "alice").unwrap();
    assert_eq!(workspace_grants(&restored).unwrap(), vec![workspace]);
    let count: i64 = connection.query_row(
        "SELECT COUNT(*) FROM local_project_records WHERE owner_user_id = 'alice' AND id = 'recovered-project'",
        [], |row| row.get(0),
    ).unwrap();
    assert_eq!(count, 1);
}

#[cfg(unix)]
#[test]
fn direct_symbolic_link_selection_is_rejected() {
    use std::os::unix::fs::symlink;
    let parent = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    let link = parent.path().join("linked");
    symlink(root.path(), &link).unwrap();
    assert!(prepare_selected_directory(&link).is_err());
}
