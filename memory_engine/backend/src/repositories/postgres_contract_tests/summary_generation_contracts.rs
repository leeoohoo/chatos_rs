// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use crate::repositories::generation_commits::{GenerationCommit, PrepareGeneration};
use crate::repositories::generation_output_commits::ThreadSummaryGenerationOutput;

mod controls;
mod empty_summaries;
mod resummarization;
mod rollups;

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
