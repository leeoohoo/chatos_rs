// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

fn identity(device: &str, session: &str) -> RelaySessionIdentity {
    RelaySessionIdentity {
        device_id: device.to_owned(),
        owner_user_id: "owner-1".into(),
        session_id: session.to_owned(),
    }
}

fn companion(client: &str) -> PendingRelayClass {
    PendingRelayClass::Companion {
        client_session_id: client.into(),
    }
}

fn response(id: &str) -> RelayResponse {
    RelayResponse {
        request_id: id.into(),
        status: 200,
        headers: BTreeMap::new(),
        body: Value::Null,
    }
}

#[tokio::test]
async fn replacing_session_releases_old_waiters_without_touching_new_or_remote_requests() {
    let relay = ConnectorRelay::default();
    let (original, _old_rx) = mpsc::channel(1);
    relay
        .register_session("device".into(), "owner-1".into(), "old".into(), original)
        .await;
    let deadline = Instant::now() + Duration::from_secs(60);
    let (mut old, _) = relay
        .insert_pending_request(
            "original",
            identity("device", "old"),
            companion("user"),
            deadline,
        )
        .await
        .unwrap();
    let (mut remote, _) = relay
        .insert_pending_request(
            "remote",
            identity("device", "other"),
            companion("user"),
            deadline,
        )
        .await
        .unwrap();
    let (replacement, _new_rx) = mpsc::channel(1);
    relay
        .register_session("device".into(), "owner-1".into(), "new".into(), replacement)
        .await;
    assert_eq!(
        old.try_recv()
            .expect("old session must release its waiter")
            .status,
        503
    );
    let (mut new, _) = relay
        .insert_pending_request(
            "new",
            identity("device", "new"),
            companion("user"),
            deadline,
        )
        .await
        .unwrap();
    relay.unregister_session("device", "old").await;
    assert_eq!(relay.stats().await.pending_relay_requests, 2);
    relay.unregister_session("device", "new").await;
    assert_eq!(new.try_recv().unwrap().request_id, "new");
    assert!(matches!(
        remote.try_recv(),
        Err(oneshot::error::TryRecvError::Empty)
    ));
    assert!(relay
        .complete_response_from_source(response("remote"), &identity("device", "other"))
        .await
        .unwrap());
    assert_eq!(relay.stats().await.pending_relay_requests, 0);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "manual synthetic relay admission benchmark"]
async fn measure_relay_admission() {
    for size in [0, 512, 4096] {
        let relay = ConnectorRelay::default();
        let end = Instant::now() + Duration::from_secs(600);
        for n in 0..size {
            let id = format!("background-{n}");
            relay
                .insert_pending_request(&id, identity(&id, "session"), companion(&id), end)
                .await
                .unwrap();
        }
        let mut jobs = Vec::new();
        let gate = Arc::new(tokio::sync::Barrier::new(8));
        for worker in 0..8 {
            let relay = relay.clone();
            let gate = gate.clone();
            jobs.push(tokio::spawn(async move {
                let id = format!("probe-{worker}");
                let source = identity(&id, "session");
                let mut times = Vec::new();
                gate.wait().await;
                for _ in 0..80 {
                    let start = Instant::now();
                    let (rx, _) = relay
                        .insert_pending_request(&id, source.clone(), companion(&id), end)
                        .await
                        .unwrap();
                    times.push(start.elapsed().as_nanos());
                    assert!(relay
                        .complete_response_from_source(response(&id), &source)
                        .await
                        .unwrap());
                    assert_eq!(rx.await.unwrap().status, 200);
                }
                times
            }));
        }
        let mut times = Vec::new();
        for job in jobs {
            times.extend(job.await.unwrap());
        }
        times.sort_unstable();
        assert_eq!(relay.stats().await.pending_relay_requests, size);
        println!(
            "pending={size} samples={} admission_ns median={} p95={}",
            times.len(),
            times[times.len() / 2],
            times[times.len() * 95 / 100]
        );
    }
}

#[tokio::test]
async fn quotas_follow_removal_and_expiry_even_with_shared_deadlines_and_reused_ids() {
    let relay = ConnectorRelay::default();
    let past = Instant::now() - Duration::from_secs(1);
    let future = past + Duration::from_secs(60);
    let source = identity("first", "a");
    let other = identity("second", "b");
    for id in ["a", "b", "c", "d"] {
        relay
            .insert_pending_request(id, source.clone(), companion("shared"), past)
            .await
            .unwrap();
    }
    assert!(matches!(
        relay
            .insert_pending_request("a", other.clone(), companion("shared"), future)
            .await,
        Err(RelayError::DuplicateRequestId(_))
    ));
    assert!(matches!(
        relay
            .insert_pending_request("e", other.clone(), companion("shared"), future)
            .await,
        Err(RelayError::TooManyPendingRequests { limit: 4, .. })
    ));
    assert!(relay
        .complete_response_from_source(response("a"), &other)
        .await
        .is_err());
    assert_eq!(relay.reap_expired_pending().await, 4);
    for id in ["a", "b", "c", "d"] {
        relay
            .insert_pending_request(id, other.clone(), companion("shared"), future)
            .await
            .unwrap();
    }
    assert_eq!(relay.reap_expired_pending().await, 0);
    relay.update_runtime_config(
        None,
        RelayRuntimeLimits {
            max_pending_requests_per_device: 4,
        },
    );
    assert!(matches!(
        relay
            .insert_pending_request("fresh", other.clone(), companion("another"), future)
            .await,
        Err(RelayError::TooManyPendingRequests { limit: 4, .. })
    ));
    for id in ["a", "b", "c", "d"] {
        relay
            .complete_response_from_source(response(id), &other)
            .await
            .unwrap();
    }
    let (rx, _) = relay
        .insert_pending_request("a", other.clone(), companion("shared"), future)
        .await
        .unwrap();
    assert!(relay
        .complete_response_from_source(response("a"), &other)
        .await
        .unwrap());
    assert_eq!(rx.await.unwrap().status, 200);
    assert_eq!(relay.stats().await.pending_relay_requests, 0);
}
