use super::*;

#[tokio::test]
async fn agent_catalog_freezes_only_manifest_backed_stdio_components() {
    let fixture = CatalogFixture::new();
    let mut record = fixture.record();
    record.spec.args = vec!["mcp".into()];
    let client = catalog_client(&record);
    let manager = PluginApplicationManager::new(fixture.app_data.clone());

    let plugins = manager
        .list_agent_plugins(&client, "owner-1")
        .await
        .unwrap();

    assert_eq!(plugins.len(), 1);
    assert_eq!(plugins[0].installation_id, "installation-1");
    assert_eq!(plugins[0].plugin_id, "plugin-1");
    assert_eq!(plugins[0].component_key, "server-1");
    assert_eq!(plugins[0].component_revision, "revision-1");
    assert_eq!(plugins[0].release_id, "release-1");
    assert_eq!(plugins[0].manifest_version, "1.0.0");
    assert_eq!(plugins[0].display_name, "Plugin Agent Tools");
    assert_eq!(plugins[0].selection_id(), "plugin-1\0server-1");
    assert!(!plugins[0]
        .frozen_identity()
        .contains(&fixture.app_data.to_string_lossy().to_string()));
    assert_eq!(client.remaining(), 0);
}

#[tokio::test]
async fn skill_only_plugin_is_selectable_and_resolves_without_an_executable() {
    let fixture = CatalogFixture::new();
    let skill = fixture.installation.join("skills").join("portable-helper");
    fs::create_dir_all(skill.join("references")).unwrap();
    fs::write(
        skill.join("SKILL.md"),
        "---\nname: portable-helper\ndescription: Portable helper rules\n---\nFollow the portable rules.\n",
    )
    .unwrap();
    fs::write(skill.join("references/guide.md"), "Guide").unwrap();
    fixture.write_manifest(json!({
        "schemaVersion": 3,
        "name": "portable-helper",
        "version": "1.0.0",
        "description": "Portable helper rules.",
        "skills": ["skills/portable-helper"],
        "mcpServers": {},
        "interface": {"displayName": "Portable Helper"},
        "permissions": []
    }));
    let mut record = fixture.record();
    record.spec.component_id = "skills-only".into();
    record.spec.server_id = "skills-only".into();
    record.spec.executable_path = fixture
        .installation
        .join("chatos.plugin.json")
        .to_string_lossy()
        .into_owned();
    record.spec.args.clear();
    let manager = PluginApplicationManager::new(fixture.app_data.clone());

    let options = manager
        .list_agent_plugins(&catalog_client(&record), "owner-1")
        .await
        .unwrap();
    assert_eq!(options.len(), 1);
    assert_eq!(options[0].component_key, "skills-only");
    assert_eq!(options[0].display_name, "Portable Helper");

    let client = ScriptedMetadataClient::new(vec![Ok(record_result(record))]);
    let resolved = manager
        .resolve_agent_plugin(&client, "owner-1", &options[0])
        .await
        .unwrap();
    assert!(resolved.executable.is_none());
    assert!(resolved.args.is_empty());
    assert!(resolved.environment.is_empty());
    assert_eq!(resolved.network_policy, "disabled");
    assert_eq!(resolved.skill_snapshot.len(), 1);
}

#[tokio::test]
async fn agent_plugin_network_permission_selects_the_sandbox_policy() {
    let fixture = CatalogFixture::new();
    let mut manifest = CatalogFixture::valid_manifest();
    manifest["permissions"] = json!([
        {
            "permission": "process.spawn",
            "required": true,
            "components": ["server-1"]
        },
        {
            "permission": "network.client",
            "required": true,
            "components": ["server-1"]
        }
    ]);
    fixture.write_manifest(manifest);
    let mut record = fixture.record();
    record.spec.args = vec!["mcp".into()];
    let manager = PluginApplicationManager::new(fixture.app_data.clone());
    let options = manager
        .list_agent_plugins(&catalog_client(&record), "owner-1")
        .await
        .unwrap();
    assert_eq!(options.len(), 1);

    let client = ScriptedMetadataClient::new(vec![Ok(record_result(record))]);
    let resolved = manager
        .resolve_agent_plugin(&client, "owner-1", &options[0])
        .await
        .unwrap();
    assert_eq!(resolved.network_policy, "controlled");
}

#[tokio::test]
async fn hook_only_plugin_is_selectable_and_resolves_without_an_executable() {
    let fixture = CatalogFixture::new();
    fixture.write_manifest(json!({
        "schemaVersion": 3,
        "name": "hook-only",
        "version": "1.0.0",
        "description": "Lifecycle hooks.",
        "hooks": [{"componentKey": "lifecycle", "source": "hooks/lifecycle.json"}],
        "mcpServers": {},
        "interface": {"displayName": "Hook Only"},
        "permissions": []
    }));
    let mut record = fixture.record();
    record.spec.component_id = "hooks-only".into();
    record.spec.server_id = "hooks-only".into();
    record.spec.executable_path = fixture
        .installation
        .join("chatos.plugin.json")
        .to_string_lossy()
        .into_owned();
    record.spec.args.clear();
    let manager = PluginApplicationManager::new(fixture.app_data.clone());

    let options = manager
        .list_agent_plugins(&catalog_client(&record), "owner-1")
        .await
        .unwrap();
    assert_eq!(options.len(), 1);
    assert_eq!(options[0].component_key, "hooks-only");
    assert_eq!(options[0].display_name, "Hook Only");

    let client = ScriptedMetadataClient::new(vec![Ok(record_result(record))]);
    let resolved = manager
        .resolve_agent_plugin(&client, "owner-1", &options[0])
        .await
        .unwrap();
    assert!(resolved.executable.is_none());
    assert!(resolved.args.is_empty());
    assert!(resolved.environment.is_empty());
    assert_eq!(resolved.skill_snapshot.len(), 0);
}

#[tokio::test]
async fn agent_catalog_rejects_missing_or_non_stdio_manifest_components() {
    let fixture = CatalogFixture::new();
    let mut record = fixture.record();
    record.spec.args = vec!["mcp".into()];
    let manager = PluginApplicationManager::new(fixture.app_data.clone());
    let mut manifest = CatalogFixture::valid_manifest();
    manifest["mcpServers"]["server-1"]["type"] = json!("http");
    fixture.write_manifest(manifest);

    let plugins = manager
        .list_agent_plugins(&catalog_client(&record), "owner-1")
        .await
        .unwrap();

    assert!(plugins.is_empty());
}

#[tokio::test]
async fn agent_catalog_hides_unresolvable_secret_or_argument_bindings() {
    let fixture = CatalogFixture::new();
    let mut secret_record = fixture.record();
    secret_record.spec.args = vec!["mcp".into()];
    secret_record
        .spec
        .environment_secret_refs
        .insert("API_TOKEN".into(), "credential-1".into());
    let manager = PluginApplicationManager::new(fixture.app_data.clone());
    assert!(manager
        .list_agent_plugins(&catalog_client(&secret_record), "owner-1")
        .await
        .unwrap()
        .is_empty());

    let mut unbound_manifest = CatalogFixture::valid_manifest();
    unbound_manifest["mcpServers"]["server-1"]["env"] =
        json!({"API_TOKEN": "${credential:primary-token}"});
    fixture.write_manifest(unbound_manifest);
    let mut unbound_record = fixture.record();
    unbound_record.spec.args = vec!["mcp".into()];
    assert!(manager
        .list_agent_plugins(&catalog_client(&unbound_record), "owner-1")
        .await
        .unwrap()
        .is_empty());

    fixture.write_manifest(CatalogFixture::valid_manifest());
    let mut drifted_record = fixture.record();
    drifted_record.spec.args = vec!["different-mode".into()];
    assert!(manager
        .list_agent_plugins(&catalog_client(&drifted_record), "owner-1")
        .await
        .unwrap()
        .is_empty());
}

#[tokio::test]
async fn agent_runtime_resolves_only_the_exact_frozen_installation() {
    let fixture = CatalogFixture::new();
    let skill = fixture.installation.join("skills").join("plugin-helper");
    fs::create_dir_all(&skill).unwrap();
    fs::write(
        skill.join("SKILL.md"),
        "---\nname: plugin-helper\ndescription: Plugin helper\n---\nFollow the Plugin rules.\n",
    )
    .unwrap();
    let mut manifest = CatalogFixture::valid_manifest();
    manifest["skills"] = json!(["./skills/plugin-helper"]);
    fixture.write_manifest(manifest);
    let mut record = fixture.record();
    record.spec.args = vec!["mcp".into()];
    let expected = frozen_agent_option(&record);
    let client = ScriptedMetadataClient::new(vec![Ok(record_result(record))]);
    let manager = PluginApplicationManager::new(fixture.app_data.clone());

    let resolved = manager
        .resolve_agent_plugin(&client, "owner-1", &expected)
        .await
        .unwrap();

    assert_eq!(resolved.identity, expected);
    assert_eq!(resolved.executable, Some(fixture.executable));
    assert_eq!(resolved.args, ["mcp"]);
    assert!(resolved.environment.is_empty());
    assert_eq!(resolved.skill_snapshot.len(), 1);
    assert_eq!(client.remaining(), 0);
}

#[tokio::test]
async fn agent_runtime_rejects_component_release_or_manifest_drift() {
    for drift in ["component", "release", "manifest", "skill"] {
        let fixture = CatalogFixture::new();
        let mut record = fixture.record();
        record.spec.args = vec!["mcp".into()];
        let expected = frozen_agent_option(&record);
        match drift {
            "component" => record.spec.component_revision = "revision-2".into(),
            "release" => record.spec.release_id = "release-2".into(),
            "manifest" => {
                let mut manifest = CatalogFixture::valid_manifest();
                manifest["version"] = json!("2.0.0");
                fixture.write_manifest(manifest);
            }
            "skill" => {
                let mut manifest = CatalogFixture::valid_manifest();
                manifest["skills"] = json!(["./skills/missing"]);
                fixture.write_manifest(manifest);
            }
            _ => unreachable!(),
        }
        let client = ScriptedMetadataClient::new(vec![Ok(record_result(record))]);
        let manager = PluginApplicationManager::new(fixture.app_data.clone());

        assert!(manager
            .resolve_agent_plugin(&client, "owner-1", &expected)
            .await
            .is_err());
    }
}

#[tokio::test]
async fn agent_runtime_fails_closed_without_a_windows_secret_resolver() {
    let fixture = CatalogFixture::new();
    let mut record = fixture.record();
    record.spec.args = vec!["mcp".into()];
    let expected = frozen_agent_option(&record);
    record
        .spec
        .environment_secret_refs
        .insert("API_TOKEN".into(), "credential-1".into());
    let client = ScriptedMetadataClient::new(vec![Ok(record_result(record))]);
    let manager = PluginApplicationManager::new(fixture.app_data.clone());

    assert!(manager
        .resolve_agent_plugin(&client, "owner-1", &expected)
        .await
        .is_err());
}

#[tokio::test]
async fn configured_secret_is_resolved_only_into_the_runtime_environment() {
    let fixture = CatalogFixture::new();
    let mut manifest = CatalogFixture::valid_manifest();
    manifest["mcpServers"]["server-1"]["env"] = json!({"API_TOKEN": "${credential:primary-token}"});
    fixture.write_manifest(manifest);
    let mut record = fixture.record();
    record.spec.args = vec!["mcp".into()];
    record.spec.environment_secret_refs = environment_secret_references(
        "owner-1",
        "plugin-1",
        &BTreeMap::from([(
            "API_TOKEN".to_owned(),
            "${credential:primary-token}".to_owned(),
        )]),
    )
    .unwrap();
    let credentials = Arc::new(MemoryPluginCredentialStore::default());
    let reference = record.spec.environment_secret_refs["API_TOKEN"].clone();
    credentials
        .save(&reference, "runtime-secret-value")
        .unwrap();
    let manager =
        PluginApplicationManager::with_credential_store(fixture.app_data.clone(), credentials);

    let options = manager
        .list_agent_plugins(&catalog_client(&record), "owner-1")
        .await
        .unwrap();
    assert_eq!(options.len(), 1);
    let resolved = manager
        .resolve_agent_plugin(
            &ScriptedMetadataClient::new(vec![Ok(record_result(record))]),
            "owner-1",
            &options[0],
        )
        .await
        .unwrap();

    assert_eq!(resolved.environment["API_TOKEN"], "runtime-secret-value");
    let public_projection = format!("{options:?}");
    assert!(!public_projection.contains("runtime-secret-value"));
    assert!(!public_projection.contains(&reference));
    assert!(!public_projection.contains("primary-token"));
    assert!(!format!("{resolved:?}").contains("runtime-secret-value"));
}

#[tokio::test]
async fn agent_runtime_rejects_arguments_that_drift_from_the_manifest() {
    let fixture = CatalogFixture::new();
    let mut record = fixture.record();
    record.spec.args = vec!["different-mode".into()];
    let expected = frozen_agent_option(&record);
    let client = ScriptedMetadataClient::new(vec![Ok(record_result(record))]);
    let manager = PluginApplicationManager::new(fixture.app_data.clone());

    assert!(manager
        .resolve_agent_plugin(&client, "owner-1", &expected)
        .await
        .is_err());
}
