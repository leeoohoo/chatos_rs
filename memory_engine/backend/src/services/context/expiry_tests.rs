// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chrono::{DateTime, TimeDelta, Utc};
use memory_engine_sdk::MemoryReviewAction;
use serde_json::json;
use uuid::Uuid;

use crate::models::structured_payload::{self, GeneratedPayloadScope};
use crate::models::{ComposeContextPolicy, ComposeContextRequest};
use crate::repositories::generation_output_commits::{
    commit_subject_memory_generation_final, SubjectMemoryGenerationFinalization,
    SubjectMemoryGenerationOutput, SubjectMemoryGenerationSources,
};
use crate::repositories::memory_dream_history::{timeline, TimelineScope};
use crate::repositories::memory_user_controls as controls;
use crate::repositories::postgres_contract_tests::{
    pool,
    subject_memory_generation_contracts::{claimed_final_generation, successful_job_result},
    summary_generation_contracts::{
        mixed_summary_with_expiry, thread, MixedSummary, PARTITION, PIPELINE,
    },
};

#[tokio::test]
async fn expiration_filters_compose_and_cache_but_preserves_history_and_user_controls() {
    let Some(db) = pool().await else { return };
    let now: DateTime<Utc> = sqlx::query_scalar("SELECT clock_timestamp()")
        .fetch_one(&db)
        .await
        .unwrap();
    let end = now + TimeDelta::hours(1);
    let MixedSummary {
        tenant,
        source,
        thread_id,
        subject,
        record_id,
        summary,
        payload,
        ..
    } = mixed_summary_with_expiry(&db, Some(end)).await;
    let fact_id = payload["open_items"][0]["fact_id"].as_str().unwrap();
    let profile = "project_memory_v2";
    let refs = vec![summary.id.clone()];
    let generation = claimed_final_generation(
        &db,
        &tenant,
        &source,
        PARTITION,
        "project_memory",
        profile,
        "summary",
        &refs,
        Some(PARTITION),
        &thread_id,
    )
    .await;
    let value = payload["open_items"][0]["value"].as_str().unwrap();
    let paraphrase = "Certification is still pending";
    let mut project = structured_payload::build_generated_payload(
        &generation.generation_id,
        GeneratedPayloadScope {
            kind: "project",
            subject_id: PARTITION,
            project_partition_key: Some(PARTITION),
        },
        paraphrase,
        &refs,
        None,
    )
    .unwrap();
    let key = payload["open_items"][0]["fact_key"].as_str().unwrap();
    let publish = async |project: &serde_json::Value| {
        commit_subject_memory_generation_final(
        &db, &generation,
        SubjectMemoryGenerationOutput {
            subject_id: PARTITION, memory_key: "test:project:expiry",
            request: serde_json::from_value(json!({
                "tenant_id":tenant,"source_id":source,"memory_type":"project_summary", "text":paraphrase,"level":0,
                "metadata":{"relation_subject_id":PARTITION,"generation_profile":profile}
            })).unwrap(),
            source_digest: None, rollup_status: "pending", generation_profile: profile,
            project_partition_key: Some(PARTITION), payload_schema: structured_payload::MEMORY_PAYLOAD_SCHEMA,
            structured_payload: project, pipeline_revision: PIPELINE,
        },
        SubjectMemoryGenerationFinalization {
            sources: SubjectMemoryGenerationSources::Summaries { summary_ids: &refs, scope_key: None },
            scope_claim: None, job_result: successful_job_result(1),
        },
    ).await
    };
    project["open_items"][0]["source_fact_refs"] = json!(["outside-the-cited-document"]);
    assert!(publish(&project)
        .await
        .unwrap_err()
        .contains("requires fact evidence"));
    project["open_items"][0]["source_fact_refs"] = json!([fact_id]);
    let archived = publish(&project).await.unwrap();
    let inputs = crate::repositories::subject_memories::list_subject_memories_by_ids(
        &db,
        &tenant,
        &source,
        PARTITION,
        &[archived.id],
    )
    .await
    .unwrap();
    let input = &inputs[0];
    let facts = input.structured_payload.as_ref().unwrap();
    assert!(facts["current_goal"].is_null());
    assert!(input.text.is_empty());
    let stored_expiry: DateTime<Utc> =
        serde_json::from_value(facts["open_items"][0]["expires_at"].clone()).unwrap();
    assert_eq!(stored_expiry, end);
    let expirations = sqlx::query_scalar::<_, DateTime<Utc>>(
        "SELECT expires_at FROM engine_memory_fact_expirations WHERE tenant_id=$1 AND source_id=$2",
    )
    .bind(&tenant)
    .bind(&source)
    .fetch_all(&db)
    .await
    .unwrap();
    assert_eq!(expirations, [end, end]);

    let request = ComposeContextRequest {
        tenant_id: tenant.clone(),
        source_id: source.clone(),
        subject_id: Some(subject.clone()),
        context_project_subject_id: Some(PARTITION.to_owned()),
        thread_id: thread_id.clone(),
        query_text: Some("awaiting certification".into()),
        current_turn_id: None,
        model_capability_revision: "contract-test".into(),
        runtime_context_assertion: "contract-test".into(),
        policy: ComposeContextPolicy {
            max_memory_tokens: 24_576,
            max_recent_record_tokens: 8_192,
            max_thread_summary_tokens: 8_192,
            max_project_memory_tokens: 8_192,
            max_agent_memory_tokens: 4_096,
        },
    };
    let project_thread = format!("other-{thread_id}");
    thread(&db, &tenant, &source, &project_thread, &subject).await;
    let mut project_request = request.clone();
    project_request.thread_id = project_thread;
    let compose = |request: &ComposeContextRequest| super::compose_context(&db, request.clone());
    let initial = compose(&request).await.unwrap();
    assert!(initial
        .blocks
        .iter()
        .any(|block| block.text.contains(value)));
    assert!(compose(&project_request)
        .await
        .unwrap()
        .blocks
        .iter()
        .any(|block| block.text.contains(paraphrase)));
    let cached_epoch = initial.meta.recall_epoch.unwrap();
    let deadline = sqlx::query_scalar::<_, DateTime<Utc>>(
        "UPDATE engine_memory_fact_expirations SET expires_at=now()-interval '1 millisecond' \
         WHERE tenant_id=$1 AND source_id=$2 RETURNING expires_at",
    )
    .bind(&tenant)
    .bind(&source)
    .fetch_one(&db)
    .await
    .unwrap();
    assert_eq!(controls::epoch(&db, &tenant, &source).await.unwrap(), -1);
    for req in [&request, &project_request] {
        let context = compose(req).await.unwrap();
        assert!(context
            .blocks
            .iter()
            .all(|block| !block.text.contains(value) && !block.text.contains(paraphrase)));
        assert!(context
            .blocks
            .iter()
            .all(|block| !block.text.contains("Archived thread goal")));
    }
    assert!(compose(&request)
        .await
        .unwrap()
        .blocks
        .iter()
        .any(|block| block.text.contains("Frankfurt")));
    crate::repositories::memory_dream::fence_expired_cache_entries(&db)
        .await
        .unwrap();
    assert!(controls::epoch(&db, &tenant, &source).await.unwrap() > cached_epoch);

    let boundary = || controls::ReviewBoundary {
        tenant: &tenant,
        source: &source,
        kind: "thread",
        key: &thread_id,
        partition: Some(PARTITION),
    };
    let scope_id = controls::scope_id(&db, &boundary()).await.unwrap().unwrap();
    let history = |as_of| {
        timeline(
            &db,
            TimelineScope {
                tenant: &tenant,
                source: &source,
                id: scope_id,
                fact_key: Some(key),
                as_of,
                limit: 20,
            },
        )
    };
    let rows = history(None).await.unwrap();
    let observation = rows.iter().find(|row| row.fact_id == fact_id).unwrap();
    assert_eq!(observation.state, "expired");
    assert_eq!(observation.expires_at, Some(deadline));
    assert!(observation.source_refs.contains(&record_id));
    let before = history(Some(deadline - TimeDelta::milliseconds(1)))
        .await
        .unwrap();
    assert!(before
        .iter()
        .any(|row| row.fact_id == fact_id && row.state == "active"));

    controls::change(
        &db,
        controls::Change {
            boundary: boundary(),
            fact_id,
            actor: &tenant,
            expected_revision: 0,
            operation_id: Uuid::new_v4(),
            action: MemoryReviewAction::Pin,
        },
    )
    .await
    .unwrap();
    assert!(compose(&request)
        .await
        .unwrap()
        .blocks
        .iter()
        .any(|block| block.text.contains(value)));
    assert!(compose(&project_request)
        .await
        .unwrap()
        .blocks
        .iter()
        .all(|block| !block.text.contains(value) && !block.text.contains(paraphrase)));

    crate::repositories::erasure::erase_thread(&db, &tenant, &source, &thread_id, "user_delete")
        .await
        .unwrap();
    let remaining = sqlx::query_scalar::<_, i64>(
        "SELECT count(*) FROM engine_memory_fact_expirations WHERE tenant_id=$1 AND source_id=$2",
    )
    .bind(&tenant)
    .bind(&source)
    .fetch_one(&db)
    .await
    .unwrap();
    assert_eq!(remaining, 0);
    assert!(history(None).await.unwrap().is_empty());
}
