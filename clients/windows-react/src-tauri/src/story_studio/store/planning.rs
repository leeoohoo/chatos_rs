use super::*;

impl StoryProjectStore {
    pub(in crate::story_studio) fn save_planning_run(
        &self,
        owner_user_id: &str,
        run: &StoryPlanningRun,
    ) -> Result<(), String> {
        let owner = validate_owner(owner_user_id)?;
        let owner_hash = owner_hash(owner);
        let project_id = canonical_project_id(&run.project_id)?;
        let run_id = canonical_project_id(run.id())?;
        run.validate(&owner_hash, &project_id)?;
        let bytes = serde_json::to_vec(run).map_err(|_| planning_store_error())?;
        if bytes.is_empty() || bytes.len() > MAXIMUM_PLANNING_RUN_BYTES {
            return Err(planning_store_error());
        }
        let _guard = self.mutation_lock.lock().map_err(|_| store_error())?;
        let projects = self
            .existing_projects_directory(owner)?
            .ok_or_else(planning_store_error)?;
        let project_directory = projects.join(&project_id);
        validate_private_directory(&project_directory)?;
        let runs_directory = private_child_directory(&project_directory, "runs")?;
        let target = runs_directory.join(format!("{run_id}.json"));
        if target.exists() {
            let existing_bytes = read_private_file(&target, MAXIMUM_PLANNING_RUN_BYTES)?;
            let existing: StoryPlanningRun =
                serde_json::from_slice(&existing_bytes).map_err(|_| planning_store_error())?;
            existing.validate(&owner_hash, &project_id)?;
            if (existing.applied && !run.applied)
                || (existing.abandoned_at_unix_ms.is_some() && run.abandoned_at_unix_ms.is_none())
            {
                return Err("剧情规划运行已经结束，不能被迟到结果覆盖。".into());
            }
        }
        commit_private_json(
            &runs_directory,
            &format!("{run_id}.json.tmp"),
            &format!("{run_id}.json"),
            &bytes,
        )
    }

    pub(in crate::story_studio) fn load_planning_run(
        &self,
        owner_user_id: &str,
        project_id: &str,
        run_id: &str,
    ) -> Result<StoryPlanningRun, String> {
        let owner = validate_owner(owner_user_id)?;
        let expected_owner_hash = owner_hash(owner);
        let project_id = canonical_project_id(project_id)?;
        let run_id = canonical_project_id(run_id)?;
        let projects = self
            .existing_projects_directory(owner)?
            .ok_or_else(planning_store_error)?;
        let project_directory = projects.join(&project_id);
        validate_private_directory(&project_directory)?;
        let runs_directory = project_directory.join("runs");
        validate_private_directory(&runs_directory)?;
        let bytes = read_private_file(
            &runs_directory.join(format!("{run_id}.json")),
            MAXIMUM_PLANNING_RUN_BYTES,
        )?;
        let run: StoryPlanningRun =
            serde_json::from_slice(&bytes).map_err(|_| planning_store_error())?;
        if run.id() != run_id {
            return Err(planning_store_error());
        }
        run.validate(&expected_owner_hash, &project_id)?;
        Ok(run)
    }

    pub(in crate::story_studio) fn load_planning_history(
        &self,
        owner_user_id: &str,
        project_id: &str,
        after: Option<StoryProjectCursor>,
        requested_limit: usize,
    ) -> Result<StoryPlanningHistoryPage, String> {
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
            .ok_or_else(planning_store_error)?;
        let project_directory = projects.join(&project_id);
        validate_private_directory(&project_directory)?;
        let runs_directory = project_directory.join("runs");
        if !runs_directory.exists() {
            return Ok(StoryPlanningHistoryPage {
                runs: Vec::new(),
                next_cursor: None,
                unreadable_count: 0,
                recovered_project: None,
            });
        }
        validate_private_directory(&runs_directory)?;
        let mut candidates = Vec::with_capacity(limit.saturating_add(1));
        for (visited, entry) in fs::read_dir(&runs_directory)
            .map_err(|_| planning_store_error())?
            .enumerate()
        {
            if visited >= MAXIMUM_STORY_HISTORY_SCAN_ENTRIES {
                return Err(planning_store_error());
            }
            let Ok(entry) = entry else { continue };
            let filename = entry.file_name().to_string_lossy().into_owned();
            let Some(run_id) = filename.strip_suffix(".json") else {
                continue;
            };
            if canonical_project_id(run_id).is_err() {
                continue;
            }
            let path = entry.path();
            let Ok(metadata) = fs::symlink_metadata(&path) else {
                continue;
            };
            if !metadata.file_type().is_file() || metadata.file_type().is_symlink() {
                continue;
            }
            let cursor = StoryProjectCursor {
                modified_at_unix_ms: system_time_milliseconds(metadata.modified().ok()),
                record_id: run_id.to_owned(),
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
        let mut runs = Vec::with_capacity(limit);
        let mut unreadable_count = 0usize;
        for (path, cursor) in candidates.iter().take(limit) {
            let loaded = read_private_file(path, MAXIMUM_PLANNING_RUN_BYTES)
                .and_then(|bytes| {
                    serde_json::from_slice::<StoryPlanningRun>(&bytes)
                        .map_err(|_| planning_store_error())
                })
                .and_then(|run| {
                    if run.id() != cursor.record_id {
                        return Err(planning_store_error());
                    }
                    run.validate(&expected_owner_hash, &project_id)?;
                    Ok(run)
                });
            match loaded {
                Ok(run) => runs.push(run),
                Err(_) => unreadable_count = unreadable_count.saturating_add(1),
            }
        }
        runs.sort_by(|left, right| {
            right
                .updated_at_unix_ms
                .cmp(&left.updated_at_unix_ms)
                .then_with(|| right.id().cmp(left.id()))
        });

        let mut recovered_project = None;
        if after.is_none() {
            let current = load_project_manifest(&project_directory, &project_id)?;
            if let Some(index) = runs.iter().position(|run| {
                !run.applied
                    && run.abandoned_at_unix_ms.is_none()
                    && run.checkpoint.pending_calls.is_empty()
                    && run.checkpoint.in_flight_call_id.is_none()
                    && super::super::tools::validate_completion(run).is_ok()
                    && (project_fingerprint(&current).ok().as_ref()
                        == Some(&run.base_project_fingerprint)
                        || project_fingerprint(&current).ok()
                            == project_fingerprint(&run.draft).ok())
            }) {
                let mut candidate = runs[index].clone();
                candidate.checkpoint.status = StoryPlanningStatus::Completed;
                candidate
                    .checkpoint
                    .completion_result
                    .get_or_insert_with(|| "本阶段规划完成，已通过客户端恢复校验。".into());
                candidate.checkpoint.result = candidate.checkpoint.completion_result.clone();
                if let Ok((applied, project)) = self.apply_planning_run(
                    owner,
                    &candidate,
                    system_time_milliseconds(Some(std::time::SystemTime::now())),
                ) {
                    runs[index] = applied;
                    recovered_project = Some(StoryProjectSnapshot::from_project(&project));
                }
            }
        }
        Ok(StoryPlanningHistoryPage {
            runs: runs.iter().map(|run| run.snapshot(owner)).collect(),
            next_cursor,
            unreadable_count,
            recovered_project,
        })
    }
}
