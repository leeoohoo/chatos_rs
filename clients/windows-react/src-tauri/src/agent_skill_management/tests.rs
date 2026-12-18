use super::*;

#[test]
fn overrides_are_account_scoped_and_persisted() {
    let directory = tempfile::tempdir().unwrap();
    let file = directory.path().join("AgentSkillOverrides.json");
    let store = AgentSkillStore::new(file.clone()).unwrap();
    let saved = store.save("alice", mutation("自定义职业")).unwrap();
    assert_eq!(saved.label, "自定义职业");
    assert!(saved.customized);
    assert_eq!(store.catalog("bob").unwrap()[0].label, "项目经理");

    let reopened = AgentSkillStore::new(file).unwrap();
    let reopened_catalog = reopened.catalog("alice").unwrap();
    assert_eq!(reopened_catalog.len(), 60);
    assert!(reopened_catalog.iter().all(|item| {
        item.resources.len() == 5
            && item.resources_en.len() == 5
            && item
                .resources
                .last()
                .is_some_and(|resource| resource.title != "缺少专属示例")
            && item
                .resources_en
                .last()
                .is_some_and(|resource| resource.title != "Missing worked example")
    }));
    let reopened_item = &reopened_catalog[0];
    assert_eq!(reopened_item.label, "自定义职业");
    assert_eq!(reopened_item.resources.len(), 5);
    assert_eq!(reopened_item.resources_en.len(), 5);
    assert_eq!(
        reopened_item.resources.last().unwrap().title,
        "完整示例与关键反例"
    );
    assert!(reopened_item
        .skill_ref
        .ends_with(&reopened_item.instructions_sha256[..12]));
    assert_eq!(reopened.catalog("bob").unwrap()[0].label, "项目经理");

    let persisted = fs::read_to_string(reopened.file.as_path()).unwrap();
    assert!(persisted.contains("\"labelEN\""));
    assert!(persisted.contains("\"skillMarkdownEN\""));
    assert!(!persisted.contains("\"labelEn\""));
}

#[test]
fn reset_restores_the_bundled_definition() {
    let directory = tempfile::tempdir().unwrap();
    let store = AgentSkillStore::new(directory.path().join("overrides.json")).unwrap();
    store.save("alice", mutation("自定义职业")).unwrap();
    let reset = store
        .reset("alice", AgentSkillKind::Profession, "project_manager")
        .unwrap();
    assert_eq!(reset.label, "项目经理");
    assert!(!reset.customized);
}

#[test]
fn runtime_snapshot_uses_the_trusted_context_language() {
    let directory = tempfile::tempdir().unwrap();
    let store = AgentSkillStore::new(directory.path().join("overrides.json")).unwrap();
    store.save("alice", mutation("自定义职业")).unwrap();

    let chinese = store
        .profession_runtime_snapshot("alice", "project_manager", "zh-CN")
        .unwrap();
    let english = store
        .profession_runtime_snapshot("alice", "project_manager", "en-US")
        .unwrap();

    assert_eq!(chinese.label, "自定义职业");
    assert_eq!(chinese.markdown, "# 自定义正文");
    assert_eq!(english.label, "Custom role");
    assert_eq!(english.markdown, "# Custom instructions");
    assert_ne!(chinese.skill_ref, english.skill_ref);
    assert!(store
        .profession_runtime_snapshot("alice", "project_manager", "fr-FR")
        .is_err());
}

#[test]
fn runtime_snapshot_trims_shared_catalog_markdown_for_host_context() {
    let directory = tempfile::tempdir().unwrap();
    let store = AgentSkillStore::new(directory.path().join("overrides.json")).unwrap();

    let snapshot = store
        .profession_runtime_snapshot("alice", "general_member", "zh-CN")
        .unwrap();

    assert!(!snapshot.markdown.is_empty());
    assert_eq!(snapshot.markdown, snapshot.markdown.trim());
    assert_eq!(
        snapshot.instructions_sha256,
        sha256(snapshot.markdown.trim())
    );
}

#[test]
fn rejects_unknown_keys_and_empty_bilingual_fields() {
    let directory = tempfile::tempdir().unwrap();
    let store = AgentSkillStore::new(directory.path().join("overrides.json")).unwrap();
    let mut unknown = mutation("自定义职业");
    unknown.key = "unknown".into();
    assert!(store.save("alice", unknown).is_err());
    let mut empty = mutation("自定义职业");
    empty.label_en = "  ".into();
    assert!(store.save("alice", empty).is_err());
}

fn mutation(label: &str) -> AgentSkillMutationInput {
    AgentSkillMutationInput {
        kind: AgentSkillKind::Profession,
        key: "project_manager".into(),
        label: label.into(),
        label_en: "Custom role".into(),
        description: "自定义说明".into(),
        description_en: "Custom description".into(),
        markdown: "# 自定义正文".into(),
        markdown_en: "# Custom instructions".into(),
    }
}
