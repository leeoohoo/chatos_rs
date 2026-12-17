use super::*;

impl StoryProjectStore {
    pub(in crate::story_studio) fn save_media_batch(
        &self,
        owner_user_id: &str,
        batch: &StoryMediaBatchRecord,
    ) -> Result<(), String> {
        let owner = validate_owner(owner_user_id)?;
        let expected_owner_hash = owner_hash(owner);
        let project_id = canonical_project_id(&batch.project_id)?;
        let batch_id = canonical_project_id(&batch.id)?;
        batch.validate(&expected_owner_hash, &project_id)?;
        let bytes = serde_json::to_vec(batch).map_err(|_| media_batch_store_error())?;
        if bytes.is_empty() || bytes.len() > MAXIMUM_MEDIA_BATCH_BYTES {
            return Err(media_batch_store_error());
        }
        let _guard = self.mutation_lock.lock().map_err(|_| store_error())?;
        let projects = self
            .existing_projects_directory(owner)?
            .ok_or_else(media_batch_store_error)?;
        let project_directory = projects.join(&project_id);
        validate_private_directory(&project_directory)?;
        commit_private_json(
            &project_directory,
            &format!("media-batch-{batch_id}.json.tmp"),
            &format!("media-batch-{batch_id}.json"),
            &bytes,
        )
    }

    /// Write-ahead batch first, canonical project second, then normalize the expected digest.
    /// A retry can safely complete either interrupted write without overwriting manual edits.
    pub(in crate::story_studio) fn commit_media_batch(
        &self,
        owner_user_id: &str,
        batch: &mut StoryMediaBatchRecord,
    ) -> Result<(), String> {
        let owner = validate_owner(owner_user_id)?;
        let expected_owner_hash = owner_hash(owner);
        let project_id = canonical_project_id(&batch.project_id)?;
        let batch_id = canonical_project_id(&batch.id)?;
        batch.validate(&expected_owner_hash, &project_id)?;
        let _guard = self.mutation_lock.lock().map_err(|_| store_error())?;
        let projects = self
            .existing_projects_directory(owner)?
            .ok_or_else(media_batch_store_error)?;
        let project_directory = projects.join(&project_id);
        validate_private_directory(&project_directory)?;
        let current = load_project_manifest(&project_directory, &project_id)?;
        let current_fingerprint = project_fingerprint(&current)?;
        let draft_fingerprint = project_fingerprint(&batch.draft)?;
        if current_fingerprint != batch.expected_project_fingerprint
            && current_fingerprint != draft_fingerprint
        {
            return Err("项目已被修改，不能覆盖旧制作批次。".into());
        }
        let batch_target = format!("media-batch-{batch_id}.json");
        let batch_temporary = format!("media-batch-{batch_id}.json.tmp");
        let batch_bytes = serde_json::to_vec(batch).map_err(|_| media_batch_store_error())?;
        if batch_bytes.is_empty() || batch_bytes.len() > MAXIMUM_MEDIA_BATCH_BYTES {
            return Err(media_batch_store_error());
        }
        commit_private_json(
            &project_directory,
            &batch_temporary,
            &batch_target,
            &batch_bytes,
        )?;
        if current_fingerprint != draft_fingerprint {
            let project_bytes = serde_json::to_vec(&batch.draft).map_err(|_| store_error())?;
            if project_bytes.is_empty() || project_bytes.len() > MAXIMUM_PROJECT_BYTES {
                return Err(store_error());
            }
            commit_project_manifest(&project_directory, &project_bytes)?;
        }
        batch.expected_project_fingerprint = draft_fingerprint;
        let normalized_bytes = serde_json::to_vec(batch).map_err(|_| media_batch_store_error())?;
        commit_private_json(
            &project_directory,
            &batch_temporary,
            &batch_target,
            &normalized_bytes,
        )
    }

    pub(in crate::story_studio) fn load_media_batch(
        &self,
        owner_user_id: &str,
        project_id: &str,
        batch_id: &str,
    ) -> Result<StoryMediaBatchRecord, String> {
        let owner = validate_owner(owner_user_id)?;
        let expected_owner_hash = owner_hash(owner);
        let project_id = canonical_project_id(project_id)?;
        let batch_id = canonical_project_id(batch_id)?;
        let projects = self
            .existing_projects_directory(owner)?
            .ok_or_else(media_batch_store_error)?;
        let project_directory = projects.join(&project_id);
        validate_private_directory(&project_directory)?;
        let path = project_directory.join(format!("media-batch-{batch_id}.json"));
        let bytes = read_private_file(&path, MAXIMUM_MEDIA_BATCH_BYTES)?;
        let batch: StoryMediaBatchRecord =
            serde_json::from_slice(&bytes).map_err(|_| media_batch_store_error())?;
        if batch.id != batch_id {
            return Err(media_batch_store_error());
        }
        batch.validate(&expected_owner_hash, &project_id)?;
        Ok(batch)
    }

    pub(in crate::story_studio) fn load_media_batch_history(
        &self,
        owner_user_id: &str,
        project_id: &str,
        after: Option<StoryProjectCursor>,
        requested_limit: usize,
    ) -> Result<StoryMediaBatchHistoryPage, String> {
        let owner = validate_owner(owner_user_id)?;
        let expected_owner_hash = owner_hash(owner);
        let project_id = canonical_project_id(project_id)?;
        if let Some(cursor) = &after {
            validate_cursor(cursor)?;
        }
        let limit = if requested_limit == 0 {
            DEFAULT_HISTORY_PAGE_SIZE
        } else {
            requested_limit.clamp(1, MAXIMUM_PROJECT_PAGE_SIZE)
        };
        let projects = self
            .existing_projects_directory(owner)?
            .ok_or_else(media_batch_store_error)?;
        let project_directory = projects.join(&project_id);
        validate_private_directory(&project_directory)?;
        let mut candidates = Vec::with_capacity(limit.saturating_add(1));
        for (visited, entry) in fs::read_dir(&project_directory)
            .map_err(|_| media_batch_store_error())?
            .enumerate()
        {
            if visited >= MAXIMUM_STORY_HISTORY_SCAN_ENTRIES {
                return Err(media_batch_store_error());
            }
            let Ok(entry) = entry else { continue };
            let filename = entry.file_name().to_string_lossy().into_owned();
            let Some(batch_id) = filename
                .strip_prefix("media-batch-")
                .and_then(|value| value.strip_suffix(".json"))
            else {
                continue;
            };
            if canonical_project_id(batch_id).is_err() {
                continue;
            }
            let path = entry.path();
            let Ok(metadata) = fs::symlink_metadata(&path) else {
                continue;
            };
            if !is_private_file_metadata(&metadata) {
                continue;
            }
            let cursor = StoryProjectCursor {
                modified_at_unix_ms: system_time_milliseconds(metadata.modified().ok()),
                record_id: batch_id.to_owned(),
            };
            if after
                .as_ref()
                .is_some_and(|after| !cursor_is_after(&cursor, after))
            {
                continue;
            }
            candidates.push((path, cursor));
        }
        let next_cursor = page_history(&mut candidates, limit);
        let mut batches = Vec::with_capacity(limit);
        let mut unreadable_count = 0usize;
        for (path, cursor) in candidates.iter().take(limit) {
            let loaded = read_private_file(path, MAXIMUM_MEDIA_BATCH_BYTES)
                .and_then(|bytes| {
                    serde_json::from_slice::<StoryMediaBatchRecord>(&bytes)
                        .map_err(|_| media_batch_store_error())
                })
                .and_then(|batch| {
                    if batch.id != cursor.record_id {
                        return Err(media_batch_store_error());
                    }
                    batch.validate(&expected_owner_hash, &project_id)?;
                    Ok(batch)
                });
            match loaded {
                Ok(batch) => batches.push(batch.snapshot(owner)),
                Err(_) => unreadable_count = unreadable_count.saturating_add(1),
            }
        }
        batches.sort_by(|left, right| {
            right
                .updated_at_unix_ms
                .cmp(&left.updated_at_unix_ms)
                .then_with(|| right.id.cmp(&left.id))
        });
        Ok(StoryMediaBatchHistoryPage {
            batches,
            next_cursor,
            unreadable_count,
        })
    }

    pub(in crate::story_studio) fn inspect_media_batches(
        &self,
        owner_user_id: &str,
        project_id: &str,
    ) -> Result<(bool, usize), String> {
        let owner = validate_owner(owner_user_id)?;
        let expected_owner_hash = owner_hash(owner);
        let project_id = canonical_project_id(project_id)?;
        let projects = self
            .existing_projects_directory(owner)?
            .ok_or_else(media_batch_store_error)?;
        let project_directory = projects.join(&project_id);
        validate_private_directory(&project_directory)?;
        let mut unfinished = false;
        let mut unreadable = 0usize;
        for (visited, entry) in fs::read_dir(&project_directory)
            .map_err(|_| media_batch_store_error())?
            .enumerate()
        {
            if visited >= MAXIMUM_STORY_HISTORY_SCAN_ENTRIES {
                return Err(media_batch_store_error());
            }
            let Ok(entry) = entry else { continue };
            let filename = entry.file_name().to_string_lossy().into_owned();
            let Some(batch_id) = filename
                .strip_prefix("media-batch-")
                .and_then(|value| value.strip_suffix(".json"))
            else {
                continue;
            };
            if canonical_project_id(batch_id).is_err() {
                continue;
            }
            let loaded = read_private_file(&entry.path(), MAXIMUM_MEDIA_BATCH_BYTES)
                .and_then(|bytes| {
                    serde_json::from_slice::<StoryMediaBatchRecord>(&bytes)
                        .map_err(|_| media_batch_store_error())
                })
                .and_then(|batch| {
                    if batch.id != batch_id {
                        return Err(media_batch_store_error());
                    }
                    batch.validate(&expected_owner_hash, &project_id)?;
                    Ok(batch)
                });
            match loaded {
                Ok(batch) => {
                    if !matches!(
                        batch.status,
                        super::super::batch::StoryMediaBatchStatus::Completed
                            | super::super::batch::StoryMediaBatchStatus::Abandoned
                    ) {
                        unfinished = true;
                    }
                }
                Err(_) => unreadable = unreadable.saturating_add(1),
            }
        }
        Ok((unfinished, unreadable))
    }
}
