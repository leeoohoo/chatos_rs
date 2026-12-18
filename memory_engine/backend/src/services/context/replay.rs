// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::time::Instant;

use futures_util::{stream, StreamExt};
use serde_json::json;
use sqlx::postgres::{PgConnectOptions, PgPoolOptions};
use uuid::Uuid;

use super::*;
use crate::models::{UpsertSubjectMemoryRequest, UpsertThreadRequest};
use crate::repositories::{subject_memories, summaries};

#[path = "replay_answers.rs"]
mod answer_cases;

const CASES: usize = 40;
const RUNS: usize = 10;
const WARMUP_RUNS: usize = 4;

#[tokio::test]
#[ignore = "requires a dedicated migrated local PostgreSQL replay database"]
async fn dream_compose_replay() {
    let url = std::env::var("MEMORY_ENGINE_REPLAY_DATABASE_URL")
        .expect("a dedicated local replay PostgreSQL URL");
    let options: PgConnectOptions = url.parse().unwrap();
    assert!(matches!(
        options.get_host(),
        "localhost" | "127.0.0.1" | "::1"
    ));
    assert!(options
        .get_database()
        .is_some_and(|db| db.starts_with("memory_dream_")));
    let min_connections = std::env::var("MEMORY_ENGINE_REPLAY_MIN_CONNECTIONS")
        .ok()
        .map(|value| value.parse::<u32>().expect("valid replay pool minimum"))
        .unwrap_or(0);
    assert!(min_connections <= 12);
    let connect_start = Instant::now();
    let db = PgPoolOptions::new()
        .max_connections(12)
        .min_connections(min_connections)
        .connect_with(options)
        .await
        .unwrap();
    let pool_open_ms = connect_start.elapsed().as_secs_f64() * 1000.0;
    let typed: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM information_schema.columns \
            WHERE table_name='engine_memory_fact_projections' AND column_name='fact_value')",
    )
    .fetch_one(&db)
    .await
    .unwrap();
    let tenant = format!("compose-replay-{}", Uuid::new_v4());
    let source = "compose-replay";
    let agent = "agent:verification-replay";
    let mut requests = Vec::new();

    for case in 0..CASES {
        let thread = format!("client-agent:agent:replay-{case}");
        let project = format!("project:replay-{case}");
        let needle = format!("verification sample {case} passed 91 checks");
        let handoff = format!("deployment handoff {case} requires certification");
        let foreign = format!("private other project {case}");
        threads::upsert_thread(
            &db,
            &thread,
            UpsertThreadRequest {
                tenant_id: tenant.clone(),
                source_id: source.into(),
                subject_id: agent.into(),
                thread_type: "client_agent".into(),
                labels: Some(vec![
                    "memory-schema:v2".into(),
                    agent.into(),
                    "thread-kind:agent_conversation".into(),
                ]),
                external_thread_id: None,
                title: None,
                metadata: None,
                status: None,
                created_at: None,
                updated_at: None,
                archived_at: None,
            },
        )
        .await
        .unwrap();
        let mut refs = Vec::new();
        for event in ["original", "independent"] {
            let summary = summaries::insert_test_thread_summary(
                &db,
                &tenant,
                source,
                &thread,
                agent,
                &needle,
                None,
                None,
                1,
                Some(&project),
            )
            .await
            .unwrap();
            store_fact(
                &db,
                typed,
                ReplayFact {
                    tenant: &tenant,
                    source,
                    scope: ("thread", &thread),
                    output: ("thread_summary", &summary.id),
                    project: &project,
                    key: "verification.result",
                    value: &needle,
                    evidence: &format!("record-{case}-{event}"),
                    id: &format!("thread-fact-{case}-{event}"),
                },
            )
            .await;
            refs.push(summary.id);
        }
        let memory = subject_memories::insert_test_subject_memory(
            &db,
            &project,
            "project-summary",
            UpsertSubjectMemoryRequest {
                id: None,
                tenant_id: tenant.clone(),
                source_id: source.into(),
                memory_type: "project_summary".into(),
                text: format!("{needle}\n{handoff}"),
                level: Some(0),
                source_digest: None,
                confidence: None,
                last_seen_at: None,
                metadata: Some(json!({"relation_subject_id":project})),
                rollup_status: None,
                rollup_memory_key: None,
                rolled_up_at: None,
                status: None,
                created_at: None,
                updated_at: None,
            },
        )
        .await
        .unwrap();
        sqlx::query("UPDATE engine_subject_memories SET project_partition_key=$4 WHERE tenant_id=$1 AND source_id=$2 AND id=$3")
            .bind(&tenant).bind(source).bind(&memory.id).bind(&project).execute(&db).await.unwrap();
        for (key, value) in [
            ("verification.result", needle.as_str()),
            ("deployment.handoff", handoff.as_str()),
        ] {
            store_fact(
                &db,
                typed,
                ReplayFact {
                    tenant: &tenant,
                    source,
                    scope: ("project", &project),
                    output: ("subject_memory", &memory.id),
                    project: &project,
                    key,
                    value,
                    evidence: &refs[0],
                    id: &format!("project-fact-{case}-{key}"),
                },
            )
            .await;
        }
        summaries::insert_test_thread_summary(
            &db,
            &tenant,
            source,
            &thread,
            agent,
            &foreign,
            None,
            None,
            1,
            Some("project:another"),
        )
        .await
        .unwrap();
        requests.push((
            ComposeContextRequest {
                tenant_id: tenant.clone(),
                source_id: source.into(),
                subject_id: Some(agent.into()),
                context_project_subject_id: Some(project),
                thread_id: thread,
                query_text: (case % 2 == 0).then(|| "verification checks".into()),
                current_turn_id: None,
                model_capability_revision: "local-replay".into(),
                runtime_context_assertion: "local-replay".into(),
                policy: ComposeContextPolicy {
                    max_memory_tokens: 24_576,
                    max_recent_record_tokens: 8_192,
                    max_thread_summary_tokens: 8_192,
                    max_project_memory_tokens: 8_192,
                    max_agent_memory_tokens: 4_096,
                },
            },
            needle,
            handoff,
            foreign,
            (refs[0].clone(), memory.id),
        ));
    }

    if typed {
        publish_fixture(&db, &tenant, source).await;
    }
    if let Some(path) = std::env::var_os("MEMORY_ENGINE_REPLAY_ANSWER_INPUT_PATH") {
        answer_cases::export(&db, typed, &requests[0].0, &path).await;
        return;
    }
    sqlx::query("ANALYZE").execute(&db).await.unwrap();
    let concurrency = std::env::var("MEMORY_ENGINE_REPLAY_CONCURRENCY")
        .ok()
        .map(|value| value.parse::<usize>().expect("valid replay concurrency"))
        .unwrap_or(1);
    assert!((1..=CASES).contains(&concurrency));
    let mut samples = Vec::with_capacity(CASES * RUNS);
    let mut counts = [0usize; 3];
    let mut cold_samples = Vec::with_capacity(CASES);
    let mut compose_samples = Vec::with_capacity(CASES * (WARMUP_RUNS + RUNS));
    for round in 0..WARMUP_RUNS + RUNS {
        let db = &db;
        let mut responses = stream::iter(&requests)
            .enumerate()
            .map(|(case, (request, repeated, distinct, foreign, (original, derivative)))| async move {
                let start = Instant::now();
                let result = compose_context(db, request.clone()).await.unwrap();
                let elapsed = start.elapsed().as_secs_f64() * 1000.0;
                let text = result
                    .blocks
                    .iter()
                    .map(|block| block.text.as_str())
                    .collect::<Vec<_>>()
                    .join("\n");
                let count = text.matches(repeated).count();
                assert!(text.contains(distinct), "missing independent project fact");
                assert!(
                    !text.contains(foreign),
                    "unrelated project content reached compose"
                );
                if typed {
                    assert_eq!(count, 2, "one copy per independent event");
                    let folded_fact = format!("project-fact-{case}-verification.result");
                    assert!(
                        result.blocks.iter().any(|block| {
                            block.text.contains(repeated)
                                && block.source_refs.contains(original)
                                && block.source_refs.contains(derivative)
                                && block.source_refs.contains(&folded_fact)
                        }),
                        "the recalled observation lost a visible derivation"
                    );
                } else {
                    assert!(count >= 3, "baseline did not reproduce duplicate recall");
                }
                (
                    elapsed,
                    count,
                    count.saturating_sub(2) * estimate_tokens(repeated),
                )
            })
            .buffer_unordered(concurrency);
        while let Some((elapsed, count, duplicate_tokens)) = responses.next().await {
            compose_samples.push(elapsed);
            if round == 0 {
                cold_samples.push(elapsed);
            }
            if round >= WARMUP_RUNS {
                counts[0] += count;
                counts[1] += 1;
                counts[2] += duplicate_tokens;
                samples.push(elapsed);
            }
        }
    }
    samples.sort_by(f64::total_cmp);
    let p95 = samples[(samples.len() * 95).div_ceil(100) - 1];
    cold_samples.sort_by(f64::total_cmp);
    let cold_p95 = cold_samples[(cold_samples.len() * 95).div_ceil(100) - 1];
    compose_samples.sort_by(f64::total_cmp);
    let compose_p95 = compose_samples[(compose_samples.len() * 95).div_ceil(100) - 1];
    if let Some(path) = std::env::var_os("MEMORY_ENGINE_REPLAY_SAMPLE_PATH") {
        let output = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(path)
            .expect("create a new replay timing file");
        serde_json::to_writer(
            output,
            &json!({"compose_ms":compose_samples,"cold_ms":cold_samples,"hot_ms":samples}),
        )
        .expect("write replay timings");
    }
    println!(
        "{}",
        json!({
            "implementation": if typed { "dream" } else { "baseline" },
            "cases": CASES, "concurrency":concurrency, "samples": samples.len(), "p95_ms": p95, "cold_p95_ms": cold_p95,
            "min_connections": min_connections, "pool_open_ms": pool_open_ms,
            "p50_ms": samples[(samples.len() * 50).div_ceil(100) - 1],
            "compose_samples": compose_samples.len(), "compose_p95_ms": compose_p95,
            "verified_observations": counts[0], "critical_fact_hits": counts[1], "duplicate_fact_tokens": counts[2],
            "unauthorized_content_hits": 0,
        })
    );
    if let Ok(ms) = std::env::var("MEMORY_ENGINE_REPLAY_BASELINE_COMPOSE_P95_MS") {
        assert!(
            compose_p95 <= ms.parse::<f64>().unwrap() * 1.10,
            "full-workload compose p95 increased by more than 10%"
        );
    }
    if let Ok(ms) = std::env::var("MEMORY_ENGINE_REPLAY_BASELINE_P95_MS") {
        assert!(
            p95 <= ms.parse::<f64>().unwrap() * 1.10,
            "warmed compose p95 increased by more than 10%"
        );
    }
    if let Ok(ms) = std::env::var("MEMORY_ENGINE_REPLAY_BASELINE_COLD_P95_MS") {
        assert!(
            cold_p95 <= ms.parse::<f64>().unwrap() * 1.10,
            "first-round compose p95 increased by more than 10%"
        );
    }
}

struct ReplayFact<'a> {
    tenant: &'a str,
    source: &'a str,
    scope: (&'a str, &'a str),
    output: (&'a str, &'a str),
    project: &'a str,
    key: &'a str,
    value: &'a str,
    evidence: &'a str,
    id: &'a str,
}

async fn store_fact(db: &Db, typed: bool, fact: ReplayFact<'_>) {
    let mark_structured = match fact.output.0 {
        "thread_summary" => "UPDATE engine_summaries SET payload_schema='memory_payload_v1',structured_payload='{}' \
                            WHERE tenant_id=$1 AND source_id=$2 AND id=$3",
        _ => "UPDATE engine_subject_memories SET payload_schema='memory_payload_v1',structured_payload='{}' \
              WHERE tenant_id=$1 AND source_id=$2 AND id=$3",
    };
    sqlx::query(mark_structured)
        .bind(fact.tenant)
        .bind(fact.source)
        .bind(fact.output.1)
        .execute(db)
        .await
        .unwrap();
    let insert = if typed {
        "INSERT INTO engine_memory_fact_projections(tenant_id,source_id,fact_id,output_kind,output_id, \
            scope_kind,scope_key,project_partition_key,fact_key,normalized_value_hash,searchable_text, \
            status,confidence,source_refs,fact_value,observed_at) \
         VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$3,'completed '||$10::text,'active','tool_evidence', \
                jsonb_build_array($11::text),to_jsonb($10::text),$12::text::timestamptz)"
    } else {
        "INSERT INTO engine_memory_fact_projections(tenant_id,source_id,fact_id,output_kind,output_id, \
            scope_kind,scope_key,project_partition_key,fact_key,normalized_value_hash,searchable_text, \
            status,confidence,source_refs,observed_at) \
         VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$3,'completed '||$10::text,'active','tool_evidence', \
                jsonb_build_array($11::text),$12::text::timestamptz)"
    };
    sqlx::query(insert)
        .bind(fact.tenant)
        .bind(fact.source)
        .bind(fact.id)
        .bind(fact.output.0)
        .bind(fact.output.1)
        .bind(fact.scope.0)
        .bind(fact.scope.1)
        .bind(fact.project)
        .bind(fact.key)
        .bind(fact.value)
        .bind(fact.evidence)
        .bind(if fact.id.ends_with("-independent") {
            "2026-12-10T02:00:00Z"
        } else {
            "2026-12-10T01:00:00Z"
        })
        .execute(db)
        .await
        .unwrap();
}

async fn publish_fixture(db: &Db, tenant: &str, source: &str) {
    let mut tx = db.begin().await.unwrap();
    sqlx::query(
        "INSERT INTO engine_memory_dream_versions(tenant_id,source_id,scope_id,input_revision, \
                  policy_revision,input_count,merged_count) \
         SELECT s.tenant_id,s.source_id,s.scope_id,s.input_revision,'fixture',count(*)::integer,0 \
           FROM engine_memory_dream_scopes s JOIN engine_memory_fact_projections f \
             ON (f.tenant_id,f.source_id,f.scope_kind,f.scope_key,f.project_partition_key)= \
                (s.tenant_id,s.source_id,s.scope_kind,s.scope_key,s.project_partition_key) \
          WHERE s.tenant_id=$1 AND s.source_id=$2 GROUP BY s.scope_id",
    )
    .bind(tenant)
    .bind(source)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO engine_memory_dream_members(tenant_id,source_id,scope_id,input_revision,fact_id,canonical_id) \
         SELECT s.tenant_id,s.source_id,s.scope_id,s.input_revision,f.fact_id,f.fact_id \
           FROM engine_memory_dream_scopes s JOIN engine_memory_fact_projections f \
             ON (f.tenant_id,f.source_id,f.scope_kind,f.scope_key,f.project_partition_key)= \
                (s.tenant_id,s.source_id,s.scope_kind,s.scope_key,s.project_partition_key) \
          WHERE s.tenant_id=$1 AND s.source_id=$2",
    )
    .bind(tenant).bind(source).execute(&mut *tx).await.unwrap();
    sqlx::query(
        "UPDATE engine_memory_dream_scopes SET published_revision=input_revision WHERE tenant_id=$1 AND source_id=$2",
    )
    .bind(tenant).bind(source).execute(&mut *tx).await.unwrap();
    tx.commit().await.unwrap();
}
