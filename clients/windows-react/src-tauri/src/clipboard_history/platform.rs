use super::*;

#[cfg(target_os = "windows")]
pub(super) fn contains_sensitive_format() -> bool {
    use clipboard_win::{raw, Clipboard, EnumFormats};
    let Ok(_clipboard) = Clipboard::new_attempts(10) else {
        return true;
    };
    let blocked = [
        "concealed",
        "transient",
        "1password",
        "lastpass",
        "bitwarden",
        "keepass",
    ];
    EnumFormats::new().any(|format| {
        raw::format_name_big(format)
            .map(|name| {
                let lower = name.to_lowercase();
                blocked.iter().any(|fragment| lower.contains(fragment))
            })
            .unwrap_or(false)
    })
}

#[cfg(target_os = "windows")]
pub(super) fn capture_windows_clipboard() -> Option<CapturedClipboard> {
    use clipboard_win::formats::FileList;
    if let Ok(paths) = clipboard_win::get_clipboard::<Vec<PathBuf>, _>(FileList) {
        if !paths.is_empty() {
            let sorted = paths
                .into_iter()
                .map(|path| path.to_string_lossy().into_owned())
                .collect::<Vec<_>>();
            let bytes = serde_json::to_vec(&sorted).ok()?;
            if bytes.len() as u64 <= MAXIMUM_PAYLOAD_BYTES {
                let preview = sorted
                    .iter()
                    .take(3)
                    .filter_map(|path| Path::new(path).file_name()?.to_str())
                    .collect::<Vec<_>>()
                    .join(", ");
                return Some(CapturedClipboard {
                    kind: ClipboardKind::Files,
                    bytes,
                    preview: Some(preview),
                    extension: "files",
                });
            }
        }
    }
    if let Ok(mut clipboard) = arboard::Clipboard::new() {
        if let Ok(image) = clipboard.get_image() {
            if u64::try_from(image.width).ok()? * u64::try_from(image.height).ok()?
                <= MAXIMUM_SOURCE_PIXELS
            {
                let bytes =
                    encode_rgba_png(image.width, image.height, image.bytes.as_ref()).ok()?;
                if bytes.len() as u64 <= MAXIMUM_PAYLOAD_BYTES {
                    return Some(CapturedClipboard {
                        kind: ClipboardKind::Image,
                        bytes,
                        preview: None,
                        extension: "png",
                    });
                }
            }
        }
        if let Ok(text) = clipboard.get_text() {
            if text.is_empty() || should_ignore_sensitive_text(&text) {
                return None;
            }
            let bytes = text.as_bytes().to_vec();
            if bytes.len() as u64 > MAXIMUM_PAYLOAD_BYTES {
                return None;
            }
            let is_url = text.starts_with("https://") || text.starts_with("http://");
            let preview = text
                .replace(['\r', '\n'], " ")
                .trim()
                .chars()
                .take(MAXIMUM_PREVIEW_CHARACTERS)
                .collect();
            return Some(CapturedClipboard {
                kind: if is_url {
                    ClipboardKind::Url
                } else {
                    ClipboardKind::Text
                },
                bytes,
                preview: Some(preview),
                extension: if is_url { "url" } else { "txt" },
            });
        }
    }
    None
}

#[cfg(target_os = "windows")]
pub(super) fn restore_payload(kind: ClipboardKind, bytes: &[u8]) -> Result<(), String> {
    match kind {
        ClipboardKind::Text | ClipboardKind::Url => {
            let text = String::from_utf8(bytes.to_vec()).map_err(|_| clipboard_error())?;
            arboard::Clipboard::new()
                .and_then(|mut clipboard| clipboard.set_text(text))
                .map_err(|_| clipboard_error())
        }
        ClipboardKind::Files => {
            use clipboard_win::Setter;
            let paths: Vec<String> =
                serde_json::from_slice(bytes).map_err(|_| clipboard_error())?;
            let _clipboard =
                clipboard_win::Clipboard::new_attempts(10).map_err(|_| clipboard_error())?;
            clipboard_win::formats::FileList
                .write_clipboard(&paths)
                .map_err(|_| clipboard_error())
        }
        ClipboardKind::Image => {
            let image = image::load_from_memory(bytes)
                .map_err(|_| clipboard_error())?
                .into_rgba8();
            let width = image.width() as usize;
            let height = image.height() as usize;
            arboard::Clipboard::new()
                .and_then(|mut clipboard| {
                    clipboard.set_image(arboard::ImageData {
                        width,
                        height,
                        bytes: std::borrow::Cow::Owned(image.into_raw()),
                    })
                })
                .map_err(|_| clipboard_error())
        }
    }
}

#[cfg(not(target_os = "windows"))]
pub(super) fn restore_payload(_kind: ClipboardKind, _bytes: &[u8]) -> Result<(), String> {
    Err("剪贴板恢复仅在 Windows 客户端中可用。".into())
}

#[cfg(target_os = "windows")]
pub(super) fn encode_rgba_png(width: usize, height: usize, rgba: &[u8]) -> Result<Vec<u8>, String> {
    let mut bytes = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut bytes, width as u32, height as u32);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        encoder
            .write_header()
            .and_then(|mut writer| writer.write_image_data(rgba))
            .map_err(|_| clipboard_error())?;
    }
    Ok(bytes)
}

#[cfg(any(target_os = "windows", test))]
pub(super) fn write_private_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    use crate::app_data_transaction::create_owned_file;
    let parent = path.parent().ok_or_else(clipboard_error)?;
    ensure_owned_directory(parent).map_err(|_| clipboard_error())?;
    create_owned_file(parent, path, ".clipboard-", bytes).map_err(|_| clipboard_error())
}

pub(super) use crate::secure_file::is_windows_reparse_point;

pub(super) fn clipboard_error() -> String {
    "无法读取或更新剪贴板历史。".into()
}
