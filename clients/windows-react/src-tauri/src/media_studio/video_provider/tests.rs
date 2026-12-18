use super::*;
use image::{DynamicImage, ImageFormat, RgbImage};
use std::io::Cursor;

fn model(name: &str) -> GatewayModelConfig {
    GatewayModelConfig {
        id: "video-model".into(),
        owner_user_id: "alice".into(),
        name: "Video".into(),
        provider: "openai".into(),
        prompt_vendor: None,
        model: name.into(),
        api_key: Some("must-not-cross".into()),
        base_url: Some("https://relay.example/route/v1/responses".into()),
        task_thinking_level: None,
        temperature: None,
        max_output_tokens: None,
        model_capability_revision: None,
        context_window_tokens: None,
        output_reserve_tokens: None,
        protocol_overhead_estimator_id: None,
        tokenizer_id: None,
        responses_compaction_threshold: None,
        enabled: true,
        task_enabled: Some(false),
        has_api_key: true,
        supports_images: true,
        supports_reasoning: false,
        supports_responses: true,
    }
}

fn request() -> VideoGenerationRequest {
    VideoGenerationRequest {
        model_config_id: "video-model".into(),
        prompt: "a running dog".into(),
        size: "768P".into(),
        seconds: 4,
        ratio: "16:9".into(),
        input_image: None,
        last_frame_image: None,
        reference_video: None,
        reference_audio: None,
        reference_purpose: VideoReferencePurpose::Reference,
        client_request_id: "request-1".into(),
    }
}

fn png(width: u32, height: u32) -> Vec<u8> {
    let mut bytes = Vec::new();
    DynamicImage::ImageRgb8(RgbImage::new(width, height))
        .write_to(&mut Cursor::new(&mut bytes), ImageFormat::Png)
        .unwrap();
    bytes
}

#[test]
fn request_matches_macos_unified_video_contract_without_secret() {
    let runtime = resolve_video_model("alice", "video-model", model("MiniMax-H3")).unwrap();
    let wire = make_video_create_request(&runtime, &request()).unwrap();
    assert_eq!(wire.url.as_str(), "https://relay.example/route/v1/videos");
    let payload: Value = serde_json::from_slice(&wire.body).unwrap();
    assert_eq!(payload["model"], "MiniMax-H3");
    assert_eq!(payload["duration"], 4);
    assert_eq!(payload["size"], "768p");
    assert_eq!(payload["metadata"]["ratio"], "16:9");
    assert!(!String::from_utf8(wire.body)
        .unwrap()
        .contains("must-not-cross"));
}

#[test]
fn only_current_owner_exact_h3_and_supported_options_are_admitted() {
    assert!(resolve_video_model("bob", "video-model", model("MiniMax-H3")).is_err());
    assert!(resolve_video_model("alice", "video-model", model("MiniMax-H3-Max")).is_err());
    let runtime = resolve_video_model("alice", "video-model", model("MiniMax-H3")).unwrap();
    for mutate in [
        |request: &mut VideoGenerationRequest| request.size = "1280x720".into(),
        |request: &mut VideoGenerationRequest| request.seconds = 3,
        |request: &mut VideoGenerationRequest| request.ratio = "2:1".into(),
    ] {
        let mut value = request();
        mutate(&mut value);
        assert!(make_video_create_request(&runtime, &value).is_err());
    }
}

#[test]
fn first_frame_and_audio_are_bounded_and_mutually_exclusive() {
    let runtime = resolve_video_model("alice", "video-model", model("MiniMax-H3")).unwrap();
    let mut value = request();
    value.input_image = Some(VideoInput {
        mime_type: "image/png".into(),
        bytes: png(256, 256),
    });
    let payload: Value =
        serde_json::from_slice(&make_video_create_request(&runtime, &value).unwrap().body).unwrap();
    assert_eq!(payload["metadata"]["ratio"], "adaptive");
    assert!(payload["metadata"]["first_frame_image"]
        .as_str()
        .unwrap()
        .starts_with("data:image/png;base64,"));

    value.reference_audio = Some(VideoInput {
        mime_type: "audio/mpeg".into(),
        bytes: b"ID3audio".to_vec(),
    });
    assert!(make_video_create_request(&runtime, &value).is_err());
}

#[test]
fn first_and_last_frames_match_the_macos_payload_contract() {
    let runtime = resolve_video_model("alice", "video-model", model("MiniMax-H3")).unwrap();
    let mut value = request();
    value.input_image = Some(VideoInput {
        mime_type: "image/png".into(),
        bytes: png(256, 256),
    });
    value.last_frame_image = Some(VideoInput {
        mime_type: "image/jpeg".into(),
        bytes: png(256, 256),
    });

    let payload: Value =
        serde_json::from_slice(&make_video_create_request(&runtime, &value).unwrap().body).unwrap();
    assert_eq!(payload["metadata"]["ratio"], "adaptive");
    assert!(payload["metadata"]["first_frame_image"]
        .as_str()
        .unwrap()
        .starts_with("data:image/png;base64,"));
    assert!(payload["metadata"]["last_frame_image"]
        .as_str()
        .unwrap()
        .starts_with("data:image/jpeg;base64,"));
}

#[test]
fn edit_and_extend_reference_videos_use_adaptive_ratio() {
    let runtime = resolve_video_model("alice", "video-model", model("MiniMax-H3")).unwrap();
    for purpose in [VideoReferencePurpose::Edit, VideoReferencePurpose::Extend] {
        let mut value = request();
        value.reference_video = Some(VideoInput {
            mime_type: "video/mp4".into(),
            bytes: b"reference-video".to_vec(),
        });
        value.reference_purpose = purpose;

        let payload: Value =
            serde_json::from_slice(&make_video_create_request(&runtime, &value).unwrap().body)
                .unwrap();
        assert_eq!(payload["metadata"]["ratio"], "adaptive");
        assert!(payload["metadata"]["video_url"]
            .as_str()
            .unwrap()
            .starts_with("data:video/mp4;base64,"));
    }
}

#[test]
fn frame_and_reference_video_contract_rejects_invalid_combinations() {
    let runtime = resolve_video_model("alice", "video-model", model("MiniMax-H3")).unwrap();

    let mut last_without_first = request();
    last_without_first.last_frame_image = Some(VideoInput {
        mime_type: "image/png".into(),
        bytes: png(256, 256),
    });
    assert!(make_video_create_request(&runtime, &last_without_first).is_err());

    let mut missing_reference = request();
    missing_reference.reference_purpose = VideoReferencePurpose::Edit;
    assert!(make_video_create_request(&runtime, &missing_reference).is_err());

    let mut mixed = request();
    mixed.input_image = Some(VideoInput {
        mime_type: "image/png".into(),
        bytes: png(256, 256),
    });
    mixed.reference_video = Some(VideoInput {
        mime_type: "video/quicktime".into(),
        bytes: b"reference-video".to_vec(),
    });
    assert!(make_video_create_request(&runtime, &mixed).is_err());
}

#[test]
fn reference_video_is_mime_and_size_bounded() {
    let runtime = resolve_video_model("alice", "video-model", model("MiniMax-H3")).unwrap();
    let mut value = request();
    value.reference_video = Some(VideoInput {
        mime_type: "video/webm".into(),
        bytes: b"reference-video".to_vec(),
    });
    assert!(make_video_create_request(&runtime, &value).is_err());

    value.reference_video = Some(VideoInput {
        mime_type: "video/mp4".into(),
        bytes: vec![0; MAXIMUM_REFERENCE_VIDEO_BYTES + 1],
    });
    assert!(make_video_create_request(&runtime, &value).is_err());
}

#[test]
fn provider_job_keeps_unknown_pollable_and_rejects_untrusted_content_url() {
    let unknown = parse_video_job(
        br#"{"task_id":"job/1","status":"unknown","progress":12.5}"#,
        "secret",
    )
    .unwrap();
    assert!(unknown.should_poll());
    assert_eq!(
        video_job_endpoint(
            &resolve_video_model("alice", "video-model", model("MiniMax-H3")).unwrap(),
            &unknown.id,
        )
        .unwrap()
        .as_str(),
        "https://relay.example/route/v1/videos/job%2F1"
    );
    let untrusted = parse_video_job(
        br#"{"id":"job","status":"completed","metadata":{"url":"http://cdn.example/a.mp4"}}"#,
        "secret",
    )
    .unwrap();
    assert!(untrusted.content_url.is_none());
}

#[test]
fn minimax_creation_response_without_status_is_queued() {
    let job = parse_video_job(br#"{"task_id":"task-123"}"#, "secret").unwrap();
    assert_eq!(job.id, "task-123");
    assert_eq!(job.status, "queued");
    assert!(job.should_poll());
}

#[test]
fn nested_minimax_payload_and_status_aliases_are_normalized() {
    let job = parse_video_job(
        br#"{"data":{"taskId":"task-123","status":"Success","progress":100,"model":"MiniMax-H3","download_url":"https://cdn.example/video.mp4"}}"#,
        "secret",
    )
    .unwrap();
    assert_eq!(job.id, "task-123");
    assert_eq!(job.status, "completed");
    assert_eq!(job.progress, Some(100.0));
    assert_eq!(
        job.content_url.unwrap().as_str(),
        "https://cdn.example/video.mp4"
    );

    let failed = parse_video_job(
        br#"{"task_id":"task-123","status":"Fail","error":"provider rejected request"}"#,
        "secret",
    )
    .unwrap();
    assert_eq!(failed.status, "failed");
    assert!(failed.is_failed());
}

#[test]
fn polling_response_may_reuse_submitted_task_id() {
    let job = parse_video_job_with_fallback(
        br#"{"status":"Success","file_id":"file-123"}"#,
        "secret",
        Some("submitted-task"),
    )
    .unwrap();
    assert_eq!(job.id, "submitted-task");
    assert_eq!(job.status, "completed");
}

#[test]
fn explicit_provider_error_is_terminal_and_bounded() {
    let body = serde_json::to_vec(&json!({
        "id": "job",
        "status": "in_progress",
        "error": {"message": format!("{}{}", "must-not-cross", "x".repeat(3_000))}
    }))
    .unwrap();
    let job = parse_video_job(&body, "must-not-cross").unwrap();
    assert!(job.is_failed());
    assert!(!job.should_poll());
    let message = job.error_message.unwrap();
    assert!(!message.contains("must-not-cross"));
    assert!(message.chars().count() <= 2_000);
}

#[test]
fn completed_video_result_is_bounded_and_has_safe_mime_type() {
    let runtime = resolve_video_model("alice", "video-model", model("MiniMax-H3")).unwrap();
    let job = parse_video_job(
        br#"{"id":"job","status":"completed","model":"MiniMax-H3"}"#,
        "secret",
    )
    .unwrap();
    let result = make_video_result(
        &runtime,
        &job,
        "video/mp4; charset=binary",
        b"video".to_vec(),
    )
    .unwrap();
    assert_eq!(result.mime_type, "video/mp4");
    assert!(make_video_result(&runtime, &job, "text/html", b"video".to_vec(),).is_err());
}
