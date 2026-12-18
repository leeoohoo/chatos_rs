use super::*;

pub(super) fn cleanup_story_temporaries(root: &Path, cutoff: SystemTime) -> usize {
    if !safe_cleanup_directory(root) {
        return 0;
    }
    let accounts = root.join("Accounts");
    if !safe_cleanup_directory(&accounts) {
        return 0;
    }
    let mut state = StoryTemporaryCleanupState::default();
    let Ok(owners) = fs::read_dir(&accounts) else {
        return 0;
    };
    for owner in owners.flatten() {
        if !state.visit() {
            break;
        }
        let Some(owner_name) = owner.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        let owner_path = owner.path();
        if !valid_owner_hash(&owner_name) || !safe_cleanup_directory(&owner_path) {
            continue;
        }
        let projects = owner_path.join("Projects");
        cleanup_story_projects(&projects, cutoff, &mut state);
    }
    state.removed
}

pub(super) fn cleanup_story_projects(
    projects: &Path,
    cutoff: SystemTime,
    state: &mut StoryTemporaryCleanupState,
) {
    if !safe_cleanup_directory(projects) {
        return;
    }
    let Ok(entries) = fs::read_dir(projects) else {
        return;
    };
    for entry in entries.flatten() {
        if !state.visit() {
            return;
        }
        let Some(project_id) = entry.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        let project = entry.path();
        if canonical_project_id(&project_id).is_err() || !safe_cleanup_directory(&project) {
            continue;
        }
        cleanup_story_project(&project, &project_id, cutoff, state);
        if state.visited >= MAXIMUM_STORY_CLEANUP_ENTRIES {
            return;
        }
    }
}

pub(super) fn cleanup_story_project(
    project: &Path,
    project_id: &str,
    cutoff: SystemTime,
    state: &mut StoryTemporaryCleanupState,
) {
    let referenced_media = load_project_manifest(project, project_id)
        .ok()
        .map(|project| project_media_filenames(&project));
    let Ok(entries) = fs::read_dir(project) else {
        return;
    };
    for entry in entries.flatten() {
        if !state.visit() {
            return;
        }
        let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        let path = entry.path();
        if name == "runs" && safe_cleanup_directory(&path) {
            cleanup_story_runs(&path, cutoff, state);
        } else if (canonical_story_project_temporary_name(&name)
            || referenced_media
                .as_ref()
                .is_some_and(|media| canonical_story_media_name(&name) && !media.contains(&name)))
            && try_remove_stale_owned_file(&path, cutoff)
        {
            state.removed = state.removed.saturating_add(1);
        }
        if state.visited >= MAXIMUM_STORY_CLEANUP_ENTRIES {
            return;
        }
    }
}

pub(super) fn project_media_filenames(project: &StoryProject) -> HashSet<String> {
    let mut filenames = HashSet::new();
    for image in project
        .characters
        .iter()
        .flat_map(|value| &value.media.images)
        .chain(project.scenes.iter().flat_map(|value| &value.media.images))
        .chain(project.props.iter().flat_map(|value| &value.media.images))
        .chain(
            project
                .segments
                .iter()
                .flat_map(|value| value.first_frames.images.iter()),
        )
        .chain(
            project
                .segments
                .iter()
                .flat_map(|value| value.last_frames.images.iter()),
        )
    {
        filenames.insert(image.filename.clone());
    }
    for video in project
        .segments
        .iter()
        .flat_map(|segment| segment.video.iter().chain(segment.archived_videos.iter()))
    {
        filenames.insert(video.filename.clone());
    }
    filenames
}

pub(super) fn cleanup_story_runs(
    runs: &Path,
    cutoff: SystemTime,
    state: &mut StoryTemporaryCleanupState,
) {
    let Ok(entries) = fs::read_dir(runs) else {
        return;
    };
    for entry in entries.flatten() {
        if !state.visit() {
            return;
        }
        let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        if canonical_story_run_temporary_name(&name)
            && try_remove_stale_owned_file(&entry.path(), cutoff)
        {
            state.removed = state.removed.saturating_add(1);
        }
    }
}

#[derive(Default)]
pub(super) struct StoryTemporaryCleanupState {
    pub(super) visited: usize,
    pub(super) removed: usize,
}

impl StoryTemporaryCleanupState {
    pub(super) fn visit(&mut self) -> bool {
        if self.visited >= MAXIMUM_STORY_CLEANUP_ENTRIES {
            return false;
        }
        self.visited += 1;
        true
    }
}

pub(super) fn canonical_story_project_temporary_name(name: &str) -> bool {
    if name == "project.json.tmp" || canonical_story_shared_temporary_name(name) {
        return true;
    }
    name.strip_prefix("media-batch-")
        .and_then(|value| value.strip_suffix(".json.tmp"))
        .is_some_and(|value| canonical_project_id(value).is_ok())
}

pub(super) fn canonical_story_run_temporary_name(name: &str) -> bool {
    name.strip_suffix(".json.tmp")
        .is_some_and(|value| canonical_project_id(value).is_ok())
        || canonical_story_shared_temporary_name(name)
}

pub(super) fn canonical_story_shared_temporary_name(name: &str) -> bool {
    name.strip_prefix(".story-json-")
        .and_then(|value| value.strip_suffix(".tmp"))
        .is_some_and(|value| canonical_project_id(value).is_ok())
}

pub(super) fn canonical_story_media_name(name: &str) -> bool {
    let (prefix, suffix) = if name.starts_with("image-") && name.ends_with(".png") {
        ("image-", ".png")
    } else if name.starts_with("video-") && name.ends_with(".mp4") {
        ("video-", ".mp4")
    } else {
        return false;
    };
    let Some(token) = name
        .strip_prefix(prefix)
        .and_then(|value| value.strip_suffix(suffix))
    else {
        return false;
    };
    token.len() == 32
        && token
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

pub(super) fn safe_cleanup_directory(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|metadata| is_private_directory_metadata(&metadata))
}

pub(super) fn project_references_media(
    project: &StoryProject,
    filename: &str,
    expected_mime_type: &str,
    maximum_bytes: usize,
) -> bool {
    if maximum_bytes == MAXIMUM_STORY_IMAGE_BYTES {
        return project
            .characters
            .iter()
            .flat_map(|value| &value.media.images)
            .chain(project.scenes.iter().flat_map(|value| &value.media.images))
            .chain(project.props.iter().flat_map(|value| &value.media.images))
            .chain(
                project
                    .segments
                    .iter()
                    .flat_map(|value| value.first_frames.images.iter()),
            )
            .chain(
                project
                    .segments
                    .iter()
                    .flat_map(|value| value.last_frames.images.iter()),
            )
            .any(|image| image.filename == filename && image.mime_type == expected_mime_type);
    }
    expected_mime_type == "video/mp4"
        && project
            .segments
            .iter()
            .flat_map(|segment| segment.video.iter().chain(segment.archived_videos.iter()))
            .any(|video| video.filename == filename)
}
