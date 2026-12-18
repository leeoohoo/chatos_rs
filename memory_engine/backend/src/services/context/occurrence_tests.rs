// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::json;
use uuid::Uuid;

use crate::repositories::postgres_contract_tests::{
    pool,
    summary_generation_contracts::{
        claimed_generation, output, thread, PARTITION, PIPELINE, PROFILE,
    },
};

#[tokio::test]
async fn identical_results_in_one_summary_keep_independent_time_and_controls() {
    use crate::models::structured_payload::{self, occurrence_fact_id, MemoryPayloadContract};
    use crate::repositories::generation_output_commits::{
        commit_subject_memory_generation_final, SubjectMemoryGenerationFinalization,
        SubjectMemoryGenerationOutput, SubjectMemoryGenerationSources,
    };
    use crate::repositories::memory_dream_history::{timeline, TimelineScope};
    use crate::repositories::memory_user_controls as controls;
    use crate::repositories::postgres_contract_tests::subject_memory_generation_contracts::{
        claimed_final_generation, successful_job_result,
    };
    use memory_engine_sdk::MemoryReviewAction;

    let Some(pool) = pool().await else { return };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let thread_id = format!("thread-{suffix}");
    let subject = format!("agent:{suffix}");
    let record_id = format!("tool-result-first-{suffix}");
    let independent_record = format!("tool-result-second-{suffix}");
    let body = "Acceptance suite passed 91 checks";
    let key = "acceptance_suite.result";
    let moments = ["2026-12-09T12:00:00Z", "2026-12-09T13:00:00Z"];
    let refs = vec![record_id.clone(), independent_record.clone()];
    thread(&pool, &tenant, &source, &thread_id, &subject).await;
    let mut tx = pool.begin().await.unwrap();
    for (id, at) in refs.iter().zip(moments) {
        crate::repositories::records::upsert_record_row(&mut tx,&crate::models::EngineRecord {
            id:id.clone(),tenant_id:tenant.clone(),source_id:source.clone(),thread_id:thread_id.clone(),
            external_record_id:None,role:"tool".into(),record_type:"tool_result".into(),content:body.into(),structured_payload:None,
            metadata:Some(json!({"memory_project_id":PARTITION,"tool_call_id":"acceptance-check","toolName":"run_acceptance"})),
            summary_status:"pending".into(),summary_id:None,summarized_at:None,created_at:at.into(),
        }).await.unwrap();
        sqlx::query("UPDATE engine_records SET project_partition_key=$4 WHERE tenant_id=$1 AND source_id=$2 AND id=$3")
            .bind(&tenant).bind(&source).bind(id).bind(PARTITION).execute(&mut *tx).await.unwrap();
    }
    tx.commit().await.unwrap();
    let (inputs, _) = crate::services::generation_identity::input_manifest(
        refs.iter().map(|id| json!({"id":id})).collect(),
    )
    .unwrap();
    let generation = claimed_generation(
        &pool,
        &tenant,
        &source,
        &thread_id,
        &subject,
        &Uuid::new_v4().to_string(),
        ("thread_summary", PROFILE),
        Some((PARTITION, inputs)),
    )
    .await;
    let mut output = output(&generation, &thread_id, &subject, 0, PROFILE, body);
    let mut payload = output.structured_payload.clone();
    payload["open_items"] = json!([]);
    payload["completed"] =
        json!(moments.iter().zip(&refs).map(|(at, reference)| json!({
        "fact_id":"model-local","fact_key":key,"value":body,"status":"active","supersedes":[],
        "source_refs":[reference],"observed_at":at,"confidence":"tool_evidence"
    })).collect::<Vec<_>>());
    let contract = MemoryPayloadContract {
        generation_id: generation.generation_id.clone(),
        scope_kind: "thread".into(),
        subject_id: subject.clone(),
        project_partition_key: Some(PARTITION.into()),
        source_refs: refs.clone(),
        supersession_candidates: vec![],
        allow_empty_facts: false,
        omit_current_goal: false,
    };
    let payload = contract
        .finalize_model_output(&payload.to_string())
        .unwrap();
    let facts = payload["completed"].as_array().unwrap();
    let first = facts[0]["fact_id"].as_str().unwrap();
    let second = facts[1]["fact_id"].as_str().unwrap();
    assert_ne!(first, second);
    assert_ne!(
        occurrence_fact_id(
            &generation.generation_id,
            "completed",
            key,
            &json!(body),
            &refs,
            &[],
            Some(moments[0].parse().unwrap())
        )
        .unwrap(),
        occurrence_fact_id(
            &generation.generation_id,
            "completed",
            key,
            &json!(body),
            &refs,
            &[],
            Some(moments[1].parse().unwrap())
        )
        .unwrap(),
    );
    output.structured_payload = &payload;
    let summary = crate::repositories::generation_output_commits::commit_thread_summary_generation(
        &pool,
        &generation,
        output,
    )
    .await
    .unwrap();
    let rejected = sqlx::query("INSERT INTO engine_memory_fact_supersessions(tenant_id,source_id,newer_fact_id,superseded_fact_id) VALUES($1,$2,$3,$4)")
        .bind(&tenant).bind(&source).bind(second).bind(first).execute(&pool).await.unwrap_err();
    assert!(rejected
        .to_string()
        .contains("an independent completed occurrence"));
    for (ordinal, id) in (0i64..).zip(&refs) {
        sqlx::query(
            "INSERT INTO engine_summary_record_coverage(id,tenant_id,source_id,thread_id,project_partition_key,summary_id, \
                 record_id,ordinal,source_ref,coverage_kind,status,generation_id) \
             VALUES($1,$2,$3,$4,$5,$6,$7,$8,$7,'full','active',$9)",
        ).bind(Uuid::new_v4().to_string()).bind(&tenant).bind(&source).bind(&thread_id).bind(PARTITION)
            .bind(&summary.id).bind(id).bind(ordinal).bind(&generation.generation_id)
            .execute(&pool).await.unwrap();
    }
    let mut tx = pool.begin().await.unwrap();
    let tool_proof = |fact| {
        sqlx::query_scalar::<_, Option<String>>(
            "SELECT engine_memory_verified_tool_execution($1,$2,$3)",
        )
        .bind(&tenant)
        .bind(&source)
        .bind(fact)
    };
    let first_proof = tool_proof(first)
        .fetch_one(&mut *tx)
        .await
        .unwrap()
        .unwrap();
    let second_proof = tool_proof(second)
        .fetch_one(&mut *tx)
        .await
        .unwrap()
        .unwrap();
    assert!(first_proof.starts_with("run_acceptance/"));
    assert_ne!(first_proof, second_proof);
    sqlx::query(
        "INSERT INTO engine_memory_withheld_records(tenant_id,source_id,record_id) VALUES($1,$2,$3)",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&independent_record)
    .execute(&mut *tx)
    .await
    .unwrap();
    assert_eq!(tool_proof(second).fetch_one(&mut *tx).await.unwrap(), None);
    sqlx::query(
        "UPDATE engine_summary_record_coverage SET status='retired' \
                 WHERE tenant_id=$1 AND source_id=$2 AND summary_id=$3 AND record_id=$4",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(&summary.id)
    .bind(&record_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    assert_eq!(tool_proof(first).fetch_one(&mut *tx).await.unwrap(), None);
    tx.rollback().await.unwrap();
    let project_refs = vec![summary.id.clone()];
    let profile = "project_memory_v2";
    let project_generation = claimed_final_generation(
        &pool,
        &tenant,
        &source,
        PARTITION,
        "project_memory",
        profile,
        "summary",
        &project_refs,
        Some(PARTITION),
        &thread_id,
    )
    .await;
    let derivative = |source_fact: &serde_json::Value, specific: bool| {
        let mut derived = source_fact.clone();
        let source_fact_refs = if specific {
            vec![source_fact["fact_id"].as_str().unwrap().to_owned()]
        } else {
            vec![]
        };
        let time = specific.then(|| {
            source_fact["observed_at"]
                .as_str()
                .unwrap()
                .parse()
                .unwrap()
        });
        derived["source_refs"] = json!(project_refs);
        derived["source_fact_refs"] = json!(source_fact_refs);
        derived["observed_at"] = json!(time);
        derived["fact_id"] = json!(occurrence_fact_id(
            &project_generation.generation_id,
            "completed",
            key,
            &json!(body),
            &project_refs,
            &source_fact_refs,
            time
        )
        .unwrap());
        derived
    };
    let publish_project = async |payload: &serde_json::Value| {
        commit_subject_memory_generation_final(
        &pool,&project_generation,
        SubjectMemoryGenerationOutput {
            subject_id:PARTITION,memory_key:"test:occurrences",request:serde_json::from_value(json!({
                "tenant_id":tenant,"source_id":source,"memory_type":"project_summary","text":body,"level":0,
                "metadata":{"relation_subject_id":PARTITION,"generation_profile":profile}
            })).unwrap(),source_digest:None,rollup_status:"pending",generation_profile:profile,
            project_partition_key:Some(PARTITION),payload_schema:structured_payload::MEMORY_PAYLOAD_SCHEMA,
            structured_payload:payload,pipeline_revision:PIPELINE,
        },
        SubjectMemoryGenerationFinalization {
            sources:SubjectMemoryGenerationSources::Summaries { summary_ids:&project_refs,scope_key:None },
            scope_claim:None,job_result:successful_job_result(1),
        },
    ).await
    };
    let mut project_payload = payload.clone();
    project_payload["scope"] =
        json!({"kind":"project","subject_id":PARTITION,"project_partition_key":PARTITION});
    project_payload["completed"] = json!([derivative(&facts[0], false)]);
    assert!(publish_project(&project_payload)
        .await
        .unwrap_err()
        .contains("requires fact evidence"));
    project_payload["completed"] = json!(facts
        .iter()
        .map(|fact| derivative(fact, true))
        .collect::<Vec<_>>());
    publish_project(&project_payload).await.unwrap();
    let boundary = || controls::ReviewBoundary {
        tenant: &tenant,
        source: &source,
        kind: "thread",
        key: &thread_id,
        partition: Some(PARTITION),
    };
    let scope = controls::scope_id(&pool, &boundary())
        .await
        .unwrap()
        .unwrap();
    let request = crate::models::ComposeContextRequest {
        tenant_id: tenant.clone(),
        source_id: source.clone(),
        thread_id: thread_id.clone(),
        subject_id: Some(subject.clone()),
        context_project_subject_id: Some(PARTITION.into()),
        query_text: Some("acceptance suite".into()),
        current_turn_id: None,
        model_capability_revision: "occurrence-fixture".into(),
        runtime_context_assertion: "occurrence-fixture".into(),
        policy: crate::models::ComposeContextPolicy {
            max_memory_tokens: 16_384,
            max_recent_record_tokens: 4_096,
            max_thread_summary_tokens: 8_192,
            max_project_memory_tokens: 4_096,
            max_agent_memory_tokens: 4_096,
        },
    };
    let compose = || crate::services::context::compose_context(&pool, request.clone());
    let context = compose().await.unwrap();
    let rendered = context
        .blocks
        .iter()
        .map(|block| block.text.as_str())
        .collect::<Vec<_>>()
        .join("\n");
    for proof in [first_proof, second_proof] {
        assert_eq!(
            rendered
                .matches(&format!("[verified tool execution {proof}]"))
                .count(),
            1
        );
    }
    for at in moments {
        let rendered = format!("{body} [observed at {at}]");
        assert_eq!(
            context
                .blocks
                .iter()
                .map(|block| block.text.matches(&rendered).count())
                .sum::<usize>(),
            1
        );
    }
    let history = || {
        timeline(
            &pool,
            TimelineScope {
                tenant: &tenant,
                source: &source,
                id: scope,
                fact_key: Some(key),
                as_of: None,
                limit: 10,
            },
        )
    };
    let rows = history().await.unwrap();
    assert_eq!(
        rows.iter()
            .map(|row| row.fact_id.as_str())
            .collect::<Vec<_>>(),
        [second, first]
    );
    assert!(rows[0].source_refs.contains(&independent_record));
    assert!(rows[1].source_refs.contains(&record_id));
    let revise = |expected_revision, action| {
        controls::change(
            &pool,
            controls::Change {
                boundary: boundary(),
                fact_id: first,
                actor: &tenant,
                operation_id: Uuid::new_v4(),
                expected_revision,
                action,
            },
        )
    };
    let correction = revise(
        0,
        MemoryReviewAction::Correct {
            replacement: "First run was invalidated".into(),
        },
    )
    .await
    .unwrap();
    let rows = history().await.unwrap();
    assert_eq!(rows[0].value.0, body);
    assert!(!rows[0].corrected);
    assert_eq!(rows[1].value.0, "First run was invalidated");
    revise(correction.revision, MemoryReviewAction::Forget)
        .await
        .unwrap();
    let rows = history().await.unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].fact_id, second);
    assert_eq!(rows[0].value.0, body);
    let context = compose().await.unwrap();
    assert!(context
        .blocks
        .iter()
        .any(|block| block.text.contains(moments[1])));
    assert!(context
        .blocks
        .iter()
        .all(|block| !block.text.contains(moments[0])));
    let project_thread = format!("project-view-{thread_id}");
    thread(&pool, &tenant, &source, &project_thread, &subject).await;
    let project_context = crate::services::context::compose_context(
        &pool,
        crate::models::ComposeContextRequest {
            thread_id: project_thread,
            ..request
        },
    )
    .await
    .unwrap();
    assert!(project_context
        .blocks
        .iter()
        .any(|block| block.text.contains(moments[1])));
    assert!(project_context
        .blocks
        .iter()
        .all(|block| !block.text.contains(moments[0])));
}
