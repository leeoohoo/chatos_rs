use super::*;

pub(super) fn search_content(
    project_root: &Path,
    project_id: &str,
    relative_path: &str,
    query: &str,
    limit: usize,
) -> Result<ProjectContentSearchResult, String> {
    let limit = limit.clamp(1, MAXIMUM_SEARCH_RESULTS);
    let start = resolve_existing_path(project_root, relative_path, true)?;
    let deadline = Instant::now() + SEARCH_DURATION;
    let needle = search_fold(query);
    let search_start = start.clone();
    let mut stack = vec![(start, relative_path.to_owned())];
    let mut matches = Vec::new();
    let mut scanned_files = 0;
    let mut visited_entries = 0;
    let mut is_truncated = false;
    let mut should_stop = false;

    while let Some((path, relative)) = stack.pop() {
        if Instant::now() >= deadline || visited_entries >= MAXIMUM_SEARCH_VISITS {
            is_truncated = true;
            break;
        }
        visited_entries += 1;
        let metadata = match fs::symlink_metadata(&path) {
            Ok(metadata) if !is_link_or_reparse_point(&metadata) => metadata,
            _ => continue,
        };
        if metadata.is_dir() {
            let directory_name = path
                .file_name()
                .and_then(|name| name.to_str())
                .unwrap_or_default();
            if path != search_start && ignored_search_directory(directory_name) {
                continue;
            }
            let remaining_visits =
                MAXIMUM_SEARCH_VISITS.saturating_sub(visited_entries + stack.len());
            if remaining_visits == 0 {
                is_truncated = true;
                continue;
            }
            let (mut children, _, directory_truncated) =
                safe_search_children(&path, remaining_visits);
            is_truncated |= directory_truncated;
            children.sort_by(|left, right| right.0.cmp(&left.0));
            for (name, child, _) in children {
                stack.push((child, child_path(&relative, &name)));
            }
            continue;
        }
        if !metadata.is_file() || metadata.len() > MAXIMUM_SEARCH_FILE_BYTES {
            continue;
        }
        let bytes = match read_bounded(&path, MAXIMUM_SEARCH_FILE_BYTES) {
            Ok(bytes)
                if !bytes
                    .iter()
                    .take(BINARY_SAMPLE_BYTES)
                    .any(|byte| *byte == 0) =>
            {
                bytes
            }
            _ => continue,
        };
        scanned_files += 1;
        let content = String::from_utf8_lossy(&bytes);
        for (index, line) in content.split('\n').enumerate() {
            if Instant::now() >= deadline {
                is_truncated = true;
                should_stop = true;
                break;
            }
            let Some(column) = normalized_match_column(line, &needle) else {
                continue;
            };
            matches.push(ProjectContentMatch {
                path: relative.clone(),
                line: index + 1,
                column,
                text: line.chars().take(MAXIMUM_LINE_PREVIEW_CHARACTERS).collect(),
            });
            if matches.len() >= limit {
                is_truncated = true;
                should_stop = true;
                break;
            }
        }
        if should_stop {
            break;
        }
    }
    Ok(ProjectContentSearchResult {
        project_id: project_id.to_owned(),
        query: query.to_owned(),
        matches,
        scanned_files,
        visited_entries,
        is_truncated,
    })
}

pub(super) fn safe_search_children(
    directory: &Path,
    maximum_entries: usize,
) -> (Vec<(String, PathBuf, fs::Metadata)>, usize, bool) {
    let Ok(children) = fs::read_dir(directory) else {
        return (Vec::new(), 0, false);
    };
    let mut entries = Vec::new();
    let mut enumerated = 0;
    for child in children {
        if enumerated >= maximum_entries {
            return (entries, enumerated, true);
        }
        enumerated += 1;
        let Ok(child) = child else { continue };
        let Some(name) = child.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        if !valid_component(&name) {
            continue;
        }
        let Ok(metadata) = fs::symlink_metadata(child.path()) else {
            continue;
        };
        if is_link_or_reparse_point(&metadata) || (!metadata.is_dir() && !metadata.is_file()) {
            continue;
        }
        entries.push((name, child.path(), metadata));
    }
    (entries, enumerated, false)
}

pub(super) fn resolve_existing_path(
    project_root: &Path,
    relative_path: &str,
    expect_directory: bool,
) -> Result<PathBuf, String> {
    let root = fs::canonicalize(project_root).map_err(|_| invalid_path())?;
    let normalized = normalized_relative_path(relative_path, expect_directory)?;
    let mut candidate = root.clone();
    if !normalized.is_empty() {
        for component in normalized.split('/') {
            candidate.push(component);
            let metadata = fs::symlink_metadata(&candidate).map_err(|_| invalid_path())?;
            if is_link_or_reparse_point(&metadata) {
                return Err(invalid_path());
            }
        }
    }
    let canonical = fs::canonicalize(&candidate).map_err(|_| invalid_path())?;
    let metadata = fs::symlink_metadata(&canonical).map_err(|_| invalid_path())?;
    if !canonical.starts_with(&root)
        || is_link_or_reparse_point(&metadata)
        || (expect_directory && !metadata.is_dir())
        || (!expect_directory && !metadata.is_file())
    {
        return Err(invalid_path());
    }
    Ok(canonical)
}

pub(super) fn entry_from_metadata(
    parent: &str,
    name: String,
    metadata: &fs::Metadata,
    is_directory: bool,
) -> ProjectFileEntry {
    ProjectFileEntry {
        path: child_path(parent, &name),
        name,
        is_directory,
        is_writable: !metadata.permissions().readonly(),
        size: (!is_directory).then_some(metadata.len()),
        modified_at_unix_ms: metadata.modified().ok().and_then(unix_milliseconds),
    }
}

pub(super) fn sort_entries(entries: &mut [ProjectFileEntry]) {
    entries.sort_by(|left, right| {
        right
            .is_directory
            .cmp(&left.is_directory)
            .then_with(|| search_fold(&left.name).cmp(&search_fold(&right.name)))
            .then_with(|| left.name.cmp(&right.name))
    });
}

pub(super) fn read_bounded(path: &Path, maximum_bytes: u64) -> std::io::Result<Vec<u8>> {
    let mut bytes = Vec::with_capacity(maximum_bytes.min(64 * 1_024) as usize);
    File::open(path)?
        .take(maximum_bytes + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() as u64 > maximum_bytes {
        return Err(std::io::Error::other("file exceeds preview limit"));
    }
    Ok(bytes)
}

pub(super) fn normalized_match_column(line: &str, needle: &str) -> Option<usize> {
    let mut folded = String::new();
    let mut byte_columns = Vec::new();
    for (index, character) in line.chars().enumerate() {
        let segment = search_fold(&character.to_string());
        for _ in 0..segment.len() {
            byte_columns.push(index + 1);
        }
        folded.push_str(&segment);
    }
    let byte_index = folded.find(needle)?;
    byte_columns.get(byte_index).copied()
}

pub(super) fn search_fold(value: &str) -> String {
    value
        .nfd()
        .filter(|character| !is_combining_mark(*character))
        .flat_map(char::to_lowercase)
        .collect()
}

pub(super) fn normalized_relative_path(input: &str, permits_root: bool) -> Result<String, String> {
    if input.len() > 4_096
        || input.trim() != input
        || input.contains('\\')
        || input.contains(':')
        || input.chars().any(char::is_control)
    {
        return Err(invalid_path());
    }
    if input.is_empty() && permits_root {
        return Ok(String::new());
    }
    if input.is_empty()
        || input
            .split('/')
            .any(|component| !valid_component(component))
    {
        return Err(invalid_path());
    }
    Ok(input.to_owned())
}

pub(super) fn normalized_query(input: String) -> Result<String, String> {
    let query = input.trim();
    if query.is_empty() || query.len() > 1_024 || query.chars().any(char::is_control) {
        Err("搜索内容无效。".into())
    } else {
        Ok(query.to_owned())
    }
}

pub(super) fn normalized_revision(value: &str) -> Result<String, String> {
    let value = value.trim();
    if value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        Ok(value.to_ascii_lowercase())
    } else {
        Err("文件内容版本无效。".into())
    }
}

pub(super) fn normalized_entry_name(value: String) -> Result<String, String> {
    let value = value.trim();
    if valid_component(value) {
        Ok(value.to_owned())
    } else {
        Err("项目文件名称无效。".into())
    }
}
