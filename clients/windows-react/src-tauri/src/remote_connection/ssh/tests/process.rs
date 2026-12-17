use super::*;

#[cfg(unix)]
#[tokio::test]
async fn timeout_terminates_the_entire_process_group() {
    let directory = tempfile::tempdir().unwrap();
    let prompt_log = directory.path().join("prompts.log");
    write_private_file(&prompt_log, &[]).unwrap();
    let marker = directory.path().join("escaped-child");
    let script = format!(
        "(sleep 1; touch {}) & wait",
        shell_quote(&marker.to_string_lossy())
    );
    let (_cancel, cancellation) = watch::channel(false);
    let outcome = run_isolated_process(
        Path::new("/bin/zsh"),
        &[OsString::from("-lc"), OsString::from(script)],
        &inherited_ssh_environment(),
        &prompt_log,
        cancellation,
        Duration::from_millis(50),
        SshProcessInput::None,
        SshProcessOutput::Capture {
            maximum_bytes: MAXIMUM_STDOUT_BYTES,
        },
    )
    .await
    .unwrap();
    assert!(outcome.timed_out);
    tokio::time::sleep(Duration::from_millis(1_200)).await;
    assert!(!marker.exists());
}

#[cfg(unix)]
#[tokio::test]
async fn process_runtime_streams_a_bounded_file_through_stdin() {
    let directory = tempfile::tempdir().unwrap();
    let prompt_log = directory.path().join("prompts.log");
    write_private_file(&prompt_log, &[]).unwrap();
    let input = directory.path().join("input.bin");
    let bytes = vec![0x5a; 2 * 1_024 * 1_024];
    fs::write(&input, &bytes).unwrap();
    let (_cancel, cancellation) = watch::channel(false);

    let outcome = run_isolated_process(
        Path::new("/bin/cat"),
        &[],
        &inherited_ssh_environment(),
        &prompt_log,
        cancellation,
        Duration::from_secs(5),
        SshProcessInput::File {
            path: input,
            maximum_bytes: 3 * 1_024 * 1_024,
            expected_bytes: bytes.len() as u64,
        },
        SshProcessOutput::Capture {
            maximum_bytes: 3 * 1_024 * 1_024,
        },
    )
    .await
    .unwrap();

    assert_eq!(outcome.exit_code, 0);
    assert_eq!(outcome.stdout, bytes);
    assert!(!outcome.output_truncated);
}

#[cfg(unix)]
#[tokio::test]
async fn unclaimed_streamed_output_is_removed_on_outcome_drop() {
    let directory = tempfile::tempdir().unwrap();
    let prompt_log = directory.path().join("prompts.log");
    write_private_file(&prompt_log, &[]).unwrap();
    let output = directory.path().join("download.tmp");
    let (_cancel, cancellation) = watch::channel(false);

    let outcome = run_isolated_process(
        Path::new("/usr/bin/printf"),
        &[OsString::from("payload")],
        &inherited_ssh_environment(),
        &prompt_log,
        cancellation,
        Duration::from_secs(5),
        SshProcessInput::None,
        SshProcessOutput::File {
            path: output.clone(),
            maximum_bytes: 1_024,
        },
    )
    .await
    .unwrap();

    assert_eq!(fs::read(&output).unwrap(), b"payload");
    drop(outcome);
    assert!(!output.exists());
}

#[tokio::test]
async fn streamed_output_is_created_under_a_verified_parent() {
    let directory = tempfile::tempdir().unwrap();
    let parent = directory.path().canonicalize().unwrap();
    let output = parent.join("download.tmp");
    let (mut writer, reader) = tokio::io::duplex(64);
    let writer_task = tokio::spawn(async move {
        use tokio::io::AsyncWriteExt;
        writer.write_all(b"payload").await.unwrap();
        writer.shutdown().await.unwrap();
    });
    let exceeded = Arc::new(AtomicBool::new(false));
    let created = Arc::new(AtomicBool::new(false));
    let _ = read_process_output(
        reader,
        SshProcessOutput::File {
            path: output.clone(),
            maximum_bytes: 1_024,
        },
        exceeded,
        created,
    )
    .await
    .unwrap();
    writer_task.await.unwrap();

    assert_eq!(fs::read(&output).unwrap(), b"payload");
}

#[cfg(unix)]
#[tokio::test]
async fn failed_create_new_never_removes_an_existing_download_target() {
    let directory = tempfile::tempdir().unwrap();
    let prompt_log = directory.path().join("prompts.log");
    write_private_file(&prompt_log, &[]).unwrap();
    let output = directory.path().join("download.tmp");
    fs::write(&output, b"existing").unwrap();
    let (_cancel, cancellation) = watch::channel(false);

    let result = run_isolated_process(
        Path::new("/usr/bin/printf"),
        &[OsString::from("replacement")],
        &inherited_ssh_environment(),
        &prompt_log,
        cancellation,
        Duration::from_secs(5),
        SshProcessInput::None,
        SshProcessOutput::File {
            path: output.clone(),
            maximum_bytes: 1_024,
        },
    )
    .await;

    assert!(result.is_err());
    assert_eq!(fs::read(output).unwrap(), b"existing");
}

#[test]
fn prepared_session_is_private_and_removed_on_drop() {
    let directory = tempfile::tempdir().unwrap();
    let runtime = directory.path().join("runtime");
    let session =
        PreparedSshSession::create(&runtime, &material(LocalRemoteHostKeyPolicy::Strict)).unwrap();
    let session_path = session.directory.clone();
    let config = fs::read_to_string(&session.config).unwrap();
    assert!(!config.contains("jump-secret"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(&session.directory)
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o700
        );
        assert_eq!(
            fs::metadata(&session.config).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
    drop(session);
    assert!(!session_path.exists());
}

#[cfg(unix)]
fn shell_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

#[test]
fn tester_constructor_keeps_runtime_under_the_supplied_app_data_directory() {
    let tester = NativeOpenSshTester::with_timeout(
        PathBuf::from("/app-data/remote-runtime"),
        Duration::from_secs(1),
    );
    assert_eq!(
        tester.runtime_root,
        PathBuf::from("/app-data/remote-runtime")
    );
}
