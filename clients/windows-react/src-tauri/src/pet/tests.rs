use super::*;
use serde_json::json;

#[test]
fn preferences_are_device_wide_and_revision_guarded() {
    let directory = tempfile::tempdir().unwrap();
    let store = PetPreferencesStore::new(directory.path().to_path_buf());
    let initial = store.state().unwrap();
    assert_eq!(initial.snapshot(), PetPreferencesFile::default().snapshot());
    let updated = store
        .update(UpdatePetPreferencesInput {
            owner_user_id: "alice".into(),
            is_enabled: false,
            size: 180,
            show_process: false,
            show_completions: true,
            show_across_spaces: false,
            expected_revision: 1,
        })
        .unwrap();
    assert_eq!(updated.revision, 2);
    assert_eq!(store.state().unwrap(), updated);
    assert!(store
        .update(UpdatePetPreferencesInput {
            owner_user_id: "bob".into(),
            is_enabled: true,
            size: 104,
            show_process: true,
            show_completions: true,
            show_across_spaces: true,
            expected_revision: 1,
        })
        .unwrap_err()
        .contains("已经变化"));
}

#[test]
fn size_requires_the_macos_range_and_step() {
    for valid in [72, 76, 104, 180] {
        assert!(validate_size(valid).is_ok());
    }
    for invalid in [0, 71, 73, 178, 181] {
        assert!(validate_size(invalid).is_err());
    }
}

#[test]
fn position_updates_do_not_advance_the_settings_revision() {
    let directory = tempfile::tempdir().unwrap();
    let store = PetPreferencesStore::new(directory.path().to_path_buf());
    store
        .save_position(PhysicalPosition::new(-120, 480))
        .unwrap();
    let saved = store.state().unwrap();
    assert_eq!(saved.revision, 1);
    assert_eq!(saved.position, Some(SavedPosition { x: -120, y: 480 }));
}

#[test]
fn bundled_fengtuan_atlas_matches_the_macos_contract() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../macos/Support/Pets/fengtuan/spritesheet.webp");
    let bytes = read_bounded(&path, MAXIMUM_ATLAS_BYTES).unwrap();
    validate_atlas(&bytes).unwrap();
}

#[test]
fn run_projection_matches_macos_priority_and_preference_filters() {
    let now = 2_000_000;
    let active = vec![
        run("working", LocalAgentRunStatus::ModelRunning, now - 10),
        run("waiting", LocalAgentRunStatus::WaitingUser, now - 20),
    ];
    let terminal = vec![run("done", LocalAgentRunStatus::Succeeded, now - 30)];
    let presentation = project_presentation(
        "alice",
        active.clone(),
        terminal.clone(),
        &BTreeMap::new(),
        &PetPreferencesFile::default(),
        "zh-CN",
        now,
    )
    .unwrap();
    assert_eq!(presentation.animation_state, "waiting");
    assert_eq!(
        presentation.primary_activity.unwrap().kind,
        "waiting_for_user"
    );
    assert_eq!(presentation.active_work_count, 1);

    let preferences = PetPreferencesFile {
        show_process: false,
        show_completions: false,
        ..PetPreferencesFile::default()
    };
    let filtered = project_presentation(
        "alice",
        active,
        terminal,
        &BTreeMap::new(),
        &preferences,
        "zh-CN",
        now,
    )
    .unwrap();
    assert_eq!(filtered.primary_activity.unwrap().kind, "waiting_for_user");
    assert_eq!(filtered.active_work_count, 0);
}

#[test]
fn run_projection_rejects_cross_owner_and_expires_old_terminal_runs() {
    let now = 2_000_000;
    let mut foreign = run("foreign", LocalAgentRunStatus::ModelRunning, now);
    foreign.owner_user_id = "bob".into();
    assert!(project_presentation(
        "alice",
        vec![foreign],
        vec![],
        &BTreeMap::new(),
        &PetPreferencesFile::default(),
        "zh-CN",
        now,
    )
    .is_err());

    let expired = run(
        "expired",
        LocalAgentRunStatus::Failed,
        now - RECENT_TERMINAL_MILLISECONDS - 1,
    );
    let presentation = project_presentation(
        "alice",
        vec![],
        vec![expired],
        &BTreeMap::new(),
        &PetPreferencesFile::default(),
        "zh-CN",
        now,
    )
    .unwrap();
    assert_eq!(presentation, idle_presentation("zh-CN"));
}

#[test]
fn task_followup_gate_overrides_stale_running_pet_activity() {
    let now = 2_000_000;
    for gate in ["reviewing_followup", "waiting_confirmation"] {
        let run = run("gated", LocalAgentRunStatus::ModelRunning, now);
        let task_id = run.owner_entity_id.clone();
        let presentation = project_presentation(
            "alice",
            vec![run],
            vec![],
            &BTreeMap::from([(task_id, gate.to_owned())]),
            &PetPreferencesFile::default(),
            "zh-CN",
            now,
        )
        .unwrap();
        assert_eq!(presentation.animation_state, "running");
        assert_eq!(presentation.active_work_count, 1);
        assert_eq!(presentation.attention_count, 0);
        let activity = presentation.primary_activity.unwrap();
        assert_eq!(activity.kind, "working");
        assert_eq!(activity.detail_code, Some(gate));
    }
}

fn run(id: &str, status: LocalAgentRunStatus, updated_at_unix_ms: i64) -> LocalAgentRunSummary {
    LocalAgentRunSummary {
        run_id: id.into(),
        owner_user_id: "alice".into(),
        owner_entity_type: "task".into(),
        owner_entity_id: format!("task-{id}"),
        profile_key: "task_execution".into(),
        capability_policy_revision: "policy-1".into(),
        input: json!({"private": "never projected"}),
        status,
        task_status: None,
        current_task_run_id: None,
        version: 1,
        terminal_outcome: Some(json!({"secret": "never projected"})),
        created_at_unix_ms: updated_at_unix_ms.saturating_sub(100),
        updated_at_unix_ms,
    }
}
