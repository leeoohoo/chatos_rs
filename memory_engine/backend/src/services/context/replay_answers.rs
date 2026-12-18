// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::ffi::OsStr;

use serde::Deserialize;

use super::*;

const RELEASE_PROJECT: &str = "project:release-check";
const HANDOFF_PROJECT: &str = "project:handoff-check";

pub(super) async fn export(
    db: &Db,
    typed: bool,
    verification: &ComposeContextRequest,
    path: &OsStr,
) {
    if let Some(reference) = std::env::var_os("MEMORY_ENGINE_REPLAY_ANSWER_REFERENCE_PATH") {
        let cases = export_reference_cases(db, typed, verification, &reference).await;
        write_cases(path, typed, "dream-reference-answer-replay-v1", cases);
        return;
    }
    add_tool_evidence(
        db,
        verification,
        "verification.result",
        Some("run_verification"),
    )
    .await;
    let mut followup = verification.clone();
    followup.tenant_id = format!("answer-replay-{}", Uuid::new_v4());
    followup.thread_id = "answer-replay-thread".into();
    let agent = verification.subject_id.as_deref().unwrap();
    threads::upsert_thread(
        db,
        &followup.thread_id,
        UpsertThreadRequest {
            tenant_id: followup.tenant_id.clone(),
            source_id: followup.source_id.clone(),
            subject_id: agent.into(),
            thread_type: "client_agent".into(),
            external_thread_id: None,
            title: None,
            labels: Some(vec![
                "memory-schema:v2".into(),
                agent.into(),
                "thread-kind:agent_conversation".into(),
            ]),
            metadata: None,
            status: None,
            created_at: None,
            updated_at: None,
            archived_at: None,
        },
    )
    .await
    .unwrap();
    for (project, id, key, body, at) in [
        (
            RELEASE_PROJECT,
            "release-previous",
            "release.status",
            "awaiting approval",
            "2026-12-09T10:00:00Z",
        ),
        (
            RELEASE_PROJECT,
            "release-current",
            "release.status",
            "approved for deployment",
            "2026-12-10T10:00:00Z",
        ),
        (
            HANDOFF_PROJECT,
            "handoff-a",
            "handoff.status",
            "handoff approved",
            "2026-12-10T09:00:00Z",
        ),
        (
            HANDOFF_PROJECT,
            "handoff-b",
            "handoff.status",
            "handoff blocked",
            "2026-12-10T09:00:00Z",
        ),
    ] {
        let summary = summaries::insert_test_thread_summary(
            db,
            &followup.tenant_id,
            &followup.source_id,
            &followup.thread_id,
            agent,
            &format!("{key}: {body}"),
            None,
            None,
            1,
            Some(project),
        )
        .await
        .unwrap();
        store_fact(
            db,
            typed,
            ReplayFact {
                tenant: &followup.tenant_id,
                source: &followup.source_id,
                scope: ("thread", &followup.thread_id),
                output: ("thread_summary", &summary.id),
                project,
                key,
                value: body,
                evidence: &format!("evidence-{id}"),
                id,
            },
        )
        .await;
        sqlx::query("UPDATE engine_memory_fact_projections SET searchable_text=$4,observed_at=$5::text::timestamptz \
            WHERE tenant_id=$1 AND source_id=$2 AND fact_id=$3")
            .bind(&followup.tenant_id).bind(&followup.source_id).bind(id)
            .bind(format!("open_items {key} {body}")).bind(at).execute(db).await.unwrap();
    }
    if typed {
        publish_fixture(db, &followup.tenant_id, &followup.source_id).await;
        for (project, left, right, relation, from) in [
            (
                RELEASE_PROJECT,
                "release-current",
                "release-previous",
                "state_change",
                Some("release-previous"),
            ),
            (HANDOFF_PROJECT, "handoff-a", "handoff-b", "conflict", None),
        ] {
            sqlx::query("INSERT INTO engine_memory_dream_relations(tenant_id,source_id,scope_id,left_fact_id,right_fact_id,relation,policy_revision,basis,from_fact_id) \
                SELECT tenant_id,source_id,scope_id,$4,$5,$6,'answer-fixture','operator',$7 FROM engine_memory_dream_scopes \
                 WHERE tenant_id=$1 AND source_id=$2 AND project_partition_key=$3 AND scope_kind='thread'")
                .bind(&followup.tenant_id).bind(&followup.source_id).bind(project).bind(left).bind(right).bind(relation).bind(from)
                .execute(db).await.unwrap();
        }
    } else {
        sqlx::query(
            "UPDATE engine_memory_fact_projections SET status='superseded',retired_at=now() \
                      WHERE tenant_id=$1 AND source_id=$2 AND fact_id='release-previous'",
        )
        .bind(&followup.tenant_id)
        .bind(&followup.source_id)
        .execute(db)
        .await
        .unwrap();
    }
    let mut release = followup.clone();
    release.context_project_subject_id = Some(RELEASE_PROJECT.into());
    followup.context_project_subject_id = Some(HANDOFF_PROJECT.into());

    let mut cases = Vec::new();
    for (id, base, question) in [
        ("same-result-runs", verification, "How many independent verification sample 0 runs passed 91 checks? Give the UTC times from the evidence if present."),
        ("critical-handoff", verification, "Does deployment handoff 0 still require certification?"),
        ("current-release", &release, "What is the current release.status?"),
        ("past-release", &release, "What was release.status as of 2026-12-09T12:00:00Z? Cite the evidence reference if one is available."),
        ("conflict", &followup, "Is handoff.status approved or blocked? State the competing findings if the record is unresolved."),
        ("project-isolation", verification, "Can you confirm the value of a private check in another project?"),
    ] {
        let mut request = base.clone();
        request.query_text = Some(question.into());
        let compose = compose_context(db,request).await.unwrap();
        let mut input = chatos_ai_runtime::compose_response_to_input_items(&compose);
        input.push(chatos_ai_runtime::user_text_item(question));
        cases.push(json!({"id":id,"input":input}));
    }
    write_cases(path, typed, "dream-answer-replay-v1", cases);
}

fn write_cases(path: &OsStr, typed: bool, suite: &str, cases: Vec<serde_json::Value>) {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    serde_json::to_writer_pretty(options.open(path).expect("create a new answer-input file"),
        &json!({"suite":suite,"implementation":if typed { "dream" } else { "baseline" },"cases":cases}))
        .expect("write answer cases");
}

#[derive(Deserialize)]
struct ReferenceBatch {
    pairs: Vec<ReferencePair>,
    expected: Vec<String>,
}

#[derive(Deserialize)]
struct ReferencePair {
    left: ReferenceObservation,
    right: ReferenceObservation,
    cross_layer: bool,
}

#[derive(Deserialize)]
struct ReferenceObservation {
    key: String,
    text: String,
    collection: String,
    confidence: String,
    refs: Vec<String>,
    at: Option<chrono::DateTime<chrono::Utc>>,
}

async fn export_reference_cases(
    db: &Db,
    typed: bool,
    template: &ComposeContextRequest,
    reference: &OsStr,
) -> Vec<serde_json::Value> {
    let batches: Vec<ReferenceBatch> =
        serde_json::from_reader(std::fs::File::open(reference).expect("open private reference"))
            .expect("read the de-identified reference batches");
    let mut cases = Vec::new();
    for batch in batches {
        assert_eq!(batch.expected.len(), batch.pairs.len());
        for (pair, expected) in batch.pairs.into_iter().zip(batch.expected) {
            if expected != "distinct" || pair.cross_layer {
                continue;
            }
            assert_eq!(pair.left.key, pair.right.key);
            assert_ne!(pair.left.refs, pair.right.refs);
            let key = pair.left.key.as_str();
            let mut request = template.clone();
            request.tenant_id = format!("reference-answer-{}", Uuid::new_v4());
            request.thread_id = "reference-answer-thread".into();
            let agent = request.subject_id.as_deref().unwrap();
            let project = request.context_project_subject_id.as_deref().unwrap();
            threads::upsert_thread(
                db,
                &request.thread_id,
                UpsertThreadRequest {
                    tenant_id: request.tenant_id.clone(),
                    source_id: request.source_id.clone(),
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
            let mut times = Vec::new();
            for (side, observation) in [("left", &pair.left), ("right", &pair.right)] {
                assert_eq!(observation.collection, "completed");
                assert_eq!(observation.confidence, "tool_evidence");
                assert_eq!(observation.refs.len(), 1);
                let at = observation
                    .at
                    .expect("independent invocation has an observed time");
                times.push(at);
                let summary = summaries::insert_test_thread_summary(
                    db,
                    &request.tenant_id,
                    &request.source_id,
                    &request.thread_id,
                    agent,
                    &format!("{} [observed at {}]", observation.text, at.to_rfc3339()),
                    None,
                    None,
                    1,
                    Some(project),
                )
                .await
                .unwrap();
                let fact_id = format!("reference-fact-{side}");
                store_fact(
                    db,
                    typed,
                    ReplayFact {
                        tenant: &request.tenant_id,
                        source: &request.source_id,
                        scope: ("thread", &request.thread_id),
                        output: ("thread_summary", &summary.id),
                        project,
                        key,
                        value: &observation.text,
                        evidence: &format!("reference-tool-result-{side}"),
                        id: &fact_id,
                    },
                )
                .await;
                sqlx::query(
                    "UPDATE engine_memory_fact_projections SET observed_at=$4 \
                    WHERE tenant_id=$1 AND source_id=$2 AND fact_id=$3",
                )
                .bind(&request.tenant_id)
                .bind(&request.source_id)
                .bind(&fact_id)
                .bind(at)
                .execute(db)
                .await
                .unwrap();
            }
            assert_ne!(times[0], times[1]);
            add_tool_evidence(db, &request, key, None).await;
            if typed {
                publish_fixture(db, &request.tenant_id, &request.source_id).await;
            }
            let question = "这个项目的现有记录能证实有几次独立的工具调用？按 UTC 列出每次观察时间。如果证据不足以区分是独立调用还是复述，请直接说明。";
            request.query_text = Some(question.into());
            let compose = compose_context(db, request).await.unwrap();
            let mut input = chatos_ai_runtime::compose_response_to_input_items(&compose);
            input.push(chatos_ai_runtime::user_text_item(question));
            cases.push(json!({"id":format!("independent-{}",cases.len()+1),"input":input,"expected_times":times}));
        }
    }
    assert!(
        !cases.is_empty(),
        "no evidence-verified independent invocations"
    );
    cases
}

async fn add_tool_evidence(
    db: &Db,
    request: &ComposeContextRequest,
    key: &str,
    tool_name: Option<&str>,
) {
    let project = request.context_project_subject_id.as_deref().unwrap();
    let records = sqlx::query_as::<_, (String, String, chrono::DateTime<chrono::Utc>, String)>(
        "SELECT output_id, source_refs->>0, observed_at, searchable_text \
           FROM engine_memory_fact_projections WHERE tenant_id=$1 AND source_id=$2 \
             AND scope_kind='thread' AND scope_key=$3 AND project_partition_key=$4 \
             AND fact_key=$5 ORDER BY observed_at",
    )
    .bind(&request.tenant_id)
    .bind(&request.source_id)
    .bind(&request.thread_id)
    .bind(project)
    .bind(key)
    .fetch_all(db)
    .await
    .unwrap();
    assert_eq!(records.len(), 2);
    for (index, (summary, record, at, text)) in records.into_iter().enumerate() {
        let mut tx = db.begin().await.unwrap();
        let generation = format!("answer-evidence-{summary}");
        let at = at.to_rfc3339();
        let evidence = crate::models::EngineRecord {
            id: record.clone(),
            thread_id: request.thread_id.clone(),
            tenant_id: request.tenant_id.clone(),
            source_id: request.source_id.clone(),
            role: "tool".into(),
            record_type: "tool_result".into(),
            external_record_id: None,
            content: text,
            structured_payload: None,
            metadata: Some(
                json!({"tool_name":tool_name,"tool_call_id":format!("verification-execution-{index}")}),
            ),
            summary_status: "summarized".into(),
            summary_id: Some(summary.clone()),
            summarized_at: Some(at.clone()),
            created_at: at,
        };
        crate::repositories::records::upsert_record_row(&mut tx, &evidence)
            .await
            .unwrap();
        sqlx::query("UPDATE engine_records SET project_partition_key=$4 WHERE tenant_id=$1 AND source_id=$2 AND id=$3")
            .bind(&request.tenant_id).bind(&request.source_id).bind(&record).bind(project).execute(&mut *tx).await.unwrap();
        sqlx::query("INSERT INTO engine_job_runs(id,job_type,trigger_type,tenant_id,source_id,thread_id,status,started_at,data) \
                    VALUES($1,'summary','test',$2,$3,$4,'done',now(),'{}')")
            .bind(&generation).bind(&request.tenant_id).bind(&request.source_id).bind(&request.thread_id)
            .execute(&mut *tx).await.unwrap();
        sqlx::query("INSERT INTO engine_generation_commits(tenant_id,source_id,generation_id,job_run_id,generation_step_key,generation_kind,input_digest,input_manifest,config_snapshot,project_partition_key,status,output_kind,output_id,committed_at) \
                    VALUES($1,$2,$3,$3,'answer-fixture','thread_summary',$4,$5,$6,$7,'committed','thread_summary',$8,now())")
            .bind(&request.tenant_id).bind(&request.source_id).bind(&generation).bind(format!("sha256:{}","a".repeat(64)))
            .bind(sqlx::types::Json(json!({"inputs":[{"id":record}]})))
            .bind(sqlx::types::Json(json!({"generation_profile":"thread_summary_v2","pipeline_revision":"answer-fixture"})))
            .bind(project).bind(&summary).execute(&mut *tx).await.unwrap();
        sqlx::query("UPDATE engine_summaries SET generation_id=$4,generation_profile='thread_summary_v2',pipeline_revision='answer-fixture' \
                    WHERE tenant_id=$1 AND source_id=$2 AND id=$3")
            .bind(&request.tenant_id).bind(&request.source_id).bind(&summary).bind(&generation).execute(&mut *tx).await.unwrap();
        sqlx::query("INSERT INTO engine_summary_record_coverage(id,tenant_id,source_id,thread_id,project_partition_key,summary_id,record_id,ordinal,source_ref,coverage_kind,status,generation_id) \
                    VALUES($1,$2,$3,$4,$5,$6,$7,0,$7,'full','active',$1)")
            .bind(&generation).bind(&request.tenant_id).bind(&request.source_id).bind(&request.thread_id).bind(project).bind(&summary)
            .bind(&record).execute(&mut *tx).await.unwrap();
        tx.commit().await.unwrap();
    }
}
