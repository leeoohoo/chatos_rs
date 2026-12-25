// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Manual benchmark using an isolated migrated PostgreSQL database and a real Host.
//! Only the external identity endpoint is a stub. The legacy case suppresses the
//! optional request flag so the SDK exercises its existing process-page fallback.

use super::*;
use axum::{middleware, routing::get, Json, Router};
use serde_json::{json, Value};
use std::{
    process::Stdio,
    sync::atomic::{AtomicBool, AtomicUsize, Ordering::Relaxed},
    time::Instant,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    process::{Child, Command},
};
use uuid::Uuid;

#[derive(Default)]
struct Counters {
    legacy: AtomicBool,
    requests: AtomicUsize,
    bytes: AtomicUsize,
}

async fn serve(router: Router) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    format!("http://{address}")
}

async fn memory_url(tenant: &str, pool: crate::db::Db, stats: Arc<Counters>) -> String {
    let user = json!({"principal":{"user_id":tenant, "principal_type":"human_user"}});
    let auth = Router::new().route("/api/auth/verify", get(async move || Json(user)));
    let mut state = test_state().await;
    let inner = Arc::get_mut(&mut state).unwrap();
    inner.pool = pool;
    inner.config.user_service_base_url = serve(auth).await;
    let router = build_public_router(state).layer(middleware::from_fn(
        move |mut req: Request<Body>, next: middleware::Next| {
            let stats = stats.clone();
            async move {
                if stats.legacy.load(Relaxed) {
                    let uri = req
                        .uri()
                        .to_string()
                        .replace("include_transcript=true", "include_transcript=false");
                    *req.uri_mut() = uri.parse().unwrap();
                }
                let response = next.run(req).await;
                use axum::body::HttpBody;
                let size = response.body().size_hint().exact().expect("JSON size");
                stats.bytes.fetch_add(size as usize, Relaxed);
                stats.requests.fetch_add(1, Relaxed);
                response
            }
        },
    ));
    format!("{}/api/memory-engine/v1", serve(router).await)
}

async fn seed(pool: &crate::db::Db, tenant: &str) {
    const THREAD: &str = "client-agent:agent:jiguli";
    sqlx::query("INSERT INTO engine_threads(id,tenant_id,source_id,subject_id,thread_type,status,created_at,updated_at,data)
        VALUES($1,$2,'chatos','agent:jiguli','main_chat','active',now(),now(),'{}')")
        .bind(THREAD).bind(tenant).execute(pool).await.unwrap();
    sqlx::query(
        "WITH src AS (
           SELECT n||'-'||i AS id, $1::text thread_id, $2::text tenant_id, 'chatos' source_id,
             CASE i WHEN 0 THEN 'user' WHEN 2 THEN 'tool' ELSE 'assistant' END role,
             'message' record_type, 'ignored' summary_status,
             TIMESTAMPTZ '2026-01-01' + (4*n+i)*interval '1 second' AS created_at,
             repeat('x',CASE i WHEN 2 THEN 4096 WHEN 3 THEN 1024 ELSE 128 END) AS content,
             jsonb_build_object('conversation_id','bench','conversation_turn_id','turn-'||n) metadata
           FROM generate_series(1,2000) n CROSS JOIN generate_series(0,3) i)
         INSERT INTO engine_records(id,thread_id,tenant_id,source_id,role,record_type,summary_status,created_at,data)
         SELECT id,thread_id,tenant_id,source_id,role,record_type,summary_status,created_at,to_jsonb(src) FROM src")
        .bind(THREAD).bind(tenant).execute(pool).await.unwrap();
    sqlx::query(
        "WITH src AS (
           SELECT 'compact-'||u.id AS id, u.thread_id,u.tenant_id,u.source_id,u.record_type,
             u.data #>> '{metadata,conversation_turn_id}' AS turn_id, u.id user_record_id,
             u.created_at user_created_at, u.data user_record, a.data final_assistant_record,
             true has_process, 1 tool_call_count, 0 thinking_count, 2 process_message_count, now() updated_at
           FROM engine_records u JOIN engine_records a
             ON a.tenant_id=u.tenant_id AND a.source_id=u.source_id AND a.id=split_part(u.id,'-',1)||'-3'
           WHERE u.tenant_id=$1 AND u.role='user')
         INSERT INTO engine_compact_turns(id,thread_id,tenant_id,source_id,record_type,turn_id,
           user_record_id,user_created_at,updated_at,data)
         SELECT id,thread_id,tenant_id,source_id,record_type,turn_id,user_record_id,user_created_at,
           updated_at,to_jsonb(src) FROM src")
        .bind(tenant).execute(pool).await.unwrap();
}

async fn request(child: &mut Child, id: usize, command: Value) -> (Value, usize, u128) {
    let bytes = serde_json::to_vec(&json!({
        "protocol_version":54,"command_id":format!("read-{id:04}"),"command":command
    }))
    .unwrap();
    let input = child.stdin.as_mut().unwrap();
    let start = Instant::now();
    input.write_u32(bytes.len() as u32).await.unwrap();
    input.write_all(&bytes).await.unwrap();
    input.flush().await.unwrap();
    let output = child.stdout.as_mut().unwrap();
    let mut data = Vec::new();
    loop {
        let frame = output.read_u32().await.unwrap();
        let offset = data.len();
        data.resize(offset + (frame & 0x7fff_ffff) as usize, 0);
        output.read_exact(&mut data[offset..]).await.unwrap();
        if frame < 0x8000_0000 {
            break;
        }
    }
    let elapsed = start.elapsed().as_micros();
    let result: Value = serde_json::from_slice(&data).unwrap();
    assert_eq!(result["ok"], true, "{}", result["error"]);
    (result, data.len(), elapsed)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "requires a disposable migrated Memory database and CHATOS_LOCAL_AGENT_HOST_TEST_PATH"]
async fn measure_history_first_page() {
    let exe = std::env::var_os("CHATOS_LOCAL_AGENT_HOST_TEST_PATH").expect("Host binary");
    let pool = crate::repositories::postgres_contract_tests::pool()
        .await
        .expect("PostgreSQL");
    let tenant = Uuid::new_v4().to_string();
    let folder = std::env::temp_dir().join(format!("history-{tenant}"));
    std::fs::create_dir(&folder).unwrap();
    seed(&pool, &tenant).await;
    let stats = Arc::new(Counters::default());
    let url = memory_url(&tenant, pool.clone(), stats.clone()).await;
    let mut child = Command::new(exe)
        .env_clear()
        .env("HOME", &folder)
        .env("CHATOS_MEMORY_ACCESS_TOKEN", "test")
        .arg("--database")
        .arg(folder.join("test.pgstore"))
        .args([
            "--owner-user-id",
            &tenant,
            "--memory-base-url",
            &url,
            "--memory-source-id",
            "chatos",
            "--stdio",
        ])
        .kill_on_drop(true)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    request(&mut child, 0, json!({"type":"create_conversation","owner_user_id":tenant,
        "conversation_id":"bench","title":"Benchmark","resource":{"kind":"contact","resource_id":"jiguli"}})).await;
    let mut reference = None;
    let mut sequence = 0;
    for (legacy, limit, count) in [(true, 10, 40), (false, 10, 40), (false, 100, 20)] {
        stats.legacy.store(legacy, Relaxed);
        let mut samples = Vec::new();
        let mut sizes = (0, 0, 0);
        for sample in 0..count + 4 {
            stats.requests.store(0, Relaxed);
            stats.bytes.store(0, Relaxed);
            sequence += 1;
            let (mut result, size, elapsed) = request(
                &mut child,
                sequence,
                json!({
                    "type":"get_conversation_history","owner_user_id":tenant,
                    "conversation_id":"bench","limit":limit
                }),
            )
            .await;
            let page = result["result"]["page"].take();
            assert_eq!(page["turns"].as_array().unwrap().len(), limit);
            assert_eq!(page["messages"].as_array().unwrap().len(), 3 * limit);
            if limit == 10 {
                assert_eq!(reference.get_or_insert_with(|| page.clone()), &page);
            }
            let requests = stats.requests.load(Relaxed);
            assert_eq!(requests, if legacy { limit + 1 } else { 1 });
            sizes = (requests, stats.bytes.load(Relaxed), size);
            if sample >= 4 {
                samples.push(elapsed);
            }
        }
        samples.sort_unstable();
        println!("legacy={legacy} limit={limit} n={count} p50_us={} p95_us={} requests={} http_body_bytes={} host_bytes={}",
            samples[count/2-1], samples[count*95/100-1],sizes.0,sizes.1,sizes.2);
    }
    // A bad live record on the page boundary must not break the other nine
    // Turns or strand the client at an unusable cursor.
    let affected = sqlx::query(
        "UPDATE engine_records SET data=data-'content' WHERE tenant_id=$1 AND id='1991-1'",
    )
    .bind(&tenant)
    .execute(&pool)
    .await
    .unwrap();
    assert_eq!(affected.rows_affected(), 1);
    let mut command = json!({"type":"get_conversation_history","owner_user_id":tenant,
        "conversation_id":"bench","limit":10});
    let (partial, _, _) = request(&mut child, sequence + 1, command.clone()).await;
    let page = &partial["result"]["page"];
    assert_eq!(page["unavailable_turn_ids"], json!(["turn-1991"]));
    assert_eq!(page["turns"].as_array().unwrap().len(), 9);
    assert_eq!(page["messages"].as_array().unwrap().len(), 27);
    assert!(page["next_before_cursor"].is_string());
    command["before_cursor"] = page["next_before_cursor"].clone();
    let (previous, _, _) = request(&mut child, sequence + 2, command).await;
    let older = &previous["result"]["page"];
    assert_eq!(older["turns"].as_array().unwrap().len(), 10);
    assert_eq!(older["turns"][9]["turn_id"], "turn-1990");
    assert!(older.get("unavailable_turn_ids").is_none());
    println!("corrupt_boundary_turn=1991 healthy_turns=9 older_last=1990");
    child.stdin.take();
    child.wait().await.unwrap();
    std::fs::remove_dir_all(folder).unwrap();
    sqlx::query("DELETE FROM engine_threads WHERE tenant_id=$1")
        .bind(tenant)
        .execute(&pool)
        .await
        .unwrap();
}
