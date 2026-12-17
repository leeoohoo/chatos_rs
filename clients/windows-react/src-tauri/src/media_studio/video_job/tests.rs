use super::*;
use reqwest::Url;

fn request(id: &str) -> VideoGenerationRequest {
    VideoGenerationRequest {
        model_config_id: "video-model".into(),
        prompt: "clip".into(),
        size: "768P".into(),
        seconds: 4,
        ratio: "16:9".into(),
        input_image: None,
        last_frame_image: None,
        reference_video: None,
        reference_audio: None,
        reference_purpose: super::super::video_provider::VideoReferencePurpose::Reference,
        client_request_id: id.into(),
    }
}

fn runtime() -> ResolvedVideoModel {
    ResolvedVideoModel {
        model_config_id: "video-model".into(),
        model_name: "MiniMax-H3".into(),
        base_url: Url::parse("https://provider.example/v1").unwrap(),
        api_key: "secret".into(),
    }
}

fn provider_job(status: &str) -> ProviderVideoJob {
    ProviderVideoJob {
        id: "provider-job".into(),
        status: status.into(),
        progress: Some(10.0),
        model_name: Some("MiniMax-H3".into()),
        error_message: None,
        content_url: None,
    }
}

#[test]
fn scope_rejects_other_owner_generation_and_presentation() {
    let dir = tempfile::tempdir().unwrap();
    let registry = MediaStudioVideoJobRegistry::new(dir.path().into());
    let presentation = Uuid::new_v4().to_string();
    let snapshot = registry
        .register(
            "alice",
            7,
            &presentation,
            request("request-1"),
            runtime(),
            provider_job("queued"),
        )
        .unwrap();
    assert!(registry
        .begin_poll("bob", 7, &presentation, &snapshot.job_id)
        .is_err());
    assert!(registry
        .begin_poll("alice", 8, &presentation, &snapshot.job_id)
        .is_err());
    assert!(registry
        .begin_poll("alice", 7, &Uuid::new_v4().to_string(), &snapshot.job_id,)
        .is_err());
}

#[test]
fn concurrent_poll_returns_snapshot_until_lease_finishes() {
    let dir = tempfile::tempdir().unwrap();
    let registry = MediaStudioVideoJobRegistry::new(dir.path().into());
    let presentation = Uuid::new_v4().to_string();
    let snapshot = registry
        .register(
            "alice",
            1,
            &presentation,
            request("request-1"),
            runtime(),
            provider_job("queued"),
        )
        .unwrap();
    let VideoPollStart::Work(work) = registry
        .begin_poll("alice", 1, &presentation, &snapshot.job_id)
        .unwrap()
    else {
        panic!("first poll must own the lease")
    };
    let VideoPollStart::Snapshot(concurrent) = registry
        .begin_poll("alice", 1, &presentation, &snapshot.job_id)
        .unwrap()
    else {
        panic!("concurrent poll must not issue provider work")
    };
    assert_eq!(concurrent.revision, 1);
    let updated = registry
        .update_waiting(&work, provider_job("in_progress"))
        .unwrap();
    assert_eq!(updated.status, "in_progress");
    assert_eq!(updated.revision, 2);
}

#[test]
fn cancellation_invalidates_in_flight_lease_and_late_completion() {
    let dir = tempfile::tempdir().unwrap();
    let registry = MediaStudioVideoJobRegistry::new(dir.path().into());
    let presentation = Uuid::new_v4().to_string();
    let snapshot = registry
        .register(
            "alice",
            1,
            &presentation,
            request("request-1"),
            runtime(),
            provider_job("queued"),
        )
        .unwrap();
    let VideoPollStart::Work(work) = registry
        .begin_poll("alice", 1, &presentation, &snapshot.job_id)
        .unwrap()
    else {
        panic!("poll must own the lease")
    };
    registry
        .cancel("alice", 1, &presentation, &snapshot.job_id)
        .unwrap();
    assert!(work.cancelled.load(Ordering::Acquire));
    assert!(registry
        .begin_download(&work, provider_job("completed"))
        .is_err());
}

#[test]
fn completed_result_is_terminal_and_contains_no_native_secret() {
    let dir = tempfile::tempdir().unwrap();
    let registry = MediaStudioVideoJobRegistry::new(dir.path().into());
    let presentation = Uuid::new_v4().to_string();
    let snapshot = registry
        .register(
            "alice",
            1,
            &presentation,
            request("request-1"),
            runtime(),
            provider_job("completed"),
        )
        .unwrap();
    let VideoPollStart::Work(work) = registry
        .begin_poll("alice", 1, &presentation, &snapshot.job_id)
        .unwrap()
    else {
        panic!("poll must own the lease")
    };
    registry
        .begin_download(&work, provider_job("completed"))
        .unwrap();
    registry.begin_saving(&work).unwrap();
    let completed = registry
        .complete(
            &work,
            VideoHistoryItem {
                id: Uuid::new_v4().to_string(),
                prompt: "clip".into(),
                model_name: "MiniMax-H3".into(),
                created_at_unix_ms: 1,
                mime_type: "video/mp4".into(),
                content_token: "a".repeat(32),
                preview_url: Some("chatos-media://localhost/token/record/content".into()),
            },
        )
        .unwrap();
    assert!(completed.terminal);
    assert_eq!(completed.status, "completed");
    let encoded = serde_json::to_string(&completed).unwrap();
    assert!(!encoded.contains("secret"));
    assert!(!encoded.contains("provider.example"));
}

#[test]
fn discarded_presentation_rejects_a_late_creation_response() {
    let dir = tempfile::tempdir().unwrap();
    let registry = MediaStudioVideoJobRegistry::new(dir.path().into());
    let presentation = Uuid::new_v4().to_string();
    registry
        .discard_presentation("alice", 1, &presentation)
        .unwrap();
    assert!(registry
        .register(
            "alice",
            1,
            &presentation,
            request("late-request"),
            runtime(),
            provider_job("queued"),
        )
        .is_err());
}

impl MediaStudioVideoJobRegistry {
    pub(in crate::media_studio) fn register(
        &self,
        owner: &str,
        generation: u64,
        page: &str,
        request: VideoGenerationRequest,
        runtime: ResolvedVideoModel,
        job: ProviderVideoJob,
    ) -> Result<MediaStudioVideoJobSnapshot, String> {
        let reservation = self.prepare(owner, generation, page, &request, &runtime)?;
        self.accepted(&reservation, &job)?;
        self.attach(
            reservation,
            request.client_request_id,
            request.prompt,
            runtime,
            job,
        )
    }
}

#[test]
fn closed_page_and_session_reset_keep_the_provider_id_but_invalidate_the_original_lease() {
    let root = tempfile::tempdir().unwrap();
    let jobs = MediaStudioVideoJobRegistry::new(root.path().into());
    let page = Uuid::new_v4().to_string();
    let ticket = jobs
        .prepare("alice", 1, &page, &request("one"), &runtime())
        .unwrap();
    assert!(jobs.recover("alice", 1, &page).is_err());
    jobs.discard_presentation("alice", 1, &page).unwrap();
    jobs.reset();
    let job = provider_job("queued");
    jobs.accepted(&ticket, &job).unwrap();
    assert!(jobs
        .attach(ticket, "one".into(), "clip".into(), runtime(), job)
        .is_err());
    let stored = std::fs::read_to_string(
        root.path()
            .join("MediaStudio/VideoJobs")
            .join(format!("{}.json", owner_hash("alice"))),
    )
    .unwrap();
    assert!(!stored.contains("secret") && !stored.contains("provider.example"));
    let jobs = MediaStudioVideoJobRegistry::new(root.path().into());
    assert!(jobs.recover("bob", 2, &page).unwrap().is_none());
    let recovery = jobs.recover("alice", 3, &page).unwrap().unwrap();
    let mut other = runtime();
    other.base_url = Url::parse("https://other.example").unwrap();
    assert!(jobs.resume(recovery, other).is_err());
    let recovery = jobs.recover("alice", 3, &page).unwrap().unwrap();
    let resumed = jobs.resume(recovery, runtime()).unwrap();
    assert_eq!(resumed.provider_job_id.as_deref(), Some("provider-job"));
    assert!(jobs.recover("alice", 3, &page).is_err());
    jobs.cancel("alice", 3, &page, &resumed.job_id).unwrap();
    assert!(jobs.recover("alice", 3, &page).unwrap().is_some());
}

#[test]
fn capacity_and_duplicate_checks_run_before_any_provider_work() {
    let root = tempfile::tempdir().unwrap();
    let jobs = MediaStudioVideoJobRegistry::new(root.path().into());
    let page = Uuid::new_v4().to_string();
    let prepare = |id: &str| jobs.prepare("alice", 1, &page, &request(id), &runtime());
    let first = prepare("first").unwrap();
    let contender = MediaStudioVideoJobRegistry::new(root.path().into());
    assert!(contender.recover("alice", 1, &page).is_err());
    assert!(prepare("first").is_err());
    let held = (1..4)
        .map(|i| prepare(&i.to_string()).unwrap())
        .collect::<Vec<_>>();
    assert!(prepare("fifth").is_err());
    drop(first);
    assert!(prepare("fifth").is_ok());
    drop(held);
    let review = jobs
        .recover("alice", 1, &page)
        .unwrap()
        .unwrap()
        .review()
        .unwrap();
    let expected: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../fixtures/media-studio-recovery.json"
    ))
    .unwrap();
    let snapshot = serde_json::to_value(review).unwrap();
    for (key, value) in expected.as_object().unwrap() {
        assert_eq!(snapshot[key], *value);
    }
    assert!(prepare("first").is_err());
}

#[test]
fn retryable_failures_stop_after_three_resumptions() {
    let root = tempfile::tempdir().unwrap();
    let jobs = MediaStudioVideoJobRegistry::new(root.path().into());
    let page = Uuid::new_v4().to_string();
    jobs.register(
        "alice",
        1,
        &page,
        request("one"),
        runtime(),
        provider_job("failed"),
    )
    .unwrap();
    for _ in 0..3 {
        let recovery = jobs.recover("alice", 1, &page).unwrap().unwrap();
        let snapshot = jobs.resume(recovery, runtime()).unwrap();
        let VideoPollStart::Work(work) = jobs
            .begin_poll("alice", 1, &page, &snapshot.job_id)
            .unwrap()
        else {
            panic!()
        };
        jobs.fail(&work, "offline".into()).unwrap();
    }
    assert!(jobs.recover("alice", 1, &page).unwrap().is_none());
}

#[tokio::test]
async fn recovery_and_replayed_client_ids_never_submit_a_second_post() {
    use std::io::{Read, Write};
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let url = Url::parse(&format!("http://{}/videos", listener.local_addr().unwrap())).unwrap();
    let server = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buf = [0; 4096];
        let len = stream.read(&mut buf).unwrap();
        assert!(buf[..len].starts_with(b"POST /videos "));
        let body = r#"{"task_id":"job-42"}"#;
        write!(
            stream,
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            body.len(),
            body
        )
        .unwrap();
        listener
    });
    let root = tempfile::tempdir().unwrap();
    let page = Uuid::new_v4().to_string();
    let jobs = MediaStudioVideoJobRegistry::new(root.path().into());
    let client = reqwest::Client::builder()
        .no_proxy()
        .timeout(std::time::Duration::from_secs(3))
        .build()
        .unwrap();
    let model = runtime();
    let input = request("one");
    let submit = || {
        super::super::video_commands::submit_video(
            &jobs,
            &client,
            "alice",
            1,
            &page,
            &input,
            &model,
            super::super::video_provider::ProviderVideoRequest {
                url: url.clone(),
                body: b"{}".to_vec(),
            },
        )
    };
    let (ticket, job) = submit().await.unwrap();
    assert_eq!(job.unwrap().id, "job-42");
    drop(ticket);
    let listener = server.join().unwrap();
    assert!(submit().await.is_err());
    let restarted = MediaStudioVideoJobRegistry::new(root.path().into());
    let recovery = restarted.recover("alice", 2, &page).unwrap().unwrap();
    let snapshot = restarted.resume(recovery, runtime()).unwrap();
    assert_eq!(snapshot.provider_job_id.as_deref(), Some("job-42"));
    listener.set_nonblocking(true).unwrap();
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
}

#[test]
fn a_damaged_or_foreign_journal_blocks_creation_without_overwriting_evidence() {
    let root = tempfile::tempdir().unwrap();
    let jobs = MediaStudioVideoJobRegistry::new(root.path().into());
    let page = Uuid::new_v4().to_string();
    let prepare = |owner| jobs.prepare(owner, 1, &page, &request("first"), &runtime());
    drop(prepare("alice").unwrap());
    let path = |owner: &str| {
        root.path()
            .join("MediaStudio/VideoJobs")
            .join(format!("{}.json", owner_hash(owner)))
    };
    std::fs::copy(path("alice"), path("bob")).unwrap();
    assert!(prepare("bob").is_err());
    std::fs::write(path("alice"), b"partial").unwrap();
    assert!(prepare("alice").is_err());
    assert_eq!(std::fs::read(path("alice")).unwrap(), b"partial");
}

#[cfg(unix)]
#[test]
fn journal_rejects_redirected_lease_files() {
    let root = tempfile::tempdir().unwrap();
    let jobs = MediaStudioVideoJobRegistry::new(root.path().into());
    let page = Uuid::new_v4().to_string();
    let directory = root.path().join("MediaStudio/VideoJobs");
    std::fs::create_dir_all(&directory).unwrap();
    let target = root.path().join("unrelated");
    std::fs::write(&target, "sentinel").unwrap();
    std::os::unix::fs::symlink(
        &target,
        directory.join(format!("{}.lock", owner_hash("alice"))),
    )
    .unwrap();
    assert!(jobs
        .prepare("alice", 1, &page, &request("first"), &runtime())
        .is_err());
    assert_eq!(std::fs::read_to_string(target).unwrap(), "sentinel");
}
