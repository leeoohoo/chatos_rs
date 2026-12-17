// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn subject_memory_l0_final_commit_is_atomic_and_idempotent() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let subject = PARTITION.to_string();
    let scope_key = format!("identity:{subject}");
    let summary = source_summary(&pool, &tenant, &source, &subject, &suffix).await;
    let source_ids = vec![summary.id.clone()];
    let generation = claimed_final_generation(
        &pool,
        &tenant,
        &source,
        &subject,
        "project_memory",
        PROFILE,
        "summary",
        &source_ids,
        Some(PARTITION),
        &suffix,
    )
    .await;
    crate::repositories::subject_memory_scopes::upsert_subject_memory_scope(
        &pool,
        &scope_key,
        crate::models::UpsertSubjectMemoryScopeRequest {
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            subject_id: subject.clone(),
            memory_type: "project_summary".to_string(),
            source_thread_label: subject.clone(),
            relation_subject_id: Some(subject.clone()),
            source_summary_type: Some("thread_incremental".to_string()),
            prompt_title: None,
            memory_metadata: None,
            status: Some("active".to_string()),
        },
    )
    .await
    .expect("create subject scope");
    assert!(
        crate::repositories::subject_memory_scopes::try_acquire_subject_memory_scope_slot(
            &pool,
            &tenant,
            &source,
            &scope_key,
            &generation.job_run_id,
            300,
        )
        .await
        .expect("claim subject scope")
    );
    crate::repositories::subject_memory_scopes::release_subject_memory_scope_slot(
        &pool,
        &tenant,
        &source,
        &scope_key,
        &generation.job_run_id,
    )
    .await
    .expect("simulate subject scope cleanup before final commit");

    let finalize = || {
        crate::repositories::generation_output_commits::commit_subject_memory_generation_final(
            &pool,
            &generation,
            final_output(
                &generation,
                &tenant,
                &source,
                &subject,
                "project:l0:atomic",
                "project_summary",
                0,
                PROFILE,
            ),
            crate::repositories::generation_output_commits::SubjectMemoryGenerationFinalization {
                sources: crate::repositories::generation_output_commits::SubjectMemoryGenerationSources::Summaries {
                    summary_ids: &source_ids,
                    scope_key: Some(&scope_key),
                },
                scope_claim: Some(crate::repositories::generation_output_commits::SubjectMemoryScopeClaim {
                    scope_key: &scope_key,
                    lock_owner: &generation.job_run_id,
                }),
                job_result: successful_job_result(1),
            },
        )
    };
    let memory = finalize()
        .await
        .expect("atomically finalize subject memory L0");
    let replay = finalize().await.expect("replay subject memory L0 callback");
    assert_eq!(replay.id, memory.id);

    let state = sqlx::query_as::<_, (i64, Vec<String>, String, String, i64, i64)>(
        "SELECT s.subject_memory_summarized,s.subject_memory_scope_keys,j.status,sc.subject_memory_status, \
         (SELECT COUNT(*) FROM engine_subject_memories m WHERE m.tenant_id=$1 AND m.source_id=$2 AND m.generation_id=$5), \
         (SELECT COUNT(*) FROM engine_derived_event_outbox e WHERE e.tenant_id=$1 AND e.source_id=$2 AND e.generation_id=$5) \
         FROM engine_summaries s JOIN engine_job_runs j ON j.id=$3 \
         JOIN engine_subject_memory_scopes sc ON sc.tenant_id=$1 AND sc.source_id=$2 AND sc.scope_key=$4 \
         WHERE s.tenant_id=$1 AND s.source_id=$2 AND s.id=$6",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&generation.job_run_id)
    .bind(&scope_key)
    .bind(&generation.generation_id)
    .bind(&summary.id)
    .fetch_one(&pool)
    .await
    .expect("load atomic subject L0 state");
    assert_eq!(state.0, 1);
    assert_eq!(state.1, vec![scope_key]);
    assert_eq!(state.2, "done");
    assert_eq!(state.3, "idle");
    assert_eq!(state.4, 1);
    assert_eq!(state.5, 1);
}

#[tokio::test]
async fn subject_memory_scope_reenters_after_release_and_fences_an_active_owner() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let subject = format!("project:{suffix}");
    let scope_key = format!("identity:{subject}");
    crate::repositories::subject_memory_scopes::upsert_subject_memory_scope(
        &pool,
        &scope_key,
        crate::models::UpsertSubjectMemoryScopeRequest {
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            subject_id: subject.clone(),
            memory_type: "project_summary".to_string(),
            source_thread_label: subject.clone(),
            relation_subject_id: Some(subject),
            source_summary_type: Some("thread_incremental".to_string()),
            prompt_title: None,
            memory_metadata: None,
            status: Some("active".to_string()),
        },
    )
    .await
    .expect("create restart-safe subject scope");
    let parent = crate::repositories::control_plane::create_job_run(
        &pool,
        crate::models::CreateEngineJobRunRequest {
            job_type: "subject_memory".to_string(),
            trigger_type: "restart-contract".to_string(),
            tenant_id: Some(tenant.clone()),
            source_id: Some(source.clone()),
            thread_id: None,
            subject_id: None,
            thread_label: None,
            metadata: None,
        },
    )
    .await
    .expect("create durable subject parent");
    assert!(
        crate::repositories::subject_memory_scopes::try_acquire_subject_memory_scope_slot(
            &pool, &tenant, &source, &scope_key, &parent.id, 300,
        )
        .await
        .expect("claim original subject scope")
    );
    sqlx::query(
        "UPDATE engine_subject_memory_scopes SET lock_expires_at=now()-interval '1 second' \
         WHERE tenant_id=$1 AND source_id=$2 AND scope_key=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&scope_key)
    .execute(&pool)
    .await
    .expect("expire original subject scope");
    assert!(
        !crate::repositories::subject_memory_scopes::try_acquire_subject_memory_scope_slot(
            &pool,
            &tenant,
            &source,
            &scope_key,
            "subject-other",
            300,
        )
        .await
        .expect("reject subject takeover from a running parent")
    );
    crate::repositories::subject_memory_scopes::release_subject_memory_scope_slot(
        &pool, &tenant, &source, &scope_key, &parent.id,
    )
    .await
    .expect("release original subject scope");
    assert!(
        crate::repositories::subject_memory_scopes::refresh_subject_memory_scope_slot(
            &pool, &tenant, &source, &scope_key, &parent.id, 300,
        )
        .await
        .expect("reenter released subject scope")
    );
    assert!(
        !crate::repositories::subject_memory_scopes::refresh_subject_memory_scope_slot(
            &pool,
            &tenant,
            &source,
            &scope_key,
            "subject-other",
            300,
        )
        .await
        .expect("fence different subject scope owner")
    );
}

#[tokio::test]
async fn subject_memory_rollup_final_commit_updates_sources_and_job_atomically() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let subject = format!("project:{suffix}");
    let source_memory = crate::repositories::subject_memories::insert_test_subject_memory(
        &pool,
        &subject,
        "project:l0:source",
        {
            let mut request = memory_request(&tenant, &source, None, "source memory");
            request.memory_type = "project_summary".to_string();
            request.rollup_status = Some("pending".to_string());
            request
        },
    )
    .await
    .expect("create rollup source memory");
    sqlx::query(
        "UPDATE engine_subject_memories SET project_partition_key=$4 \
         WHERE tenant_id=$1 AND source_id=$2 AND id=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&source_memory.id)
    .bind(PARTITION)
    .execute(&pool)
    .await
    .expect("set source memory partition");
    let source_ids = vec![source_memory.id.clone()];
    let profile = "subject_memory_rollup_v2";
    let generation = claimed_final_generation(
        &pool,
        &tenant,
        &source,
        &subject,
        "subject_memory_rollup",
        profile,
        "subject_memory",
        &source_ids,
        Some(PARTITION),
        &suffix,
    )
    .await;
    let output_key = "project:l1:atomic";
    let output =
        crate::repositories::generation_output_commits::commit_subject_memory_generation_final(
            &pool,
            &generation,
            final_output(
                &generation,
                &tenant,
                &source,
                &subject,
                output_key,
                "project_summary",
                1,
                profile,
            ),
            crate::repositories::generation_output_commits::SubjectMemoryGenerationFinalization {
                sources: crate::repositories::generation_output_commits::SubjectMemoryGenerationSources::SubjectMemories {
                    memory_ids: &source_ids,
                },
                scope_claim: None,
                job_result: successful_job_result(1),
            },
        )
        .await
        .expect("atomically finalize subject memory rollup");
    let state = sqlx::query_as::<_, (String, Option<String>, String, String)>(
        "SELECT source.rollup_status,source.data->>'rollup_memory_key',job.status,registry.status \
         FROM engine_subject_memories source JOIN engine_job_runs job ON job.id=$4 \
         JOIN engine_generation_commits registry ON registry.tenant_id=$1 AND registry.source_id=$2 \
          AND registry.generation_id=$5 WHERE source.tenant_id=$1 AND source.source_id=$2 AND source.id=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&source_memory.id)
    .bind(&generation.job_run_id)
    .bind(&generation.generation_id)
    .fetch_one(&pool)
    .await
    .expect("load atomic rollup state");
    assert_eq!(state.0, "done");
    assert_eq!(state.1.as_deref(), Some(output_key));
    assert_eq!(state.2, "done");
    assert_eq!(state.3, "committed");
    assert_eq!(output.level, 1);
}
