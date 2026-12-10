// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use crate::repositories::generation_commits::{GenerationCommit, PrepareGeneration};
use crate::repositories::generation_output_commits::ThreadSummaryGenerationOutput;

pub(crate) const PARTITION: &str = "project:alpha";
pub(crate) const PROFILE: &str = "thread_summary_v2";
pub(crate) const PIPELINE: &str = "pipeline-v1";

fn manifest(record_id: &str) -> serde_json::Value {
    json!({
        "schema_version": "memory_generation_input_v1",
        "digest_algorithm": "sha256",
        "canonicalizer_revision": "canonical-json-v1",
        "inputs": [{
            "kind": "record",
            "id": record_id,
            "ordinal": 0,
            "project_partition_key": PARTITION,
            "digest": format!("sha256:{}", "b".repeat(64))
        }]
    })
}

fn config(profile: &str) -> serde_json::Value {
    json!({
        "generation_profile": profile,
        "prompt_checksum": format!("sha256:{}", "c".repeat(64)),
        "pipeline_revision": PIPELINE,
        "model_provider": "test-provider",
        "model_id": "test-model",
        "tokenizer_id": "test-tokenizer-v1",
        "policy_checksum": format!("sha256:{}", "d".repeat(64))
    })
}

pub(crate) async fn thread(
    pool: &crate::db::Db,
    tenant: &str,
    source: &str,
    id: &str,
    subject: &str,
) {
    crate::repositories::threads::upsert_thread(
        pool,
        id,
        UpsertThreadRequest {
            tenant_id: tenant.to_string(),
            source_id: source.to_string(),
            subject_id: subject.to_string(),
            thread_type: "client_agent".to_string(),
            external_thread_id: None,
            title: None,
            labels: Some(vec![
                "memory-schema:v2".to_string(),
                "thread-kind:agent_conversation".to_string(),
                subject.to_string(),
            ]),
            metadata: None,
            status: None,
            created_at: None,
            updated_at: None,
            archived_at: None,
        },
    )
    .await
    .expect("create summary generation thread");
}

pub(crate) async fn claimed_generation(
    pool: &crate::db::Db,
    tenant: &str,
    source: &str,
    thread_id: &str,
    subject: &str,
    suffix: &str,
    (kind, profile): (&str, &str),
    inputs: Option<(&str, serde_json::Value)>,
) -> GenerationCommit {
    let job_id = format!("summary-generation-job-{suffix}");
    sqlx::query(
        "INSERT INTO engine_job_runs(id,job_type,trigger_type,tenant_id,source_id,thread_id, \
         subject_id,status,started_at,data) \
         VALUES($1,'summary','database_worker',$2,$3,$4,$5,'running',now(),'{}'::jsonb)",
    )
    .bind(&job_id)
    .bind(tenant)
    .bind(source)
    .bind(thread_id)
    .bind(subject)
    .execute(pool)
    .await
    .expect("create summary generation job");
    let (partition, input_manifest) =
        inputs.unwrap_or_else(|| (PARTITION, manifest(&format!("record-{suffix}"))));
    let config_snapshot = config(profile);
    let input_digest = format!("sha256:{}", "a".repeat(64));
    let prepared = crate::repositories::generation_commits::prepare_generation(
        pool,
        PrepareGeneration {
            tenant_id: tenant,
            source_id: source,
            job_run_id: &job_id,
            generation_step_key: if kind == "thread_summary" {
                "thread-l0:project:alpha:0"
            } else {
                "thread-rollup:project:alpha:1"
            },
            generation_kind: kind,
            input_digest: &input_digest,
            input_manifest: &input_manifest,
            config_snapshot: &config_snapshot,
            project_partition_key: Some(partition),
        },
    )
    .await
    .expect("prepare summary generation");
    crate::repositories::generation_commits::claim_generation(
        pool,
        tenant,
        source,
        &prepared.generation_id,
        "summary-generation-worker",
        300,
    )
    .await
    .expect("claim summary generation")
    .expect("summary generation claim")
}

pub(crate) fn output<'a>(
    generation: &'a GenerationCommit,
    thread_id: &'a str,
    subject: &'a str,
    level: i64,
    profile: &'a str,
    text: &'a str,
) -> ThreadSummaryGenerationOutput<'a> {
    let source_refs = generation
        .input_manifest
        .get("inputs")
        .and_then(serde_json::Value::as_array)
        .expect("generation inputs")
        .iter()
        .map(|input| {
            input
                .get("id")
                .and_then(serde_json::Value::as_str)
                .expect("input id")
                .to_string()
        })
        .collect::<Vec<_>>();
    let payload = Box::leak(Box::new(
        crate::models::structured_payload::build_generated_payload(
            generation.generation_id.as_str(),
            crate::models::structured_payload::GeneratedPayloadScope {
                kind: "thread",
                subject_id: subject,
                project_partition_key: Some(PARTITION),
            },
            text,
            &source_refs,
            None,
        )
        .expect("test summary payload"),
    ));
    ThreadSummaryGenerationOutput {
        thread_id,
        subject_id: subject,
        summary_type: "thread_incremental",
        level,
        source_digest: Some(format!("sha256:{}", "e".repeat(64))),
        summary_text: text,
        source_record_start_id: Some("record-start".to_string()),
        source_record_end_id: Some("record-end".to_string()),
        source_record_count: 2,
        metadata: Some(json!({"generator":"memory_engine_summary_v2"})),
        generation_reason: "threshold",
        generation_profile: profile,
        project_partition_key: PARTITION,
        payload_schema: crate::models::structured_payload::MEMORY_PAYLOAD_SCHEMA,
        structured_payload: payload,
        pipeline_revision: PIPELINE,
    }
}

pub(crate) struct MixedSummary {
    pub(crate) tenant: String,
    pub(crate) source: String,
    pub(crate) thread_id: String,
    pub(crate) subject: String,
    pub(crate) record_id: String,
    pub(crate) independent_record: String,
    pub(crate) summary: crate::models::EngineSummary,
    pub(crate) payload: serde_json::Value,
}

pub(crate) async fn mixed_summary(pool: &crate::db::Db) -> MixedSummary {
    mixed_summary_with_expiry(pool, None).await
}

pub(crate) async fn mixed_summary_with_expiry(
    pool: &crate::db::Db,
    expires_at: Option<chrono::DateTime<chrono::Utc>>,
) -> MixedSummary {
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let thread_id = format!("thread-{suffix}");
    let subject = format!("agent:{suffix}");
    let record_id = format!("record-{suffix}");
    let independent_record = format!("deployment-{suffix}");
    let observations = [
        (&record_id, "Release is awaiting certification"),
        (&independent_record, "Deployment target is Frankfurt"),
    ];
    thread(pool, &tenant, &source, &thread_id, &subject).await;
    let mut tx = pool.begin().await.unwrap();
    for (id, content) in observations {
        crate::repositories::records::upsert_record_row(
            &mut tx,
            &crate::models::EngineRecord {
                id: id.clone(),
                thread_id: thread_id.clone(),
                tenant_id: tenant.clone(),
                source_id: source.clone(),
                external_record_id: None,
                role: "user".into(),
                record_type: "message".into(),
                content: content.into(),
                structured_payload: None,
                metadata: Some(json!({"memory_project_id":PARTITION})),
                summary_status: "pending".into(),
                summary_id: None,
                summarized_at: None,
                created_at: "2026-12-09T09:00:00Z".into(),
            },
        )
        .await
        .unwrap();
        sqlx::query("UPDATE engine_records SET project_partition_key=$4 WHERE tenant_id=$1 AND source_id=$2 AND id=$3")
            .bind(&tenant).bind(&source).bind(id).bind(PARTITION).execute(&mut *tx).await.unwrap();
    }
    tx.commit().await.unwrap();
    let mut input = manifest(&record_id);
    let mut second = manifest(&independent_record)["inputs"][0].clone();
    second["ordinal"] = json!(1);
    input["inputs"].as_array_mut().unwrap().push(second);
    let generation = claimed_generation(
        pool,
        &tenant,
        &source,
        &thread_id,
        &subject,
        &suffix,
        ("thread_summary", PROFILE),
        Some((PARTITION, input)),
    )
    .await;
    let mut output = output(
        &generation,
        &thread_id,
        &subject,
        0,
        PROFILE,
        "Awaiting certification. Deployment target is Frankfurt.",
    );
    let observations = [
        (&record_id, "Awaiting certification"),
        (&independent_record, "Deployment target is Frankfurt"),
    ];
    let mut payload = output.structured_payload.clone();
    payload["open_items"] = json!(observations.map(|(id, text)| {
        crate::models::structured_payload::build_generated_payload(
            &generation.generation_id,
            crate::models::structured_payload::GeneratedPayloadScope {
                kind: "thread",
                subject_id: &subject,
                project_partition_key: Some(PARTITION),
            },
            text,
            std::slice::from_ref(id),
            None,
        )
        .unwrap()["open_items"][0]
            .clone()
    }));
    payload["current_goal"] = json!("Archived thread goal");
    if let Some(expires_at) = expires_at {
        payload["open_items"][0]["expires_at"] = json!(expires_at);
    }
    output.structured_payload = &payload;
    let summary = crate::repositories::generation_output_commits::commit_thread_summary_generation(
        pool,
        &generation,
        output,
    )
    .await
    .unwrap();
    for (ordinal, (id, _)) in (0i64..).zip(observations) {
        sqlx::query(
            "INSERT INTO engine_summary_record_coverage(id,tenant_id,source_id,thread_id,project_partition_key,summary_id, \
                      record_id,ordinal,source_ref,coverage_kind,status,generation_id) \
             VALUES($1,$2,$3,$4,$5,$6,$7,$8,$7,'full','active',$9)",
        )
        .bind(format!("{suffix}-{ordinal}")).bind(&tenant).bind(&source).bind(&thread_id)
        .bind(PARTITION).bind(&summary.id).bind(id).bind(ordinal).bind(&generation.generation_id)
        .execute(pool).await.unwrap();
    }
    MixedSummary {
        tenant,
        source,
        thread_id,
        subject,
        record_id,
        independent_record,
        summary,
        payload,
    }
}

#[tokio::test]
async fn explicit_memory_controls_survive_retry_and_withdraw_derived_recall() {
    use crate::repositories::{memory_facts, memory_user_controls as controls};
    use memory_engine_sdk::MemoryReviewAction;

    let Some(pool) = pool().await else { return };
    let MixedSummary {
        tenant,
        source,
        thread_id,
        subject,
        record_id,
        independent_record,
        summary,
        payload,
    } = mixed_summary(&pool).await;
    let fact_id = payload["open_items"][0]["fact_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let independent_fact = payload["open_items"][1]["fact_id"].as_str().unwrap();

    let edit = |partition, revision, operation_id, action| controls::Change {
        boundary: controls::ReviewBoundary {
            tenant: &tenant,
            source: &source,
            kind: "thread",
            key: &thread_id,
            partition,
        },
        fact_id: &fact_id,
        actor: &tenant,
        expected_revision: revision,
        operation_id,
        action,
    };
    assert!(matches!(
        controls::change(
            &pool,
            edit(
                Some("project:other"),
                0,
                Uuid::new_v4(),
                MemoryReviewAction::Pin
            )
        )
        .await,
        Err(controls::ControlError::Missing)
    ));
    let before = controls::epoch(&pool, &tenant, &source).await.unwrap();
    let operation = Uuid::new_v4();
    let correct = || {
        edit(
            Some(PARTITION),
            0,
            operation,
            MemoryReviewAction::Correct {
                replacement: "Release certified".into(),
            },
        )
    };
    let (first, retry) = tokio::join!(
        controls::change(&pool, correct()),
        controls::change(&pool, correct()),
    );
    let first = first.unwrap();
    assert_eq!(retry.unwrap().revision, first.revision);
    assert_eq!(
        first.revision,
        controls::epoch(&pool, &tenant, &source).await.unwrap()
    );
    assert!(first.revision > before);
    assert!(matches!(
        controls::change(
            &pool,
            edit(Some(PARTITION), 0, Uuid::new_v4(), MemoryReviewAction::Pin)
        )
        .await,
        Err(controls::ControlError::Changed)
    ));
    let fixed = controls::change(
        &pool,
        edit(
            Some(PARTITION),
            first.revision,
            Uuid::new_v4(),
            MemoryReviewAction::Pin,
        ),
    )
    .await
    .unwrap();
    let preferred =
        memory_facts::list_user_preferred(&pool, &tenant, &source, &thread_id, PARTITION, &subject)
            .await
            .unwrap();
    assert_eq!(preferred.len(), 1);
    assert!(preferred[0].pinned && preferred[0].corrected);
    assert_eq!(
        &preferred[0].fact_value.as_ref().unwrap().0,
        &json!("Release certified")
    );
    let matching = memory_facts::search_relevant(
        &pool,
        &tenant,
        &source,
        &thread_id,
        PARTITION,
        &[],
        "certified",
        10,
    )
    .await
    .unwrap();
    assert!(matching
        .iter()
        .any(|hit| hit.fact_id == fact_id && hit.corrected));

    let corrected_at: chrono::DateTime<chrono::Utc> =
        sqlx::query_scalar("SELECT clock_timestamp()")
            .fetch_one(&pool)
            .await
            .unwrap();
    let change = async |revision, action| {
        controls::change(
            &pool,
            edit(Some(PARTITION), revision, Uuid::new_v4(), action),
        )
        .await
        .unwrap()
    };
    let cleared = change(fixed.revision, MemoryReviewAction::ClearCorrection).await;
    let scope_id = controls::scope_id(
        &pool,
        &edit(
            Some(PARTITION),
            cleared.revision,
            Uuid::new_v4(),
            MemoryReviewAction::Unpin,
        )
        .boundary,
    )
    .await
    .unwrap()
    .unwrap();
    let review_at = async |as_of| {
        crate::repositories::memory_dream_history::timeline(
            &pool,
            crate::repositories::memory_dream_history::TimelineScope {
                tenant: &tenant,
                source: &source,
                id: scope_id,
                fact_key: None,
                as_of,
                limit: 20,
            },
        )
        .await
        .unwrap()
        .into_iter()
        .find(|fact| fact.fact_id == fact_id)
        .unwrap()
    };
    assert_eq!(
        review_at(Some(corrected_at)).await.value.0,
        json!("Release certified")
    );
    let current = review_at(None).await;
    assert_eq!(current.value.0, json!("Awaiting certification"));
    assert!(current.pinned && !current.corrected);
    let lowered = change(cleared.revision, MemoryReviewAction::Deprioritize).await;
    assert!(review_at(None).await.deprioritized);
    let restored = change(lowered.revision, MemoryReviewAction::RestorePriority).await;
    assert!(!review_at(None).await.deprioritized);
    let corrected = change(
        restored.revision,
        MemoryReviewAction::Correct {
            replacement: "Release certified".into(),
        },
    )
    .await;

    let receipt = controls::change(
        &pool,
        edit(
            Some(PARTITION),
            corrected.revision,
            Uuid::new_v4(),
            MemoryReviewAction::Forget,
        ),
    )
    .await
    .unwrap();
    assert!(receipt.revision > corrected.revision);
    let forgotten = memory_facts::search_relevant(
        &pool,
        &tenant,
        &source,
        &thread_id,
        PARTITION,
        &[],
        "certified",
        10,
    )
    .await
    .unwrap();
    assert!(forgotten.is_empty());
    let retained = memory_facts::search_relevant(
        &pool,
        &tenant,
        &source,
        &thread_id,
        PARTITION,
        &[],
        "Frankfurt",
        10,
    )
    .await
    .unwrap();
    assert!(retained.iter().any(|hit| hit.fact_id == independent_fact));
    let recent = crate::repositories::records::list_context_records_for_project(
        &pool,
        &tenant,
        &source,
        &thread_id,
        Some(PARTITION),
        None,
        20,
    )
    .await
    .unwrap();
    assert_eq!(recent.len(), 1);
    assert_eq!(recent[0].id, independent_record);
    let mixed_summary_withheld: bool =
        sqlx::query_scalar("SELECT engine_memory_output_withheld($1,$2,'thread_summary',$3)")
            .bind(&tenant)
            .bind(&source)
            .bind(&summary.id)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert!(mixed_summary_withheld);
    assert!(crate::repositories::records::get_record_by_id(
        &pool,
        &record_id,
        &tenant,
        &source,
        Some(&thread_id)
    )
    .await
    .unwrap()
    .is_some());
    let retained_corrections=sqlx::query_scalar::<_,i64>(
        "SELECT count(*) FROM engine_memory_user_actions WHERE tenant_id=$1 AND source_id=$2 AND correction_value IS NOT NULL",
    ).bind(&tenant).bind(&source).fetch_one(&pool).await.unwrap();
    assert_eq!(retained_corrections, 0);
    assert!(controls::verify_generation_inputs(&pool,&json!({
        "tenant_id":tenant,"source_id":source,"generation":{"input_manifest":{"inputs":[{"id":record_id}]}}
    })).await.is_err());
}

#[tokio::test]
async fn thread_summary_generation_commit_is_idempotent_and_persists_frozen_identity() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let thread_id = format!("thread-{suffix}");
    let subject = format!("agent:{suffix}");
    thread(&pool, &tenant, &source, &thread_id, &subject).await;
    let generation = claimed_generation(
        &pool,
        &tenant,
        &source,
        &thread_id,
        &subject,
        &suffix,
        ("thread_summary", PROFILE),
        None,
    )
    .await;

    let summary = crate::repositories::generation_output_commits::commit_thread_summary_generation(
        &pool,
        &generation,
        output(
            &generation,
            &thread_id,
            &subject,
            0,
            PROFILE,
            "first summary",
        ),
    )
    .await
    .expect("commit generated thread summary");
    let replay = crate::repositories::generation_output_commits::commit_thread_summary_generation(
        &pool,
        &generation,
        output(
            &generation,
            &thread_id,
            &subject,
            0,
            PROFILE,
            "ignored replay",
        ),
    )
    .await
    .expect("replay generated thread summary callback");
    assert_eq!(replay.id, summary.id);
    assert_eq!(replay.summary_text, "first summary");

    let stored = sqlx::query_as::<_, (String, String, String, String, bool, i64, i64)>(
        "SELECT generation_id,generation_reason,generation_profile,pipeline_revision, \
         recall_eligible,rollup_dispatch_version,subject_memory_source_dispatch_version \
         FROM engine_summaries WHERE tenant_id=$1 AND source_id=$2 AND id=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&summary.id)
    .fetch_one(&pool)
    .await
    .expect("load generated summary identity");
    assert_eq!(stored.0, generation.generation_id);
    assert_eq!(stored.1, "threshold");
    assert_eq!(stored.2, PROFILE);
    assert_eq!(stored.3, PIPELINE);
    assert!(stored.4);
    assert_eq!((stored.5, stored.6), (1, 1));
    let downstream = sqlx::query_as::<_, (String, sqlx::types::Json<serde_json::Value>)>(
        "SELECT event_kind,payload FROM engine_derived_event_outbox \
         WHERE tenant_id=$1 AND source_id=$2 AND generation_id=$3 ORDER BY event_kind",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&generation.generation_id)
    .fetch_all(&pool)
    .await
    .expect("load summary downstream events");
    assert_eq!(downstream.len(), 2);
    assert_eq!(downstream[0].0, "subject_memory_source_requested");
    assert_eq!(downstream[1].0, "thread_rollup_requested");
    assert!(downstream
        .iter()
        .all(|(_, payload)| payload.get("summary_text").is_none()));
    let claimed = crate::repositories::derived_events::claim_publish_batch_for_scope(
        &pool,
        "summary-output-publisher",
        300,
        10,
        Some(&tenant),
        Some(&source),
    )
    .await
    .expect("claim summary downstream events");
    assert_eq!(claimed.len(), 2);
    for event in claimed {
        assert!(
            crate::repositories::derived_events::mark_published(&pool, &event)
                .await
                .expect("publish summary downstream event")
        );
    }
    let count = sqlx::query_scalar::<_, i64>(
        "SELECT COUNT(*) FROM engine_summaries \
         WHERE tenant_id=$1 AND source_id=$2 AND generation_id=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&generation.generation_id)
    .fetch_one(&pool)
    .await
    .expect("count idempotent generated summary");
    assert_eq!(count, 1);
}

#[tokio::test]
async fn summary_generation_scope_constraint_rolls_back_wrong_thread_then_allows_retry() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let subject = format!("agent:{suffix}");
    let expected_thread = format!("thread-expected-{suffix}");
    let wrong_thread = format!("thread-wrong-{suffix}");
    thread(&pool, &tenant, &source, &expected_thread, &subject).await;
    thread(&pool, &tenant, &source, &wrong_thread, &subject).await;
    let generation = claimed_generation(
        &pool,
        &tenant,
        &source,
        &expected_thread,
        &subject,
        &suffix,
        ("thread_summary", PROFILE),
        None,
    )
    .await;

    let error = crate::repositories::generation_output_commits::commit_thread_summary_generation(
        &pool,
        &generation,
        output(
            &generation,
            &wrong_thread,
            &subject,
            0,
            PROFILE,
            "wrong thread",
        ),
    )
    .await
    .expect_err("database rejects summary output outside job thread");
    assert!(error.contains("output thread does not match job scope"));
    let output_count = sqlx::query_scalar::<_, i64>(
        "SELECT COUNT(*) FROM engine_summaries \
         WHERE tenant_id=$1 AND source_id=$2 AND generation_id=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&generation.generation_id)
    .fetch_one(&pool)
    .await
    .expect("count rolled back wrong-thread output");
    assert_eq!(output_count, 0);
    let current = crate::repositories::generation_commits::get_generation(
        &pool,
        &tenant,
        &source,
        &generation.generation_id,
    )
    .await
    .expect("load generation after scope rollback")
    .expect("generation remains after scope rollback");
    assert_eq!(current.status, "running");

    let summary = crate::repositories::generation_output_commits::commit_thread_summary_generation(
        &pool,
        &generation,
        output(
            &generation,
            &expected_thread,
            &subject,
            0,
            PROFILE,
            "correct thread",
        ),
    )
    .await
    .expect("retry summary commit after scope rollback");
    assert_eq!(summary.thread_id, expected_thread);
}

#[tokio::test]
async fn thread_rollup_generation_requires_rollup_kind_and_matching_frozen_config() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let thread_id = format!("thread-{suffix}");
    let subject = format!("agent:{suffix}");
    thread(&pool, &tenant, &source, &thread_id, &subject).await;
    let rollup_profile = "thread_rollup_v2";
    let generation = claimed_generation(
        &pool,
        &tenant,
        &source,
        &thread_id,
        &subject,
        &suffix,
        ("thread_rollup", rollup_profile),
        None,
    )
    .await;
    let config_error =
        crate::repositories::generation_output_commits::commit_thread_summary_generation(
            &pool,
            &generation,
            output(&generation, &thread_id, &subject, 1, PROFILE, "rollup"),
        )
        .await
        .expect_err("rollup callback cannot change frozen profile");
    assert!(config_error.contains("frozen generation"));
    let rollup = crate::repositories::generation_output_commits::commit_thread_summary_generation(
        &pool,
        &generation,
        output(
            &generation,
            &thread_id,
            &subject,
            1,
            rollup_profile,
            "rollup",
        ),
    )
    .await
    .expect("commit rollup generation");
    assert_eq!(rollup.level, 1);
}

#[tokio::test]
async fn thread_l0_noop_final_commit_covers_records_without_false_facts_or_downstream_work() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let thread_id = format!("thread-{suffix}");
    let subject = format!("agent:{suffix}");
    let record_id = format!("record-{suffix}");
    thread(&pool, &tenant, &source, &thread_id, &subject).await;
    crate::repositories::records::batch_sync_records(
        &test_config("unused".to_string()),
        &pool,
        &thread_id,
        &crate::models::BatchSyncRecordsRequest {
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            project_partition_key: PARTITION.to_string(),
            runtime_context_assertion: "repository-test".to_string(),
            records: vec![crate::models::UpsertRecordInput {
                id: record_id.clone(),
                external_record_id: None,
                role: "user".to_string(),
                record_type: "message".to_string(),
                content: "atomic source".to_string(),
                structured_payload: None,
                metadata: Some(json!({
                    "conversation_turn_id": format!("turn-{suffix}"),
                    "memory_project_id": "alpha"
                })),
                created_at: "2026-11-09T00:00:00Z".to_string(),
            }],
        },
    )
    .await
    .expect("ingest L0 source record");
    let pending = sqlx::query_as::<_, (i64, i64)>(
        "SELECT pending_record_count,pending_summary_tokens \
         FROM engine_thread_summary_partitions WHERE tenant_id=$1 AND source_id=$2 \
         AND thread_id=$3 AND project_partition_key=$4",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&thread_id)
    .bind(PARTITION)
    .fetch_one(&pool)
    .await
    .expect("load pending L0 partition");
    assert_eq!(pending.0, 1);
    let job = crate::repositories::control_plane::create_job_run(
        &pool,
        crate::models::CreateEngineJobRunRequest {
            job_type: "summary".to_string(),
            trigger_type: "database_worker".to_string(),
            tenant_id: Some(tenant.clone()),
            source_id: Some(source.clone()),
            thread_id: Some(thread_id.clone()),
            subject_id: Some(subject.clone()),
            thread_label: None,
            metadata: Some(json!({"phase":"running"})),
        },
    )
    .await
    .expect("create atomic L0 job");
    crate::repositories::thread_partitions::try_claim_summary(
        &pool, &tenant, &source, &thread_id, PARTITION, &job.id, 300,
    )
    .await
    .expect("claim v2 L0 partition")
    .expect("v2 L0 partition claim");
    assert_eq!(
        crate::repositories::records::claim_records_for_summary(
            &pool,
            &tenant,
            &source,
            &thread_id,
            std::slice::from_ref(&record_id),
            &job.id,
        )
        .await
        .expect("claim L0 source record"),
        1
    );

    let input_manifest = manifest(&record_id);
    let config_snapshot = config(PROFILE);
    let input_digest = format!("sha256:{}", "a".repeat(64));
    let prepared = crate::repositories::generation_commits::prepare_generation(
        &pool,
        PrepareGeneration {
            tenant_id: &tenant,
            source_id: &source,
            job_run_id: &job.id,
            generation_step_key: "thread-l0:project:alpha:0",
            generation_kind: "thread_summary",
            input_digest: &input_digest,
            input_manifest: &input_manifest,
            config_snapshot: &config_snapshot,
            project_partition_key: Some(PARTITION),
        },
    )
    .await
    .expect("prepare atomic L0 generation");
    let generation = crate::repositories::generation_commits::claim_generation(
        &pool,
        &tenant,
        &source,
        &prepared.generation_id,
        "atomic-L0-worker",
        300,
    )
    .await
    .expect("claim atomic L0 generation")
    .expect("atomic L0 generation claim");
    let mut summary_output = output(
        &generation,
        &thread_id,
        &subject,
        0,
        PROFILE,
        "atomic L0 summary",
    );
    summary_output.source_record_start_id = Some(record_id.clone());
    summary_output.source_record_end_id = Some(record_id.clone());
    summary_output.source_record_count = 1;
    summary_output.summary_type = "thread_noop";
    summary_output.summary_text = "No durable memory extracted from the covered source records.";
    summary_output.structured_payload = Box::leak(Box::new(json!({
        "schema_version": crate::models::structured_payload::MEMORY_PAYLOAD_SCHEMA,
        "scope": {
            "kind": "thread",
            "subject_id": subject,
            "project_partition_key": PARTITION
        },
        "current_goal": null,
        "completed": [],
        "decisions": [],
        "open_items": [],
        "blockers": [],
        "artifacts": [],
        "constraints": [],
        "stable_preferences": [],
        "uncertainties": []
    })));
    assert!(
        crate::repositories::thread_partitions::release_summary_claim(
            &pool, &tenant, &source, &thread_id, PARTITION, &job.id, 0, 0,
        )
        .await
        .expect("simulate summary lease cleanup before final commit")
    );
    sqlx::query(
        "UPDATE engine_thread_summary_partitions SET \
         pending_summary_tokens=GREATEST(pending_summary_tokens-1,0) \
         WHERE tenant_id=$1 AND source_id=$2 AND thread_id=$3 AND project_partition_key=$4",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&thread_id)
    .bind(PARTITION)
    .execute(&pool)
    .await
    .expect("simulate scheduling-token estimate drift before final commit");
    let summary =
        crate::repositories::generation_output_commits::commit_thread_summary_generation_final(
            &pool,
            &generation,
            summary_output,
            crate::repositories::generation_output_commits::ThreadL0GenerationFinalization {
                record_ids: std::slice::from_ref(&record_id),
                job_result: crate::models::FinishEngineJobRunRequest {
                    status: "done".to_string(),
                    input_count: 1,
                    output_count: 1,
                    processed_count: 1,
                    success_count: 1,
                    error_count: 0,
                    metadata: Some(json!({"summary_id":"committed"})),
                    error_message: None,
                },
            },
        )
        .await
        .expect("atomically commit L0 generation");

    let record_state = sqlx::query_as::<_, (String, Option<String>, Option<String>)>(
        "SELECT summary_status,summary_id,summary_job_run_id FROM engine_records \
         WHERE tenant_id=$1 AND source_id=$2 AND id=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&record_id)
    .fetch_one(&pool)
    .await
    .expect("load committed L0 source record");
    assert_eq!(record_state.0, "summarized");
    assert_eq!(record_state.1.as_deref(), Some(summary.id.as_str()));
    assert!(record_state.2.is_none());
    let partition_state = sqlx::query_as::<_, (i64, i64, String, Option<String>)>(
        "SELECT pending_record_count,pending_summary_tokens,summary_status,summary_job_run_id \
         FROM engine_thread_summary_partitions WHERE tenant_id=$1 AND source_id=$2 \
         AND thread_id=$3 AND project_partition_key=$4",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&thread_id)
    .bind(PARTITION)
    .fetch_one(&pool)
    .await
    .expect("load finalized L0 partition");
    assert_eq!(partition_state, (0, 0, "idle".to_string(), None));
    let job_state = sqlx::query_as::<_, (String, i64, i64)>(
        "SELECT status,(data->>'success_count')::bigint,(data->>'output_count')::bigint \
         FROM engine_job_runs WHERE id=$1",
    )
    .bind(&job.id)
    .fetch_one(&pool)
    .await
    .expect("load finalized L0 job");
    assert_eq!(job_state, ("done".to_string(), 1, 1));
    assert_eq!(summary.summary_type, "thread_noop");
    assert_eq!(summary.rollup_status, "done");
    assert_eq!(summary.subject_memory_summarized, 1);
    let coverage_count = sqlx::query_scalar::<_, i64>(
        "SELECT COUNT(*) FROM engine_summary_record_coverage \
         WHERE tenant_id=$1 AND source_id=$2 AND summary_id=$3 AND record_id=$4 AND status='active'",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&summary.id)
    .bind(&record_id)
    .fetch_one(&pool)
    .await
    .expect("count no-op coverage");
    assert_eq!(coverage_count, 1);
    let fact_count = sqlx::query_scalar::<_, i64>(
        "SELECT COUNT(*) FROM engine_memory_fact_projections \
         WHERE tenant_id=$1 AND source_id=$2 AND output_kind='thread_summary' AND output_id=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&summary.id)
    .fetch_one(&pool)
    .await
    .expect("count no-op memory facts");
    assert_eq!(fact_count, 0);
    let downstream_count = sqlx::query_scalar::<_, i64>(
        "SELECT COUNT(*) FROM engine_derived_event_outbox \
         WHERE tenant_id=$1 AND source_id=$2 AND generation_id=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&generation.generation_id)
    .fetch_one(&pool)
    .await
    .expect("count no-op downstream events");
    assert_eq!(downstream_count, 0);
}

#[tokio::test]
async fn covered_range_resummarization_atomically_swaps_active_coverage_without_pending_gap() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let thread_id = format!("thread-{suffix}");
    let subject = format!("agent:{suffix}");
    let record_id = format!("record-{suffix}");
    thread(&pool, &tenant, &source, &thread_id, &subject).await;
    crate::repositories::records::batch_sync_records(
        &test_config("unused".to_string()),
        &pool,
        &thread_id,
        &crate::models::BatchSyncRecordsRequest {
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            project_partition_key: PARTITION.to_string(),
            runtime_context_assertion: "repository-test".to_string(),
            records: vec![crate::models::UpsertRecordInput {
                id: record_id.clone(),
                external_record_id: None,
                role: "user".to_string(),
                record_type: "message".to_string(),
                content: "covered range source".to_string(),
                structured_payload: None,
                metadata: Some(json!({
                    "conversation_turn_id": format!("turn-{suffix}"),
                    "memory_project_id": "alpha"
                })),
                created_at: "2026-11-09T00:00:00Z".to_string(),
            }],
        },
    )
    .await
    .expect("ingest resummarization source");
    let first_job = crate::repositories::control_plane::create_job_run(
        &pool,
        crate::models::CreateEngineJobRunRequest {
            job_type: "summary".to_string(),
            trigger_type: "database_worker".to_string(),
            tenant_id: Some(tenant.clone()),
            source_id: Some(source.clone()),
            thread_id: Some(thread_id.clone()),
            subject_id: Some(subject.clone()),
            thread_label: None,
            metadata: Some(json!({"phase":"running"})),
        },
    )
    .await
    .expect("create initial summary job");
    crate::repositories::thread_partitions::try_claim_summary(
        &pool,
        &tenant,
        &source,
        &thread_id,
        PARTITION,
        &first_job.id,
        300,
    )
    .await
    .expect("claim initial summary partition")
    .expect("initial summary partition claim");
    crate::repositories::records::claim_records_for_summary(
        &pool,
        &tenant,
        &source,
        &thread_id,
        std::slice::from_ref(&record_id),
        &first_job.id,
    )
    .await
    .expect("claim initial covered record");
    let frozen_manifest = manifest(&record_id);
    let frozen_config = config(PROFILE);
    let digest = format!("sha256:{}", "a".repeat(64));
    let first_prepared = crate::repositories::generation_commits::prepare_generation(
        &pool,
        PrepareGeneration {
            tenant_id: &tenant,
            source_id: &source,
            job_run_id: &first_job.id,
            generation_step_key: "thread-l0:project:alpha:0",
            generation_kind: "thread_summary",
            input_digest: &digest,
            input_manifest: &frozen_manifest,
            config_snapshot: &frozen_config,
            project_partition_key: Some(PARTITION),
        },
    )
    .await
    .expect("prepare initial summary generation");
    let first_generation = crate::repositories::generation_commits::claim_generation(
        &pool,
        &tenant,
        &source,
        &first_prepared.generation_id,
        "initial-summary-worker",
        300,
    )
    .await
    .expect("claim initial generation")
    .expect("initial generation lease");
    let mut first_output = output(
        &first_generation,
        &thread_id,
        &subject,
        0,
        PROFILE,
        "initial summary",
    );
    first_output.source_record_start_id = Some(record_id.clone());
    first_output.source_record_end_id = Some(record_id.clone());
    first_output.source_record_count = 1;
    let first =
        crate::repositories::generation_output_commits::commit_thread_summary_generation_final(
            &pool,
            &first_generation,
            first_output,
            crate::repositories::generation_output_commits::ThreadL0GenerationFinalization {
                record_ids: std::slice::from_ref(&record_id),
                job_result: crate::models::FinishEngineJobRunRequest {
                    status: "done".to_string(),
                    input_count: 1,
                    output_count: 1,
                    processed_count: 1,
                    success_count: 1,
                    error_count: 0,
                    metadata: Some(json!({"phase":"committed"})),
                    error_message: None,
                },
            },
        )
        .await
        .expect("commit initial covered summary");

    let replacement_job = crate::repositories::control_plane::create_job_run(
        &pool,
        crate::models::CreateEngineJobRunRequest {
            job_type: "summary".to_string(),
            trigger_type: "covered_range_resummarize".to_string(),
            tenant_id: Some(tenant.clone()),
            source_id: Some(source.clone()),
            thread_id: Some(thread_id.clone()),
            subject_id: Some(subject.clone()),
            thread_label: None,
            metadata: Some(json!({"previous_summary_id":first.id})),
        },
    )
    .await
    .expect("create resummarization job");
    sqlx::query(
        "INSERT INTO engine_covered_range_resummarization_claims(tenant_id,source_id,summary_id, \
         job_run_id,status,lease_token,lease_expires_at,reason) \
         VALUES($1,$2,$3,$4,'running',$5,now()+interval '5 minutes','correct stale summary')",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&first.id)
    .bind(&replacement_job.id)
    .bind(format!("resum-lease-{suffix}"))
    .execute(&pool)
    .await
    .expect("claim covered range for resummarization");
    let replacement_prepared = crate::repositories::generation_commits::prepare_generation(
        &pool,
        PrepareGeneration {
            tenant_id: &tenant,
            source_id: &source,
            job_run_id: &replacement_job.id,
            generation_step_key: "thread-resummarize:project:alpha:0",
            generation_kind: "thread_summary",
            input_digest: &digest,
            input_manifest: &frozen_manifest,
            config_snapshot: &frozen_config,
            project_partition_key: Some(PARTITION),
        },
    )
    .await
    .expect("prepare resummarization generation");
    let replacement_generation = crate::repositories::generation_commits::claim_generation(
        &pool,
        &tenant,
        &source,
        &replacement_prepared.generation_id,
        "resummarization-worker",
        300,
    )
    .await
    .expect("claim resummarization generation")
    .expect("resummarization generation lease");
    let mut replacement_output = output(
        &replacement_generation,
        &thread_id,
        &subject,
        0,
        PROFILE,
        "corrected summary",
    );
    replacement_output.source_record_start_id = Some(record_id.clone());
    replacement_output.source_record_end_id = Some(record_id.clone());
    replacement_output.source_record_count = 1;
    replacement_output.generation_reason = "resummarize";
    let replacement = crate::repositories::generation_output_commits::commit_thread_summary_resummarization_final(
        &pool,
        &replacement_generation,
        replacement_output,
        crate::repositories::generation_output_commits::ThreadL0ResummarizationFinalization {
            previous_summary_id: &first.id,
            record_ids: std::slice::from_ref(&record_id),
            job_result: crate::models::FinishEngineJobRunRequest {
                status: "done".to_string(), input_count: 1, output_count: 1,
                processed_count: 1, success_count: 1, error_count: 0,
                metadata: Some(json!({"phase":"resummarized"})), error_message: None,
            },
        },
    )
    .await
    .expect("atomically replace covered range");

    let active: (i64, String) = sqlx::query_as(
        "SELECT COUNT(*),MIN(summary_id) FROM engine_summary_record_coverage \
         WHERE tenant_id=$1 AND source_id=$2 AND record_id=$3 AND status='active'",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&record_id)
    .fetch_one(&pool)
    .await
    .expect("load replacement active coverage");
    assert_eq!(active, (1, replacement.id.clone()));
    let prior: (String, bool, String) = sqlx::query_as(
        "SELECT status,recall_eligible,retired_reason FROM engine_summaries \
         WHERE tenant_id=$1 AND source_id=$2 AND id=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&first.id)
    .fetch_one(&pool)
    .await
    .expect("load superseded summary");
    assert_eq!(
        prior,
        (
            "superseded".to_string(),
            false,
            "covered_range_resummarized".to_string()
        )
    );
    let record_summary: String = sqlx::query_scalar(
        "SELECT summary_id FROM engine_records WHERE tenant_id=$1 AND source_id=$2 AND id=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&record_id)
    .fetch_one(&pool)
    .await
    .expect("load resummarized source record");
    assert_eq!(record_summary, replacement.id);
}

#[tokio::test]
async fn thread_rollup_final_commit_atomically_marks_sources_releases_claim_and_finishes_job() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let thread_id = format!("thread-{suffix}");
    let subject = format!("agent:{suffix}");
    thread(&pool, &tenant, &source, &thread_id, &subject).await;

    let source_generation = claimed_generation(
        &pool,
        &tenant,
        &source,
        &thread_id,
        &subject,
        &format!("source-{suffix}"),
        ("thread_summary", PROFILE),
        None,
    )
    .await;
    let mut source_output = output(
        &source_generation,
        &thread_id,
        &subject,
        0,
        PROFILE,
        "rollup source",
    );
    source_output.source_record_count = 1;
    let source_summary =
        crate::repositories::generation_output_commits::commit_thread_summary_generation(
            &pool,
            &source_generation,
            source_output,
        )
        .await
        .expect("commit rollup source summary");

    let mut tx = pool.begin().await.expect("begin rollup partition setup");
    crate::repositories::thread_partitions::lock_or_create(
        &mut tx, &tenant, &source, &thread_id, PARTITION,
    )
    .await
    .expect("create rollup partition");
    tx.commit().await.expect("commit rollup partition setup");
    let job = crate::repositories::control_plane::create_job_run(
        &pool,
        crate::models::CreateEngineJobRunRequest {
            job_type: "rollup".to_string(),
            trigger_type: "database_worker".to_string(),
            tenant_id: Some(tenant.clone()),
            source_id: Some(source.clone()),
            thread_id: Some(thread_id.clone()),
            subject_id: Some(subject.clone()),
            thread_label: None,
            metadata: Some(json!({"phase":"running"})),
        },
    )
    .await
    .expect("create atomic rollup job");
    crate::repositories::thread_partitions::try_claim_rollup(
        &pool, &tenant, &source, &thread_id, PARTITION, &job.id, 300,
    )
    .await
    .expect("claim v2 rollup partition")
    .expect("v2 rollup partition claim");

    let input_manifest = json!({
        "schema_version": "memory_generation_input_v1",
        "digest_algorithm": "sha256",
        "canonicalizer_revision": "canonical-json-v1",
        "inputs": [{
            "kind": "summary",
            "id": source_summary.id,
            "ordinal": 0,
            "project_partition_key": PARTITION,
            "digest": format!("sha256:{}", "b".repeat(64))
        }]
    });
    let rollup_profile = "thread_rollup_v2";
    let config_snapshot = config(rollup_profile);
    let input_digest = format!("sha256:{}", "a".repeat(64));
    let prepared = crate::repositories::generation_commits::prepare_generation(
        &pool,
        PrepareGeneration {
            tenant_id: &tenant,
            source_id: &source,
            job_run_id: &job.id,
            generation_step_key: "thread-rollup:project:alpha:1",
            generation_kind: "thread_rollup",
            input_digest: &input_digest,
            input_manifest: &input_manifest,
            config_snapshot: &config_snapshot,
            project_partition_key: Some(PARTITION),
        },
    )
    .await
    .expect("prepare atomic rollup generation");
    let generation = crate::repositories::generation_commits::claim_generation(
        &pool,
        &tenant,
        &source,
        &prepared.generation_id,
        "atomic-rollup-worker",
        300,
    )
    .await
    .expect("claim atomic rollup generation")
    .expect("atomic rollup generation claim");
    let mut rollup_output = output(
        &generation,
        &thread_id,
        &subject,
        1,
        rollup_profile,
        "atomic rollup",
    );
    rollup_output.source_record_start_id = Some(source_summary.id.clone());
    rollup_output.source_record_end_id = Some(source_summary.id.clone());
    rollup_output.source_record_count = 1;
    assert!(
        crate::repositories::thread_partitions::release_rollup_claim(
            &pool, &tenant, &source, &thread_id, PARTITION, &job.id,
        )
        .await
        .expect("simulate rollup lease cleanup before final commit")
    );
    let rollup =
        crate::repositories::generation_output_commits::commit_thread_rollup_generation_final(
            &pool,
            &generation,
            rollup_output,
            crate::repositories::generation_output_commits::ThreadRollupGenerationFinalization {
                summary_ids: std::slice::from_ref(&source_summary.id),
                job_result: crate::models::FinishEngineJobRunRequest {
                    status: "done".to_string(),
                    input_count: 1,
                    output_count: 1,
                    processed_count: 1,
                    success_count: 1,
                    error_count: 0,
                    metadata: Some(json!({"phase":"committed"})),
                    error_message: None,
                },
            },
        )
        .await
        .expect("atomically commit rollup generation");

    let source_state = sqlx::query_as::<_, (String, Option<String>, bool)>(
        "SELECT rollup_status,data->>'rollup_summary_id',rollup_dispatch_pending \
         FROM engine_summaries WHERE tenant_id=$1 AND source_id=$2 AND id=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&source_summary.id)
    .fetch_one(&pool)
    .await
    .expect("load finalized rollup source");
    assert_eq!(source_state.0, "done");
    assert_eq!(source_state.1.as_deref(), Some(rollup.id.as_str()));
    assert!(!source_state.2);
    let partition_state = sqlx::query_as::<_, (String, Option<String>)>(
        "SELECT rollup_status,rollup_job_run_id FROM engine_thread_summary_partitions \
         WHERE tenant_id=$1 AND source_id=$2 AND thread_id=$3 AND project_partition_key=$4",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&thread_id)
    .bind(PARTITION)
    .fetch_one(&pool)
    .await
    .expect("load finalized rollup partition");
    assert_eq!(partition_state, ("pending".to_string(), None));
    let job_status =
        sqlx::query_scalar::<_, String>("SELECT status FROM engine_job_runs WHERE id=$1")
            .bind(&job.id)
            .fetch_one(&pool)
            .await
            .expect("load finalized rollup job");
    assert_eq!(job_status, "done");

    let delta_id = format!("summary-delta-{suffix}");
    let delta = crate::repositories::summaries::insert_test_summary(
        &pool,
        Some(delta_id.as_str()),
        &tenant,
        &source,
        &thread_id,
        &subject,
        "thread_incremental",
        0,
        None,
        "unrolled delta",
        None,
        None,
        1,
        Some(json!({"generation_profile": PROFILE})),
        Some(PARTITION),
    )
    .await
    .expect("insert post-rollup delta");
    let frontier = crate::repositories::summaries::list_latest_thread_summary_frontier(
        &pool,
        &tenant,
        &source,
        &thread_id,
        "thread_incremental",
        100,
    )
    .await
    .expect("load canonical summary frontier");
    assert_eq!(
        frontier
            .iter()
            .map(|summary| summary.id.as_str())
            .collect::<Vec<_>>(),
        vec![rollup.id.as_str(), delta.id.as_str()]
    );
    assert!(!frontier
        .iter()
        .any(|summary| summary.id == source_summary.id));
}

#[tokio::test]
async fn agent_experience_requires_independent_eligible_observations() {
    use super::subject_memory_generation_contracts::{
        claimed_final_generation, successful_job_result,
    };
    use crate::models::structured_payload::{self, GeneratedPayloadScope};
    use crate::repositories::generation_output_commits::{
        commit_subject_memory_generation_final, commit_thread_summary_generation,
        SubjectMemoryGenerationFinalization, SubjectMemoryGenerationOutput,
        SubjectMemoryGenerationSources,
    };
    use crate::repositories::{memory_dream, memory_facts, subject_memory_scopes};

    let Some(pool) = pool().await else { return };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("experience-{suffix}");
    let source = "contract";
    let agent = format!("agent:{suffix}");
    let preference = "Publish the reproducible check before reporting a fix";
    let mut summary_ids = Vec::new();
    let observations = [
        ("thread-a", PARTITION, "event-a"),
        ("thread-replay", PARTITION, "event-a"),
        ("thread-b", "project:beta", "event-b"),
    ];
    for (ordinal, (thread_id, partition, event)) in observations.into_iter().enumerate() {
        let label = format!("{suffix}-{ordinal}");
        let record = format!("record-{label}");
        thread(&pool, &tenant, source, thread_id, &agent).await;
        let mut tx = pool.begin().await.unwrap();
        sqlx::query(
            "INSERT INTO engine_records(tenant_id,source_id,id,thread_id,role,record_type,summary_status, \
                created_at,data,project_partition_key) VALUES($1,$2,$3,$4,'user','message','pending',now(),$5,$6)",
        )
        .bind(&tenant).bind(source).bind(&record).bind(thread_id)
        .bind(sqlx::types::Json(json!({"content":preference,"metadata":{"conversation_turn_id":event}})))
        .bind(partition).execute(&mut *tx).await.unwrap();
        tx.commit().await.unwrap();
        let mut input = manifest(&record);
        input["inputs"][0]["project_partition_key"] = json!(partition);
        let generation = claimed_generation(
            &pool,
            &tenant,
            source,
            thread_id,
            &agent,
            &label,
            ("thread_summary", PROFILE),
            Some((partition, input)),
        )
        .await;
        let mut payload = structured_payload::build_generated_payload(
            &generation.generation_id,
            GeneratedPayloadScope {
                kind: "thread",
                subject_id: &agent,
                project_partition_key: Some(partition),
            },
            preference,
            std::slice::from_ref(&record),
            None,
        )
        .unwrap();
        payload["open_items"][0]["confidence"] = json!("explicit_user");
        let mut summary_output = output(&generation, thread_id, &agent, 0, PROFILE, preference);
        summary_output.project_partition_key = partition;
        summary_output.structured_payload = &payload;
        let summary = commit_thread_summary_generation(&pool, &generation, summary_output)
            .await
            .unwrap();
        sqlx::query(
            "INSERT INTO engine_summary_record_coverage(id,tenant_id,source_id,thread_id,project_partition_key, \
                summary_id,record_id,ordinal,source_ref,coverage_kind,status,generation_id) \
             VALUES($1,$2,$3,$4,$5,$6,$1,0,$1,'full','active',$7)",
        )
        .bind(&record).bind(&tenant).bind(source).bind(thread_id).bind(partition)
        .bind(&summary.id).bind(&generation.generation_id).execute(&pool).await.unwrap();
        summary_ids.push(summary.id);
    }

    let profile = subject_memory_scopes::AGENT_STABLE_MEMORY_PROFILE;
    let generation = claimed_final_generation(
        &pool,
        &tenant,
        source,
        &agent,
        "agent_memory",
        profile,
        "summary",
        &summary_ids,
        None,
        &suffix,
    )
    .await;
    let mut agent_payload = structured_payload::build_generated_payload(
        &generation.generation_id,
        GeneratedPayloadScope {
            kind: "agent",
            subject_id: &agent,
            project_partition_key: None,
        },
        preference,
        &summary_ids,
        None,
    )
    .unwrap();
    agent_payload["open_items"] = json!([]);
    let stable_key = "collaboration.verified_reporting";
    let stable_value = json!(preference);
    for (key, refs) in [
        (stable_key, summary_ids.as_slice()),
        ("collaboration.replay_only", &summary_ids[..2]),
    ] {
        let id = structured_payload::deterministic_fact_id(
            &generation.generation_id,
            "stable_preferences",
            key,
            &stable_value,
            refs,
        )
        .unwrap();
        agent_payload["stable_preferences"]
            .as_array_mut()
            .unwrap()
            .push(json!({
                "fact_id":id,"fact_key":key,"value":stable_value,"source_refs":refs,
                "confidence":"explicit_user","status":"active","supersedes":[],"observed_at":null
            }));
    }
    let subject_memory: UpsertSubjectMemoryRequest = serde_json::from_value(json!({
        "tenant_id":tenant,"source_id":source,"memory_type":"agent_memory","text":preference,
        "level":0,"metadata":{"relation_subject_id":agent,"generation_profile":profile}
    }))
    .unwrap();
    commit_subject_memory_generation_final(
        &pool,
        &generation,
        SubjectMemoryGenerationOutput {
            subject_id: &agent,
            memory_key: "experience",
            request: subject_memory,
            source_digest: None,
            rollup_status: "pending",
            generation_profile: profile,
            project_partition_key: None,
            payload_schema: structured_payload::MEMORY_PAYLOAD_SCHEMA,
            structured_payload: &agent_payload,
            pipeline_revision: PIPELINE,
        },
        SubjectMemoryGenerationFinalization {
            sources: SubjectMemoryGenerationSources::Summaries {
                summary_ids: &summary_ids,
                scope_key: None,
            },
            scope_claim: None,
            job_result: successful_job_result(summary_ids.len()),
        },
    )
    .await
    .unwrap();

    let agent_keys = vec![agent.clone()];
    let frontier = || memory_facts::list_dream_frontier(&pool, &tenant, source, &agent_keys);
    assert!(frontier().await.unwrap().is_empty());
    sqlx::query("UPDATE engine_memory_dream_scopes SET ready_at='-infinity' WHERE tenant_id=$1 AND scope_kind='agent'")
        .bind(&tenant).execute(&pool).await.unwrap();
    memory_dream::reconcile(&pool).await.unwrap();
    let promoted = frontier().await.unwrap();
    assert_eq!(promoted.len(), 1);
    assert_eq!(promoted[0].fact_key, stable_key);

    let search = async |agents: &[String]| {
        memory_facts::search_relevant(
            &pool,
            &tenant,
            source,
            "thread-a",
            PARTITION,
            agents,
            "reproducible check",
            20,
        )
        .await
        .unwrap()
    };
    let matching = search(&agent_keys).await;
    assert_eq!(
        matching
            .iter()
            .filter(|fact| fact.scope_kind == "agent")
            .map(|fact| fact.fact_key.as_str())
            .collect::<Vec<_>>(),
        [stable_key],
    );
    assert!(search(&[])
        .await
        .iter()
        .all(|fact| fact.scope_kind != "agent"));

    sqlx::query("UPDATE engine_records SET recall_eligible=false WHERE tenant_id=$1 AND source_id=$2 AND thread_id='thread-b'")
        .bind(&tenant).bind(source).execute(&pool).await.unwrap();
    assert!(frontier().await.unwrap().is_empty());
}
