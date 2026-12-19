use super::*;
use serde_json::json;

fn request(request_id: &str) -> RelayRequest {
    RelayRequest {
        message_type: "companion_resources_request".to_string(),
        request_id: request_id.to_string(),
        owner_user_id: "owner-1".to_string(),
        device_id: "device-1".to_string(),
        workspace_id: String::new(),
        method: "GET".to_string(),
        path: "/companion/resources".to_string(),
        headers: BTreeMap::new(),
        body: Value::Null,
        platform_signature: None,
        platform_signature_key_id: None,
        platform_signature_alg: None,
        platform_timestamp: None,
        platform_nonce: None,
    }
}

async fn connected_relay() -> (ConnectorRelay, mpsc::Receiver<String>) {
    let relay = ConnectorRelay::default();
    let (outbound, receiver) = mpsc::channel(8);
    relay
        .register_session(
            "device-1".to_string(),
            "owner-1".to_string(),
            "session-1".to_string(),
            outbound,
        )
        .await;
    (relay, receiver)
}

#[tokio::test]
async fn active_session_requires_matching_owner_and_registered_websocket() {
    let (relay, _) = connected_relay().await;
    assert!(relay
        .has_active_session("owner-1", "device-1")
        .await
        .unwrap());
    assert!(!relay
        .has_active_session("owner-2", "device-1")
        .await
        .unwrap());
    relay.unregister_session("device-1", "session-1").await;
    assert!(!relay
        .has_active_session("owner-1", "device-1")
        .await
        .unwrap());
}

#[tokio::test]
async fn companion_response_completes_the_original_request() {
    let (relay, mut outbound) = connected_relay().await;
    let dispatched = {
        let relay = relay.clone();
        tokio::spawn(async move {
            relay
                .dispatch_companion(request("request-1"), Duration::from_secs(2), "client-1")
                .await
        })
    };
    let sent = outbound.recv().await.expect("dispatched request");
    assert_eq!(
        serde_json::from_str::<Value>(sent.as_str()).unwrap()["type"],
        "companion_resources_request"
    );
    assert!(relay
        .handle_inbound_text_from(
            RelaySessionIdentity {
                owner_user_id: "owner-1".to_string(),
                device_id: "device-1".to_string(),
                session_id: "session-1".to_string(),
            },
            &json!({
                "type": "companion_resources_response",
                "request_id": "request-1",
                "status": 200,
                "body": {"resources": []}
            })
            .to_string(),
        )
        .await
        .unwrap());
    let response = dispatched.await.unwrap().unwrap();
    assert_eq!(response.status, 200);
    assert_eq!(response.body, json!({"resources": []}));
}

#[tokio::test]
async fn response_from_another_connector_session_is_rejected() {
    let (relay, mut outbound) = connected_relay().await;
    let dispatched = {
        let relay = relay.clone();
        tokio::spawn(async move {
            relay
                .dispatch_companion(request("request-2"), Duration::from_millis(100), "client-1")
                .await
        })
    };
    outbound.recv().await.expect("dispatched request");
    let error = relay
        .handle_inbound_text_from(
            RelaySessionIdentity {
                owner_user_id: "owner-1".to_string(),
                device_id: "device-1".to_string(),
                session_id: "other-session".to_string(),
            },
            &json!({
                "type": "companion_resources_response",
                "request_id": "request-2",
                "status": 200
            })
            .to_string(),
        )
        .await
        .expect_err("wrong source must fail");
    assert!(error.contains("source does not match"));
    assert!(matches!(
        dispatched.await.unwrap(),
        Err(RelayError::Timeout)
    ));
}

#[tokio::test]
async fn removed_execution_response_types_are_rejected() {
    let relay = ConnectorRelay::default();
    let error = relay
        .handle_inbound_text(
            &json!({
                "type": "terminal_response",
                "request_id": "legacy-request",
                "status": 200
            })
            .to_string(),
        )
        .await
        .expect_err("legacy execution response must fail closed");
    assert!(error.contains("unsupported relay response type"));
}

#[tokio::test]
async fn companion_pending_limits_are_scoped_by_device_and_client() {
    let relay = ConnectorRelay::default();
    let source = RelaySessionIdentity {
        owner_user_id: "owner-1".to_string(),
        device_id: "device-1".to_string(),
        session_id: "session-1".to_string(),
    };
    for index in 0..MAX_PENDING_COMPANION_REQUESTS_PER_CLIENT_SESSION {
        relay
            .insert_pending_request(
                format!("request-{index}").as_str(),
                source.clone(),
                PendingRelayClass::Companion {
                    client_session_id: "client-1".to_string(),
                },
                Instant::now() + Duration::from_secs(10),
            )
            .await
            .unwrap();
    }
    let error = relay
        .insert_pending_request(
            "request-over-limit",
            source,
            PendingRelayClass::Companion {
                client_session_id: "client-1".to_string(),
            },
            Instant::now() + Duration::from_secs(10),
        )
        .await
        .expect_err("per-client limit must reject");
    assert!(matches!(error, RelayError::TooManyPendingRequests { .. }));
}

#[tokio::test]
async fn pending_reaper_removes_expired_requests() {
    let relay = ConnectorRelay::default();
    relay
        .insert_pending_request(
            "expired",
            RelaySessionIdentity {
                owner_user_id: "owner-1".to_string(),
                device_id: "device-1".to_string(),
                session_id: "session-1".to_string(),
            },
            PendingRelayClass::Companion {
                client_session_id: "client-1".to_string(),
            },
            Instant::now() - Duration::from_secs(1),
        )
        .await
        .unwrap();
    assert_eq!(relay.reap_expired_pending().await, 1);
    assert_eq!(relay.stats().await.pending_relay_requests, 0);
}

#[test]
fn inter_instance_protocol_contains_only_dispatch_and_response_messages() {
    let dispatch = InterInstanceRelayMessage::Dispatch {
        request: Box::new(request("request-3")),
        requester_instance_id: "instance-a".to_string(),
        expires_at_unix_ms: None,
    };
    assert_eq!(serde_json::to_value(dispatch).unwrap()["type"], "dispatch");
    let response = InterInstanceRelayMessage::Response {
        response: RelayResponse {
            request_id: "request-3".to_string(),
            status: 200,
            headers: BTreeMap::new(),
            body: Value::Null,
        },
    };
    assert_eq!(serde_json::to_value(response).unwrap()["type"], "response");
}

#[tokio::test]
async fn full_queue_cannot_outlive_the_request_or_deliver_after_timeout() {
    let relay = ConnectorRelay::default();
    let (outbound, mut receiver) = mpsc::channel(1);
    outbound.try_send("occupied".to_string()).unwrap();
    relay
        .register_session("device-1".into(), "owner-1".into(), "s1".into(), outbound)
        .await;
    let result = tokio::time::timeout(
        Duration::from_secs(1),
        relay.dispatch_companion(request("slow"), Duration::from_millis(30), "client-1"),
    )
    .await
    .expect("queue wait must observe the request timeout");
    assert!(matches!(result, Err(RelayError::Timeout)));
    assert_eq!(relay.stats().await.pending_relay_requests, 0);
    assert_eq!(receiver.recv().await.as_deref(), Some("occupied"));
    tokio::task::yield_now().await;
    assert!(receiver.try_recv().is_err());
}

#[tokio::test]
async fn timeout_starts_before_device_lookup_and_zero_budget_never_queues() {
    let (relay, mut outbound) = connected_relay().await;
    let state = relay.inner.lock().await;
    let lookup = relay.dispatch_companion(request("locked"), Duration::from_millis(25), "client");
    let result = tokio::time::timeout(Duration::from_secs(1), lookup)
        .await
        .unwrap();
    assert!(matches!(result, Err(RelayError::Timeout)));
    drop(state);
    let result = relay
        .dispatch_companion(request("expired"), Duration::ZERO, "client")
        .await;
    assert!(matches!(result, Err(RelayError::Timeout)));
    assert_eq!(relay.stats().await.pending_relay_requests, 0);
    assert!(outbound.try_recv().is_err());
}

#[tokio::test]
async fn remote_delivery_drops_expired_requests_before_enqueue() {
    let (relay, mut outbound) = connected_relay().await;
    relay
        .handle_inter_instance_message(InterInstanceRelayMessage::Dispatch {
            request: Box::new(request("expired")),
            requester_instance_id: "source".into(),
            expires_at_unix_ms: Some(chrono::Utc::now().timestamp_millis() - 1),
        })
        .await
        .unwrap();
    assert!(outbound.try_recv().is_err());
    let legacy: InterInstanceRelayMessage = serde_json::from_value(json!({
        "type":"dispatch","request":request("legacy"),"requester_instance_id":"source"
    }))
    .unwrap();
    relay.handle_inter_instance_message(legacy).await.unwrap();
    assert_eq!(
        serde_json::from_str::<RelayRequest>(&outbound.try_recv().unwrap())
            .unwrap()
            .request_id,
        "legacy"
    );
}

#[tokio::test]
async fn replacing_a_full_socket_cancels_queued_send_and_allows_id_reuse() {
    let relay = ConnectorRelay::default();
    let (old, mut old_queue) = mpsc::channel(1);
    old.try_send("occupied".into()).unwrap();
    relay
        .register_session("device-1".into(), "owner-1".into(), "old".into(), old)
        .await;
    // A deadline identifies a timeout, not a particular registration of an ID.
    let deadline = Instant::now() + Duration::from_secs(10);
    let class = PendingRelayClass::Companion {
        client_session_id: "client".into(),
    };
    let mut waiting = Box::pin(relay.dispatch_until(request("reuse"), class.clone(), deadline));
    assert!(futures::poll!(&mut waiting).is_pending());
    let (new, mut new_queue) = mpsc::channel(1);
    relay
        .register_session("device-1".into(), "owner-1".into(), "new".into(), new)
        .await;
    let mut current = Box::pin(relay.dispatch_until(request("reuse"), class, deadline));
    assert!(futures::poll!(&mut current).is_pending());
    let offline = waiting.await.unwrap();
    assert_eq!(
        (offline.status, offline.request_id.as_str()),
        (503, "reuse")
    );
    relay.unregister_session("device-1", "old").await;
    assert_eq!(relay.stats().await.pending_relay_requests, 1);
    assert_eq!(old_queue.try_recv().unwrap(), "occupied");
    assert!(old_queue.try_recv().is_err());
    let sent: RelayRequest = serde_json::from_str(&new_queue.try_recv().unwrap()).unwrap();
    assert_eq!(sent.request_id, "reuse");
    let source = RelaySessionIdentity {
        owner_user_id: "owner-1".into(),
        device_id: "device-1".into(),
        session_id: "new".into(),
    };
    relay
        .handle_inbound_text_from(
            source,
            &json!({
                "type":"companion_resources_response","request_id":"reuse","status":200
            })
            .to_string(),
        )
        .await
        .unwrap();
    assert_eq!(current.await.unwrap().status, 200);
    assert_eq!(relay.stats().await.pending_relay_requests, 0);
}

#[tokio::test]
async fn cancelled_waiter_releases_pending_slot_and_does_not_send() {
    let relay = ConnectorRelay::default();
    let (outbound, mut queue) = mpsc::channel(1);
    outbound.try_send("occupied".into()).unwrap();
    relay
        .register_session(
            "device-1".into(),
            "owner-1".into(),
            "session".into(),
            outbound,
        )
        .await;
    let waiting = relay.dispatch_companion(request("cancelled"), Duration::from_secs(10), "client");
    let mut waiting = Box::pin(waiting);
    assert!(futures::poll!(&mut waiting).is_pending());
    assert_eq!(relay.stats().await.pending_relay_requests, 1);
    drop(waiting);
    assert_eq!(relay.stats().await.pending_relay_requests, 0);
    assert_eq!(queue.recv().await.as_deref(), Some("occupied"));
    assert!(queue.try_recv().is_err());
}

#[tokio::test]
#[ignore = "requires an isolated CHATOS_TEST_VALKEY_URL"]
async fn distributed_busy_device_does_not_block_a_healthy_device() {
    use futures::StreamExt;
    let coordinator = ValkeyCoordinator::connect(
        &std::env::var("CHATOS_TEST_VALKEY_URL").expect("isolated Valkey URL"),
        &format!("relay-test-{}", uuid::Uuid::new_v4()),
        Duration::from_secs(20),
    )
    .await
    .unwrap();
    let instance = |id: &str| {
        ConnectorRelay::new_distributed(
            None,
            RelayRuntimeLimits::default(),
            id.into(),
            coordinator.clone(),
            Duration::from_secs(5),
        )
    };
    let (caller, target) = (instance("caller"), instance("target"));
    let mut queues = Vec::new();
    for device in ["device-1", "device-2"] {
        let (sender, queue) = mpsc::channel(1);
        if device == "device-1" {
            sender.try_send("occupied".into()).unwrap();
        }
        target
            .register_session(device.into(), "owner-1".into(), device.into(), sender)
            .await;
        coordinator
            .register_device_presence(&DevicePresence {
                device_id: device.into(),
                owner_user_id: "owner-1".into(),
                session_id: device.into(),
                instance_id: "target".into(),
            })
            .await
            .unwrap();
        queues.push(queue);
    }
    let target_sub = coordinator.subscribe_instance("target").await.unwrap();
    let caller_sub = coordinator.subscribe_instance("caller").await.unwrap();
    let listen = |relay: ConnectorRelay, mut messages: redis::aio::PubSub| async move {
        let mut stream = messages.on_message();
        for _ in 0..2 {
            let payload: String = stream.next().await.unwrap().get_payload().unwrap();
            relay
                .handle_inter_instance_message(serde_json::from_str(&payload).unwrap())
                .await
                .unwrap();
        }
    };
    let work = async {
        let timeout = Duration::from_secs(3);
        let busy = caller
            .dispatch_companion(request("busy"), timeout, "client")
            .await
            .unwrap();
        assert_eq!(busy.status, 503);
        let mut healthy = request("healthy");
        healthy.device_id = "device-2".into();
        let respond =
            async {
                let text = queues[1].recv().await.unwrap();
                let forwarded: RelayRequest = serde_json::from_str(&text).unwrap();
                assert_eq!(forwarded.request_id, "healthy");
                let source = RelaySessionIdentity {
                    owner_user_id: "owner-1".into(),
                    device_id: "device-2".into(),
                    session_id: "device-2".into(),
                };
                assert!(target.handle_inbound_text_from(source, &json!({
                "type":"companion_resources_response","request_id":"healthy","status":200
            }).to_string()).await.unwrap());
            };
        let (result, ()) = tokio::join!(
            caller.dispatch_companion(healthy, timeout, "client"),
            respond
        );
        assert_eq!(result.unwrap().status, 200);
        assert_eq!(queues[0].try_recv().unwrap(), "occupied");
        assert!(queues[0].try_recv().is_err());
    };
    tokio::time::timeout(Duration::from_secs(8), async {
        tokio::join!(
            listen(target.clone(), target_sub),
            listen(caller.clone(), caller_sub),
            work
        );
    })
    .await
    .unwrap();
    assert_eq!(caller.stats().await.pending_relay_requests, 0);
    for id in ["busy", "healthy"] {
        assert!(coordinator.relay_correlation(id).await.unwrap().is_none());
    }
}
