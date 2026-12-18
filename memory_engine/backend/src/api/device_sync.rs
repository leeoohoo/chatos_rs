// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Authenticated opaque log. This module never receives private keys or
//! invokes AI services. The public account token and device proof are both required.
use super::memory_auth::{self, MemoryAuthContext};
use axum::{
    body::Body,
    extract::{DefaultBodyLimit, State},
    http::{Request as HttpRequest, StatusCode},
    middleware::{self, Next},
    response::Response as HttpResponse,
    routing::{get, post},
    Extension, Json, Router,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use memory_engine_sdk::replication::*;
use ring::signature::{UnparsedPublicKey, ED25519};
use sqlx::PgPool;
use uuid::Uuid;

type Fail = StatusCode;
const BAD: Fail = StatusCode::BAD_REQUEST;
const DENIED: Fail = StatusCode::FORBIDDEN;
const CONFLICT: Fail = StatusCode::CONFLICT;
const UNAVAILABLE: Fail = StatusCode::SERVICE_UNAVAILABLE;

pub(super) fn routes<S: Clone + Send + Sync + 'static>(pool: PgPool) -> Router<S> {
    Router::new()
        .route(SYNC_PATH, post(sync))
        .layer(DefaultBodyLimit::max(PACKET_LIMIT))
        .layer(Extension(pool))
}

async fn sync(
    Extension(pool): Extension<PgPool>,
    auth: MemoryAuthContext,
    Json(signed): Json<Signed>,
) -> Result<Json<Response>, Fail> {
    let MemoryAuthContext::User(user) = auth else {
        return Err(DENIED);
    };
    if user.principal_type != "human_user"
        || user.user_id.as_deref() != Some(signed.request.owner.as_str())
    {
        return Err(DENIED);
    }
    validate(&signed)?;
    execute(&pool, signed.request).await.map(Json)
}

fn bytes<const N: usize>(value: &str) -> Result<[u8; N], Fail> {
    B64.decode(value)
        .map_err(|_| BAD)?
        .try_into()
        .map_err(|_| BAD)
}
fn verify(key: &str, message: &[u8], sig: &str) -> Result<(), Fail> {
    UnparsedPublicKey::new(&ED25519, bytes::<32>(key)?)
        .verify(message, &bytes::<64>(sig)?)
        .map_err(|_| DENIED)
}
fn validate(signed: &Signed) -> Result<(), Fail> {
    let q = &signed.request;
    if q.source != "chatos"
        || q.owner.is_empty()
        || q.owner.len() > 256
        || q.issued.abs_diff(chrono::Utc::now().timestamp()) > CLOCK_SKEW_SECONDS
        || Uuid::parse_str(&q.request_id).is_err()
    {
        return Err(BAD);
    }
    bytes::<32>(&q.vault)?;
    verify(
        &q.device,
        &q.signing_bytes().map_err(|_| BAD)?,
        &signed.signature,
    )?;
    match &q.action {
        Action::Enroll { certificate } => verify(
            &q.vault,
            &certificate_bytes(&q.owner, &q.source, &q.vault, &q.device).map_err(|_| BAD)?,
            certificate,
        )?,
        Action::Revoke { target } => {
            bytes::<32>(target)?;
        }
        Action::Exchange { after, events } => {
            if *after < 0 || events.len() > PAGE_LIMIT {
                return Err(BAD);
            }
        }
    }
    Ok(())
}

async fn execute(pool: &PgPool, q: Request) -> Result<Response, Fail> {
    let (owner, source) = (&q.owner, &q.source);
    let mut tx = pool.begin().await.map_err(|_| UNAVAILABLE)?;
    let enroll = matches!(q.action, Action::Enroll { .. });
    if enroll {
        sqlx::query("INSERT INTO device_sync_vaults(owner_id,source_id,vault) VALUES($1,$2,$3) ON CONFLICT DO NOTHING")
            .bind(owner).bind(source).bind(&q.vault).execute(&mut *tx).await.map_err(|_|UNAVAILABLE)?;
    }
    let (vault, mut head) = sqlx::query_as::<_, (String, i64)>(
        "SELECT vault,head FROM device_sync_vaults WHERE owner_id=$1 AND source_id=$2 FOR UPDATE",
    )
    .bind(owner)
    .bind(source)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| UNAVAILABLE)?
    .ok_or(DENIED)?;
    if vault != q.vault {
        return Err(CONFLICT);
    }
    if enroll {
        sqlx::query("INSERT INTO device_sync_members(owner_id,source_id,device) VALUES($1,$2,$3) ON CONFLICT DO NOTHING")
            .bind(owner).bind(source).bind(&q.device).execute(&mut *tx).await.map_err(|_|UNAVAILABLE)?;
    }
    let active=sqlx::query_scalar::<_,bool>("SELECT NOT revoked FROM device_sync_members WHERE owner_id=$1 AND source_id=$2 AND device=$3")
        .bind(owner).bind(source).bind(&q.device).fetch_optional(&mut *tx).await.map_err(|_|UNAVAILABLE)?;
    if active != Some(true) {
        return Err(DENIED);
    }
    let mut result = Response {
        request_id: q.request_id,
        ..Default::default()
    };
    match q.action {
        Action::Enroll{..} => {}
        Action::Revoke{target} => {
            if sqlx::query("UPDATE device_sync_members SET revoked=TRUE WHERE owner_id=$1 AND source_id=$2 AND device=$3")
                .bind(owner).bind(source).bind(target).execute(&mut *tx).await.map_err(|_|UNAVAILABLE)?.rows_affected()!=1 {
                return Err(BAD);
            }
        }
        Action::Exchange{after,events}=>{
            if after>head{return Err(CONFLICT)}
            for evt in events {
                let id=Uuid::parse_str(&evt.op).map_err(|_|BAD)?;
                let cipher=B64.decode(evt.ciphertext).map_err(|_|BAD)?;
                if !(16..=MAX_CIPHERTEXT).contains(&cipher.len()) || id.to_string()!=evt.op {return Err(BAD)}
                // Nonces change on retry. The authenticated op ID, rather than a
                // ciphertext digest, is the immutable idempotency key.
                let next=head.checked_add(1).ok_or(CONFLICT)?;
                let inserted=sqlx::query("INSERT INTO device_sync_events(owner_id,source_id,seq,op,nonce,ciphertext)
                    VALUES($1,$2,$3,$4,$5,$6) ON CONFLICT(owner_id,source_id,op) DO NOTHING")
                    .bind(owner).bind(source).bind(next).bind(id).bind(bytes::<12>(&evt.nonce)?.as_slice())
                    .bind(cipher).execute(&mut *tx).await.map_err(|_|UNAVAILABLE)?.rows_affected();
                if inserted>0 {head=next}
                result.acknowledged.push(evt.op);
            }
            sqlx::query("UPDATE device_sync_vaults SET head=$3 WHERE owner_id=$1 AND source_id=$2")
                .bind(owner).bind(source).bind(head).execute(&mut *tx).await.map_err(|_|UNAVAILABLE)?;
            sqlx::query("UPDATE device_sync_members SET acknowledged=GREATEST(acknowledged,$4) WHERE owner_id=$1 AND source_id=$2 AND device=$3")
                .bind(owner).bind(source).bind(&q.device).bind(after).execute(&mut *tx).await.map_err(|_|UNAVAILABLE)?;
            let rows=sqlx::query_as::<_,(i64,Uuid,Vec<u8>,Vec<u8>)>("WITH page AS (
                SELECT seq,sum(octet_length(ciphertext)) OVER(ORDER BY seq) AS total FROM (
                    SELECT seq,ciphertext FROM device_sync_events WHERE owner_id=$1 AND source_id=$2 AND seq>$3 ORDER BY seq LIMIT $4
                ) p)
                SELECT e.seq,e.op,e.nonce,e.ciphertext FROM page p JOIN device_sync_events e ON p.seq=e.seq
                WHERE e.owner_id=$1 AND e.source_id=$2 AND p.total<=$5 ORDER BY e.seq")
                .bind(owner).bind(source).bind(after).bind(PAGE_LIMIT as i64).bind(MAX_CIPHERTEXT as i64)
                .fetch_all(&mut *tx).await.map_err(|_|UNAVAILABLE)?;
            result.events=rows.into_iter().map(|(seq,id,n,c)|(seq,SealedEvent{
                op:id.to_string(),nonce:B64.encode(n),ciphertext:B64.encode(c)
            })).collect();
        }
    }
    result.head = head;
    result.devices=sqlx::query_scalar("SELECT device FROM device_sync_members WHERE owner_id=$1 AND source_id=$2 AND NOT revoked ORDER BY device LIMIT 65")
        .bind(owner).bind(source).fetch_all(&mut *tx).await.map_err(|_|UNAVAILABLE)?;
    if result.devices.len() > 64 {
        return Err(CONFLICT);
    }
    tx.commit().await.map_err(|_| UNAVAILABLE)?;
    Ok(result)
}

// The relay-only deployment skips legacy configuration, model resolvers,
// worker queues, internal operator endpoints and model-service permissions.
#[derive(Clone)]
struct Auth {
    base: String,
    http: reqwest::Client,
}
async fn authenticate(
    State(state): State<Auth>,
    mut req: HttpRequest<Body>,
    next: Next,
) -> Result<HttpResponse, Fail> {
    let token = memory_auth::bearer_token_from_request(&req)
        .map_err(|_| StatusCode::UNAUTHORIZED)?
        .ok_or(StatusCode::UNAUTHORIZED)?;
    let (principal, refresh) =
        memory_auth::verify_user_service_principal(&token, &state.base, &state.http)
            .await
            .map_err(|(status, _)| status)?;
    req.extensions_mut()
        .insert(MemoryAuthContext::User(principal));
    let mut response = next.run(req).await;
    memory_auth::attach_refreshed_access_token(&mut response, refresh)
        .map_err(|(status, _)| status)?;
    Ok(response)
}

pub(crate) async fn serve() -> Result<(), String> {
    let required = |key: &str| {
        std::env::var(key)
            .ok()
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| format!("missing {key}"))
    };
    let config = chatos_postgres::PostgresConfig::new(required("MEMORY_ENGINE_DATABASE_URL")?)
        .and_then(|v| v.with_application_name("memory-sync"))
        .map_err(|e| e.to_string())?;
    let pool = chatos_postgres::connect(&config)
        .await
        .map_err(|e| e.to_string())?;
    sqlx::query(
        "SELECT 1 FROM device_sync_vaults, device_sync_members, device_sync_events LIMIT 0",
    )
    .execute(&pool)
    .await
    .map_err(|_| "apply device sync migration 0057 first")?;
    let auth = Auth {
        base: required("MEMORY_ENGINE_USER_SERVICE_BASE_URL")?,
        http: reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(std::time::Duration::from_secs(10))
            .build()
            .map_err(|e| e.to_string())?,
    };
    let app = routes(pool)
        .route_layer(middleware::from_fn_with_state(auth, authenticate))
        .route("/health", get(super::health_api::health));
    let port = required("MEMORY_ENGINE_PORT")?
        .parse::<u16>()
        .map_err(|_| "invalid port")?;
    let listener = tokio::net::TcpListener::bind((required("MEMORY_ENGINE_HOST")?, port))
        .await
        .map_err(|e| e.to_string())?;
    let _registration =
        chatos_service_runtime::register_current_service("memory-engine", port, "/health").await;
    axum::serve(listener, app).await.map_err(|e| e.to_string())
}
