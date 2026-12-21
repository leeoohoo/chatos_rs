#[cfg(target_os = "windows")]
mod capture;

use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use std::sync::{Arc, Mutex};
use tauri::{
    AppHandle, Manager, PhysicalPosition, PhysicalSize, State, WebviewUrl, WebviewWindow,
    WebviewWindowBuilder,
};
use uuid::Uuid;

use crate::{
    authentication::AuthenticationManager, global_utilities::GlobalUtilityPreferencesStore,
};

pub(crate) const WINDOW_LABEL: &str = "screenshot";
const MAXIMUM_PIXELS: u64 = 64_000_000;
const MAXIMUM_PNG_BYTES: usize = 64 * 1_024 * 1_024;

#[derive(Clone, Default)]
pub(crate) struct ScreenshotManager(Arc<Mutex<ScreenshotState>>);

#[derive(Default)]
struct ScreenshotState {
    request: Option<Uuid>,
    capture: Option<Arc<Capture>>,
}

struct Capture {
    id: Uuid,
    owner: String,
    generation: u64,
    desktop: DesktopImage,
}

pub(super) struct DesktopImage {
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    png: Vec<u8>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ScreenshotProjection {
    id: String,
    width: u32,
    height: u32,
    image_url: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ScreenshotExport {
    capture_id: String,
    image_url: String,
    destination: ScreenshotDestination,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum ScreenshotDestination {
    Clipboard,
    File,
}

impl ScreenshotManager {
    pub(crate) fn cancel(&self, app: &AppHandle) {
        self.clear();
        if let Some(window) = app.get_webview_window(WINDOW_LABEL) {
            let _ = window.destroy();
        }
    }

    pub(crate) fn clear(&self) {
        if let Ok(mut state) = self.0.lock() {
            state.request = None;
            state.capture = None;
        }
    }

    fn get(&self, capture_id: &str) -> Result<Arc<Capture>, String> {
        let state = self.0.lock().map_err(|_| screenshot_error())?;
        state
            .capture
            .as_ref()
            .filter(|capture| capture.id.to_string() == capture_id)
            .cloned()
            .ok_or_else(|| "截图已结束，请重新截屏。".into())
    }

    fn discard_request(&self, id: Uuid) {
        if let Ok(mut state) = self.0.lock() {
            if state.request == Some(id) {
                state.request = None;
                state.capture = None;
            }
        }
    }
}

pub(crate) fn start_screenshot(app: &AppHandle) {
    if let Some(window) = app.get_webview_window(WINDOW_LABEL) {
        let _ = window.show();
        let _ = window.set_focus();
        return;
    }
    let manager = app.state::<ScreenshotManager>().inner().clone();
    let id = Uuid::new_v4();
    {
        let Ok(mut state) = manager.0.lock() else {
            return;
        };
        if state.request.is_some() {
            return;
        }
        state.request = Some(id);
    }
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        if let Err(error) = prepare_capture(&app, &manager, id).await {
            manager.discard_request(id);
            // Capturing runs outside the UI thread, so errors must remain visible to the user.
            tauri::async_runtime::spawn_blocking(move || {
                rfd::MessageDialog::new()
                    .set_title("无法截屏")
                    .set_description(error)
                    .set_buttons(rfd::MessageButtons::Ok)
                    .show();
            });
        }
    });
}

async fn prepare_capture(
    app: &AppHandle,
    manager: &ScreenshotManager,
    id: Uuid,
) -> Result<(), String> {
    let owner = app
        .state::<GlobalUtilityPreferencesStore>()
        .active_owner()?;
    let authentication = app.state::<AuthenticationManager>();
    let generation = authentication.session_generation_for_owner(&owner).await?;
    // Freeze the desktop before creating the selection window, matching the macOS workflow.
    let desktop = tauri::async_runtime::spawn_blocking(capture_desktop)
        .await
        .map_err(|_| screenshot_error())??;
    authentication
        .require_session_generation(&owner, generation)
        .await?;
    {
        let mut state = manager.0.lock().map_err(|_| screenshot_error())?;
        if state.request != Some(id) {
            return Ok(());
        }
        state.capture = Some(Arc::new(Capture {
            id,
            owner,
            generation,
            desktop,
        }));
    }
    let capture = manager.get(&id.to_string())?;
    let window = WebviewWindowBuilder::new(
        app,
        WINDOW_LABEL,
        WebviewUrl::App(format!("index.html?surface=screenshot&captureId={id}").into()),
    )
    .title("ChatOS 截图标注")
    .decorations(false)
    .shadow(false)
    .resizable(false)
    .always_on_top(true)
    .skip_taskbar(true)
    .visible(false)
    .disable_drag_drop_handler()
    .build()
    .map_err(|_| screenshot_error())?;
    let result = (|| {
        window
            .set_position(PhysicalPosition::new(capture.desktop.x, capture.desktop.y))
            .map_err(|_| screenshot_error())?;
        window
            .set_size(PhysicalSize::new(
                capture.desktop.width,
                capture.desktop.height,
            ))
            .map_err(|_| screenshot_error())?;
        window.show().map_err(|_| screenshot_error())?;
        window.set_focus().map_err(|_| screenshot_error())
    })();
    if result.is_err() {
        let _ = window.destroy();
    }
    // A logout or disabled shortcut may have cancelled this request while the window was created.
    if manager.get(&id.to_string()).is_err() {
        let _ = window.destroy();
    }
    result
}

fn require_capture_window(window: &WebviewWindow) -> Result<(), String> {
    if window.label() != WINDOW_LABEL {
        return Err("此操作仅可用于截图标注窗口。".into());
    }
    Ok(())
}

#[tauri::command]
pub(crate) async fn load_screenshot_capture(
    capture_id: String,
    window: WebviewWindow,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, ScreenshotManager>,
) -> Result<ScreenshotProjection, String> {
    require_capture_window(&window)?;
    let capture = manager.get(&capture_id)?;
    authentication
        .require_session_generation(&capture.owner, capture.generation)
        .await?;
    Ok(ScreenshotProjection {
        id: capture_id,
        width: capture.desktop.width,
        height: capture.desktop.height,
        image_url: format!(
            "data:image/png;base64,{}",
            STANDARD.encode(&capture.desktop.png)
        ),
    })
}

#[tauri::command]
pub(crate) async fn export_screenshot_capture(
    input: ScreenshotExport,
    window: WebviewWindow,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, ScreenshotManager>,
) -> Result<bool, String> {
    require_capture_window(&window)?;
    let capture = manager.get(&input.capture_id)?;
    authentication
        .require_session_generation(&capture.owner, capture.generation)
        .await?;
    let width = capture.desktop.width;
    let height = capture.desktop.height;
    let (png, image) = tauri::async_runtime::spawn_blocking(move || {
        decode_export(&input.image_url, width, height)
    })
    .await
    .map_err(|_| screenshot_error())??;
    match input.destination {
        ScreenshotDestination::Clipboard => {
            authentication
                .require_session_generation(&capture.owner, capture.generation)
                .await?;
            manager.get(&capture.id.to_string())?;
            tauri::async_runtime::spawn_blocking(move || {
                arboard::Clipboard::new()
                    .and_then(|mut clipboard| {
                        clipboard.set_image(arboard::ImageData {
                            width: image.width() as usize,
                            height: image.height() as usize,
                            bytes: std::borrow::Cow::Owned(image.into_raw()),
                        })
                    })
                    .map_err(|_| "复制截图失败，请重试。".to_string())
            })
            .await
            .map_err(|_| screenshot_error())??;
        }
        ScreenshotDestination::File => {
            let destination = rfd::AsyncFileDialog::new()
                .set_parent(&window)
                .set_title("保存截图")
                .set_file_name(format!(
                    "ChatOS-截图-{}.png",
                    chrono::Local::now().format("%Y%m%d-%H%M%S")
                ))
                .add_filter("PNG 图片", &["png"])
                .save_file()
                .await;
            let Some(destination) = destination else {
                return Ok(false);
            };
            authentication
                .require_session_generation(&capture.owner, capture.generation)
                .await?;
            manager.get(&capture.id.to_string())?;
            let path = destination.path().to_path_buf();
            tauri::async_runtime::spawn_blocking(move || {
                crate::app_owned_export::export_bytes(&path, ".chatos-screenshot-", &png)
            })
            .await
            .map_err(|_| screenshot_error())??;
        }
    }
    Ok(true)
}

#[tauri::command]
pub(crate) fn close_screenshot_capture(
    capture_id: String,
    window: WebviewWindow,
    app: AppHandle,
    manager: State<'_, ScreenshotManager>,
) -> Result<(), String> {
    require_capture_window(&window)?;
    manager.get(&capture_id)?;
    manager.cancel(&app);
    Ok(())
}

fn decode_export(
    value: &str,
    maximum_width: u32,
    maximum_height: u32,
) -> Result<(Vec<u8>, image::RgbaImage), String> {
    let encoded = value
        .strip_prefix("data:image/png;base64,")
        .ok_or_else(screenshot_error)?;
    if encoded.len() > MAXIMUM_PNG_BYTES.div_ceil(3) * 4 {
        return Err("截图过大，请缩小截屏区域。".into());
    }
    let bytes = STANDARD.decode(encoded).map_err(|_| screenshot_error())?;
    if bytes.len() > MAXIMUM_PNG_BYTES {
        return Err(screenshot_error());
    }
    let mut reader =
        image::ImageReader::with_format(std::io::Cursor::new(&bytes), image::ImageFormat::Png);
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(maximum_width);
    limits.max_image_height = Some(maximum_height);
    limits.max_alloc = Some(MAXIMUM_PIXELS * 4);
    reader.limits(limits);
    let image = reader
        .decode()
        .map_err(|_| screenshot_error())?
        .into_rgba8();
    if image.width() == 0
        || image.height() == 0
        || u64::from(image.width()) * u64::from(image.height()) > MAXIMUM_PIXELS
    {
        return Err(screenshot_error());
    }
    Ok((bytes, image))
}

#[cfg(not(target_os = "windows"))]
fn capture_desktop() -> Result<DesktopImage, String> {
    Err("当前平台不支持 Windows 截图。".into())
}
#[cfg(target_os = "windows")]
use capture::capture_desktop;

fn screenshot_error() -> String {
    "无法处理截图，请重新截屏。".into()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn png(width: u32, height: u32) -> String {
        let mut bytes = Vec::new();
        let image = image::RgbaImage::from_pixel(width, height, image::Rgba([255, 0, 0, 255]));
        image
            .write_to(
                &mut std::io::Cursor::new(&mut bytes),
                image::ImageFormat::Png,
            )
            .expect("test PNG");
        format!("data:image/png;base64,{}", STANDARD.encode(bytes))
    }

    #[test]
    fn export_accepts_a_crop_and_rejects_images_larger_than_the_capture() {
        let value = png(8, 6);
        assert!(decode_export(&value, 10, 10).is_ok());
        assert!(decode_export(&value, 7, 10).is_err());
        assert!(decode_export(&value, 10, 5).is_err());
    }

    #[test]
    fn export_rejects_invalid_payloads() {
        for value in [
            "file:///screenshot.png",
            "data:image/jpeg;base64,AA==",
            "data:image/png;base64,broken",
        ] {
            assert!(decode_export(value, 10, 10).is_err());
        }
    }

    #[test]
    fn cancelled_capture_cannot_be_reused() {
        let manager = ScreenshotManager::default();
        let id = Uuid::new_v4();
        {
            let mut state = manager.0.lock().expect("test lock");
            state.request = Some(id);
            state.capture = Some(Arc::new(Capture {
                id,
                owner: "screenshot-test-owner".into(),
                generation: 1,
                desktop: DesktopImage {
                    x: 0,
                    y: 0,
                    width: 1,
                    height: 1,
                    png: vec![1, 2, 3],
                },
            }));
        }
        assert!(manager.get(&id.to_string()).is_ok());
        manager.clear();
        assert!(manager.0.lock().expect("test lock").request.is_none());
        assert!(manager.get(&id.to_string()).is_err());
    }
}
