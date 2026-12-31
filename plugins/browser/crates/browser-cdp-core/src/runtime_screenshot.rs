use super::*;

const STABILITY_WINDOW: Duration = Duration::from_millis(100);
const SETTLE_TIMEOUT: Duration = Duration::from_millis(2500);

// Poll from the host. Hidden tabs can suspend both animation frames and JS timers.
// No styles, input events or page globals are changed. Return only geometry, not
// text or URLs. Infinite animations such as carets must not stall an entire tab.
const PROBE: &str = r#"(fullPage => {
  const root = document.documentElement;
  if (!root || document.readyState === 'loading' || document.fonts?.status === 'loading') return null;
  const visible = (el, r) => r.width > 0 && r.height > 0 &&
    (fullPage || (r.right > 0 && r.bottom > 0 && r.left < innerWidth && r.top < innerHeight)) &&
    getComputedStyle(el).visibility === 'visible';
  for (const anim of document.getAnimations?.() || []) {
    const el = anim.effect?.target;
    if ((!anim.pending && anim.playState !== 'running') || !el?.getBoundingClientRect ||
        !Number.isFinite(anim.effect.getComputedTiming().endTime)) continue;
    if (visible(el, el.getBoundingClientRect())) return null;
  }
  const state = [performance.timeOrigin, innerWidth, innerHeight, scrollX, scrollY,
    root.scrollWidth, root.scrollHeight];
  const busy = '[aria-busy="true"],.ant-spin-spinning,.el-loading-mask';
  const panels = 'dialog[open],[role="dialog"],[aria-modal="true"],.ant-drawer-content-wrapper,.ant-modal';
  for (const el of document.querySelectorAll(busy + ',' + panels)) {
    const r = el.getBoundingClientRect();
    // A hidden tab can suspend the very first animation frame. The drawer
    // then has a layout box but is still translated entirely off the page.
    const opening = el.matches('dialog[open],[data-state="open"],.ant-drawer-open .ant-drawer-content-wrapper');
    if (!visible(el, r)) {
      if (opening && r.width && r.height) return null;
      continue;
    }
    if (el.matches(busy)) {
      if (Number(getComputedStyle(el).opacity) > 0) return null;
      continue;
    }
    // A stalled entry class may leave a panel partially transparent even
    // when the browser reports no active CSS transitions.
    for (let parent = el; parent; parent = parent.parentElement) {
      const opacity = Number(getComputedStyle(parent).opacity);
      if (opacity < 1 && (opening || opacity > 0)) return null;
    }
    state.push(r.x, r.y, r.width, r.height);
  }
  for (const x of [0.25, 0.5, 0.75]) {
    const r = document.elementFromPoint(innerWidth * x, innerHeight / 2)?.getBoundingClientRect();
    if (r) state.push(r.x, r.y, r.width, r.height);
  }
  return state;
})"#;

async fn probe(
    backend: &dyn BrowserBackend,
    id: &BackendSessionId,
    expression: &str,
) -> CoreResult<Value> {
    let response = backend
        .send_command(
            Some(id),
            "Runtime.evaluate",
            json!({"expression":expression, "returnByValue":true, "silent":true}),
            Duration::from_secs(2),
        )
        .await?;
    match response.pointer("/result/value") {
        Some(value @ (Value::Null | Value::Array(_))) => Ok(value.clone()),
        _ => Err(CoreError::Backend(
            "could not verify screenshot layout".into(),
        )),
    }
}

async fn capture(
    backend: &dyn BrowserBackend,
    id: &BackendSessionId,
    full_page: bool,
    wait_for_stable: bool,
) -> CoreResult<Value> {
    let expression = format!("{PROBE}({full_page})");
    let deadline = Instant::now() + SETTLE_TIMEOUT;
    let mut previous = Value::Null;
    let mut captures = 0;
    loop {
        if wait_for_stable {
            if Instant::now() >= deadline || captures >= 2 {
                return Err(CoreError::Timeout(
                    "Page is still loading, moving or has a translucent panel. Check the page and retry the screenshot.".into(),
                ));
            }
            let state = probe(backend, id, &expression).await?;
            if state.is_null() || state != previous {
                previous = state;
                tokio::time::sleep(STABILITY_WINDOW).await;
                continue;
            }
        }
        let result = backend
            .send_command(
                Some(id),
                "Page.captureScreenshot",
                json!({"format":"png", "captureBeyondViewport":full_page}),
                Duration::from_secs(10),
            )
            .await?;
        // Discard a frame that raced a new overlay/layout change. Never write
        // the rejected PNG or expose it to the model as a selectable artifact.
        if !wait_for_stable || probe(backend, id, &expression).await? == previous {
            return Ok(result);
        }
        captures += 1;
        previous = Value::Null;
    }
}

impl BrowserRuntime {
    pub async fn screenshot(
        &self,
        browser_session_id: &str,
        full_page: bool,
    ) -> CoreResult<ScreenshotCapture> {
        self.screenshot_with_options(browser_session_id, full_page, true)
            .await
    }

    pub async fn screenshot_with_options(
        &self,
        browser_session_id: &str,
        full_page: bool,
        wait_for_stable: bool,
    ) -> CoreResult<ScreenshotCapture> {
        let session = self.session(browser_session_id).await?;
        let (backend, id) = {
            let session = session.lock().await;
            (session.backend.clone(), session.tab_session(None)?.1)
        };
        let result = tokio::time::timeout(
            Duration::from_secs(16),
            capture(backend.as_ref(), &id, full_page, wait_for_stable),
        )
        .await
        .map_err(|_| CoreError::Timeout("browser_screenshot".into()))??;
        let encoded = result
            .get("data")
            .and_then(Value::as_str)
            .ok_or_else(|| CoreError::Backend("screenshot response did not include data".into()))?;
        let bytes = BASE64
            .decode(encoded)
            .map_err(|error| CoreError::Backend(format!("invalid screenshot data: {error}")))?;
        let artifact = self
            .write_artifact("screenshot.png", "image/png", &bytes)
            .await?;
        Ok(ScreenshotCapture {
            artifact,
            png_base64: encoded.to_owned(),
        })
    }
}
