use super::*;
use tempfile::tempdir;

fn text_model() -> GatewayModelConfig {
    GatewayModelConfig {
        id: "text-model".into(),
        owner_user_id: "alice".into(),
        name: "Text".into(),
        provider: "openai".into(),
        prompt_vendor: None,
        model: "gpt-6.1-sol".into(),
        api_key: Some("test-key".into()),
        base_url: Some("https://relay.example/v1/responses".into()),
        task_thinking_level: Some("medium".into()),
        temperature: None,
        max_output_tokens: Some(2_000),
        model_capability_revision: Some("capability-v1".into()),
        context_window_tokens: Some(128_000),
        output_reserve_tokens: Some(8_000),
        protocol_overhead_estimator_id: Some("responses-json-v1".into()),
        tokenizer_id: Some("o200k_base".into()),
        responses_compaction_threshold: None,
        enabled: true,
        task_enabled: Some(true),
        has_api_key: true,
        supports_images: true,
        supports_reasoning: true,
        supports_responses: true,
    }
}

fn workflow() -> MediaWorkflow {
    MediaWorkflow {
        id: Uuid::new_v4().to_string(),
        name: "demo".into(),
        input_prompt: "input".into(),
        input_images: vec![],
        nodes: vec![MediaWorkflowNode {
            id: Uuid::new_v4().to_string(),
            kind: MediaWorkflowNodeKind::Image,
            model_config_id: "image".into(),
            prompt: "draw".into(),
            reference_images: vec![],
            image_size: default_image_size(),
            video_size: default_video_size(),
            video_ratio: default_video_ratio(),
            video_seconds: default_video_seconds(),
        }],
        created_at_unix_ms: 1,
        updated_at_unix_ms: 2,
    }
}

fn model_for(id: &str, model_name: &str) -> GatewayModelConfig {
    let mut model = text_model();
    model.id = id.into();
    model.name = model_name.into();
    model.model = model_name.into();
    model.base_url = Some("https://provider.example/v1".into());
    model
}

fn node(kind: MediaWorkflowNodeKind, model_config_id: &str) -> MediaWorkflowNode {
    MediaWorkflowNode {
        id: Uuid::new_v4().to_string(),
        kind,
        model_config_id: model_config_id.into(),
        prompt: "run".into(),
        reference_images: vec![],
        image_size: default_image_size(),
        video_size: default_video_size(),
        video_ratio: default_video_ratio(),
        video_seconds: default_video_seconds(),
    }
}

#[test]
fn validates_video_is_last_and_unique() {
    let mut value = workflow();
    value.nodes.push(MediaWorkflowNode {
        id: Uuid::new_v4().to_string(),
        kind: MediaWorkflowNodeKind::Video,
        model_config_id: "video".into(),
        prompt: "animate".into(),
        reference_images: vec![],
        image_size: default_image_size(),
        video_size: default_video_size(),
        video_ratio: default_video_ratio(),
        video_seconds: 4,
    });
    assert!(validate_workflow(&value).is_ok());
    value.nodes.swap(0, 1);
    assert!(validate_workflow(&value).is_err());
}

#[test]
fn validates_workflow_text_capability_and_output_budget() {
    let model = text_model();
    let capability = validate_workflow_text_capability(&model).unwrap();
    assert_eq!(capability.0, "capability-v1");
    assert_eq!(capability.1, 128_000);
    assert_eq!(capability.2, 8_000);
    assert_eq!(capability.3, "responses-json-v1");

    let mut missing_revision = model.clone();
    missing_revision.model_capability_revision = Some("  ".into());
    assert!(validate_workflow_text_capability(&missing_revision).is_err());

    let mut explicit = model;
    explicit.max_output_tokens = Some(8_001);
    assert!(validate_workflow_text_capability(&explicit).is_ok());
}

#[test]
fn rejects_non_positive_or_overlapping_workflow_text_capability() {
    let mut model = text_model();
    model.context_window_tokens = Some(0);
    assert!(validate_workflow_text_capability(&model).is_err());

    let mut model = text_model();
    model.output_reserve_tokens = model.context_window_tokens;
    assert!(validate_workflow_text_capability(&model).is_err());

    let mut model = text_model();
    model.max_output_tokens = Some(0);
    assert!(validate_workflow_text_capability(&model).is_err());
}

#[test]
fn validates_every_workflow_model_before_execution() {
    let mut value = workflow();
    value.nodes.push(node(MediaWorkflowNodeKind::Text, "text"));
    value
        .nodes
        .push(node(MediaWorkflowNodeKind::Video, "video"));
    let models = HashMap::from([
        ("image".into(), model_for("image", "gpt-image-1")),
        ("text".into(), model_for("text", "gpt-6.1-sol")),
        ("video".into(), model_for("video", "MiniMax-H3")),
    ]);
    assert!(validate_workflow_models("alice", &value, &models).is_ok());

    let mut wrong_image = value.clone();
    wrong_image.nodes[0].model_config_id = "chat-as-image".into();
    let mut wrong_models = models.clone();
    wrong_models.insert(
        "chat-as-image".into(),
        model_for("chat-as-image", "gpt-6.1-sol"),
    );
    assert_eq!(
        validate_workflow_models("alice", &wrong_image, &wrong_models).unwrap_err(),
        "所选模型不支持图片生成。"
    );

    let mut no_vision = models;
    no_vision.get_mut("text").unwrap().supports_images = false;
    assert_eq!(
        validate_workflow_models("alice", &value, &no_vision).unwrap_err(),
        "文本节点所选模型不支持读取当前图片输入。"
    );
}

#[test]
fn persists_lists_and_deletes_account_scoped_workflows() {
    let root = tempdir().unwrap();
    let store = MediaStudioWorkflowStore::new(root.path().to_path_buf()).unwrap();
    let value = workflow();
    assert!(store.save("alice", &value).unwrap());
    assert_eq!(store.list("alice").unwrap(), vec![value.clone()]);
    assert!(store.list("bob").unwrap().is_empty());
    store.delete("alice", &value.id).unwrap();
    assert!(store.list("alice").unwrap().is_empty());
}

#[test]
fn loads_legacy_workflow_video_default_as_minimax_h3_768p() {
    let root = tempdir().unwrap();
    let store = MediaStudioWorkflowStore::new(root.path().to_path_buf()).unwrap();
    let mut value = workflow();
    value
        .nodes
        .push(node(MediaWorkflowNodeKind::Video, "video"));
    value.nodes[0].video_size = "1280x720".into();
    value.nodes[1].video_size = "1280x720".into();
    let folder = store.owner_directory("alice").join(&value.id);
    fs::create_dir_all(folder.join("assets")).unwrap();
    fs::write(
        folder.join("workflow.json"),
        serde_json::to_vec(&value).unwrap(),
    )
    .unwrap();

    let loaded = store.list("alice").unwrap();
    assert_eq!(loaded.len(), 1);
    assert_eq!(loaded[0].nodes[0].video_size, default_video_size());
    assert_eq!(loaded[0].nodes[0].video_seconds, default_video_seconds());
    assert_eq!(loaded[0].nodes[1].video_size, default_video_size());
    assert_eq!(loaded[0].nodes[1].video_seconds, default_video_seconds());
}

#[test]
fn migrates_legacy_openai_video_sizes_and_durations() {
    let root = tempdir().unwrap();
    let store = MediaStudioWorkflowStore::new(root.path().to_path_buf()).unwrap();
    let mut value = workflow();
    value.nodes = vec![node(MediaWorkflowNodeKind::Video, "video")];
    value.nodes[0].video_size = "1024x1792".into();
    value.nodes[0].video_seconds = 120;
    let folder = store.owner_directory("alice").join(&value.id);
    fs::create_dir_all(folder.join("assets")).unwrap();
    fs::write(
        folder.join("workflow.json"),
        serde_json::to_vec(&value).unwrap(),
    )
    .unwrap();

    let loaded = store.list("alice").unwrap();

    assert_eq!(loaded[0].nodes[0].video_size, "768P");
    assert_eq!(loaded[0].nodes[0].video_seconds, 15);
}

#[test]
fn leaves_unknown_legacy_video_size_invalid() {
    let mut value = workflow();
    value.nodes = vec![node(MediaWorkflowNodeKind::Video, "video")];
    value.nodes[0].video_size = "640x360".into();
    assert!(validate_workflow(&value).is_err());
}

#[test]
fn migrates_hidden_video_defaults_on_text_and_image_nodes_for_the_client_contract() {
    let root = tempdir().unwrap();
    let store = MediaStudioWorkflowStore::new(root.path().to_path_buf()).unwrap();
    let mut value = workflow();
    value.nodes = vec![
        node(MediaWorkflowNodeKind::Text, "text"),
        node(MediaWorkflowNodeKind::Image, "image"),
    ];
    for item in &mut value.nodes {
        item.video_size = "720x1280".into();
        item.video_seconds = 120;
    }
    let folder = store.owner_directory("alice").join(&value.id);
    fs::create_dir_all(folder.join("assets")).unwrap();
    fs::write(
        folder.join("workflow.json"),
        serde_json::to_vec(&value).unwrap(),
    )
    .unwrap();

    let loaded = store.list("alice").unwrap();

    assert_eq!(loaded[0].nodes[0].kind, MediaWorkflowNodeKind::Text);
    assert_eq!(loaded[0].nodes[1].kind, MediaWorkflowNodeKind::Image);
    for item in &loaded[0].nodes {
        assert!(validate_video_options(
            &item.video_size,
            &item.video_ratio,
            item.video_seconds
        ));
    }
}

#[test]
fn rejects_stale_workflow_saves() {
    let root = tempdir().unwrap();
    let store = MediaStudioWorkflowStore::new(root.path().to_path_buf()).unwrap();
    let mut current = workflow();
    current.updated_at_unix_ms = 20;
    assert!(store.save("alice", &current).unwrap());

    let mut stale = current.clone();
    stale.name = "stale".into();
    stale.updated_at_unix_ms = 19;
    assert!(!store.save("alice", &stale).unwrap());
    assert_eq!(store.list("alice").unwrap(), vec![current]);
}

#[test]
fn preserves_assets_created_after_the_previous_manifest_until_a_later_save() {
    let root = tempdir().unwrap();
    let store = MediaStudioWorkflowStore::new(root.path().to_path_buf()).unwrap();
    let mut value = workflow();
    assert!(store.save("alice", &value).unwrap());
    std::thread::sleep(std::time::Duration::from_millis(20));

    let assets = store
        .owner_directory("alice")
        .join(&value.id)
        .join("assets");
    let concurrent_asset = assets.join("concurrent.png");
    fs::write(&concurrent_asset, b"new asset").unwrap();
    value.updated_at_unix_ms += 1;
    assert!(store.save("alice", &value).unwrap());
    assert!(concurrent_asset.exists());

    std::thread::sleep(std::time::Duration::from_millis(20));
    value.updated_at_unix_ms += 1;
    assert!(store.save("alice", &value).unwrap());
    assert!(!concurrent_asset.exists());
}

#[test]
fn device_text_workflow_accepts_an_id_only_catalog() {
    let mut model = text_model();
    model.model_capability_revision = Some("device-v2-0".into());
    model.context_window_tokens = Some(0);
    model.output_reserve_tokens = Some(0);
    model.max_output_tokens = None;
    let (_, window, reserve, _) = validate_workflow_text_capability(&model).unwrap();
    assert_eq!((window, reserve), (0, 0));
}
