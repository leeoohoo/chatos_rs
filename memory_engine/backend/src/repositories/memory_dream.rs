// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use sqlx::FromRow;
use uuid::Uuid;

use crate::db::Db;

const POLICY_REVISION: &str = "evidence-v1";
const MAX_SCOPES_PER_TICK: usize = 8;

pub(crate) async fn fence_expired_cache_entries(db: &Db) -> Result<(), sqlx::Error> {
    // Compose filters on expires_at immediately. Keep cached content fenced
    // until the durable source epoch advances for each batch of due facts.
    sqlx::query(
        "WITH due AS ( \
            SELECT tenant_id,source_id,fact_id FROM engine_memory_fact_expirations \
             WHERE fenced_at IS NULL AND expires_at<=now() \
             ORDER BY expires_at,tenant_id,source_id,fact_id LIMIT 256 FOR UPDATE SKIP LOCKED \
         ), fenced AS ( \
            UPDATE engine_memory_fact_expirations e SET fenced_at=now() FROM due \
            WHERE (e.tenant_id,e.source_id,e.fact_id)=(due.tenant_id,due.source_id,due.fact_id) \
            RETURNING e.tenant_id,e.source_id \
         ) SELECT engine_memory_bump_recall_epoch(source.tenant_id,source.source_id) \
             FROM (SELECT DISTINCT tenant_id,source_id FROM fenced ORDER BY tenant_id,source_id) source",
    )
    .execute(db)
    .await?;
    Ok(())
}

#[derive(FromRow)]
struct ScopeLease {
    scope_id: i64,
    input_revision: i64,
    lease_token: Uuid,
}

pub(crate) async fn reconcile(db: &Db) -> Result<usize, sqlx::Error> {
    let mut published = 0;
    for _ in 0..MAX_SCOPES_PER_TICK {
        let Some(lease) = claim_next(db).await? else {
            break;
        };
        match publish(db, &lease).await {
            Ok(true) => published += 1,
            Ok(false) => release(db, &lease, false).await?,
            Err(error) => {
                release(db, &lease, true).await?;
                return Err(error);
            }
        }
    }
    Ok(published)
}

async fn claim_next(db: &Db) -> Result<Option<ScopeLease>, sqlx::Error> {
    sqlx::query_as::<_, ScopeLease>(
        "WITH next_scope AS ( \
             SELECT scope_id FROM engine_memory_dream_scopes \
              WHERE NOT paused AND published_revision IS DISTINCT FROM input_revision \
                AND ready_at<=now() AND (lease_expires_at IS NULL OR lease_expires_at<=now()) \
              ORDER BY ready_at,scope_id LIMIT 1 FOR UPDATE SKIP LOCKED \
         ) UPDATE engine_memory_dream_scopes scope \
               SET lease_token=$1,lease_expires_at=now()+interval '60 seconds' \
             FROM next_scope WHERE scope.scope_id=next_scope.scope_id \
         RETURNING scope.scope_id,scope.input_revision,scope.lease_token",
    )
    .bind(Uuid::new_v4())
    .fetch_optional(db)
    .await
}

async fn publish(db: &Db, lease: &ScopeLease) -> Result<bool, sqlx::Error> {
    let mut tx = db.begin().await?;
    sqlx::query("SET LOCAL statement_timeout='5s'")
        .execute(&mut *tx)
        .await?;
    sqlx::query("SET LOCAL lock_timeout='1s'")
        .execute(&mut *tx)
        .await?;
    let owned = sqlx::query_scalar::<_, i64>(
        "SELECT scope_id FROM engine_memory_dream_scopes \
          WHERE scope_id=$1 AND input_revision=$2 AND lease_token=$3 AND lease_expires_at>now() \
            AND NOT paused AND published_revision IS DISTINCT FROM input_revision FOR UPDATE",
    )
    .bind(lease.scope_id)
    .bind(lease.input_revision)
    .bind(lease.lease_token)
    .fetch_optional(&mut *tx)
    .await?;
    if owned.is_none() {
        tx.rollback().await?;
        return Ok(false);
    }

    sqlx::query(
        "WITH scoped_facts AS ( \
            SELECT f.tenant_id,f.source_id,f.fact_id,f.fact_key,f.fact_value, \
                   f.observed_at,expiry.expires_at,f.status,split_part(f.searchable_text,' ',1) AS collection, \
                   engine_memory_fact_refs_digest(f.source_fact_refs) AS fact_ref_digest, \
                   ARRAY(SELECT value FROM jsonb_array_elements_text(f.source_refs) ORDER BY value) refs \
              FROM engine_memory_dream_scopes scope \
              JOIN engine_memory_fact_projections f \
                ON (f.tenant_id,f.source_id,f.scope_kind,f.scope_key)= \
                   (scope.tenant_id,scope.source_id,scope.scope_kind,scope.scope_key) \
               AND f.project_partition_key IS NOT DISTINCT FROM NULLIF(scope.project_partition_key,'') \
              LEFT JOIN engine_memory_fact_expirations expiry \
                ON (expiry.tenant_id,expiry.source_id,expiry.fact_id)=(f.tenant_id,f.source_id,f.fact_id) \
             WHERE scope.scope_id=$1 AND f.status IN ('active','uncertain') \
               AND ((f.output_kind='thread_summary' AND EXISTS ( \
                       SELECT 1 FROM engine_summaries s \
                        WHERE (s.tenant_id,s.source_id,s.id)=(f.tenant_id,f.source_id,f.output_id) \
                          AND s.status='done' AND s.recall_eligible)) \
                 OR (f.output_kind='subject_memory' AND EXISTS ( \
                       SELECT 1 FROM engine_subject_memories m \
                        WHERE (m.tenant_id,m.source_id,m.id)=(f.tenant_id,f.source_id,f.output_id) \
                          AND m.status='active' AND m.recall_eligible))) \
         ), groups AS ( \
            SELECT tenant_id,source_id,fact_id, \
                   min(fact_id) OVER (PARTITION BY collection,fact_key,fact_value,observed_at,expires_at,status,refs,fact_ref_digest, \
                      CASE WHEN fact_value IS NULL OR cardinality(refs)=0 THEN fact_id END) AS anchor \
              FROM scoped_facts \
         ), version AS ( \
            INSERT INTO engine_memory_dream_versions(tenant_id,source_id,scope_id,input_revision, \
                                                    policy_revision,input_count,merged_count,pending_since) \
            SELECT scope.tenant_id,scope.source_id,$1,$2,$3, \
                   (SELECT count(*) FROM groups),(SELECT count(*) FROM groups WHERE anchor<>fact_id), \
                   scope.pending_since \
              FROM engine_memory_dream_scopes scope WHERE scope.scope_id=$1 \
            RETURNING tenant_id,source_id,scope_id,input_revision \
         ) INSERT INTO engine_memory_dream_members(tenant_id,source_id,scope_id,input_revision,fact_id,canonical_id) \
           SELECT v.tenant_id,v.source_id,v.scope_id,v.input_revision,g.fact_id, \
                  encode(sha256(convert_to(v.scope_id||':'||g.anchor,'UTF8')),'hex') \
             FROM groups g JOIN version v USING (tenant_id,source_id)",
    )
    .bind(lease.scope_id)
    .bind(lease.input_revision)
    .bind(POLICY_REVISION)
    .execute(&mut *tx)
    .await?;
    sqlx::query(include_str!("memory_dream_agent_support.sql"))
        .bind(lease.scope_id)
        .bind(lease.input_revision)
        .bind(super::subject_memory_scopes::AGENT_STABLE_MEMORY_PROFILE)
        .execute(&mut *tx)
        .await?;
    sqlx::query(
        "UPDATE engine_memory_dream_scopes SET published_revision=$2,lease_token=NULL, \
                lease_expires_at=NULL,consecutive_failures=0 WHERE scope_id=$1",
    )
    .bind(lease.scope_id)
    .bind(lease.input_revision)
    .execute(&mut *tx)
    .await?;
    super::memory_dream_adjudication::enqueue(&mut tx, lease.scope_id, lease.input_revision)
        .await?;
    tx.commit().await?;
    Ok(true)
}

async fn release(db: &Db, lease: &ScopeLease, failed: bool) -> Result<(), sqlx::Error> {
    sqlx::query(
        "UPDATE engine_memory_dream_scopes SET lease_token=NULL,lease_expires_at=NULL, \
           consecutive_failures=CASE WHEN $3 AND input_revision=$4 \
                                     THEN LEAST(consecutive_failures+1,8) ELSE consecutive_failures END, \
           ready_at=CASE WHEN $3 AND input_revision=$4 THEN \
                       now()+make_interval(secs=>LEAST(300,(1<<LEAST(consecutive_failures,7))*5)) \
                         ELSE ready_at END \
         WHERE scope_id=$1 AND lease_token=$2",
    )
    .bind(lease.scope_id)
    .bind(lease.lease_token)
    .bind(failed)
    .bind(lease.input_revision)
    .execute(db)
    .await?;
    Ok(())
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::models::{
        ComposeContextPolicy, ComposeContextRequest, CreateEngineJobRunRequest, UpsertThreadRequest,
    };
    use crate::repositories::memory_dream_adjudication::{self as adjudication, Relation};
    use crate::repositories::memory_dream_history::{timeline, TimelineScope};
    use crate::repositories::{control_plane, derived_events, generation_commits as registry};
    use crate::repositories::{summaries, threads};
    use serde_json::json;

    async fn lease(db: &Db, tenant: &str) -> ScopeLease {
        sqlx::query_as(
            "UPDATE engine_memory_dream_scopes SET lease_token=$2,lease_expires_at=now()+interval '1 minute' \
             WHERE tenant_id=$1 RETURNING scope_id,input_revision,lease_token",
        )
        .bind(tenant)
        .bind(Uuid::new_v4())
        .fetch_one(db)
        .await
        .unwrap()
    }

    #[tokio::test]
    async fn queue_age_tracks_unpublished_work_across_retries_and_new_input() {
        let Ok(url) = std::env::var("MEMORY_ENGINE_DATABASE_URL") else {
            return;
        };
        let db = Db::connect(&url).await.unwrap();
        let tenant = format!("dream-age-{}", Uuid::new_v4());
        let enqueue = || {
            sqlx::query(
                "SELECT engine_memory_dream_enqueue('thread',$1,'test','thread','__none__')",
            )
            .bind(&tenant)
            .execute(&db)
        };
        let read_queue = || {
            sqlx::query_as::<
                _,
                (
                    Option<chrono::DateTime<chrono::Utc>>,
                    chrono::DateTime<chrono::Utc>,
                ),
            >(
                "SELECT pending_since,ready_at FROM engine_memory_dream_scopes WHERE tenant_id=$1"
            )
            .bind(&tenant)
            .fetch_one(&db)
        };

        enqueue().await.unwrap();
        let (original, ready_at) = read_queue().await.unwrap();
        assert!(original.is_some());
        let first = lease(&db, &tenant).await;
        release(&db, &first, true).await.unwrap();
        let (during_retry, next_retry) = read_queue().await.unwrap();
        assert_eq!(during_retry, original);
        assert!(next_retry > ready_at);
        enqueue().await.unwrap();
        assert_eq!(read_queue().await.unwrap().0, original);

        let second = lease(&db, &tenant).await;
        assert!(publish(&db, &second).await.unwrap());
        assert_eq!(read_queue().await.unwrap().0, None);
        let published = sqlx::query_scalar::<_, Option<chrono::DateTime<chrono::Utc>>>(
            "SELECT pending_since FROM engine_memory_dream_versions WHERE scope_id=$1 AND input_revision=$2",
        )
        .bind(second.scope_id)
        .bind(second.input_revision)
        .fetch_one(&db)
        .await
        .unwrap();
        assert_eq!(published, original);

        enqueue().await.unwrap();
        assert!(read_queue().await.unwrap().0 > original);
    }

    pub(crate) async fn published_dream_fixture(db: &Db) -> (ComposeContextRequest, i64, String) {
        let tenant = format!("dream-{}", Uuid::new_v4());
        let source = "test";
        let thread = "same-thread";
        let subject = "agent:dream";
        threads::upsert_thread(
            db,
            thread,
            UpsertThreadRequest {
                tenant_id: tenant.clone(),
                source_id: source.to_owned(),
                subject_id: subject.to_owned(),
                thread_type: "client_agent".to_owned(),
                external_thread_id: None,
                title: None,
                labels: Some(vec![
                    "memory-schema:v2".to_owned(),
                    subject.to_owned(),
                    "thread-kind:agent_conversation".to_owned(),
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

        let request = ComposeContextRequest {
            tenant_id: tenant.clone(),
            source_id: source.to_owned(),
            subject_id: Some(subject.to_owned()),
            context_project_subject_id: Some("project:one".to_owned()),
            thread_id: thread.to_owned(),
            query_text: Some("verification 91 deployment handoff".to_owned()),
            current_turn_id: None,
            model_capability_revision: "dream-contract".to_owned(),
            runtime_context_assertion: "dream-contract".to_owned(),
            policy: ComposeContextPolicy {
                max_memory_tokens: 24_576,
                max_recent_record_tokens: 8_192,
                max_thread_summary_tokens: 8_192,
                max_project_memory_tokens: 8_192,
                max_agent_memory_tokens: 4_096,
            },
        };

        let insert = |id: &'static str, evidence: &'static str| {
            let tenant = tenant.as_str();
            async move {
                let summary = summaries::insert_test_thread_summary(
                    db,
                    tenant,
                    source,
                    thread,
                    subject,
                    "Completed",
                    None,
                    None,
                    1,
                    Some("project:one"),
                )
                .await
                .unwrap();
                sqlx::query(
                    "UPDATE engine_summaries SET payload_schema='memory_payload_v1',structured_payload='{}' \
                     WHERE tenant_id=$1 AND source_id=$2 AND id=$3",
                )
                .bind(tenant)
                .bind(source)
                .bind(&summary.id)
                .execute(db)
                .await
                .unwrap();
                sqlx::query(
                    "INSERT INTO engine_memory_fact_projections(tenant_id,source_id,fact_id,output_kind,output_id, \
                     scope_kind,scope_key,project_partition_key,fact_key,normalized_value_hash,searchable_text, \
                     status,confidence,source_refs,fact_value) VALUES \
                     ($1,$2,$3,'thread_summary',$4,'thread',$5,'project:one','verification.result','same-hash', \
                     'completed verification.result passed 91','active','tool_evidence',jsonb_build_array($6::text), \
                     to_jsonb('PASSED 91'::text))",
                )
                .bind(tenant)
                .bind(source)
                .bind(id)
                .bind(summary.id)
                .bind(thread)
                .bind(evidence)
                .execute(db)
                .await
                .unwrap();
            }
        };
        insert("a", "record-1").await;
        let first = lease(db, &tenant).await;
        insert("b", "record-1").await;
        insert("c", "record-2").await;
        assert!(!publish(db, &first).await.unwrap());
        release(db, &first, false).await.unwrap();

        let second = lease(db, &tenant).await;
        assert!(publish(db, &second).await.unwrap());
        assert!(!publish(db, &second).await.unwrap());
        let members = sqlx::query_as::<_, (String, String)>(
            "SELECT fact_id,canonical_id FROM engine_memory_dream_current_members \
             WHERE tenant_id=$1 AND source_id=$2 ORDER BY fact_id",
        )
        .bind(&tenant)
        .bind(source)
        .fetch_all(db)
        .await
        .unwrap();
        assert_eq!(members.len(), 3);
        assert_eq!(members[0].1, members[1].1);
        assert_ne!(members[0].1, members[2].1);
        insert("d", "record-3").await;
        insert("e", "record-4").await;
        sqlx::query(
            "UPDATE engine_memory_fact_projections SET fact_key='deployment.status', \
                    fact_value=to_jsonb(CASE WHEN fact_id='d' THEN 'awaiting validation' ELSE 'validated and released' END), \
                    observed_at=CASE WHEN fact_id='d' THEN '2026-12-09T10:00:00Z'::timestamptz \
                                     ELSE '2026-12-10T10:00:00Z'::timestamptz END \
             WHERE tenant_id=$1 AND source_id=$2 AND fact_id IN ('d','e')",
        )
        .bind(&tenant).bind(source).execute(db).await.unwrap();
        insert("f", "record-5").await;
        insert("g", "record-6").await;
        sqlx::query(
            "UPDATE engine_memory_fact_projections SET fact_key='deployment.handoff', \
                    fact_value=to_jsonb(CASE WHEN fact_id='f' THEN 'handoff approved' ELSE 'handoff blocked' END), \
                    observed_at='2026-12-10T10:00:00Z'::timestamptz \
             WHERE tenant_id=$1 AND source_id=$2 AND fact_id IN ('f','g')",
        )
        .bind(&tenant).bind(source).execute(db).await.unwrap();
        let latest = lease(db, &tenant).await;
        assert!(publish(db, &latest).await.unwrap());
        let events = derived_events::claim_publish_batch_for_scope(
            db,
            "dream-test",
            30,
            30,
            Some(&tenant),
            Some(source),
        )
        .await
        .unwrap();
        assert!(events.iter().any(|event| event.event_kind
            == "memory_dream_adjudication_requested"
            && event.dispatch_version == latest.input_revision));
        for event in events {
            assert!(derived_events::mark_published(db, &event).await.unwrap());
        }
        let claim = adjudication::claim_in_scope(db, Some(latest.scope_id))
            .await
            .unwrap()
            .unwrap();
        let decisions: Vec<_> = adjudication::candidates(db, &claim)
            .await
            .unwrap()
            .into_iter()
            .map(|pair| {
                let relation = match (pair.left.id.as_str(), pair.right.id.as_str()) {
                    ("d", "e") => Relation::LeftSuperseded,
                    ("f", "g") => Relation::Conflict,
                    _ => Relation::Distinct,
                };
                (pair, relation)
            })
            .collect();
        assert!(decisions
            .iter()
            .any(|(_, decision)| *decision == Relation::LeftSuperseded));
        assert!(decisions
            .iter()
            .any(|(_, decision)| *decision == Relation::Conflict));
        let job = control_plane::create_job_run(
            db,
            CreateEngineJobRunRequest {
                job_type: "dream_adjudication".into(),
                trigger_type: "scheduler".into(),
                tenant_id: Some(tenant.clone()),
                source_id: Some(source.into()),
                thread_id: Some(thread.into()),
                subject_id: None,
                thread_label: None,
                metadata: None,
            },
        )
        .await
        .unwrap();
        let manifest = json!({
            "schema_version":"memory_generation_input_v1",
            "digest_algorithm":"sha256",
            "canonicalizer_revision":"canonical-json-v1",
            "inputs":decisions.iter().enumerate().map(|(index,(pair,_))|
               json!({"id":index.to_string(),"left":pair.left.id,"right":pair.right.id})
            ).collect::<Vec<_>>()
        });
        let digest = format!("sha256:{}", "b".repeat(64));
        let config = json!({
            "generation_profile":adjudication::POLICY_REVISION,"prompt_checksum":"test-prompt",
            "pipeline_revision":adjudication::POLICY_REVISION,"model_provider":"test","model_id":"test",
            "tokenizer_id":"test","policy_checksum":"test-policy",
            "scope_id":latest.scope_id,"input_revision":latest.input_revision
        });
        let prepared = registry::prepare_dream_generation(
            db,
            registry::PrepareGeneration {
                tenant_id: &tenant,
                source_id: source,
                job_run_id: &job.id,
                generation_step_key: "dream-test",
                generation_kind: "dream_adjudication",
                input_digest: &digest,
                input_manifest: &manifest,
                config_snapshot: &config,
                project_partition_key: Some("project:one"),
            },
        )
        .await
        .unwrap();
        let generation = registry::claim_generation(
            db,
            &tenant,
            source,
            &prepared.generation_id,
            "dream-test",
            30,
        )
        .await
        .unwrap()
        .unwrap();
        assert!(adjudication::publish(db, &claim, &generation, &decisions)
            .await
            .unwrap());
        assert!(!adjudication::publish(db, &claim, &generation, &decisions)
            .await
            .unwrap());
        let recall = sqlx::query_scalar::<_, String>(
            "SELECT fact_id FROM engine_memory_dream_recall_facts \
             WHERE tenant_id=$1 AND source_id=$2 AND fact_key='deployment.status'",
        )
        .bind(&tenant)
        .bind(source)
        .fetch_all(db)
        .await
        .unwrap();
        assert_eq!(recall, ["e"]);
        let history = |as_of| {
            timeline(
                db,
                TimelineScope {
                    tenant: &tenant,
                    source,
                    id: latest.scope_id,
                    fact_key: Some("deployment.status"),
                    as_of,
                    limit: 20,
                },
            )
        };
        let rows = history(None).await.unwrap();
        assert_eq!(rows[0].replaces, ["d"]);
        assert_eq!(rows[1].state, "superseded");
        let yesterday = history(Some("2026-12-09T12:00:00Z".parse().unwrap()))
            .await
            .unwrap();
        assert_eq!(yesterday.len(), 1);
        assert_eq!(yesterday[0].fact_id, "d");
        assert_eq!(yesterday[0].state, "active");
        assert!(timeline(
            db,
            TimelineScope {
                tenant: "another-tenant",
                source,
                id: latest.scope_id,
                fact_key: None,
                as_of: None,
                limit: 20,
            }
        )
        .await
        .unwrap()
        .is_empty());

        (request, latest.scope_id, generation.generation_id)
    }

    #[tokio::test]
    async fn stale_dream_cannot_publish_and_erasure_invalidates_a_published_version() {
        let Ok(url) = std::env::var("MEMORY_ENGINE_DATABASE_URL") else {
            return;
        };
        let db = sqlx::PgPool::connect(&url).await.unwrap();
        let (request, scope_id, generation_id) = published_dream_fixture(&db).await;
        let tenant = request.tenant_id.as_str();
        let source = request.source_id.as_str();
        let thread = request.thread_id.as_str();
        crate::repositories::erasure::erase_thread(&db, tenant, source, thread, "user_delete")
            .await
            .unwrap();
        let surviving = sqlx::query_scalar::<_, i64>(
            "SELECT count(*) FROM engine_memory_dream_members WHERE tenant_id=$1 AND source_id=$2",
        )
        .bind(tenant)
        .bind(source)
        .fetch_one(&db)
        .await
        .unwrap();
        assert_eq!(surviving, 0);
        assert!(
            registry::get_generation(&db, tenant, source, &generation_id)
                .await
                .unwrap()
                .is_none()
        );
        assert!(timeline(
            &db,
            TimelineScope {
                tenant,
                source,
                id: scope_id,
                fact_key: None,
                as_of: None,
                limit: 20,
            }
        )
        .await
        .unwrap()
        .is_empty());
    }
}
