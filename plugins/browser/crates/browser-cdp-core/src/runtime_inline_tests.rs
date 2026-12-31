use std::sync::{
    Mutex as StdMutex,
    atomic::{AtomicBool, AtomicUsize, Ordering},
};

use async_trait::async_trait;
use browser_cdp_protocol::{
    BrowserDescriptor, BrowserMode, EventBatch, EventFilter, OpenBrowserRequest, RouteRule,
    TargetDescriptor,
};
use tokio::sync::Notify;

use super::*;

#[derive(Default)]
struct WaitingBackend {
    first_evaluation: Notify,
    screenshot_steps: StdMutex<std::collections::VecDeque<(&'static str, Value)>>,
}

#[async_trait]
impl BrowserBackend for WaitingBackend {
    async fn open(&self, request: OpenBrowserRequest) -> CoreResult<BrowserDescriptor> {
        Ok(BrowserDescriptor {
            mode: request.mode,
            product: "test-browser".into(),
            user_agent: "test-agent".into(),
            capabilities: Vec::new(),
        })
    }

    async fn list_targets(&self) -> CoreResult<Vec<TargetDescriptor>> {
        Ok(vec![TargetDescriptor {
            id: "target-1".into(),
            title: Some("Test".into()),
            url: Some("about:blank".into()),
            kind: "page".into(),
        }])
    }

    async fn create_target(&self, url: &str) -> CoreResult<TargetDescriptor> {
        Ok(TargetDescriptor {
            id: "target-created".into(),
            title: None,
            url: Some(url.into()),
            kind: "page".into(),
        })
    }

    async fn close_target(&self, _target_id: &str) -> CoreResult<()> {
        Ok(())
    }

    async fn attach_target(&self, _target_id: &str) -> CoreResult<BackendSessionId> {
        Ok(BackendSessionId("backend-session-1".into()))
    }

    async fn detach_target(&self, _session_id: &BackendSessionId) -> CoreResult<()> {
        Ok(())
    }

    async fn send_command(
        &self,
        _session_id: Option<&BackendSessionId>,
        method: &str,
        params: Value,
        _timeout: Duration,
    ) -> CoreResult<Value> {
        if let Some((expected, value)) = self.screenshot_steps.lock().unwrap().pop_front() {
            assert_eq!(method, expected);
            if method == "Page.captureScreenshot" {
                assert_eq!(params["captureBeyondViewport"], true);
                return Ok(json!({"data": value}));
            }
            assert!(params.get("userGesture").is_none());
            return Ok(json!({"result":{"value":value}}));
        }
        assert_eq!(method, "Runtime.evaluate");
        self.first_evaluation.notify_waiters();
        Ok(json!({ "result": { "value": false } }))
    }

    async fn subscribe(&self, _filter: EventFilter) -> CoreResult<String> {
        unreachable!("not used by this test")
    }

    async fn poll_events(
        &self,
        _subscription_id: &str,
        _after_sequence: u64,
        _max_events: usize,
        _wait: Duration,
    ) -> CoreResult<EventBatch> {
        unreachable!("not used by this test")
    }

    async fn unsubscribe(&self, _subscription_id: &str) -> CoreResult<()> {
        unreachable!("not used by this test")
    }

    async fn add_route(
        &self,
        _session_id: &BackendSessionId,
        _rule: RouteRule,
    ) -> CoreResult<String> {
        unreachable!("not used by this test")
    }

    async fn remove_route(&self, _route_id: &str) -> CoreResult<()> {
        unreachable!("not used by this test")
    }

    async fn close(&self) -> CoreResult<()> {
        Ok(())
    }
}

struct WaitingBackendFactory {
    backend: Arc<WaitingBackend>,
}

struct UnavailableExtensionFactory;

#[async_trait]
impl BrowserBackendFactory for UnavailableExtensionFactory {
    fn supports(&self, mode: BrowserMode) -> bool {
        mode == BrowserMode::ChromeExtension
    }

    async fn create(&self, _mode: BrowserMode) -> CoreResult<Arc<dyn BrowserBackend>> {
        Err(CoreError::Backend(
            "Chrome extension is not connected. Start a Browser CDP task, then click First connect in the Chatos Browser Bridge extension.".into(),
        ))
    }
}

struct ObservedLinkBackend {
    page: StdMutex<PageState>,
    methods: StdMutex<Vec<String>>,
    snapshot_href: Option<String>,
    visibility_state: &'static str,
    mouse_events: StdMutex<Vec<String>>,
    connected: AtomicBool,
    fail_create_once: AtomicBool,
    close_count: AtomicUsize,
}

#[async_trait]
impl BrowserBackend for ObservedLinkBackend {
    async fn open(&self, request: OpenBrowserRequest) -> CoreResult<BrowserDescriptor> {
        if self.connected.swap(true, Ordering::SeqCst) {
            return Err(CoreError::Backend("already connected".into()));
        }
        Ok(BrowserDescriptor {
            mode: request.mode,
            product: "paired-chrome".into(),
            user_agent: "test-agent".into(),
            capabilities: vec!["native_tab_groups".into()],
        })
    }

    async fn list_targets(&self) -> CoreResult<Vec<TargetDescriptor>> {
        Ok(vec![])
    }

    async fn create_target(&self, url: &str) -> CoreResult<TargetDescriptor> {
        if self.fail_create_once.swap(false, Ordering::SeqCst) {
            return Err(CoreError::Backend("temporary tab creation failure".into()));
        }
        Ok(TargetDescriptor {
            id: "task-tab".into(),
            title: Some("Start".into()),
            url: Some(url.into()),
            kind: "page".into(),
        })
    }

    async fn close_target(&self, _target_id: &str) -> CoreResult<()> {
        Ok(())
    }

    async fn attach_target(&self, _target_id: &str) -> CoreResult<BackendSessionId> {
        Ok(BackendSessionId("task-session".into()))
    }

    async fn detach_target(&self, _session_id: &BackendSessionId) -> CoreResult<()> {
        Ok(())
    }

    async fn send_command(
        &self,
        _session_id: Option<&BackendSessionId>,
        method: &str,
        params: Value,
        _timeout: Duration,
    ) -> CoreResult<Value> {
        self.methods.lock().unwrap().push(method.into());
        match method {
            "Runtime.evaluate" => {
                let expression = params["expression"].as_str().unwrap_or_default();
                let page = self.page.lock().unwrap().clone();
                let value = if expression.contains("text_truncated") {
                    json!({
                        "url": page.url,
                        "title": page.title,
                        "ready_state": page.ready_state,
                        "document_id": page.document_id,
                        "text": "Official article",
                        "text_truncated": false,
                        "nodes": [{
                            "role": if self.snapshot_href.is_some() { "link" } else { "button" },
                            "name": if self.snapshot_href.is_some() { "MiniMax H3" } else { "Save" },
                            "value": null, "href": self.snapshot_href, "tag": if self.snapshot_href.is_some() { "a" } else { "button" },
                            "selector": if self.snapshot_href.is_some() { "body > a:nth-of-type(1)" } else { "body > button:nth-of-type(1)" },
                            "disabled": false
                        }]
                    })
                } else if expression.contains("visibility_state: document.visibilityState") {
                    json!({"x": 120.0, "y": 80.0, "visibility_state": self.visibility_state})
                } else if expression.contains("animation='none'") {
                    json!(true)
                } else {
                    serde_json::to_value(page).unwrap()
                };
                Ok(json!({"result": {"value": value}}))
            }
            "Page.addScriptToEvaluateOnNewDocument" => Ok(json!({"identifier": "cursor-script"})),
            "Page.removeScriptToEvaluateOnNewDocument" => Ok(json!({})),
            "Input.dispatchMouseEvent" => {
                self.mouse_events
                    .lock()
                    .unwrap()
                    .push(params["type"].as_str().unwrap_or_default().to_owned());
                Ok(json!({}))
            }
            "Page.navigate" => {
                let mut page = self.page.lock().unwrap();
                page.url = params["url"].as_str().unwrap().into();
                page.title = "MiniMax H3".into();
                page.ready_state = "complete".into();
                page.document_id = "doc-2".into();
                Ok(json!({"frameId": "frame-1"}))
            }
            other => Err(CoreError::Backend(format!("unexpected command: {other}"))),
        }
    }

    async fn close(&self) -> CoreResult<()> {
        self.connected.store(false, Ordering::SeqCst);
        self.close_count.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}

struct ObservedLinkBackendFactory {
    backend: Arc<ObservedLinkBackend>,
}

#[async_trait]
impl BrowserBackendFactory for ObservedLinkBackendFactory {
    fn supports(&self, mode: BrowserMode) -> bool {
        mode == BrowserMode::ChromeExtension
    }

    async fn create(&self, _mode: BrowserMode) -> CoreResult<Arc<dyn BrowserBackend>> {
        Ok(self.backend.clone())
    }
}

#[async_trait]
impl BrowserBackendFactory for WaitingBackendFactory {
    fn supports(&self, mode: BrowserMode) -> bool {
        mode == BrowserMode::Managed
    }

    async fn create(&self, _mode: BrowserMode) -> CoreResult<Arc<dyn BrowserBackend>> {
        Ok(self.backend.clone())
    }
}

#[tokio::test]
async fn preferred_session_falls_back_when_the_paired_extension_is_unavailable() {
    let runtime = BrowserRuntime::new(
        vec![
            Arc::new(UnavailableExtensionFactory),
            Arc::new(WaitingBackendFactory {
                backend: Arc::new(WaitingBackend::default()),
            }),
        ],
        std::env::temp_dir(),
    );

    let session = runtime
        .open_preferred_session(OpenBrowserRequest {
            mode: BrowserMode::ChromeExtension,
            headless: true,
            persistent_profile: false,
            session_name: Some("automatic fallback".into()),
        })
        .await
        .expect("open managed fallback");

    assert_eq!(session.mode, BrowserMode::Managed);
}

#[tokio::test]
async fn wait_does_not_hold_session_lock_while_polling() {
    let backend = Arc::new(WaitingBackend::default());
    let runtime = Arc::new(BrowserRuntime::new(
        vec![Arc::new(WaitingBackendFactory {
            backend: backend.clone(),
        })],
        std::env::temp_dir(),
    ));
    let session = runtime
        .open_session(OpenBrowserRequest {
            mode: BrowserMode::Managed,
            headless: true,
            persistent_profile: false,
            session_name: None,
        })
        .await
        .expect("open fake browser session");

    let waiting_runtime = runtime.clone();
    let browser_session_id = session.browser_session_id.clone();
    let wait_task = tokio::spawn(async move {
        waiting_runtime
            .wait(
                &browser_session_id,
                Some("#never-matches"),
                None,
                Duration::from_millis(400),
            )
            .await
    });
    backend.first_evaluation.notified().await;

    let status = tokio::time::timeout(
        Duration::from_millis(100),
        runtime.session_status(&session.browser_session_id),
    )
    .await
    .expect("session status must not wait for browser_wait's polling loop")
    .expect("read session status");
    assert_eq!(status.browser_session_id, session.browser_session_id);

    let wait_error = wait_task
        .await
        .expect("join browser_wait task")
        .expect_err("the fake selector never matches");
    assert!(matches!(wait_error, CoreError::Timeout(ref name) if name == "browser_wait"));
}

#[tokio::test]
async fn screenshot_discards_a_raced_frame_before_writing_the_artifact() {
    let backend = Arc::new(WaitingBackend::default());
    let probe = "Runtime.evaluate";
    let capture = "Page.captureScreenshot";
    backend.screenshot_steps.lock().unwrap().extend([
        (probe, Value::Null),
        (probe, json!([1])),
        (probe, json!([1])),
        (capture, json!(BASE64.encode("transient"))),
        (probe, json!([2])),
        (probe, json!([2])),
        (probe, json!([2])),
        (capture, json!(BASE64.encode("stable"))),
        (probe, json!([2])),
    ]);
    let directory = std::env::temp_dir().join(opaque_id("screenshot-test"));
    let runtime = BrowserRuntime::new(
        vec![Arc::new(WaitingBackendFactory {
            backend: backend.clone(),
        })],
        &directory,
    );
    let session = runtime
        .open_session(OpenBrowserRequest {
            mode: BrowserMode::Managed,
            headless: true,
            persistent_profile: false,
            session_name: None,
        })
        .await
        .unwrap();
    let image = runtime
        .screenshot(&session.browser_session_id, true)
        .await
        .unwrap();
    assert_eq!(image.png_base64, BASE64.encode("stable"));
    assert!(backend.screenshot_steps.lock().unwrap().is_empty());
    assert_eq!(std::fs::read_dir(&directory).unwrap().count(), 1);
    let path = directory.join(image.artifact.relative_path);
    assert_eq!(std::fs::read(&path).unwrap(), b"stable");
    std::fs::remove_file(path).unwrap();
    std::fs::remove_dir(directory).unwrap();
}

#[tokio::test]
async fn chrome_extension_click_follows_the_exact_safe_href_from_the_fresh_snapshot() {
    let backend = Arc::new(ObservedLinkBackend {
        page: StdMutex::new(PageState {
            url: "about:blank".into(),
            title: "Start".into(),
            ready_state: "complete".into(),
            document_id: "doc-1".into(),
        }),
        methods: StdMutex::new(Vec::new()),
        snapshot_href: Some("https://www.minimax.io/news/h3".into()),
        visibility_state: "visible",
        mouse_events: StdMutex::new(Vec::new()),
        connected: AtomicBool::new(false),
        fail_create_once: AtomicBool::new(false),
        close_count: AtomicUsize::new(0),
    });
    let runtime = BrowserRuntime::new(
        vec![Arc::new(ObservedLinkBackendFactory {
            backend: backend.clone(),
        })],
        std::env::temp_dir(),
    );
    let session = runtime
        .open_session(OpenBrowserRequest {
            mode: BrowserMode::ChromeExtension,
            headless: false,
            persistent_profile: false,
            session_name: Some("H3 verification".into()),
        })
        .await
        .expect("open paired Chrome session");
    let snapshot = runtime
        .snapshot(&session.browser_session_id, None)
        .await
        .expect("snapshot task tab");
    let link = snapshot.nodes.first().expect("observed link");

    let result = runtime
        .click(&session.browser_session_id, &link.reference)
        .await
        .expect("follow observed safe link");

    assert_eq!(result["interaction"], "follow_snapshot_link");
    assert_eq!(result["after"]["url"], "https://www.minimax.io/news/h3");
    assert_eq!(result["navigated"], true);
    let methods = backend.methods.lock().unwrap().clone();
    assert!(methods.contains(&"Page.navigate".to_string()));
    assert!(!methods.contains(&"Input.dispatchMouseEvent".to_string()));
    let stale = runtime
        .click(&session.browser_session_id, &link.reference)
        .await;
    assert!(matches!(
        stale,
        Err(CoreError::InvalidRequest(_)) | Err(CoreError::NotFound(_))
    ));
}

#[tokio::test]
async fn background_chrome_extension_click_does_not_send_mouse_moved() {
    let backend = Arc::new(ObservedLinkBackend {
        page: StdMutex::new(PageState {
            url: "https://app.test/".into(),
            title: "Background app".into(),
            ready_state: "complete".into(),
            document_id: "doc-background".into(),
        }),
        methods: StdMutex::new(Vec::new()),
        snapshot_href: None,
        visibility_state: "hidden",
        mouse_events: StdMutex::new(Vec::new()),
        connected: AtomicBool::new(false),
        fail_create_once: AtomicBool::new(false),
        close_count: AtomicUsize::new(0),
    });
    let runtime = BrowserRuntime::new(
        vec![Arc::new(ObservedLinkBackendFactory {
            backend: backend.clone(),
        })],
        std::env::temp_dir(),
    );
    let session = runtime
        .open_session(OpenBrowserRequest {
            mode: BrowserMode::ChromeExtension,
            headless: false,
            persistent_profile: false,
            session_name: Some("background task".into()),
        })
        .await
        .expect("open paired Chrome session");
    let snapshot = runtime
        .snapshot(&session.browser_session_id, None)
        .await
        .expect("snapshot background tab");
    let button = snapshot.nodes.first().expect("observed button");

    let result = runtime
        .click(&session.browser_session_id, &button.reference)
        .await
        .expect("click background button");

    assert_eq!(result["dispatch_response"], "confirmed");
    assert_eq!(result["timed_out_events"], json!([]));
    assert_eq!(
        result["skipped_events"],
        json!(["mouseMoved:background_tab"])
    );
    assert_eq!(
        *backend.mouse_events.lock().unwrap(),
        vec!["mousePressed".to_string(), "mouseReleased".to_string()],
    );
}

#[tokio::test]
async fn open_session_closes_backend_after_initialization_failure() {
    let backend = Arc::new(ObservedLinkBackend {
        page: StdMutex::new(PageState {
            url: "about:blank".into(),
            title: "Start".into(),
            ready_state: "complete".into(),
            document_id: "doc-1".into(),
        }),
        methods: StdMutex::new(Vec::new()),
        snapshot_href: None,
        visibility_state: "visible",
        mouse_events: StdMutex::new(Vec::new()),
        connected: AtomicBool::new(false),
        fail_create_once: AtomicBool::new(true),
        close_count: AtomicUsize::new(0),
    });
    let runtime = BrowserRuntime::new(
        vec![Arc::new(ObservedLinkBackendFactory {
            backend: backend.clone(),
        })],
        std::env::temp_dir(),
    );
    let request = OpenBrowserRequest {
        mode: BrowserMode::ChromeExtension,
        headless: false,
        persistent_profile: false,
        session_name: Some("retry test".into()),
    };

    let error = runtime
        .open_session(request.clone())
        .await
        .expect_err("first tab creation should fail");
    assert!(
        matches!(error, CoreError::Backend(ref message) if message == "temporary tab creation failure")
    );
    assert_eq!(backend.close_count.load(Ordering::SeqCst), 1);

    let session = runtime
        .open_session(request)
        .await
        .expect("retry should reconnect after cleanup");
    runtime
        .close_session(&session.browser_session_id)
        .await
        .expect("close retried session");
    assert_eq!(backend.close_count.load(Ordering::SeqCst), 2);
}
