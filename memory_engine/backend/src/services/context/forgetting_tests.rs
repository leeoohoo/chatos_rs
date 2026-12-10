// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::json;
use uuid::Uuid;

use crate::repositories::postgres_contract_tests::{
    pool,
    subject_memory_generation_contracts::{claimed_final_generation, successful_job_result},
    summary_generation_contracts::{mixed_summary, thread, MixedSummary, PARTITION, PIPELINE},
};

#[tokio::test]
async fn forgetting_project_fact_preserves_provably_independent_evidence() {
    use crate::models::structured_payload::{self, GeneratedPayloadScope};
    use crate::models::{ComposeContextPolicy, ComposeContextRequest};
    use crate::repositories::generation_output_commits::{
        commit_subject_memory_generation_final, SubjectMemoryGenerationFinalization,
        SubjectMemoryGenerationOutput, SubjectMemoryGenerationSources,
    };
    use crate::repositories::memory_user_controls as controls;
    use memory_engine_sdk::MemoryReviewAction;

    let Some(pool) = pool().await else { return };
    for ambiguous in [false, true] {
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
        let refs = vec![summary.id.clone()];
        let profile = "project_memory_v2";
        let generation = claimed_final_generation(
            &pool,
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
        let mut project_payload = structured_payload::build_generated_payload(
            &generation.generation_id,
            GeneratedPayloadScope {
                kind: "project",
                subject_id: PARTITION,
                project_partition_key: Some(PARTITION),
            },
            "Archived project goal",
            &refs,
            None,
        )
        .unwrap();
        let thread_facts = payload["open_items"].as_array().unwrap();
        let project_facts = thread_facts
            .iter()
            .map(|fact| {
                let id = structured_payload::deterministic_fact_id(
                    &generation.generation_id,
                    "open_items",
                    fact["fact_key"].as_str().unwrap(),
                    &fact["value"],
                    &refs,
                )
                .unwrap();
                let mut fact = fact.clone();
                fact["fact_id"] = json!(id);
                fact["source_refs"] = json!(refs);
                fact
            })
            .collect::<Vec<_>>();
        project_payload["open_items"] = json!(project_facts);
        let memory = commit_subject_memory_generation_final(
            &pool,
            &generation,
            SubjectMemoryGenerationOutput {
                subject_id: PARTITION,
                memory_key: "test:project:forget",
                request: serde_json::from_value(json!({
                    "tenant_id":tenant,"source_id":source,"memory_type":"project_summary",
                    "text":"Archived certification and deployment details","level":0,
                    "metadata":{"relation_subject_id":PARTITION,"generation_profile":profile}
                }))
                .unwrap(),
                source_digest: None,
                rollup_status: "pending",
                generation_profile: profile,
                project_partition_key: Some(PARTITION),
                payload_schema: structured_payload::MEMORY_PAYLOAD_SCHEMA,
                structured_payload: &project_payload,
                pipeline_revision: PIPELINE,
            },
            SubjectMemoryGenerationFinalization {
                sources: SubjectMemoryGenerationSources::Summaries {
                    summary_ids: &refs,
                    scope_key: None,
                },
                scope_claim: None,
                job_result: successful_job_result(refs.len()),
            },
        )
        .await
        .unwrap();
        let id = |fact: &serde_json::Value| fact["fact_id"].as_str().unwrap().to_owned();
        let other_thread = format!("other-{thread_id}");
        thread(&pool, &tenant, &source, &other_thread, &subject).await;
        let request = ComposeContextRequest {
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            subject_id: Some(subject),
            context_project_subject_id: Some(PARTITION.to_owned()),
            thread_id: thread_id.clone(),
            query_text: None,
            current_turn_id: None,
            model_capability_revision: "contract-test".to_owned(),
            runtime_context_assertion: "contract-test".to_owned(),
            policy: ComposeContextPolicy {
                max_memory_tokens: 24_576,
                max_recent_record_tokens: 8_192,
                max_thread_summary_tokens: 8_192,
                max_project_memory_tokens: 8_192,
                max_agent_memory_tokens: 4_096,
            },
        };
        let mut project_only = request.clone();
        project_only.thread_id = other_thread;
        let compose =
            |request: &ComposeContextRequest| super::compose_context(&pool, request.clone());
        let initial = compose(&request).await.unwrap();
        let initial_project = compose(&project_only).await.unwrap();
        assert!(initial_project
            .blocks
            .iter()
            .any(|block| block.text.contains("Archived project goal")));
        assert!(initial
            .blocks
            .iter()
            .any(|block| block.text.contains("Archived thread goal")));

        if ambiguous {
            // A second matching historical projection has lost its citation.
            // Ignoring it would give the other match a false proof of uniqueness.
            sqlx::query(
                "INSERT INTO engine_memory_fact_projections(tenant_id,source_id,fact_id,output_kind,
                    output_id,scope_kind,scope_key,project_partition_key,fact_key,normalized_value_hash,
                    searchable_text,status,confidence,observed_at,source_refs,fact_value)
                 SELECT tenant_id,source_id,'malformed-peer',output_kind,output_id,scope_kind,scope_key,
                    project_partition_key,fact_key,'malformed-peer',searchable_text,status,confidence,
                    observed_at,'[\"missing-record\"]'::jsonb,fact_value
                   FROM engine_memory_fact_projections WHERE (tenant_id,source_id,fact_id)=($1,$2,$3)",
            )
            .bind(&tenant).bind(&source).bind(id(&thread_facts[0]))
            .execute(&pool).await.unwrap();
        }
        controls::change(
            &pool,
            controls::Change {
                boundary: controls::ReviewBoundary {
                    tenant: &tenant,
                    source: &source,
                    kind: "project",
                    key: PARTITION,
                    partition: Some(PARTITION),
                },
                fact_id: &id(&project_facts[0]),
                actor: &tenant,
                operation_id: Uuid::new_v4(),
                expected_revision: 0,
                action: MemoryReviewAction::Forget,
            },
        )
        .await
        .unwrap();

        for (request, before, pool_name) in [
            (&request, initial, "thread_continuity"),
            (&project_only, initial_project, "project_state"),
        ] {
            let current = compose(request).await.unwrap();
            assert!(current.meta.recall_epoch > before.meta.recall_epoch);
            assert!(current
                .blocks
                .iter()
                .all(|block| !block.text.contains("certification")
                    && !block.text.contains("Archived")));
            assert_eq!(
                current.blocks.iter().any(|block| {
                    block.pool == pool_name && block.text.contains("Deployment target is Frankfurt")
                }),
                !ambiguous,
                "{pool_name}, ambiguous={ambiguous}"
            );
        }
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
        let expected = if ambiguous {
            vec![]
        } else {
            vec![independent_record]
        };
        assert_eq!(
            recent
                .into_iter()
                .map(|record| record.id)
                .collect::<Vec<_>>(),
            expected
        );
        assert!(crate::repositories::records::get_record_by_id(
            &pool,
            &record_id,
            &tenant,
            &source,
            Some(&thread_id),
        )
        .await
        .unwrap()
        .is_some());
        assert!(controls::verify_generation_inputs(
            &pool,
            &json!({
                "tenant_id":tenant,"source_id":source,
                "generation":{"input_manifest":{"inputs":[{"id":summary.id},{"id":memory.id}]}}
            })
        )
        .await
        .is_err());
    }
}
