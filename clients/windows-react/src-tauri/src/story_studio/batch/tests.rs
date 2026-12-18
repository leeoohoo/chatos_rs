use super::*;
use crate::story_studio::domain::{
    StoryImage, StoryModelSelection, StoryProp, StorySegmentDetail, StorySegmentKind, StoryShot,
    StorySourceRange, STORY_SCHEMA_VERSION,
};
use crate::story_studio::store::StoryProjectStore;
use sha2::{Digest, Sha256};
use tempfile::tempdir;

#[test]
fn pipeline_preserves_native_asset_frame_tail_video_order() {
    let mut project = project();
    project.segments[0].detail = Some(detail());
    project.segments[0].video_guidance_mode = StoryVideoGuidanceMode::FirstAndLastFrames;
    let fingerprint = project_fingerprint(&project).unwrap();

    let preview = prepare_media_batch(
        &project,
        "alice",
        &models(),
        StoryMediaBatchPreviewInput {
            project_id: project.id.clone(),
            base_fingerprint: fingerprint,
            kind: StoryMediaBatchKind::Pipeline,
            target_ids: None,
            user_ideas: "暖色调".into(),
        },
    )
    .unwrap();

    assert_eq!(
        preview
            .steps
            .iter()
            .map(|step| (step.kind, step.target_id.as_str()))
            .collect::<Vec<_>>(),
        vec![
            (StoryMediaBatchKind::Assets, "key"),
            (StoryMediaBatchKind::Frames, "s1"),
            (StoryMediaBatchKind::LastFrames, "s1"),
            (StoryMediaBatchKind::Videos, "s1"),
        ]
    );
    assert_eq!(
        preview.execution_mode,
        StoryMediaBatchExecutionMode::PersistentBatch
    );
}

#[test]
fn pipeline_never_chooses_an_existing_unconfirmed_image() {
    let mut project = project();
    project.segments[0].detail = Some(detail());
    project.props[0]
        .media
        .images
        .push(StoryImage::test_image("asset.png"));
    let fingerprint = project_fingerprint(&project).unwrap();

    let error = prepare_media_batch(
        &project,
        "alice",
        &models(),
        StoryMediaBatchPreviewInput {
            project_id: project.id.clone(),
            base_fingerprint: fingerprint,
            kind: StoryMediaBatchKind::Pipeline,
            target_ids: None,
            user_ideas: String::new(),
        },
    )
    .unwrap_err();

    assert!(error.contains("尚未确认版本"));
}

#[test]
fn video_preview_uses_the_direct_queue_and_checks_duration() {
    let mut project = project();
    project.segments[0].detail = Some(detail());
    confirm_image(&mut project.segments[0].first_frames, "first.png");
    let fingerprint = project_fingerprint(&project).unwrap();
    let preview = prepare_media_batch(
        &project,
        "alice",
        &models(),
        StoryMediaBatchPreviewInput {
            project_id: project.id.clone(),
            base_fingerprint: fingerprint,
            kind: StoryMediaBatchKind::Videos,
            target_ids: None,
            user_ideas: String::new(),
        },
    )
    .unwrap();
    assert_eq!(preview.steps.len(), 1);
    assert_eq!(
        preview.execution_mode,
        StoryMediaBatchExecutionMode::DirectVideos
    );

    project.models.supported_video_durations = Some(vec![5, 10]);
    let error = prepare_media_batch(
        &project,
        "alice",
        &models(),
        StoryMediaBatchPreviewInput {
            project_id: project.id.clone(),
            base_fingerprint: project_fingerprint(&project).unwrap(),
            kind: StoryMediaBatchKind::Videos,
            target_ids: None,
            user_ideas: String::new(),
        },
    )
    .unwrap_err();
    assert!(error.contains("时长"));
}

#[test]
fn batch_execution_registry_is_single_flight_and_releases_its_lease() {
    let registry = StoryMediaBatchExecutionRegistry::default();
    let project_id = Uuid::new_v4().to_string();
    let batch_id = Uuid::new_v4().to_string();
    let lease = registry.begin("alice", 7, &project_id, &batch_id).unwrap();
    assert!(registry.begin("alice", 7, &project_id, &batch_id).is_err());
    assert!(registry.begin("alice", 8, &project_id, &batch_id).is_ok());
    drop(lease);
    assert!(registry.begin("alice", 7, &project_id, &batch_id).is_ok());
}

#[test]
fn durable_batch_history_is_owner_scoped_and_hides_native_job_identity() {
    let directory = tempdir().unwrap();
    let store = StoryProjectStore::for_tests(directory.path().to_path_buf()).unwrap();
    let mut project = project();
    project.segments[0].detail = Some(detail());
    store.save("alice", &project).unwrap();
    let preparation = prepare_media_batch(
        &project,
        "alice",
        &models(),
        StoryMediaBatchPreviewInput {
            project_id: project.id.clone(),
            base_fingerprint: project_fingerprint(&project).unwrap(),
            kind: StoryMediaBatchKind::Pipeline,
            target_ids: None,
            user_ideas: String::new(),
        },
    )
    .unwrap();
    let owner_hash = format!("{:x}", Sha256::digest(b"alice"));
    let mut batch = StoryMediaBatchRecord::from_preparation(
        owner_hash,
        project.clone(),
        &preparation,
        "保持克制".into(),
        10,
    )
    .unwrap();
    batch.steps[0].generation_intent_id = Some(Uuid::new_v4().to_string());
    batch.steps[0].provider_job_id = Some("provider-job-must-stay-native".into());
    store.save_media_batch("alice", &batch).unwrap();
    assert_eq!(
        store.inspect_media_batches("alice", &project.id).unwrap(),
        (true, 0)
    );

    let loaded = store
        .load_media_batch("alice", &project.id, &batch.id)
        .unwrap();
    assert_eq!(loaded, batch);
    assert!(store
        .load_media_batch("bob", &project.id, &batch.id)
        .is_err());
    let page = store
        .load_media_batch_history("alice", &project.id, None, 20)
        .unwrap();
    assert_eq!(page.batches.len(), 1);
    let safe_json = serde_json::to_string(&page.batches[0]).unwrap();
    assert!(!safe_json.contains("provider-job-must-stay-native"));
    assert!(!safe_json.contains("generationIntentId"));
    assert!(!safe_json.contains("expectedProjectFingerprint"));
    assert!(!safe_json.contains("draft"));

    batch.abandon(project, 20).unwrap();
    store.commit_media_batch("alice", &mut batch).unwrap();
    assert_eq!(
        store
            .inspect_media_batches("alice", &batch.project_id)
            .unwrap(),
        (false, 0)
    );
    let ended = store
        .load_media_batch("alice", &batch.project_id, &batch.id)
        .unwrap();
    assert_eq!(ended.status, StoryMediaBatchStatus::Abandoned);
}

fn confirm_image(collection: &mut StoryImageCollection, filename: &str) {
    let image = StoryImage::test_image(filename);
    collection.confirmed_image_id = Some(image.id.clone());
    collection.images.push(image);
}

fn project() -> StoryProject {
    StoryProject {
        id: Uuid::new_v4().to_string(),
        version: STORY_SCHEMA_VERSION,
        title: "Story".into(),
        description: String::new(),
        models: StoryModelSelection {
            text_model_id: "text".into(),
            image_model_id: "image".into(),
            video_model_id: "video".into(),
            supported_video_durations: Some(vec![5, 10, 15]),
        },
        source: "x".into(),
        style: "cinematic".into(),
        ratio: "16:9".into(),
        summary: String::new(),
        characters: vec![],
        scenes: vec![],
        props: vec![StoryProp {
            id: "key".into(),
            name: "Key".into(),
            description: "An old key".into(),
            image_prompt: "An old brass key".into(),
            media: StoryImageCollection::default(),
        }],
        segments: vec![StorySegment {
            id: "s1".into(),
            title: "Segment".into(),
            synopsis: "Segment".into(),
            kind: StorySegmentKind::Story,
            seconds: 15,
            source_range: StorySourceRange { start: 0, end: 1 },
            character_ids: vec![],
            scene_ids: vec![],
            prop_ids: vec!["key".into()],
            detail: None,
            first_frames: StoryImageCollection::default(),
            user_selected_first_frame_id: None,
            inherited_first_frame_source_segment_id: None,
            last_frames: StoryImageCollection::default(),
            actual_video_last_frame_id: None,
            video_guidance_mode: StoryVideoGuidanceMode::FirstFrame,
            attempt: None,
            previous_attempts: vec![],
            video: None,
            archived_videos: vec![],
            error: None,
        }],
        relations: vec![],
        created_at_unix_ms: 1,
        updated_at_unix_ms: 1,
    }
}

fn detail() -> StorySegmentDetail {
    StorySegmentDetail {
        first_frame_prompt: "first frame".into(),
        last_frame_prompt: Some("last frame".into()),
        shots: vec![StoryShot {
            start: 0,
            end: 15,
            prompt: "continuous shot".into(),
        }],
        continuity_in: String::new(),
        continuity_out: String::new(),
        audio: String::new(),
        constraints: String::new(),
    }
}

fn models() -> Vec<GatewayModelConfig> {
    [("image", "gpt-image-1"), ("video", "MiniMax-H3")]
        .into_iter()
        .map(|(id, model)| GatewayModelConfig {
            id: id.into(),
            owner_user_id: "alice".into(),
            name: id.into(),
            provider: "openai".into(),
            prompt_vendor: None,
            model: model.into(),
            api_key: Some("native-only".into()),
            base_url: None,
            task_thinking_level: None,
            temperature: None,
            max_output_tokens: None,
            model_capability_revision: Some("test-capability-v1".into()),
            context_window_tokens: Some(200_000),
            output_reserve_tokens: Some(30_000),
            protocol_overhead_estimator_id: Some("responses-json-v1".into()),
            tokenizer_id: Some("o200k_base".into()),
            responses_compaction_threshold: Some(170_000),
            enabled: true,
            task_enabled: Some(false),
            has_api_key: true,
            supports_images: id == "image",
            supports_reasoning: false,
            supports_responses: false,
        })
        .collect()
}
