// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use sqlx::FromRow;
use uuid::Uuid;

use crate::db::Db;

const POLICY_REVISION: &str = "evidence-v1";
const MAX_SCOPES_PER_TICK: usize = 8;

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
                   f.observed_at,f.status,split_part(f.searchable_text,' ',1) AS collection, \
                   ARRAY(SELECT value FROM jsonb_array_elements_text(f.source_refs) ORDER BY value) refs \
              FROM engine_memory_dream_scopes scope \
              JOIN engine_memory_fact_projections f \
                ON (f.tenant_id,f.source_id,f.scope_kind,f.scope_key)= \
                   (scope.tenant_id,scope.source_id,scope.scope_kind,scope.scope_key) \
               AND f.project_partition_key IS NOT DISTINCT FROM NULLIF(scope.project_partition_key,'') \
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
                   min(fact_id) OVER (PARTITION BY collection,fact_key,fact_value,observed_at,status,refs, \
                      CASE WHEN fact_value IS NULL OR cardinality(refs)=0 THEN fact_id END) AS anchor \
              FROM scoped_facts \
         ), version AS ( \
            INSERT INTO engine_memory_dream_versions(tenant_id,source_id,scope_id,input_revision, \
                                                    policy_revision,input_count,merged_count) \
            SELECT scope.tenant_id,scope.source_id,$1,$2,$3, \
                   (SELECT count(*) FROM groups),(SELECT count(*) FROM groups WHERE anchor<>fact_id) \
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
    sqlx::query(
        "UPDATE engine_memory_dream_scopes SET published_revision=$2,lease_token=NULL, \
                lease_expires_at=NULL,consecutive_failures=0 WHERE scope_id=$1",
    )
    .bind(lease.scope_id)
    .bind(lease.input_revision)
    .execute(&mut *tx)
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
mod tests {
    use super::*;
    use crate::models::UpsertThreadRequest;
    use crate::repositories::{summaries, threads};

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
    async fn stale_dream_cannot_publish_and_erasure_invalidates_a_published_version() {
        let Ok(url) = std::env::var("MEMORY_ENGINE_DATABASE_URL") else {
            return;
        };
        let db = sqlx::PgPool::connect(&url).await.unwrap();
        let tenant = format!("dream-{}", Uuid::new_v4());
        let source = "test";
        let thread = "same-thread";
        let subject = "agent:dream";
        threads::upsert_thread(
            &db,
            thread,
            UpsertThreadRequest {
                tenant_id: tenant.clone(),
                source_id: source.to_owned(),
                subject_id: subject.to_owned(),
                thread_type: "client_agent".to_owned(),
                external_thread_id: None,
                title: None,
                labels: None,
                metadata: None,
                status: None,
                created_at: None,
                updated_at: None,
                archived_at: None,
            },
        )
        .await
        .unwrap();

        let insert = |id: &'static str, evidence: &'static str| {
            let db = &db;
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
        let first = lease(&db, &tenant).await;
        insert("b", "record-1").await;
        insert("c", "record-2").await;
        assert!(!publish(&db, &first).await.unwrap());
        release(&db, &first, false).await.unwrap();

        let second = lease(&db, &tenant).await;
        assert!(publish(&db, &second).await.unwrap());
        assert!(!publish(&db, &second).await.unwrap());
        let members = sqlx::query_as::<_, (String, String)>(
            "SELECT fact_id,canonical_id FROM engine_memory_dream_current_members \
             WHERE tenant_id=$1 AND source_id=$2 ORDER BY fact_id",
        )
        .bind(&tenant)
        .bind(source)
        .fetch_all(&db)
        .await
        .unwrap();
        assert_eq!(members.len(), 3);
        assert_eq!(members[0].1, members[1].1);
        assert_ne!(members[0].1, members[2].1);

        crate::repositories::erasure::erase_thread(&db, &tenant, source, thread, "user_delete")
            .await
            .unwrap();
        let surviving = sqlx::query_scalar::<_, i64>(
            "SELECT count(*) FROM engine_memory_dream_members WHERE tenant_id=$1 AND source_id=$2",
        )
        .bind(&tenant)
        .bind(source)
        .fetch_one(&db)
        .await
        .unwrap();
        assert_eq!(surviving, 0);
    }
}
