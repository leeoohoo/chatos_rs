use super::*;

#[tokio::test]
async fn update_commits_metadata_version_and_replaces_incompatible_credentials() {
    let directory = tempfile::tempdir().unwrap();
    let vault = Arc::new(memory_vault(directory.path().join("credentials.json")));
    vault
        .save(
            "owner-1",
            "connection-1",
            &RemoteCredentialBundle {
                password: Some("old-secret".into()),
                ..RemoteCredentialBundle::default()
            },
        )
        .unwrap();
    let manager = manager_with_vault(vault.clone());
    let private_key = directory.path().join("id_ed25519");
    std::fs::write(&private_key, b"private-key").unwrap();
    let private_key = private_key.canonicalize().unwrap();
    let selection = manager
        .credential_file_selections
        .stage(
            "owner-1",
            "editor-1",
            credential_files::RemoteCredentialFileKind::PrivateKey,
            private_key.clone(),
            "id_ed25519".into(),
        )
        .unwrap();
    let mut updated = record("connection-1", 5);
    updated.authentication_type = LocalRemoteAuthenticationType::PrivateKey;
    let client = ScriptedMetadata::new(vec![
        Ok(HostResult::RemoteConnection {
            connection: Some(record("connection-1", 4)),
        }),
        Ok(HostResult::RemoteConnection {
            connection: Some(updated),
        }),
    ]);
    let mut input = password_input(RemoteSecretMutation::Keep);
    input.authentication_type = LocalRemoteAuthenticationType::PrivateKey;
    input.credentials.private_key_path = RemoteSecretMutation::Replace(selection.selection_id);

    let presented = manager
        .update(
            &client,
            "owner-1",
            "connection-1",
            4,
            Some("editor-1"),
            input,
        )
        .await
        .unwrap();

    assert_eq!(presented.version, 5);
    assert!(!presented.has_password);
    assert!(presented.has_private_key_path);
    let stored = vault.load("owner-1", "connection-1").unwrap().unwrap();
    assert!(stored.password.is_none());
    assert_eq!(stored.private_key_path.as_deref(), private_key.to_str());
    let commands = client.commands();
    let HostCommand::UpdateRemoteConnection(command) = &commands[1] else {
        panic!("expected update command");
    };
    assert_eq!(command.expected_version, 4);
    assert_eq!(
        command.spec.authentication_type,
        LocalRemoteAuthenticationType::PrivateKey
    );
}

#[tokio::test]
async fn delete_restores_credentials_when_host_delete_fails() {
    let directory = tempfile::tempdir().unwrap();
    let vault = Arc::new(memory_vault(directory.path().join("credentials.json")));
    vault
        .save(
            "owner-1",
            "connection-1",
            &RemoteCredentialBundle {
                password: Some("secret".into()),
                ..RemoteCredentialBundle::default()
            },
        )
        .unwrap();
    let manager = manager_with_vault(vault.clone());
    let client = ScriptedMetadata::new(vec![
        Ok(HostResult::RemoteConnection {
            connection: Some(record("connection-1", 3)),
        }),
        Err("删除冲突。".into()),
    ]);

    let error = manager
        .delete(&client, "owner-1", "connection-1", 3)
        .await
        .unwrap_err();

    assert_eq!(error, "删除冲突。");
    assert_eq!(
        vault
            .load("owner-1", "connection-1")
            .unwrap()
            .unwrap()
            .password
            .as_deref(),
        Some("secret")
    );
}

#[tokio::test]
async fn delete_commits_host_version_and_removes_local_credentials() {
    let directory = tempfile::tempdir().unwrap();
    let vault = Arc::new(memory_vault(directory.path().join("credentials.json")));
    vault
        .save(
            "owner-1",
            "connection-1",
            &RemoteCredentialBundle {
                password: Some("secret".into()),
                ..RemoteCredentialBundle::default()
            },
        )
        .unwrap();
    let manager = manager_with_vault(vault.clone());
    let client = ScriptedMetadata::new(vec![
        Ok(HostResult::RemoteConnection {
            connection: Some(record("connection-1", 3)),
        }),
        Ok(HostResult::RemoteConnectionDeleted {
            connection_id: "connection-1".into(),
        }),
    ]);

    let deleted = manager
        .delete(&client, "owner-1", "connection-1", 3)
        .await
        .unwrap();

    assert_eq!(deleted, "connection-1");
    assert!(vault.load("owner-1", "connection-1").unwrap().is_none());
    let commands = client.commands();
    let HostCommand::DeleteRemoteConnection(command) = &commands[1] else {
        panic!("expected delete command");
    };
    assert_eq!(command.expected_version, 3);
}

#[tokio::test]
async fn get_removes_a_local_credential_when_host_no_longer_has_the_connection() {
    let directory = tempfile::tempdir().unwrap();
    let vault = Arc::new(memory_vault(directory.path().join("credentials.json")));
    vault
        .save(
            "owner-1",
            "connection-1",
            &RemoteCredentialBundle {
                password: Some("orphaned".into()),
                ..RemoteCredentialBundle::default()
            },
        )
        .unwrap();
    let manager = manager_with_vault(vault.clone());
    let client = ScriptedMetadata::new(vec![Ok(HostResult::RemoteConnection { connection: None })]);

    assert!(manager
        .get(&client, "owner-1", "connection-1")
        .await
        .unwrap()
        .is_none());
    assert!(vault.load("owner-1", "connection-1").unwrap().is_none());
}

#[tokio::test]
async fn list_uses_only_local_credential_flags_and_removes_stale_vault_entries() {
    let directory = tempfile::tempdir().unwrap();
    let vault = Arc::new(memory_vault(directory.path().join("credentials.json")));
    for connection_id in ["connection-1", "stale-connection"] {
        vault
            .save(
                "owner-1",
                connection_id,
                &RemoteCredentialBundle {
                    password: Some(format!("secret-{connection_id}")),
                    ..RemoteCredentialBundle::default()
                },
            )
            .unwrap();
    }
    let manager = manager_with_vault(vault.clone());
    let client = ScriptedMetadata::new(vec![Ok(HostResult::RemoteConnections {
        connections: vec![record("connection-1", 1)],
    })]);

    let listed = manager.list(&client, "owner-1").await.unwrap();

    assert_eq!(listed.len(), 1);
    assert!(listed[0].has_password);
    assert!(!listed[0].has_private_key_path);
    assert!(!listed[0].has_jump_password);
    assert!(vault.load("owner-1", "stale-connection").unwrap().is_none());
}

#[tokio::test]
async fn update_rejects_stale_expected_version_before_touching_credentials() {
    let directory = tempfile::tempdir().unwrap();
    let vault = Arc::new(memory_vault(directory.path().join("credentials.json")));
    vault
        .save(
            "owner-1",
            "connection-1",
            &RemoteCredentialBundle {
                password: Some("old-secret".into()),
                ..RemoteCredentialBundle::default()
            },
        )
        .unwrap();
    let manager = manager_with_vault(vault.clone());
    let client = ScriptedMetadata::new(vec![Ok(HostResult::RemoteConnection {
        connection: Some(record("connection-1", 7)),
    })]);

    let error = manager
        .update(
            &client,
            "owner-1",
            "connection-1",
            6,
            None,
            password_input(RemoteSecretMutation::Replace("new-secret".into())),
        )
        .await
        .unwrap_err();

    assert!(error.contains("刷新"));
    assert_eq!(client.commands().len(), 1);
    assert_eq!(
        vault
            .load("owner-1", "connection-1")
            .unwrap()
            .unwrap()
            .password
            .as_deref(),
        Some("old-secret")
    );
}

#[tokio::test]
async fn referenced_jump_connection_is_owner_scoped_and_supplies_route_metadata() {
    let directory = tempfile::tempdir().unwrap();
    let vault = Arc::new(memory_vault(directory.path().join("credentials.json")));
    let manager = manager_with_vault(vault.clone());
    let mut jump = record("jump-1", 2);
    jump.host = "jump.example.com".into();
    jump.port = 2202;
    jump.username = "jumper".into();
    let client = ScriptedMetadata::new(vec![
        Ok(HostResult::RemoteConnection {
            connection: Some(jump),
        }),
        Ok(HostResult::RemoteConnection {
            connection: Some(record("connection-1", 1)),
        }),
    ]);
    let mut input = password_input(RemoteSecretMutation::Replace("secret".into()));
    input.jump_enabled = true;
    input.jump_connection_id = Some("jump-1".into());
    input.jump_host = Some("untrusted.example.com".into());
    input.jump_port = Some(1234);
    input.jump_username = Some("untrusted".into());
    input.credentials.jump_password = RemoteSecretMutation::Replace("must-not-store".into());

    manager
        .create(&client, "owner-1", None, input)
        .await
        .unwrap();

    let commands = client.commands();
    let HostCommand::CreateRemoteConnection(command) = &commands[1] else {
        panic!("expected create command");
    };
    assert_eq!(command.spec.jump_host.as_deref(), Some("jump.example.com"));
    assert_eq!(command.spec.jump_port, Some(2202));
    assert_eq!(command.spec.jump_username.as_deref(), Some("jumper"));
    let stored = vault.load("owner-1", "connection-1").unwrap().unwrap();
    assert!(stored.jump_password.is_none());
}
