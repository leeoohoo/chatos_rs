// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use memory_engine_sdk::SdkCountThreadRecordsRequest;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Mutex,
};

struct AssertionServer {
    base_url: String,
    requests: Arc<Mutex<Vec<(String, String, Value)>>>,
    stop: Arc<AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl AssertionServer {
    fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let base_url = format!("http://{}", listener.local_addr().unwrap());
        let requests = Arc::new(Mutex::new(Vec::new()));
        let captured = requests.clone();
        let stop = Arc::new(AtomicBool::new(false));
        let stopping = stop.clone();
        let thread = std::thread::spawn(move || {
            let mut expected_token = "renewed-token";
            while !stopping.load(Ordering::SeqCst) {
                let (mut stream, _) = match listener.accept() {
                    Ok(connection) => connection,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("accept request: {error}"),
                };
                stream.set_nonblocking(false).unwrap();
                stream
                    .set_read_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                let mut reader = BufReader::new(&stream);
                let mut first = String::new();
                reader.read_line(&mut first).unwrap();
                let path = first.split_whitespace().nth(1).unwrap().to_string();
                let mut authorization = String::new();
                let mut length = 0;
                loop {
                    let mut line = String::new();
                    reader.read_line(&mut line).unwrap();
                    if line == "\r\n" || line.is_empty() {
                        break;
                    }
                    if let Some((name, value)) = line.split_once(':') {
                        if name.eq_ignore_ascii_case("authorization") {
                            authorization = value.trim().to_string();
                        }
                        if name.eq_ignore_ascii_case("content-length") {
                            length = value.trim().parse().unwrap();
                        }
                    }
                }
                let mut bytes = vec![0; length];
                reader.read_exact(&mut bytes).unwrap();
                let body: Value = if bytes.is_empty() {
                    Value::Null
                } else {
                    serde_json::from_slice(&bytes).unwrap()
                };
                captured
                    .lock()
                    .unwrap()
                    .push((path.clone(), authorization.clone(), body.clone()));
                let (status, body, header) = if path == "/api/user/auth/refresh" {
                    assert_eq!(authorization, "Bearer expired-token");
                    ("200 OK", json!({"token":"renewed-token"}), "")
                } else if authorization != format!("Bearer {expected_token}") {
                    ("401 Unauthorized", json!({"error":"expired"}), "")
                } else if path == "/api/memory/project-history/search" {
                    let lookup: ProjectHistoryQuery =
                        serde_json::from_value(body["lookup"].clone()).unwrap();
                    lookup.validate().unwrap();
                    assert_eq!(body["project_id"], "first");
                    assert_eq!(body["runtime_context_assertion"], "signed-assertion");
                    assert_eq!(lookup.query.as_deref(), Some("最开始"));
                    let page = if let Some(cursor) = lookup.cursor.as_deref() {
                        assert_eq!(cursor, "next-page");
                        json!({"messages":[
                            {"message_id":"page-two","source":"task","task_id":"older-task",
                             "role":"user","created_at":"2026-12-09T06:59:00Z",
                             "text":"最开始的另一条任务消息","attachments":[]}
                        ],"next_cursor":null})
                    } else {
                        json!({"messages":[
                            {"message_id":"main-message","source":"conversation","role":"user",
                             "created_at":"2026-12-09T07:00:00Z","text":"最开始的主会话","attachments":[]},
                            {"message_id":"task-message","source":"task","task_id":"older-task",
                             "role":"assistant","created_at":"2026-12-09T07:01:00Z","text":"最开始的任务",
                             "attachments":[{"attachment_id":"older-image","display_name":"old.png","media_type":"image/png"}]}
                        ],"next_cursor":"next-page"})
                    };
                    ("200 OK", page, "")
                } else if path.starts_with("/api/memory/") {
                    expected_token = "rotated-token";
                    (
                        "200 OK",
                        json!({"count":0}),
                        "x-access-token: rotated-token\r\n",
                    )
                } else {
                    assert_eq!(path, "/api/local/runtime-context-assertions");
                    (
                        "200 OK",
                        json!({
                            "runtime_context_assertion":"signed-assertion",
                            "source_id":body["source_id"],
                            "canonical_agent_subject_id":body["canonical_agent_subject_id"],
                            "thread_id":body["thread_id"],
                            "project_partition_key":body["project_id"].as_str().map(|id| format!("project:{id}")).unwrap_or_else(|| "__none__".into()),
                            "runtime_identity_revision":"revision-1"
                        }),
                        "",
                    )
                };
                let body = body.to_string();
                // A rejected caller may close as soon as it receives the status.
                let _ = write!(stream, "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n{header}Connection: close\r\n\r\n{body}", body.len());
            }
        });
        Self {
            base_url,
            requests,
            stop,
            thread: Some(thread),
        }
    }
}

#[tokio::test]
async fn project_history_calls_the_assertion_service_and_reads_remote_messages() {
    let server = AssertionServer::start();
    let store = Arc::new(
        chatos_client_storage::PostgresClientStorage::connect_isolated()
            .await
            .unwrap(),
    );
    let services = LocalMemoryRuntimeConfig::new(
        format!("{}/api/memory", server.base_url),
        "chatos",
        Duration::from_secs(2),
    )
    .with_access_token(Some("renewed-token".into()))
    .build_services(store, "owner-1")
    .unwrap();
    let result = services
        .project_history
        .search(
            "owner-1",
            "first",
            "jiguli",
            "client-agent:agent:jiguli",
            ProjectHistoryQuery {
                query: Some("最开始".into()),
                message_id: None,
                cursor: None,
                offset: None,
            },
        )
        .await
        .unwrap();
    assert_eq!(result["messages"][0]["source"], "conversation");
    assert_eq!(result["messages"][1]["task_id"], "older-task");
    assert_eq!(
        result["messages"][1]["attachments"][0]["attachment_id"],
        "older-image"
    );
    assert!(result.get("coverage").is_none());
    let cursor = result["next_cursor"].as_str().unwrap();
    let next = services
        .project_history
        .search(
            "owner-1",
            "first",
            "jiguli",
            "client-agent:agent:jiguli",
            ProjectHistoryQuery {
                query: Some("最开始".into()),
                message_id: None,
                cursor: Some(cursor.into()),
                offset: None,
            },
        )
        .await
        .unwrap();
    assert_eq!(next["messages"][0]["message_id"], "page-two");
    assert!(next["next_cursor"].is_null());
    let requests = server.requests.lock().unwrap();
    assert_eq!(requests.len(), 4);
    assert_eq!(requests[0].0, "/api/local/runtime-context-assertions");
    assert_eq!(requests[0].2["operation"], PROJECT_HISTORY_OPERATION);
    assert_eq!(requests[0].2["project_id"], "first");
    assert_eq!(requests[1].0, "/api/memory/project-history/search");
    assert_eq!(requests[1].2["lookup"]["query"], "最开始");
    assert_eq!(requests[3].2["lookup"]["cursor"], cursor);
    assert_eq!(requests[3].2["lookup"]["query"], "最开始");
}

impl Drop for AssertionServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(thread) = self.thread.take() {
            let result = thread.join();
            if !std::thread::panicking() {
                result.unwrap();
            }
        }
    }
}

#[tokio::test]
async fn assertion_and_memory_share_refresh_and_rotation_across_projects_and_operations() {
    let server = AssertionServer::start();
    let config = LocalMemoryRuntimeConfig::new(
        format!("{}/api/memory", server.base_url),
        "chatos",
        Duration::from_secs(2),
    )
    .with_access_token(Some("expired-token".into()));
    let client = config.build_client().unwrap();
    let provider = LocalConnectorRuntimeContextAssertionProvider::new(
        runtime_context_assertion_endpoint(&config.base_url).unwrap(),
        client.clone(),
    );
    for (index, (project_partition_key, operation)) in [
        ("project:first", "compose"),
        ("project:second", "record_ingest"),
        ("__none__", "summarize"),
        ("project:third", "repair"),
    ]
    .into_iter()
    .enumerate()
    {
        assert_eq!(
            provider
                .issue(RuntimeContextAssertionRequest {
                    principal_id: "owner-1",
                    tenant_id: "owner-1",
                    source_id: "chatos",
                    canonical_agent_subject_id: "agent:jiguli",
                    thread_id: "client-agent:agent:jiguli",
                    project_partition_key,
                    operation,
                })
                .await
                .unwrap(),
            "signed-assertion"
        );
        if index == 0 {
            let result = client
                .count_thread_records(
                    "client-agent:agent:jiguli",
                    &SdkCountThreadRecordsRequest {
                        tenant_id: "owner-1".into(),
                        role: None,
                        record_type: None,
                        summary_status: None,
                    },
                )
                .await
                .unwrap();
            assert_eq!(result, 0);
        }
    }
    let requests = server.requests.lock().unwrap();
    assert_eq!(requests.len(), 7);
    assert_eq!(
        requests
            .iter()
            .filter(|(path, _, _)| path == "/api/user/auth/refresh")
            .count(),
        1
    );
    assert_eq!(requests[0].1, "Bearer expired-token");
    assert_eq!(requests[2].1, "Bearer renewed-token");
    assert!(requests[4..]
        .iter()
        .all(|(_, token, _)| token == "Bearer rotated-token"));
}

#[tokio::test]
async fn concurrent_project_assertions_refresh_the_shared_session_once() {
    let server = AssertionServer::start();
    let config = LocalMemoryRuntimeConfig::new(
        format!("{}/api/memory", server.base_url),
        "chatos",
        Duration::from_secs(2),
    )
    .with_access_token(Some("expired-token".into()));
    let provider = LocalConnectorRuntimeContextAssertionProvider::new(
        runtime_context_assertion_endpoint(&config.base_url).unwrap(),
        config.build_client().unwrap(),
    );
    let request = |project_partition_key| RuntimeContextAssertionRequest {
        principal_id: "owner-1",
        tenant_id: "owner-1",
        source_id: "chatos",
        canonical_agent_subject_id: "agent:jiguli",
        thread_id: "client-agent:agent:jiguli",
        project_partition_key,
        operation: "compose",
    };
    let (first, second) = tokio::join!(
        provider.issue(request("project:first")),
        provider.issue(request("project:second")),
    );
    assert_eq!(first.unwrap(), "signed-assertion");
    assert_eq!(second.unwrap(), "signed-assertion");
    let requests = server.requests.lock().unwrap();
    assert_eq!(
        requests
            .iter()
            .filter(|(path, _, _)| path == "/api/user/auth/refresh")
            .count(),
        1
    );
}
