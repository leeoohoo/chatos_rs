use super::*;

pub(crate) fn cleanup_stale_attachment_files(database: &Path, cutoff: SystemTime) -> usize {
    if reject_link_or_non_file(database).is_err() {
        return 0;
    }
    let Some(parent) = database.parent() else {
        return 0;
    };
    let root = parent.join("AgentMessageAttachments");
    let Ok(metadata) = fs::symlink_metadata(&root) else {
        return 0;
    };
    if !is_safe_attachment_directory(&metadata) {
        return 0;
    }
    let Ok(root) = fs::canonicalize(root) else {
        return 0;
    };
    let Ok(connection) = super::super::open_database(database, true) else {
        return 0;
    };
    let referenced = match referenced_attachment_paths(&connection, &root) {
        Ok(paths) => paths,
        Err(_) => return 0,
    };
    let mut budget = MAXIMUM_ATTACHMENT_CLEANUP_ENTRIES;
    cleanup_attachment_scope(
        &root,
        "messages",
        "attachment_",
        &referenced,
        cutoff,
        &mut budget,
    ) + cleanup_attachment_scope(
        &root,
        "drafts",
        "document-draft_",
        &referenced,
        cutoff,
        &mut budget,
    )
}

pub(super) fn referenced_attachment_paths(
    connection: &Connection,
    root: &Path,
) -> Result<HashSet<PathBuf>, String> {
    let mut statement = connection
        .prepare(
            "SELECT relative_path FROM project_agent_message_attachments \
             UNION ALL \
             SELECT relative_path FROM windows_agent_document_drafts",
        )
        .map_err(|_| document_store_error())?;
    let mut referenced = HashSet::new();
    let rows = statement
        .query_map([], |row| row.get::<_, String>(0))
        .map_err(|_| document_store_error())?;
    for row in rows {
        let relative_path = row.map_err(|_| document_store_error())?;
        let path = canonical_attachment_relative_path(root, &relative_path)
            .ok_or_else(document_store_error)?;
        referenced.insert(path);
    }
    Ok(referenced)
}

pub(super) fn canonical_attachment_relative_path(
    root: &Path,
    relative_path: &str,
) -> Option<PathBuf> {
    let mut components = Path::new(relative_path).components();
    let scope = components.next()?.as_os_str().to_str()?;
    if scope != "messages" && scope != "drafts" {
        return None;
    }
    let bucket = components.next()?.as_os_str().to_str()?;
    let leaf = components.next()?.as_os_str().to_str()?;
    if components.next().is_some()
        || bucket.is_empty()
        || !canonical_attachment_name(
            leaf,
            if scope == "messages" {
                "attachment_"
            } else {
                "document-draft_"
            },
        )
    {
        return None;
    }
    Some(root.join(scope).join(bucket).join(leaf))
}

pub(super) fn cleanup_attachment_scope(
    root: &Path,
    scope_name: &str,
    leaf_prefix: &str,
    referenced: &HashSet<PathBuf>,
    cutoff: SystemTime,
    budget: &mut usize,
) -> usize {
    if *budget == 0 {
        return 0;
    }
    let scope = root.join(scope_name);
    let Ok(scope_metadata) = fs::symlink_metadata(&scope) else {
        return 0;
    };
    if !is_safe_attachment_directory(&scope_metadata) {
        return 0;
    }
    let Ok(buckets) = fs::read_dir(scope) else {
        return 0;
    };
    let mut removed = 0;
    for bucket in buckets {
        if *budget == 0 {
            break;
        }
        *budget -= 1;
        let Ok(bucket) = bucket else {
            continue;
        };
        let bucket_path = bucket.path();
        let Ok(bucket_metadata) = fs::symlink_metadata(&bucket_path) else {
            continue;
        };
        if !is_safe_attachment_directory(&bucket_metadata) {
            continue;
        }
        let Ok(entries) = fs::read_dir(&bucket_path) else {
            continue;
        };
        for entry in entries {
            if *budget == 0 {
                break;
            }
            *budget -= 1;
            let Ok(entry) = entry else {
                continue;
            };
            let path = entry.path();
            let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
                continue;
            };
            if !canonical_attachment_name(&name, leaf_prefix) || referenced.contains(&path) {
                continue;
            }
            if try_remove_stale_owned_file(&path, cutoff) {
                removed += 1;
            }
        }
    }
    removed
}

pub(super) fn canonical_attachment_name(name: &str, prefix: &str) -> bool {
    let Some(value) = name.strip_prefix(prefix).filter(|value| value.len() == 32) else {
        return false;
    };
    value
        .bytes()
        .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

pub(super) fn is_safe_attachment_directory(metadata: &fs::Metadata) -> bool {
    metadata.file_type().is_dir()
        && !metadata.file_type().is_symlink()
        && !is_windows_reparse_point(metadata)
}

pub(super) use crate::secure_file::is_windows_reparse_point;

pub(super) fn ensure_private_directory(path: &Path) -> Result<(), String> {
    if let Ok(metadata) = fs::symlink_metadata(path) {
        if metadata.file_type().is_symlink() || !metadata.is_dir() {
            return Err(document_store_error());
        }
        return set_private_permissions(path, true);
    }
    let parent = path.parent().ok_or_else(document_store_error)?;
    if parent.exists() {
        let metadata = fs::symlink_metadata(parent).map_err(|_| document_store_error())?;
        if metadata.file_type().is_symlink() || !metadata.is_dir() {
            return Err(document_store_error());
        }
    } else {
        ensure_private_directory(parent)?;
    }
    fs::create_dir(path).map_err(|_| document_store_error())?;
    set_private_permissions(path, true)
}

pub(super) fn write_private_file(path: &Path, data: &[u8]) -> Result<(), String> {
    let mut options = fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
        options
            .share_mode(0)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(path).map_err(|_| document_store_error())?;
    if file.write_all(data).and_then(|_| file.sync_all()).is_err() {
        let _ = fs::remove_file(path);
        return Err(document_store_error());
    }
    Ok(())
}

pub(super) fn read_verified_file(
    path: &Path,
    expected_size: usize,
    expected_sha256: &str,
) -> Result<Vec<u8>, String> {
    let link_metadata = fs::symlink_metadata(path).map_err(|_| document_store_error())?;
    if link_metadata.file_type().is_symlink()
        || !link_metadata.is_file()
        || link_metadata.len() != expected_size as u64
    {
        return Err(document_store_error());
    }
    let mut options = fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
        options.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    let mut file = options.open(path).map_err(|_| document_store_error())?;
    let before = file.metadata().map_err(|_| document_store_error())?;
    if !before.is_file() || before.len() != expected_size as u64 {
        return Err(document_store_error());
    }
    let mut data = Vec::with_capacity(expected_size);
    (&mut file)
        .take(expected_size.saturating_add(1) as u64)
        .read_to_end(&mut data)
        .map_err(|_| document_store_error())?;
    let after = file.metadata().map_err(|_| document_store_error())?;
    if before.len() != after.len()
        || before.modified().ok() != after.modified().ok()
        || data.len() != expected_size
        || format!("{:x}", Sha256::digest(&data)) != expected_sha256
    {
        return Err("The Agent document integrity check failed.".into());
    }
    Ok(data)
}

#[cfg(unix)]
pub(super) fn set_private_permissions(path: &Path, directory: bool) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(
        path,
        fs::Permissions::from_mode(if directory { 0o700 } else { 0o600 }),
    )
    .map_err(|_| document_store_error())
}

#[cfg(not(unix))]
pub(super) fn set_private_permissions(_path: &Path, _directory: bool) -> Result<(), String> {
    Ok(())
}

pub(super) fn document_error() -> String {
    "The Agent document input is invalid.".into()
}

pub(super) fn document_store_error() -> String {
    "The Agent document store is unavailable.".into()
}
