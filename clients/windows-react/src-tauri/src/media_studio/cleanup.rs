use super::*;

pub(super) fn cleanup_history_temporaries(
    image_accounts: &Path,
    video_accounts: &Path,
    cutoff: SystemTime,
) -> usize {
    let mut removed = 0usize;
    for root in [image_accounts, video_accounts] {
        let mut state = HistoryTemporaryCleanupState::default();
        cleanup_history_account_root(root, cutoff, &mut state);
        removed = removed.saturating_add(state.removed);
    }
    removed
}

pub(super) fn cleanup_history_account_root(
    root: &Path,
    cutoff: SystemTime,
    state: &mut HistoryTemporaryCleanupState,
) {
    if !safe_cleanup_directory(root) {
        return;
    }
    let Ok(owners) = fs::read_dir(root) else {
        return;
    };
    for owner in owners.flatten() {
        if !state.visit() {
            return;
        }
        let owner_path = owner.path();
        if !owner.file_name().to_str().is_some_and(canonical_owner_hash)
            || !safe_cleanup_directory(&owner_path)
        {
            continue;
        }
        cleanup_history_owner(&owner_path, cutoff, state);
    }
}

pub(super) fn cleanup_history_owner(
    owner: &Path,
    cutoff: SystemTime,
    state: &mut HistoryTemporaryCleanupState,
) {
    let Ok(records) = fs::read_dir(owner) else {
        return;
    };
    for record in records.flatten() {
        if !state.visit() {
            return;
        }
        let record_path = record.path();
        if !record.file_name().to_str().is_some_and(canonical_record_id)
            || !safe_cleanup_directory(&record_path)
        {
            continue;
        }
        cleanup_history_record(&record_path, cutoff, state);
        if state.visited >= MAXIMUM_HISTORY_CLEANUP_ENTRIES_PER_ROOT {
            return;
        }
    }
}

pub(super) fn cleanup_history_record(
    record: &Path,
    cutoff: SystemTime,
    state: &mut HistoryTemporaryCleanupState,
) {
    let manifest = record.join("record.json");
    match fs::symlink_metadata(&manifest) {
        Ok(metadata)
            if metadata.file_type().is_file()
                && !metadata.file_type().is_symlink()
                && !is_windows_reparse_point(&metadata) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            if try_remove_stale_owned_directory_tree(
                record,
                cutoff,
                MAXIMUM_HISTORY_CLEANUP_TREE_ENTRIES,
            ) {
                state.removed = state.removed.saturating_add(1);
            }
            return;
        }
        _ => return,
    }
    let Ok(entries) = fs::read_dir(record) else {
        return;
    };
    for entry in entries.flatten() {
        if !state.visit() {
            return;
        }
        let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        if !canonical_history_manifest_temporary_name(&name) {
            continue;
        }
        let path = entry.path();
        let Ok(metadata) = fs::symlink_metadata(&path) else {
            continue;
        };
        if metadata.file_type().is_file()
            && !metadata.file_type().is_symlink()
            && !is_windows_reparse_point(&metadata)
            && metadata.modified().is_ok_and(|modified| modified <= cutoff)
            && try_remove_stale_owned_file(&path, cutoff)
        {
            state.removed = state.removed.saturating_add(1);
        }
    }
}

#[derive(Default)]
pub(super) struct HistoryTemporaryCleanupState {
    pub(super) visited: usize,
    pub(super) removed: usize,
}

impl HistoryTemporaryCleanupState {
    pub(super) fn visit(&mut self) -> bool {
        if self.visited >= MAXIMUM_HISTORY_CLEANUP_ENTRIES_PER_ROOT {
            return false;
        }
        self.visited += 1;
        true
    }
}

pub(super) fn canonical_owner_hash(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

pub(super) fn canonical_record_id(value: &str) -> bool {
    Uuid::parse_str(value).is_ok_and(|uuid| uuid.to_string() == value)
}

pub(super) fn canonical_history_manifest_temporary_name(value: &str) -> bool {
    if value == "record.json.tmp" {
        return true;
    }
    [".image-history-", ".video-history-"].iter().any(|prefix| {
        value
            .strip_prefix(prefix)
            .and_then(|value| value.strip_suffix(".tmp"))
            .is_some_and(canonical_record_id)
    })
}

pub(super) fn cleanup_workflow_temporaries(accounts: &Path, cutoff: SystemTime) -> usize {
    if !safe_cleanup_directory(accounts) {
        return 0;
    }
    let mut state = HistoryTemporaryCleanupState::default();
    let Ok(owners) = fs::read_dir(accounts) else {
        return 0;
    };
    for owner in owners {
        if !state.visit() {
            break;
        }
        let Ok(owner) = owner else {
            continue;
        };
        let Some(owner_name) = owner.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        let owner_path = owner.path();
        if !canonical_owner_hash(&owner_name) || !safe_cleanup_directory(&owner_path) {
            continue;
        }
        let Ok(workflows) = fs::read_dir(owner_path) else {
            continue;
        };
        for workflow in workflows {
            if !state.visit() {
                return state.removed;
            }
            let Ok(workflow) = workflow else {
                continue;
            };
            let Some(workflow_name) = workflow.file_name().to_str().map(str::to_owned) else {
                continue;
            };
            let workflow_path = workflow.path();
            if !canonical_record_id(&workflow_name) || !safe_cleanup_directory(&workflow_path) {
                continue;
            }
            let Ok(entries) = fs::read_dir(workflow_path) else {
                continue;
            };
            for entry in entries {
                if !state.visit() {
                    return state.removed;
                }
                let Ok(entry) = entry else {
                    continue;
                };
                let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
                    continue;
                };
                if canonical_workflow_manifest_temporary_name(&name)
                    && try_remove_stale_owned_file(&entry.path(), cutoff)
                {
                    state.removed = state.removed.saturating_add(1);
                }
            }
        }
    }
    state.removed
}

pub(super) fn canonical_workflow_manifest_temporary_name(value: &str) -> bool {
    value
        .strip_prefix(".workflow-")
        .and_then(|value| value.strip_suffix(".tmp"))
        .is_some_and(canonical_record_id)
}

pub(super) fn safe_cleanup_directory(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|metadata| {
        metadata.file_type().is_dir()
            && !metadata.file_type().is_symlink()
            && !is_windows_reparse_point(&metadata)
    })
}

pub(super) use crate::secure_file::is_windows_reparse_point;
