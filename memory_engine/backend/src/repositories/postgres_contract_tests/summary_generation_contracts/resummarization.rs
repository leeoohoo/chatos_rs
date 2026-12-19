// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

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
                dispatch_version: None,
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
