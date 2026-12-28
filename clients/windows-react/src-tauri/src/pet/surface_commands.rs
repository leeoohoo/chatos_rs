use tauri::{AppHandle, Emitter, Manager};

use super::{PET_ACTIVITY_WINDOW_LABEL, PET_WINDOW_LABEL};

#[tauri::command]
pub(crate) fn open_pet_notepad(app: AppHandle) -> Result<(), String> {
    open_pet_surface(&app, "notepad", "无法打开快速记事本。")
}

#[tauri::command]
pub(crate) fn open_pet_quick_chat(app: AppHandle) -> Result<(), String> {
    open_pet_surface(&app, "quick-chat", "无法打开快捷聊天。")
}

fn open_pet_surface(app: &AppHandle, surface: &str, error: &str) -> Result<(), String> {
    let window = app
        .get_webview_window("main")
        .ok_or_else(|| "无法找到 ChatOS 主窗口。".to_owned())?;
    window
        .show()
        .map_err(|_| "无法显示 ChatOS 主窗口。".to_owned())?;
    window
        .set_focus()
        .map_err(|_| "无法聚焦 ChatOS 主窗口。".to_owned())?;
    app.emit("pet-open-surface", surface)
        .map_err(|_| error.to_owned())
}

pub(crate) fn hide_pet_overlay(app: &AppHandle) {
    if let Some(window) = app.get_webview_window(PET_WINDOW_LABEL) {
        let _ = window.hide();
    }
    if let Some(window) = app.get_webview_window(PET_ACTIVITY_WINDOW_LABEL) {
        let _ = window.hide();
    }
}

#[tauri::command]
pub(crate) async fn open_pet_requirement(
    app: AppHandle,
    action: String,
    store: tauri::State<'_, super::PetPreferencesStore>,
    authentication: tauri::State<'_, super::AuthenticationManager>,
) -> Result<(), String> {
    let route = store
        .route
        .lock()
        .map_err(|_| super::pet_error())?
        .clone()
        .filter(|route| route.key == action)
        .ok_or("通知已更新。")?;
    authentication
        .session_generation_for_owner(&route.owner)
        .await?;
    let window = app.get_webview_window("main").ok_or("无法找到主窗口。")?;
    window.show().map_err(|_| super::pet_error())?;
    window.set_focus().map_err(|_| super::pet_error())?;
    window
        .emit("pet-open-requirement", (route.owner, route.survey))
        .map_err(|_| super::pet_error())
}
