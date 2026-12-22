async fn spill_large_outputs(
    store: &PostgresClientStorage,
    now: i64,
) -> (String, Vec<LocalHookOutputBlobRecord>) {
    let base_event = event();
    store
        .prepare_hook_event(&base_event, 10)
        .await
        .expect("event");
    let invocation = LocalHookInvocationSpec {
        invocation_id: "hook-invocation-large".to_string(),
        event_id: base_event.event_id.clone(),
        bundle_id: "bundle-large".to_string(),
        hook_id: "hook-large".to_string(),
        is_async: false,
    };
    store
        .begin_hook_invocation(&invocation, 20)
        .await
        .expect("begin");
    let stdout = vec![b'x'; OUTPUT_SPILL_THRESHOLD_BYTES + 1];
    let stderr = vec![b's'; OUTPUT_SPILL_THRESHOLD_BYTES + 2];
    let completion = LocalHookInvocationCompletion {
        status: "failed".to_string(),
        exit_code: Some(1),
        timed_out: false,
        duration_ms: 45,
        stdout_sha256: Some(format!("{:x}", Sha256::digest(&stdout))),
        stdout_bytes: stdout.len() as u64,
        stdout_overflow: false,
        stderr_sha256: Some(format!("{:x}", Sha256::digest(&stderr))),
        stderr_bytes: stderr.len() as u64,
        stderr_overflow: false,
        stderr_summary: Some("redacted diagnostic".to_string()),
        additional_context: None,
        stdout_spill: Some(chatos_local_agent_ports::LocalHookOutputSpill::new(
            stdout.clone(),
        )),
        stderr_spill: Some(chatos_local_agent_ports::LocalHookOutputSpill::new(
            stderr.clone(),
        )),
    };

    let completed = store
        .complete_hook_invocation(&invocation.invocation_id, 1, &completion, now)
        .await
        .expect("complete");
    assert_eq!(completed.duration_ms, 45);
    assert_eq!(
        completed.stderr_summary.as_deref(),
        Some("redacted diagnostic")
    );
    let blobs = store
        .list_hook_output_blobs(&invocation.invocation_id)
        .await
        .expect("blobs");
    assert_eq!(blobs.len(), 2);
    assert_eq!(blobs[0].stream, "stderr");
    assert_eq!(blobs[1].stream, "stdout");
    assert!(!format!("{blobs:?}").contains(&"s".repeat(128)));
    (invocation.invocation_id, blobs)
}

#[tokio::test]
async fn large_hook_outputs_spill_outside_postgres_and_expire() {
    let store = PostgresClientStorage::connect_isolated()
        .await
        .expect("store");
    let (invocation_id, blobs) = spill_large_outputs(&store, 100).await;
    let paths = blobs
        .iter()
        .map(|blob| store.hook_output_root.join(&blob.storage_ref))
        .collect::<Vec<_>>();
    assert_eq!(
        std::fs::read(&paths[0]).expect("stderr blob"),
        vec![b's'; OUTPUT_SPILL_THRESHOLD_BYTES + 2]
    );
    assert_eq!(
        std::fs::read(&paths[1]).expect("stdout blob"),
        vec![b'x'; OUTPUT_SPILL_THRESHOLD_BYTES + 1]
    );

    let mut cleanup_event = event();
    cleanup_event.event_id = "hook-event-cleanup".to_string();
    cleanup_event.subject_id = "conversation-cleanup".to_string();
    cleanup_event.sequence = 2;
    store
        .prepare_hook_event(&cleanup_event, 30)
        .await
        .expect("cleanup event");
    let cleanup_invocation = LocalHookInvocationSpec {
        invocation_id: "hook-invocation-cleanup".to_string(),
        event_id: cleanup_event.event_id,
        bundle_id: "bundle-cleanup".to_string(),
        hook_id: "hook-cleanup".to_string(),
        is_async: false,
    };
    store
        .begin_hook_invocation(&cleanup_invocation, 40)
        .await
        .expect("cleanup begin");
    let cleanup_completion = LocalHookInvocationCompletion {
        status: "succeeded".to_string(),
        exit_code: Some(0),
        timed_out: false,
        duration_ms: 1,
        stdout_sha256: Some(format!("{:x}", Sha256::digest([]))),
        stdout_bytes: 0,
        stdout_overflow: false,
        stderr_sha256: None,
        stderr_bytes: 0,
        stderr_overflow: false,
        stderr_summary: None,
        additional_context: None,
        stdout_spill: None,
        stderr_spill: None,
    };
    store
        .complete_hook_invocation(
            &cleanup_invocation.invocation_id,
            1,
            &cleanup_completion,
            100 + OUTPUT_RETENTION_MS,
        )
        .await
        .expect("cleanup completion");

    assert!(store
        .list_hook_output_blobs(&invocation_id)
        .await
        .expect("expired blobs")
        .is_empty());
    assert!(paths.iter().all(|path| !path.exists()));
}

fn age_output(path: &Path) {
    std::fs::OpenOptions::new()
        .write(true)
        .open(path)
        .unwrap()
        .set_modified(std::time::SystemTime::now() - std::time::Duration::from_secs(8 * 86_400))
        .unwrap();
}

#[tokio::test]
async fn opening_postgres_never_sweeps_legacy_or_other_store_outputs() {
    let temp = tempfile::tempdir().unwrap();
    let old = temp.path().join("local-agent.sqlite3");
    std::fs::write(&old, b"old store marker").unwrap();
    let root = old.with_extension("artifacts").join(".hook-outputs");
    std::fs::create_dir_all(&root).unwrap();
    let legacy = root.join(format!("{}.hook-output", "a".repeat(64)));
    std::fs::write(&legacy, b"old output").unwrap();
    age_output(&legacy);
    let path = old.with_extension("pgstore");
    let first = PostgresClientStorage::connect_local(&path).await.unwrap();
    assert_eq!(std::fs::read(&legacy).unwrap(), b"old output");

    // A second schema can have the same artifact root (same stem, different identifier).
    let other = PostgresClientStorage::connect_local(&old.with_extension("second"))
        .await
        .unwrap();
    assert_ne!(first.hook_output_prefix, other.hook_output_prefix);
    let now = chrono::Utc::now().timestamp_millis();
    let (invocation, current_blobs) = spill_large_outputs(&first, now).await;
    let (_, other_blobs) = spill_large_outputs(&other, now).await;
    assert_eq!(current_blobs[0].blob_id, other_blobs[0].blob_id);
    assert_ne!(current_blobs[0].storage_ref, other_blobs[0].storage_ref);
    for blob in current_blobs.iter().chain(&other_blobs) {
        age_output(&root.join(&blob.storage_ref));
    }
    let orphan = root.join(format!(
        "{}{}.hook-output",
        first.hook_output_prefix,
        "b".repeat(64)
    ));
    let in_flight = root.join(format!(
        "{}{}.hook-output",
        first.hook_output_prefix,
        "c".repeat(64)
    ));
    std::fs::write(&orphan, b"old orphan").unwrap();
    std::fs::write(&in_flight, b"pending commit").unwrap();
    age_output(&orphan);
    drop(other);
    drop(first);

    let reopened = PostgresClientStorage::connect_local(&path).await.unwrap();
    assert!(!orphan.exists());
    assert!(in_flight.exists());
    assert_eq!(
        reopened
            .list_hook_output_blobs(&invocation)
            .await
            .unwrap()
            .len(),
        2
    );
    assert!(current_blobs
        .iter()
        .all(|b| root.join(&b.storage_ref).exists()));
    reopened
        .prune_hook_output_blobs(now + OUTPUT_RETENTION_MS)
        .await
        .unwrap();
    assert!(current_blobs
        .iter()
        .all(|b| !root.join(&b.storage_ref).exists()));
    assert!(other_blobs
        .iter()
        .all(|b| root.join(&b.storage_ref).exists()));
    assert_eq!(std::fs::read(&legacy).unwrap(), b"old output");
    assert_eq!(std::fs::read(&old).unwrap(), b"old store marker");
}

#[tokio::test]
async fn pre_namespace_postgres_keeps_readable_output_without_claiming_shared_files() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("host.pgstore");
    let store = PostgresClientStorage::connect_local(&path).await.unwrap();
    let now = chrono::Utc::now().timestamp_millis();
    let (invocation, blobs) = spill_large_outputs(&store, now).await;

    // Reconstruct a v1 PostgreSQL schema and its pre-namespace filenames.
    for blob in &blobs {
        let legacy = format!("{}.hook-output", blob.blob_id);
        let file = store.hook_output_root.join(&legacy);
        std::fs::rename(store.hook_output_root.join(&blob.storage_ref), &file).unwrap();
        age_output(&file);
        sqlx::query("UPDATE local_hook_output_blobs SET storage_ref=$1 WHERE blob_id=$2")
            .bind(&legacy)
            .bind(&blob.blob_id)
            .execute(&store.pool)
            .await
            .unwrap();
    }
    sqlx::query("DROP TABLE local_hook_output_namespace")
        .execute(&store.pool)
        .await
        .unwrap();
    drop(store);

    let reopened = PostgresClientStorage::connect_local(&path).await.unwrap();
    let legacy = reopened.list_hook_output_blobs(&invocation).await.unwrap();
    assert_eq!(legacy.len(), 2);
    for blob in &legacy {
        let bytes = std::fs::read(reopened.hook_output_root.join(&blob.storage_ref)).unwrap();
        assert_eq!(format!("{:x}", Sha256::digest(bytes)), blob.sha256);
    }
    reopened
        .prune_hook_output_blobs(now + OUTPUT_RETENTION_MS)
        .await
        .unwrap();
    assert!(reopened
        .list_hook_output_blobs(&invocation)
        .await
        .unwrap()
        .is_empty());
    assert!(legacy
        .iter()
        .all(|b| reopened.hook_output_root.join(&b.storage_ref).exists()));
}
