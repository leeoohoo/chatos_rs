// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Available only in the legacy public router. Never expose this path on a relay.
use super::memory_auth::MemoryAuthContext;
use axum::{http::StatusCode, routing::post, Extension, Json, Router};
use memory_engine_sdk::archive::{Cursor, Page, PAGE_SIZE, PATH};
use serde::Deserialize;
use sqlx::PgPool;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HistoryRequest {
    owner: String,
    cursor: Option<Cursor>,
}

pub(super) fn routes<S: Clone + Send + Sync + 'static>(pool: PgPool) -> Router<S> {
    Router::new()
        .route(PATH, post(export))
        .layer(Extension(pool))
}

async fn export(
    Extension(pool): Extension<PgPool>,
    auth: MemoryAuthContext,
    Json(request): Json<HistoryRequest>,
) -> Result<Json<Page>, StatusCode> {
    let MemoryAuthContext::User(user) = auth else {
        return Err(StatusCode::FORBIDDEN);
    };
    if user.principal_type != "human_user"
        || request.owner.is_empty()
        || user.user_id.as_deref() != Some(request.owner.as_str())
    {
        return Err(StatusCode::FORBIDDEN);
    }
    page(&pool, request.owner, request.cursor).await.map(Json)
}

// No arbitrary metadata, hidden content, tools, summaries, task state or withheld evidence.
// JSON text is kept verbatim so the client can verify PostgreSQL's digest byte-for-byte.
const PROJECT: &str = r#"
SELECT r.id COLLATE "C" AS id,json_build_object(
    'id',r.id,'thread',r.thread_id,'conversation',coalesce(nullif(r.data#>>'{metadata,conversation_id}',''),r.thread_id),
    'project',coalesce(nullif(r.project_partition_key,''),'__none__'),'role',r.role,'text',r.data->>'content',
    'created_at',to_char(r.created_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'))::text AS line
FROM engine_memory_input_records r
JOIN engine_threads t ON (t.tenant_id,t.source_id,t.id)=(r.tenant_id,r.source_id,r.thread_id)
WHERE r.tenant_id=$1 AND r.source_id='chatos' AND t.recall_eligible AND t.archived_at IS NULL
  AND r.role IN ('user','assistant') AND r.record_type='message'
  AND r.data#>>'{metadata,hidden}' IS DISTINCT FROM 'true'
  AND r.data#>>'{metadata,type}' IS DISTINCT FROM 'session_summary'
  AND r.data#>>'{metadata,thread_kind}' IN ('main_chat','agent_conversation','agent_task','todo_execution','client_agent')
  AND coalesce(r.data->'structured_payload','null'::jsonb)='null'::jsonb
  AND coalesce(r.data#>'{metadata,tool_calls}','null'::jsonb) IN ('null'::jsonb,'[]'::jsonb)
  AND jsonb_typeof(r.data->'content')='string' AND btrim(r.data->>'content')<>''
  AND octet_length(r.data->>'content')<=524288
"#;
const UNAVAILABLE: StatusCode = StatusCode::SERVICE_UNAVAILABLE;
async fn page(pool: &PgPool, owner: String, cursor: Option<Cursor>) -> Result<Page, StatusCode> {
    let mut tx = pool.begin().await.map_err(|_| UNAVAILABLE)?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
        .execute(&mut *tx)
        .await
        .map_err(|_| UNAVAILABLE)?;
    let epoch:i64=sqlx::query_scalar("SELECT coalesce((SELECT revision FROM engine_memory_recall_epochs WHERE tenant_id=$1 AND source_id='chatos'),0)")
        .bind(&owner).fetch_one(&mut *tx).await.map_err(|_|UNAVAILABLE)?;
    if cursor.as_ref().is_some_and(|c| {
        c.epoch != epoch || c.after.len() > 1024 || c.digest.len() != 64 || c.total < 0
    }) {
        return Err(StatusCode::CONFLICT);
    }
    let after = cursor.as_ref().map(|v| v.after.clone());
    let query =
        format!(r#"SELECT line FROM ({PROJECT}) p WHERE id>$2 COLLATE "C" ORDER BY id LIMIT $3"#);
    let rows = sqlx::query_scalar::<_, String>(sqlx::AssertSqlSafe(query))
        .bind(&owner)
        .bind(after.as_deref().unwrap_or(""))
        .bind(PAGE_SIZE as i64 + 1)
        .fetch_all(&mut *tx)
        .await
        .map_err(|_| UNAVAILABLE)?;
    let mut lines = Vec::new();
    let mut size = 0usize;
    let mut more = false;
    for row in rows {
        size += row.len();
        if lines.len() == PAGE_SIZE || (!lines.is_empty() && size > 2 * 1024 * 1024) {
            more = true;
            break;
        }
        lines.push(row);
    }
    let (total, digest) = if let Some(c) = cursor.as_ref().filter(|_| more) {
        (c.total, c.digest.clone())
    } else {
        let sql=format!("SELECT count(*),encode(sha256(coalesce(string_agg(sha256(convert_to(line,'UTF8')), ''::bytea ORDER BY id),''::bytea)),'hex') FROM ({PROJECT}) p");
        let manifest = sqlx::query_as::<_, (i64, String)>(sqlx::AssertSqlSafe(sql))
            .bind(&owner)
            .fetch_one(&mut *tx)
            .await
            .map_err(|_| UNAVAILABLE)?;
        if cursor.is_some_and(|c| c.total != manifest.0 || c.digest != manifest.1) {
            return Err(StatusCode::CONFLICT);
        }
        manifest
    };
    tx.commit().await.map_err(|_| UNAVAILABLE)?;
    Ok(Page {
        owner,
        source: "chatos".into(),
        after,
        digest,
        total,
        epoch,
        lines,
        more,
    })
}

#[cfg(test)]
mod tests {
    use super::super::memory_auth::MemoryPrincipal;
    use super::*;
    use sha2::{Digest, Sha256};

    #[tokio::test]
    #[ignore = "requires a disposable migrated PostgreSQL database"]
    async fn migrated_postgres_history_is_bound_filtered_and_complete() {
        let url = std::env::var("CHATOS_ARCHIVE_TEST_DATABASE").unwrap();
        let pool = PgPool::connect(&url).await.unwrap();
        let owner = uuid::Uuid::new_v4().to_string();
        let principal = || {
            MemoryAuthContext::User(MemoryPrincipal {
                principal_type: "human_user".into(),
                user_id: Some(owner.clone()),
                role: None,
                owner_user_id: None,
            })
        };
        let request = HistoryRequest {
            owner: "wrong".into(),
            cursor: None,
        };
        assert!(matches!(
            export(Extension(pool.clone()), principal(), Json(request)).await,
            Err(StatusCode::FORBIDDEN)
        ));
        sqlx::query("INSERT INTO engine_threads (id,tenant_id,source_id,subject_id,thread_type,status,created_at,updated_at,data)
            VALUES ($1,$1,'chatos','agent:test','chat','active',now(),now(),'{}')")
            .bind(&owner).execute(&pool).await.unwrap();
        sqlx::query("INSERT INTO engine_records (id,thread_id,tenant_id,source_id,role,record_type,summary_status,created_at,data,project_partition_key)
              SELECT $1||i::text,$1,$1,'chatos','user','message','pending',now(),
                jsonb_build_object('content','test-history','metadata',jsonb_build_object('thread_kind','main_chat','hidden',i=67,'api_key','excluded')),
                '__none__' FROM generate_series(1,67) i")
            .bind(&owner).execute(&pool).await.unwrap();
        sqlx::query("INSERT INTO engine_memory_withheld_records(tenant_id,source_id,record_id) VALUES($1,'chatos',$1||'66')")
            .bind(&owner).execute(&pool).await.unwrap();
        let a = export(
            Extension(pool.clone()),
            principal(),
            Json(HistoryRequest {
                owner: owner.clone(),
                cursor: None,
            }),
        )
        .await
        .unwrap()
        .0;
        assert_eq!(a.total, 65);
        assert!(a.more && a.lines.len() == 64);
        let last: memory_engine_sdk::archive::Entry =
            serde_json::from_str(a.lines.last().unwrap()).unwrap();
        let cursor = || {
            Some(Cursor {
                after: last.id.clone(),
                digest: a.digest.clone(),
                total: a.total,
                epoch: a.epoch,
            })
        };
        let b = page(&pool, owner.clone(), cursor()).await.unwrap();
        assert!(!b.more && b.lines.len() == 1);
        let mut h = Sha256::new();
        for line in a.lines.iter().chain(&b.lines) {
            assert!(!line.contains("excluded"));
            h.update(Sha256::digest(line.as_bytes()));
        }
        assert_eq!(hex::encode(h.finalize()), b.digest);
        sqlx::query(
            "UPDATE engine_records SET recall_eligible=false WHERE tenant_id=$1 AND id=$1||'1'",
        )
        .bind(&owner)
        .execute(&pool)
        .await
        .unwrap();
        assert!(matches!(
            page(&pool, owner.clone(), cursor()).await,
            Err(StatusCode::CONFLICT)
        ));
    }
}
