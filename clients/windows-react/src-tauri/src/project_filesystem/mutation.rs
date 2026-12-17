use super::*;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum MutationKind {
    File,
    Directory,
}

pub(super) fn write_file(
    project_root: &Path,
    project_id: &str,
    relative_path: &str,
    expected_revision: &str,
    content: &str,
) -> Result<ProjectFileWriteResult, String> {
    let file_path = resolve_existing_path(project_root, relative_path, false)?;
    let metadata = fs::symlink_metadata(&file_path).map_err(|_| file_error())?;
    if is_link_or_reparse_point(&metadata)
        || !metadata.is_file()
        || metadata.permissions().readonly()
    {
        return Err("项目文件不可写。".into());
    }
    let maximum = if is_previewable_image(&file_path) {
        MAXIMUM_IMAGE_PREVIEW_BYTES
    } else {
        MAXIMUM_TEXT_PREVIEW_BYTES
    };
    let current = read_bounded(&file_path, maximum).map_err(|_| file_error())?;
    if content_revision(&current) != expected_revision {
        return Err("文件已被其他程序修改，请重新加载后再保存。".into());
    }
    replace_bytes_preserving_permissions(
        &file_path,
        ".chatos-project-file-",
        content.as_bytes(),
        metadata.permissions(),
    )
    .map_err(|_| file_error())?;
    Ok(ProjectFileWriteResult {
        project_id: project_id.to_owned(),
        path: relative_path.to_owned(),
        file: read_file(project_root, project_id, relative_path).ok(),
    })
}

pub(super) fn create_entry(
    project_root: &Path,
    project_id: &str,
    parent_path: &str,
    name: &str,
    kind: MutationKind,
) -> Result<ProjectEntryMutationResult, String> {
    let parent = resolve_existing_path(project_root, parent_path, true)?;
    let target = parent.join(name);
    match kind {
        MutationKind::File => {
            let mut options = OpenOptions::new();
            options.write(true).create_new(true);
            #[cfg(windows)]
            {
                use std::os::windows::fs::OpenOptionsExt;
                const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
                options
                    .share_mode(0)
                    .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
            }
            options
                .open(&target)
                .map_err(|_| "同名文件或目录已存在。".to_owned())?;
        }
        MutationKind::Directory => {
            fs::create_dir(&target).map_err(|_| "同名文件或目录已存在。".to_owned())?;
        }
    }
    Ok(ProjectEntryMutationResult {
        project_id: project_id.to_owned(),
        path: child_path(parent_path, name),
        parent_path: parent_path.to_owned(),
        listing: list_directory(project_root, project_id, parent_path).ok(),
    })
}

pub(super) fn delete_entry(
    project_root: &Path,
    project_id: &str,
    relative_path: &str,
    kind: MutationKind,
    expected_revision: Option<&str>,
) -> Result<ProjectEntryMutationResult, String> {
    let target =
        resolve_existing_path(project_root, relative_path, kind == MutationKind::Directory)?;
    let metadata = fs::symlink_metadata(&target).map_err(|_| file_error())?;
    if is_link_or_reparse_point(&metadata) {
        return Err(invalid_path());
    }
    match kind {
        MutationKind::File => {
            let expected_revision =
                expected_revision.ok_or_else(|| "删除文件缺少内容版本。".to_owned())?;
            let maximum = if is_previewable_image(&target) {
                MAXIMUM_IMAGE_PREVIEW_BYTES
            } else {
                MAXIMUM_TEXT_PREVIEW_BYTES
            };
            let current = read_bounded(&target, maximum).map_err(|_| file_error())?;
            if content_revision(&current) != expected_revision {
                return Err("文件已被其他程序修改，请重新加载后再删除。".into());
            }
            fs::remove_file(&target).map_err(|_| "无法删除项目文件。".to_owned())?;
        }
        MutationKind::Directory => {
            if expected_revision.is_some() {
                return Err("目录删除不能携带文件内容版本。".into());
            }
            fs::remove_dir_all(&target).map_err(|_| "无法删除项目目录。".to_owned())?;
        }
    }
    let parent = parent_path(relative_path).ok_or_else(invalid_path)?;
    Ok(ProjectEntryMutationResult {
        project_id: project_id.to_owned(),
        path: relative_path.to_owned(),
        parent_path: parent.clone(),
        listing: list_directory(project_root, project_id, &parent).ok(),
    })
}

pub(super) fn content_revision(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

pub(super) fn search_entries(
    project_root: &Path,
    project_id: &str,
    relative_path: &str,
    query: &str,
    limit: usize,
) -> Result<ProjectEntrySearchResult, String> {
    let limit = limit.clamp(1, MAXIMUM_SEARCH_RESULTS);
    let start = resolve_existing_path(project_root, relative_path, true)?;
    let deadline = Instant::now() + SEARCH_DURATION;
    let needle = search_fold(query);
    let mut stack = vec![(start, relative_path.to_owned())];
    let mut matches = Vec::new();
    let mut visited_directories = 0;
    let mut visited_entries = 0;
    let mut is_truncated = false;

    while let Some((directory, directory_relative)) = stack.pop() {
        if Instant::now() >= deadline || visited_directories >= MAXIMUM_SEARCH_VISITS {
            is_truncated = true;
            break;
        }
        visited_directories += 1;
        let remaining_visits = MAXIMUM_SEARCH_VISITS.saturating_sub(visited_entries + stack.len());
        if remaining_visits == 0 {
            is_truncated = true;
            break;
        }
        let (mut children, enumerated, directory_truncated) =
            safe_search_children(&directory, remaining_visits);
        visited_entries += enumerated;
        is_truncated |= directory_truncated;
        children.sort_by(|left, right| left.0.cmp(&right.0));
        for (name, path, metadata) in children {
            if Instant::now() >= deadline {
                is_truncated = true;
                break;
            }
            let child_relative = child_path(&directory_relative, &name);
            let is_directory = metadata.is_dir();
            if is_directory && !ignored_search_directory(&name) {
                if visited_directories + stack.len() < MAXIMUM_SEARCH_VISITS {
                    stack.push((path, child_relative.clone()));
                } else {
                    is_truncated = true;
                }
            }
            if search_fold(&name).contains(&needle)
                || search_fold(&child_relative).contains(&needle)
            {
                matches.push(entry_from_metadata(
                    &directory_relative,
                    name,
                    &metadata,
                    is_directory,
                ));
                if matches.len() >= limit {
                    is_truncated = true;
                    break;
                }
            }
        }
        if is_truncated {
            break;
        }
    }
    matches.sort_by(|left, right| search_fold(&left.path).cmp(&search_fold(&right.path)));
    Ok(ProjectEntrySearchResult {
        project_id: project_id.to_owned(),
        query: query.to_owned(),
        matches,
        visited_directories,
        visited_entries,
        is_truncated,
    })
}
