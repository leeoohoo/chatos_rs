use super::*;

pub(super) fn scan_applications() -> Vec<ApplicationRecord> {
    let mut records = Vec::new();
    let mut seen = std::collections::BTreeSet::new();
    for root in application_roots() {
        let mut directories = VecDeque::from([root]);
        while let Some(directory) = directories.pop_front() {
            let Ok(entries) = fs::read_dir(directory) else {
                continue;
            };
            for entry in entries.flatten() {
                if records.len() >= MAXIMUM_APPLICATION_RECORDS {
                    break;
                }
                let path = entry.path();
                let Ok(metadata) = fs::symlink_metadata(&path) else {
                    continue;
                };
                if metadata.file_type().is_symlink() || is_reparse_point(&metadata) {
                    continue;
                }
                let is_application = is_application_path(&path);
                if metadata.is_dir() && !is_application {
                    if directories.len() < MAXIMUM_SEARCH_DIRECTORIES {
                        directories.push_back(path);
                    }
                    continue;
                }
                if !is_application {
                    continue;
                }
                let identity = normalize(&path.to_string_lossy());
                if !seen.insert(identity) {
                    continue;
                }
                let title = path
                    .file_stem()
                    .and_then(|value| value.to_str())
                    .unwrap_or("Application")
                    .trim()
                    .to_owned();
                if title.is_empty() {
                    continue;
                }
                records.push(ApplicationRecord {
                    title,
                    subtitle: Some(application_subtitle(&path)),
                    path,
                });
            }
        }
    }
    records.sort_by(|left, right| normalize(&left.title).cmp(&normalize(&right.title)));
    records
}

#[cfg(target_os = "windows")]
pub(super) fn application_roots() -> Vec<PathBuf> {
    let mut roots = Vec::new();
    if let Some(program_data) = std::env::var_os("ProgramData") {
        roots.push(PathBuf::from(program_data).join("Microsoft/Windows/Start Menu/Programs"));
    }
    if let Some(app_data) = std::env::var_os("APPDATA") {
        roots.push(PathBuf::from(app_data).join("Microsoft/Windows/Start Menu/Programs"));
    }
    if let Some(local_app_data) = std::env::var_os("LOCALAPPDATA") {
        roots.push(PathBuf::from(local_app_data).join("Microsoft/WindowsApps"));
    }
    roots
}

#[cfg(target_os = "macos")]
pub(super) fn application_roots() -> Vec<PathBuf> {
    vec![
        PathBuf::from("/Applications"),
        PathBuf::from("/System/Applications"),
    ]
}

#[cfg(not(any(target_os = "windows", target_os = "macos")))]
pub(super) fn application_roots() -> Vec<PathBuf> {
    vec![PathBuf::from("/usr/share/applications")]
}

pub(super) fn is_application_path(path: &Path) -> bool {
    let extension = path
        .extension()
        .and_then(|value| value.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    #[cfg(target_os = "windows")]
    return matches!(extension.as_str(), "lnk" | "url" | "exe");
    #[cfg(target_os = "macos")]
    return extension == "app";
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    return extension == "desktop";
}

pub(super) fn application_subtitle(path: &Path) -> String {
    path.parent()
        .and_then(Path::file_name)
        .and_then(|value| value.to_str())
        .filter(|value| !value.trim().is_empty())
        .unwrap_or("Installed application")
        .to_owned()
}

#[cfg(target_os = "windows")]
pub(super) fn is_reparse_point(metadata: &fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    metadata.file_attributes() & 0x400 != 0
}

#[cfg(not(target_os = "windows"))]
pub(super) fn is_reparse_point(_: &fs::Metadata) -> bool {
    false
}

pub(super) fn load_usage(path: &Path) -> Result<BTreeMap<String, UsageRecord>, String> {
    let file = match File::open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(BTreeMap::new()),
        Err(_) => return Err(search_error()),
    };
    let metadata = file.metadata().map_err(|_| search_error())?;
    if !metadata.is_file() || metadata.len() > MAXIMUM_USAGE_FILE_BYTES {
        return Err(search_error());
    }
    let mut bytes = Vec::with_capacity(metadata.len() as usize);
    file.take(MAXIMUM_USAGE_FILE_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| search_error())?;
    if bytes.len() as u64 > MAXIMUM_USAGE_FILE_BYTES {
        return Err(search_error());
    }
    let mut parsed: UsageFile = serde_json::from_slice(&bytes).map_err(|_| search_error())?;
    if parsed.version != USAGE_FILE_VERSION
        || parsed.records.values().any(|record| {
            !record.last_used_at_unix_seconds.is_finite()
                || record.last_used_at_unix_seconds < 0.0
                || record.count == 0
        })
    {
        return Err(search_error());
    }
    prune_usage(&mut parsed.records);
    Ok(parsed.records)
}

pub(super) fn save_usage(
    path: &Path,
    records: &BTreeMap<String, UsageRecord>,
) -> Result<(), String> {
    let bytes = serde_json::to_vec(&UsageFile {
        version: USAGE_FILE_VERSION,
        records: records.clone(),
    })
    .map_err(|_| search_error())?;
    if bytes.len() as u64 > MAXIMUM_USAGE_FILE_BYTES {
        return Err(search_error());
    }
    let parent = path.parent().ok_or_else(search_error)?;
    ensure_owned_directory(parent).map_err(|_| search_error())?;
    replace_owned_file(parent, path, ".quick-search-", &bytes).map_err(|_| search_error())?;
    if let Ok(directory) = File::open(parent) {
        let _ = directory.sync_all();
    }
    Ok(())
}
