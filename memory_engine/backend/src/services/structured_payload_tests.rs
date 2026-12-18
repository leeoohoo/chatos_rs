// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::json;

use super::{MemoryPayloadContract, MEMORY_PAYLOAD_SCHEMA};

fn contract() -> MemoryPayloadContract {
    MemoryPayloadContract {
        generation_id: "generation-1".to_string(),
        scope_kind: "thread".to_string(),
        subject_id: "agent:test".to_string(),
        project_partition_key: Some("project:alpha".to_string()),
        source_refs: vec!["record-1".to_string()],
        supersession_candidates: vec!["fact-old".to_string()],
        allow_empty_facts: false,
        omit_current_goal: false,
    }
}

fn valid_payload() -> serde_json::Value {
    json!({
        "schema_version": MEMORY_PAYLOAD_SCHEMA,
        "scope": {
            "kind": "thread",
            "subject_id": "agent:test",
            "project_partition_key": "project:alpha"
        },
        "current_goal": null,
        "completed": [],
        "decisions": [{
            "fact_id": "model-local",
            "fact_key": "architecture.current",
            "value": "use the new architecture",
            "status": "active",
            "supersedes": ["fact-old"],
            "source_refs": ["record-1"],
            "observed_at": "2026-11-09T00:00:00Z",
            "confidence": "explicit_user"
        }],
        "open_items": [],
        "blockers": [],
        "artifacts": [],
        "constraints": [],
        "stable_preferences": [],
        "uncertainties": []
    })
}

#[test]
fn payload_contract_requires_scope_appropriate_frozen_partition() {
    let mut value = contract();
    assert!(value.validate().is_ok());

    value.project_partition_key = None;
    assert!(value.validate().is_err());
    value.scope_kind = "project".to_string();
    value.project_partition_key = Some("__none__".to_string());
    assert!(value.validate().is_err());
    value.scope_kind = "agent".to_string();
    value.project_partition_key = Some("project:alpha".to_string());
    assert!(value.validate().is_err());
    value.project_partition_key = None;
    assert!(value.validate().is_ok());
}

#[test]
fn finalization_replaces_model_fact_id_and_keeps_frozen_provenance() {
    let payload = valid_payload();
    let finalized = contract()
        .finalize_model_output(payload.to_string().as_str())
        .expect("valid structured payload");
    let fact = &finalized["decisions"][0];

    assert!(fact["fact_id"]
        .as_str()
        .is_some_and(|value| value.starts_with("fact-") && value != "model-local"));
    assert_eq!(fact["source_refs"], json!(["record-1"]));
    assert_eq!(fact["supersedes"], json!(["fact-old"]));
}

#[test]
fn expiration_requires_a_temporary_collection_and_valid_time() {
    let mut payload = valid_payload();
    let mut fact = payload["decisions"].as_array_mut().unwrap().remove(0);
    fact["expires_at"] = json!("2026-11-10T08:00:00+08:00");
    payload["open_items"] = json!([fact.clone()]);
    let finalized = contract()
        .finalize_model_output(&payload.to_string())
        .unwrap();
    assert_eq!(
        finalized["open_items"][0]["expires_at"],
        "2026-11-10T00:00:00Z"
    );

    payload["open_items"][0]["expires_at"] = json!("2026-11-08T00:00:00Z");
    assert!(contract()
        .finalize_model_output(&payload.to_string())
        .is_err());
    payload["open_items"] = json!([]);
    payload["decisions"] = json!([fact]);
    assert!(contract()
        .finalize_model_output(&payload.to_string())
        .is_err());
}

#[test]
fn response_schema_uses_only_provider_supported_constraints() {
    let response_format = contract().response_format().expect("response schema");
    let encoded = response_format.to_string();
    for unsupported in [
        "uniqueItems",
        "minItems",
        "minLength",
        "maxLength",
        "pattern",
        "format",
    ] {
        assert!(
            !encoded.contains(unsupported),
            "provider schema must not contain {unsupported}"
        );
    }
}

#[test]
fn provider_contract_inlines_frozen_id_sets() {
    let mut value = contract();
    value.source_refs = vec!["record-provider-size-marker".to_string()];
    value.supersession_candidates = vec!["fact-provider-size-marker".to_string()];

    let response_format = value
        .response_format()
        .expect("response schema")
        .to_string();
    let instruction = value.model_instruction().expect("model instruction");

    assert!(response_format.contains("record-provider-size-marker"));
    assert!(response_format.contains("fact-provider-size-marker"));
    assert!(!instruction.contains("fact-provider-size-marker"));
}

#[test]
fn finalization_rejects_schema_scope_provenance_and_fact_field_drift() {
    let mut invalid_payloads = Vec::new();

    let mut extra = valid_payload();
    extra["unexpected"] = json!(true);
    invalid_payloads.push(extra);

    let mut wrong_scope = valid_payload();
    wrong_scope["scope"]["project_partition_key"] = json!("project:beta");
    invalid_payloads.push(wrong_scope);

    let mut wrong_ref = valid_payload();
    wrong_ref["decisions"][0]["source_refs"] = json!(["record-2"]);
    invalid_payloads.push(wrong_ref);

    let mut duplicate_ref = valid_payload();
    duplicate_ref["decisions"][0]["source_refs"] = json!(["record-1", "record-1"]);
    invalid_payloads.push(duplicate_ref);

    let mut wrong_supersession = valid_payload();
    wrong_supersession["decisions"][0]["supersedes"] = json!(["fact-unknown"]);
    invalid_payloads.push(wrong_supersession);

    let mut duplicate_supersession = valid_payload();
    duplicate_supersession["decisions"][0]["supersedes"] = json!(["fact-old", "fact-old"]);
    invalid_payloads.push(duplicate_supersession);

    let mut wrong_status = valid_payload();
    wrong_status["decisions"][0]["status"] = json!("done");
    invalid_payloads.push(wrong_status);

    let mut wrong_confidence = valid_payload();
    wrong_confidence["decisions"][0]["confidence"] = json!("guessed");
    invalid_payloads.push(wrong_confidence);

    let mut wrong_time = valid_payload();
    wrong_time["decisions"][0]["observed_at"] = json!("yesterday");
    invalid_payloads.push(wrong_time);

    for payload in invalid_payloads {
        assert!(contract()
            .finalize_model_output(payload.to_string().as_str())
            .is_err());
    }
}

#[test]
fn empty_facts_are_only_valid_for_an_explicit_noop_contract() {
    let mut payload = valid_payload();
    payload["decisions"] = json!([]);

    let mut strict = contract();
    assert!(strict
        .finalize_model_output(payload.to_string().as_str())
        .is_err());

    strict.allow_empty_facts = true;
    let finalized = strict
        .finalize_model_output(payload.to_string().as_str())
        .expect("explicit no-op payload");
    assert_eq!(super::durable_fact_count(&finalized), Ok(0));
}
