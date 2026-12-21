// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_protocol::{HostCommand, HostResult, LOCAL_AGENT_PROTOCOL_VERSION};
use std::time::Duration;
use tokio::time::timeout;

struct LargeReply(mpsc::UnboundedSender<String>);

#[async_trait::async_trait]
impl HostRequestHandler for LargeReply {
    async fn handle_request(&self, request: HostRequestEnvelope) -> HostResponseEnvelope {
        self.0
            .send(request.command_id.clone())
            .expect("report handled request");
        HostResponseEnvelope::success(
            request.command_id,
            HostResult::Health {
                service: "s".repeat(650),
                storage_ready: true,
                recovered_claims: 0,
                max_frame_bytes: LOCAL_AGENT_MAX_FRAME_BYTES,
                max_message_bytes: LOCAL_AGENT_MAX_MESSAGE_BYTES,
                scheduler: None,
            },
        )
    }
}

#[tokio::test]
async fn slow_reader_pauses_admission_then_receives_every_response() {
    // Scale the message ceiling down. Each response uses more than half
    // of one slot, and the socket cannot drain even the first one.
    let (mut client, server) = tokio::io::duplex(256);
    let (reader, writer) = tokio::io::split(server);
    let (tx, mut handled) = mpsc::unbounded_channel();
    let server = tokio::spawn(serve_reader_writer_with_response_limit(
        reader,
        writer,
        Arc::new(LargeReply(tx)),
        1024,
    ));
    for id in ["one", "two", "three"] {
        let request = HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: id.to_owned(),
            command: HostCommand::Health,
        };
        write_frame(&mut client, &serde_json::to_vec(&request).unwrap())
            .await
            .unwrap();
        if id != "three" {
            assert_eq!(
                timeout(Duration::from_secs(2), handled.recv())
                    .await
                    .unwrap()
                    .as_deref(),
                Some(id)
            );
        }
    }
    assert!(
        timeout(Duration::from_millis(80), handled.recv())
            .await
            .is_err(),
        "started another handler while large responses were stalled"
    );
    for id in ["one", "two", "three"] {
        let body = timeout(Duration::from_secs(2), read_frame(&mut client))
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert!((513..=1024).contains(&body.len()));
        let response = decode_response(&body).unwrap();
        assert!(response.ok);
        assert_eq!(response.command_id, id);
    }
    drop(client);
    timeout(Duration::from_secs(2), server)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn byte_budget_tracks_actual_sizes_and_releases_cancelled_waiters() {
    let budget = MessageBudget::new(1024).unwrap();
    let first = retain_bytes(budget.reserve().await.unwrap(), 400).unwrap();
    let second = retain_bytes(budget.reserve().await.unwrap(), 625).unwrap();
    // 1023 bytes remain. The next read must wait for room for a whole message.
    assert!(timeout(Duration::from_millis(30), budget.reserve())
        .await
        .is_err());
    drop(first);
    let next = timeout(Duration::from_secs(1), budget.reserve())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(next.num_permits(), 1024);
    assert!(retain_bytes(next, 1025).is_err());
    drop(second);
    let _one = budget.reserve().await.unwrap();
    let _two = timeout(Duration::from_secs(1), budget.reserve())
        .await
        .unwrap()
        .unwrap();
}
