use super::*;

fn material(policy: LocalRemoteHostKeyPolicy) -> SshConnectionMaterial {
    SshConnectionMaterial {
        spec: LocalRemoteConnectionSpec {
            name: Some("Production".into()),
            host: "server.example.com".into(),
            port: 22,
            username: "deploy".into(),
            authentication_type: LocalRemoteAuthenticationType::PrivateKeyCert,
            default_remote_path: Some("/srv/app".into()),
            host_key_policy: policy,
            local_connector_device_id: "device".into(),
            local_connector_workspace_id: "workspace".into(),
            jump_enabled: true,
            jump_connection_id: Some("jump-1".into()),
            jump_host: Some("jump.example.com".into()),
            jump_port: Some(2202),
            jump_username: Some("jumper".into()),
        },
        credentials: RemoteCredentialBundle {
            private_key_path: Some("C:\\Keys\\id_ed25519".into()),
            certificate_path: Some("C:\\Keys\\id_ed25519-cert.pub".into()),
            ..RemoteCredentialBundle::default()
        },
        jump_authentication_type: Some(LocalRemoteAuthenticationType::Password),
        jump_credentials: Some(RemoteCredentialBundle {
            password: Some("jump-secret".into()),
            ..RemoteCredentialBundle::default()
        }),
    }
}

fn password_material() -> SshConnectionMaterial {
    let mut material = material(LocalRemoteHostKeyPolicy::Strict);
    material.spec.authentication_type = LocalRemoteAuthenticationType::Password;
    material.spec.jump_enabled = false;
    material.spec.jump_connection_id = None;
    material.spec.jump_host = None;
    material.spec.jump_port = None;
    material.spec.jump_username = None;
    material.credentials = RemoteCredentialBundle {
        password: Some("target-secret".into()),
        ..RemoteCredentialBundle::default()
    };
    material.jump_authentication_type = None;
    material.jump_credentials = None;
    material
}

#[test]
fn config_matches_macos_host_key_authentication_and_proxy_jump_semantics() {
    let strict = ssh_config(&material(LocalRemoteHostKeyPolicy::Strict)).unwrap();
    assert!(strict.contains("Host chatos-jump"));
    assert!(strict.contains("ProxyJump chatos-jump"));
    assert!(strict.contains("StrictHostKeyChecking yes"));
    assert!(strict.contains("Port 2202"));
    assert!(strict.contains("PreferredAuthentications keyboard-interactive,password"));
    assert!(strict.contains("IdentityFile \"C:\\\\Keys\\\\id_ed25519\""));
    assert!(strict.contains("CertificateFile \"C:\\\\Keys\\\\id_ed25519-cert.pub\""));
    assert!(!strict.contains("jump-secret"));

    let accept_new = ssh_config(&material(LocalRemoteHostKeyPolicy::AcceptNew)).unwrap();
    assert!(accept_new.contains("StrictHostKeyChecking accept-new"));
}

#[test]
fn askpass_routes_target_jump_and_verification_without_logging_secrets() {
    assert_eq!(
        askpass_response(
            "deploy@server password:",
            "target-secret",
            "jump-secret",
            "jump.example.com",
            "jumper",
            "123456",
            None,
        ),
        "target-secret"
    );
    assert_eq!(
        askpass_response(
            "jumper@jump.example.com password:",
            "target-secret",
            "jump-secret",
            "jump.example.com",
            "jumper",
            "123456",
            None,
        ),
        "jump-secret"
    );
    assert_eq!(
        askpass_response(
            "Verification code:",
            "target-secret",
            "jump-secret",
            "jump.example.com",
            "jumper",
            "123456",
            None,
        ),
        "123456"
    );
}

#[test]
fn terminal_startup_command_matches_macos_directory_semantics() {
    assert_eq!(remote_terminal_startup_command("~"), None);
    assert_eq!(
        remote_terminal_startup_command("~/Work Folder"),
        Some("cd -- \"$HOME\"/'Work Folder' && exec \"${SHELL:-/bin/sh}\" -l".into())
    );
    assert_eq!(
        remote_terminal_startup_command("/srv/it's here"),
        Some("cd -- '/srv/it'\\''s here' && exec \"${SHELL:-/bin/sh}\" -l".into())
    );
}

#[test]
fn askpass_waits_for_a_code_submitted_to_the_same_verification_file() {
    let directory = tempfile::tempdir().unwrap();
    let response = directory.path().join("verification-response");
    write_private_file(&response, &[]).unwrap();
    let waiting_path = response.clone();
    let waiter = std::thread::spawn(move || {
        askpass_response(
            "MFA code:",
            "target-secret",
            "jump-secret",
            "",
            "",
            "",
            Some(&waiting_path),
        )
    });
    std::thread::sleep(Duration::from_millis(50));
    let mut file = OpenOptions::new()
        .write(true)
        .truncate(true)
        .open(&response)
        .unwrap();
    file.write_all(b"654321").unwrap();
    file.sync_all().unwrap();
    drop(file);
    assert_eq!(waiter.join().unwrap(), "654321");
    assert_eq!(fs::metadata(response).unwrap().len(), 0);
}

#[test]
fn submitted_verification_code_replaces_the_private_response_atomically() {
    let directory = tempfile::tempdir().unwrap();
    let prepared = PreparedSshSession::create(directory.path(), &password_material()).unwrap();
    fs::write(&prepared.verification_response, b"stale").unwrap();

    prepared.write_verification_code("654321").unwrap();

    assert_eq!(
        fs::read(&prepared.verification_response).unwrap(),
        b"654321"
    );
    let entries = fs::read_dir(&prepared.directory)
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .collect::<Vec<_>>();
    assert!(entries
        .iter()
        .all(|name| { !name.to_string_lossy().starts_with(".ssh-verification-") }));
}

#[tokio::test]
async fn submitted_mfa_code_resumes_the_retained_session_instead_of_reconnecting() {
    let directory = tempfile::tempdir().unwrap();
    let tester =
        NativeOpenSshTester::with_timeout(directory.path().join("runtime"), Duration::from_secs(1));
    let connection = password_material();
    let fingerprint = connection_fingerprint(&connection);
    let prepared = Arc::new(PreparedSshSession::create(&tester.runtime_root, &connection).unwrap());
    fs::write(&prepared.prompt_log, b"MFA verification code:\n").unwrap();
    let (cancel, _cancellation) = watch::channel(false);
    let session = Arc::new(ActiveSshSession {
        operation_fingerprint: fingerprint.clone(),
        connection: connection.clone(),
        prepared: prepared.clone(),
        cancel,
        completion: Mutex::new(None),
        changed: Notify::new(),
        _resource_permit: None,
    });
    tester
        .sessions
        .lock()
        .await
        .insert(format!("connection-test:{fingerprint}"), session.clone());
    let completion_session = session.clone();
    tokio::spawn(async move {
        loop {
            let response = fs::read_to_string(&prepared.verification_response).unwrap_or_default();
            if response == "654321" {
                *completion_session.completion.lock().await = Some(Ok(ProcessOutcome {
                    exit_code: 0,
                    stdout: format!("{SUCCESS_MARKER} host").into_bytes(),
                    stdout_bytes: SUCCESS_MARKER.len() as u64 + 5,
                    stderr: Vec::new(),
                    prompts: "MFA verification code:\n".into(),
                    timed_out: false,
                    output_truncated: false,
                    output_file: None,
                }));
                completion_session.changed.notify_waiters();
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    });

    let result = tester
        .run_test(connection, Some("654321".into()))
        .await
        .unwrap();

    assert!(result.success);
    assert!(tester.sessions.lock().await.is_empty());
}

#[tokio::test]
async fn retained_session_keeps_resource_permit_until_drop() {
    let directory = tempfile::tempdir().unwrap();
    let tester =
        NativeOpenSshTester::with_timeout(directory.path().join("runtime"), Duration::from_secs(1));
    let governor = MachineResourceGovernor::default();
    let permit = governor
        .acquire(
            MachineResourceKind::CodeReadWorker,
            MachineResourcePriority::Interactive,
        )
        .await
        .unwrap();
    let snapshot = serde_json::to_value(governor.snapshot()).unwrap();
    assert_eq!(snapshot["usedResourceUnits"], 1);

    let connection = password_material();
    let prepared = Arc::new(PreparedSshSession::create(&tester.runtime_root, &connection).unwrap());
    let (cancel, _cancellation) = watch::channel(false);
    let session = Arc::new(ActiveSshSession {
        operation_fingerprint: "resource-permit".into(),
        connection,
        prepared,
        cancel,
        completion: Mutex::new(None),
        changed: Notify::new(),
        _resource_permit: Some(permit),
    });
    let snapshot = serde_json::to_value(governor.snapshot()).unwrap();
    assert_eq!(snapshot["usedResourceUnits"], 1);
    drop(session);
    tokio::task::yield_now().await;
    let snapshot = serde_json::to_value(governor.snapshot()).unwrap();
    assert_eq!(snapshot["usedResourceUnits"], 0);
}

#[tokio::test]
async fn submitted_mfa_code_never_starts_a_replacement_session() {
    let directory = tempfile::tempdir().unwrap();
    let tester =
        NativeOpenSshTester::with_timeout(directory.path().join("runtime"), Duration::from_secs(1));

    let error = tester
        .run_test(password_material(), Some("654321".into()))
        .await
        .unwrap_err();

    assert_eq!(error, "SSH 二次验证会话已过期，请重新执行当前操作。");
    assert!(tester.sessions.lock().await.is_empty());
    assert!(!tester.runtime_root.exists());
}

#[tokio::test]
async fn changed_operation_cancels_the_retained_mfa_process() {
    let directory = tempfile::tempdir().unwrap();
    let tester =
        NativeOpenSshTester::with_timeout(directory.path().join("runtime"), Duration::from_secs(1));
    let connection = password_material();
    let prepared = Arc::new(PreparedSshSession::create(&tester.runtime_root, &connection).unwrap());
    let (cancel, cancellation) = watch::channel(false);
    let session = Arc::new(ActiveSshSession {
        operation_fingerprint: "old-operation".into(),
        connection: connection.clone(),
        prepared,
        cancel,
        completion: Mutex::new(None),
        changed: Notify::new(),
        _resource_permit: None,
    });
    tester
        .sessions
        .lock()
        .await
        .insert("remote-file:request".into(), session);

    let error = tester
        .run_remote_command(
            "remote-file:request".into(),
            "new-operation".into(),
            connection,
            "true".into(),
            Some("654321".into()),
            Duration::from_secs(1),
            Duration::from_secs(1),
            SshProcessInput::None,
            SshProcessOutput::Capture {
                maximum_bytes: MAXIMUM_STDOUT_BYTES,
            },
        )
        .await
        .unwrap_err();

    assert_eq!(error, "SSH 二次验证操作已变化，请重新执行当前操作。");
    assert!(tester.sessions.lock().await.is_empty());
    assert!(*cancellation.borrow());
}

#[tokio::test]
async fn expiration_timer_does_not_retain_a_completed_session() {
    let directory = tempfile::tempdir().unwrap();
    let tester =
        NativeOpenSshTester::with_timeout(directory.path().join("runtime"), Duration::from_secs(1));
    let connection = password_material();
    let prepared = Arc::new(PreparedSshSession::create(&tester.runtime_root, &connection).unwrap());
    let session_path = prepared.directory.clone();
    let (cancel, _cancellation) = watch::channel(false);
    let session = Arc::new(ActiveSshSession {
        operation_fingerprint: "session".into(),
        connection,
        prepared,
        cancel,
        completion: Mutex::new(None),
        changed: Notify::new(),
        _resource_permit: None,
    });

    tester.schedule_expiration("completed".into(), session.clone());
    drop(session);
    tokio::task::yield_now().await;

    assert!(!session_path.exists());
}

#[tokio::test]
async fn reset_cancels_and_removes_every_retained_mfa_session() {
    let directory = tempfile::tempdir().unwrap();
    let tester =
        NativeOpenSshTester::with_timeout(directory.path().join("runtime"), Duration::from_secs(1));
    let connection = password_material();
    let prepared = Arc::new(PreparedSshSession::create(&tester.runtime_root, &connection).unwrap());
    let (cancel, cancellation) = watch::channel(false);
    let session = Arc::new(ActiveSshSession {
        operation_fingerprint: "completed".into(),
        connection,
        prepared,
        cancel,
        completion: Mutex::new(Some(Err("cancelled".into()))),
        changed: Notify::new(),
        _resource_permit: None,
    });
    tester
        .sessions
        .lock()
        .await
        .insert("session".into(), session);

    tester.reset_sessions().await;

    assert!(tester.sessions.lock().await.is_empty());
    assert!(*cancellation.borrow());
}

#[test]
fn verification_prompt_is_bounded_and_redacts_every_local_secret() {
    let connection = material(LocalRemoteHostKeyPolicy::Strict);
    let prompt = verification_prompt(
        &format!(
            "MFA code for jump-secret at {}",
            "x".repeat(MAXIMUM_PRESENTED_PROMPT_CHARACTERS * 2)
        ),
        &connection,
    )
    .unwrap();
    assert!(!prompt.contains("jump-secret"));
    assert!(prompt.chars().count() <= MAXIMUM_PRESENTED_PROMPT_CHARACTERS);
}

#[test]
fn diagnostics_are_classified_without_returning_raw_stderr_or_secrets() {
    let raw = b"Permission denied for password super-secret at C:\\Users\\alice";
    let message = user_facing_failure(raw);
    assert_eq!(
        message,
        "SSH 认证失败，请检查用户名和本机保存的密码或私钥。"
    );
    assert!(!message.contains("super-secret"));
    assert!(!message.contains("C:\\Users"));
}

mod process;
