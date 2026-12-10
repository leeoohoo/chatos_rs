// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::{fs::OpenOptions, io::Write};

use serde::{Deserialize, Serialize};

use super::*;

#[derive(Deserialize, Serialize)]
pub(super) struct ReferenceBatch {
    pub(super) pairs: Vec<Pair>,
    pub(super) expected: Vec<String>,
}

impl ReferenceBatch {
    fn validate(&self) {
        assert!(
            (1..=12).contains(&self.pairs.len()),
            "expected 1–12 candidate pairs"
        );
        assert_eq!(self.pairs.len(), self.expected.len());
        assert!(
            self.expected.iter().all(|label| matches!(
                label.as_str(),
                "equivalent"
                    | "left_superseded"
                    | "right_superseded"
                    | "conflict"
                    | "distinct"
                    | "review"
            )),
            "unrecognized evidence reference label"
        );
    }
}

#[derive(Deserialize, Serialize)]
pub(super) struct LabeledBatch {
    #[serde(flatten)]
    reference: ReferenceBatch,
    pub(super) model_response: Value,
    capture: Option<Capture>,
}

#[derive(Deserialize, Serialize)]
struct Capture {
    captured_at: chrono::DateTime<chrono::Utc>,
    policy_revision: String,
    provider: String,
    model: String,
    capability_revision: String,
    request_digest: String,
    response_digest: String,
}

fn digest(value: &Value) -> String {
    generation_identity::sha256_json(value).expect("digest of model audit data")
}

fn request_digest(pairs: &[Pair]) -> String {
    digest(
        &json!({"instructions":PROMPT,"input":judgment_payload(pairs),"format":response_format()}),
    )
}

pub(super) async fn capture_answers(
    ai: &AiClient,
    batches: Vec<ReferenceBatch>,
) -> Result<Vec<LabeledBatch>, &'static str> {
    if batches.is_empty() {
        return Err("missing evidence reference batches");
    }
    for batch in &batches {
        batch.validate();
        for pair in &batch.pairs {
            for observation in [&pair.left, &pair.right] {
                crate::repositories::memory_facts::reject_secret_material(&observation.text)
                    .map_err(|_| "audit observation contains credential material")?;
            }
        }
        ai.payload_source_capacity(
            PROMPT,
            &judgment_payload(&batch.pairs).to_string(),
            &response_format(),
        )
        .map_err(|_| "reference batch exceeds the development model budget")?;
    }
    let mut frozen = Vec::with_capacity(batches.len());
    for reference in batches {
        let answer = request_judgment(ai, &reference.pairs).await?;
        checked_decisions(&answer, reference.pairs.len())?;
        let model_response: Value =
            serde_json::from_str(&answer).map_err(|_| "invalid judgment JSON")?;
        frozen.push(LabeledBatch {
            capture: Some(Capture {
                captured_at: chrono::Utc::now(),
                policy_revision: adjudication::POLICY_REVISION.to_owned(),
                provider: ai.budget().provider.clone(),
                model: ai.budget().model.clone(),
                capability_revision: ai.budget().revision.clone(),
                request_digest: request_digest(&reference.pairs),
                response_digest: digest(&model_response),
            }),
            reference,
            model_response,
        });
    }
    Ok(frozen)
}

#[tokio::test]
#[ignore = "requires de-identified reference batches and a configured development account or profile"]
async fn dream_capture_frozen_answers() {
    let source = std::env::var_os("MEMORY_ENGINE_DREAM_REFERENCE_REPLAY")
        .expect("path to de-identified evidence reference batches");
    let output = std::env::var_os("MEMORY_ENGINE_DREAM_LABELED_REPLAY")
        .expect("path for a new frozen replay file");
    assert!(
        !std::path::Path::new(&output).exists(),
        "output replay already exists"
    );
    let batches =
        serde_json::from_reader(std::fs::File::open(source).expect("open reference batches"))
            .expect("decode reference batches");
    let ai = replay_model_client().await;
    let frozen = capture_answers(&ai, batches)
        .await
        .expect("capture complete model answers");
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let bytes = serde_json::to_vec_pretty(&frozen).expect("encode replay");
    options
        .open(output)
        .expect("create private replay file")
        .write_all(&bytes)
        .expect("save frozen replay");
    println!("{} development model batches captured", frozen.len());
}

async fn replay_model_client() -> AiClient {
    use crate::config::{test_app_config, AppConfig, PublishedModelCapability};
    use crate::models::EngineModelProfile;

    #[derive(Deserialize)]
    struct DevelopmentModel {
        profile: EngineModelProfile,
        capability: PublishedModelCapability,
    }

    let owner = std::env::var("MEMORY_ENGINE_DREAM_DEV_OWNER_USER_ID").ok();
    let profile_path = std::env::var_os("MEMORY_ENGINE_DREAM_DEV_PROFILE");
    let (config, profile) = match (owner, profile_path) {
        (Some(owner), None) => {
            assert!(!owner.trim().is_empty(), "development owner ID is empty");
            chatos_service_runtime::load_service_dotenv(std::path::Path::new(env!(
                "CARGO_MANIFEST_DIR"
            )));
            chatos_service_runtime::apply_config_center_env("memory-engine")
                .await
                .expect("load development Memory Engine managed configuration");
            let config = AppConfig::from_env().expect("load development Memory Engine environment");
            let profile = crate::services::control_plane::get_effective_model_profile_for_job(
                &config,
                "dream_adjudication",
                &owner,
            )
            .await
            .expect("resolve the development account's selected Memory Engine summary model");
            (config, profile)
        }
        (None, Some(path)) => {
            let model: DevelopmentModel =
                serde_json::from_reader(std::fs::File::open(path).expect("open model profile"))
                    .expect("decode development model profile");
            let mut config = test_app_config("");
            config.ai_request_timeout_secs = 60;
            config.model_capabilities.clear();
            config.model_capabilities.insert(
                model.profile.model_capability_revision.clone(),
                model.capability,
            );
            (config, model.profile)
        }
        _ => panic!(
            "set one of MEMORY_ENGINE_DREAM_DEV_OWNER_USER_ID or MEMORY_ENGINE_DREAM_DEV_PROFILE"
        ),
    };
    assert!(profile.enabled, "development model profile is disabled");
    let ai = AiClient::new_with_profile(&config, Some(&profile))
        .expect("development profile must match its published capability");
    assert!(ai.is_enabled(), "development model credential is missing");
    ai
}

#[test]
#[ignore = "requires de-identified observations, evidence labels, and frozen model answers"]
fn dream_semantic_precision_replay() {
    let path = std::env::var_os("MEMORY_ENGINE_DREAM_LABELED_REPLAY")
        .expect("path to a labeled semantic replay");
    let batches: Vec<LabeledBatch> =
        serde_json::from_reader(std::fs::File::open(path).expect("open semantic replay dataset"))
            .expect("decode labeled batches");
    let mut decisions = 0;
    let mut reviewed = 0;
    let mut expected_merges = 0;
    let mut automatic_merges = 0;
    let mut correct_merges = 0;
    let mut outcomes = std::collections::BTreeMap::new();
    for batch in batches {
        batch.reference.validate();
        if let Some(capture) = batch.capture {
            assert_eq!(capture.policy_revision, adjudication::POLICY_REVISION);
            assert_eq!(
                capture.request_digest,
                request_digest(&batch.reference.pairs)
            );
            assert_eq!(capture.response_digest, digest(&batch.model_response));
        }
        let resolved = resolve(&batch.model_response.to_string(), batch.reference.pairs)
            .expect("validate and replay frozen model output");
        for ((_, relation), expected) in resolved.into_iter().zip(batch.reference.expected) {
            let actual = match relation {
                Relation::Equivalent => "equivalent",
                Relation::LeftSuperseded => "left_superseded",
                Relation::RightSuperseded => "right_superseded",
                Relation::Conflict => "conflict",
                Relation::Distinct => "distinct",
                Relation::Review => "review",
            };
            decisions += 1;
            reviewed += usize::from(actual == "review");
            automatic_merges += usize::from(actual == "equivalent");
            expected_merges += usize::from(expected == "equivalent");
            correct_merges += usize::from(actual == "equivalent" && actual == expected);
            *outcomes
                .entry(format!("{expected}/{actual}"))
                .or_insert(0usize) += 1;
        }
    }
    assert!(
        automatic_merges > 0 && expected_merges > 0,
        "merge precision needs positive examples"
    );
    let precision = correct_merges as f64 / automatic_merges as f64;
    println!(
        "{}",
        json!({
            "labeled_pairs":decisions, "sent_to_review":reviewed,
            "reference_merges":expected_merges,"reference_nonmerges":decisions-expected_merges,
            "automatic_merges":automatic_merges,"correct_merges":correct_merges,
            "false_merges":automatic_merges-correct_merges,
            "merge_precision":precision,"merge_recall":correct_merges as f64 / expected_merges as f64,
            "expected_vs_actual":outcomes,
        })
    );
    assert!(
        decisions > expected_merges,
        "merge precision needs cases that must remain separate"
    );
    assert!(
        precision >= 0.995,
        "automatic merge precision is below 99.5%"
    );
}
