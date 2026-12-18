#![cfg_attr(not(test), allow(dead_code))]

mod editing;
mod images;
mod presentation;
mod video;
pub(crate) use presentation::*;
mod references;
use references::*;

use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    fs::{self, OpenOptions},
    io::{Cursor, Read},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};
use tauri::http;
use uuid::Uuid;

use crate::authentication::GatewayModelConfig;
use crate::media_studio::{
    StoryImageReference, StoryVideoMediaInput, StoryVideoProviderRequest,
    StoryVideoReferencePurpose,
};

use super::{
    application::{
        allow_story_image_retry, allow_story_video_retry, apply_actual_video_last_frame,
        apply_story_project_settings, apply_story_project_source, apply_story_resource_prompt,
        apply_story_segment_duration, apply_story_segment_edit, apply_story_video_guidance,
        archive_completed_story_video, begin_story_asset_image_generation,
        begin_story_frame_image_generation, begin_story_video_generation,
        complete_story_asset_image_generation, complete_story_frame_image_generation,
        complete_story_video_generation, fail_story_video_generation, make_story_project,
        story_asset_image_prompt, update_story_video_generation_progress,
        StoryActualVideoLastFrame, StoryAssetImageCompletion, StoryAssetImageGenerationInput,
        StoryCompletedVideoArchiveInput, StoryFrameImageCompletion, StoryFrameImageGenerationInput,
        StoryFrameRoleInput, StoryImageConfirmationInput, StoryImageImportInput,
        StoryImageRetryInput, StoryLastFrameClearInput, StoryLatestFramesInput,
        StoryLatestResourceImagesInput, StoryProjectCreationInput, StoryProjectSettingsInput,
        StoryProjectSourceInput, StoryResourcePromptInput, StorySegmentDurationInput,
        StorySegmentEditInput, StorySegmentStructureInput, StoryVideoCompletion,
        StoryVideoGenerationPollInput, StoryVideoGenerationStartInput, StoryVideoGuidanceInput,
        StoryVideoRetryInput,
    },
    batch::StoryMediaBatchExecutionRegistry,
    domain::{
        StoryImage, StoryImageCollection, StoryProject, StorySegment, StorySegmentKind,
        StoryVideoAttempt, StoryVideoGuidanceMode,
    },
    execution::StoryPlanningExecutionRegistry,
    planning::project_fingerprint,
    projection::{StoryMediaPresentation, StoryProjectSnapshot},
    store::{
        StoryProjectCursor, StoryProjectPage, StoryProjectStore, MAXIMUM_STORY_IMAGE_BYTES,
        MAXIMUM_STORY_VIDEO_BYTES,
    },
};

const MAXIMUM_CLOSED_PRESENTATIONS: usize = 64;

pub(super) struct StoryAssetImageGenerationIntent {
    pub snapshot: StoryProjectSnapshot,
    pub project_id: String,
    pub resource_id: String,
    pub attempt_id: String,
    pub model_config_id: String,
    pub prompt: String,
}

pub(super) struct StoryFrameImageGenerationIntent {
    pub snapshot: StoryProjectSnapshot,
    pub project_id: String,
    pub segment_id: String,
    pub frame_role: StoryFrameRoleInput,
    pub attempt_id: String,
    pub model_config_id: String,
    pub prompt: String,
    pub references: Vec<StoryImageReference>,
}

pub(super) struct StoryVideoGenerationIntent {
    pub snapshot: StoryProjectSnapshot,
    pub project_id: String,
    pub segment_id: String,
    pub attempt_id: String,
    pub provider_request: StoryVideoProviderRequest,
}

pub(super) struct StoryVideoPollIntent {
    pub snapshot: StoryProjectSnapshot,
    pub project_id: String,
    pub segment_id: String,
    pub attempt: StoryVideoAttempt,
    pub provider_job_id: String,
}

struct StoryFrameImageReferences {
    values: Vec<StoryImageReference>,
    previous_tail_index: Option<usize>,
    current_first_index: Option<usize>,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct StoryMediaScope {
    owner_hash: String,
    authentication_generation: u64,
    presentation_id: String,
}

#[derive(Clone)]
struct StoryMediaEntry {
    scope: StoryMediaScope,
    project_id: String,
    filename: String,
    mime_type: String,
    maximum_bytes: usize,
    token: String,
}

#[derive(Default)]
struct StoryMediaState {
    entries: HashMap<String, StoryMediaEntry>,
    open_presentations: HashSet<StoryMediaScope>,
    closed_presentations: HashSet<StoryMediaScope>,
}

#[derive(Clone, Default)]
struct StoryMediaVault {
    state: Arc<Mutex<StoryMediaState>>,
}

impl StoryMediaVault {
    fn present_project(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        session_token: &str,
        project: &StoryProject,
    ) -> Result<HashMap<String, StoryMediaPresentation>, String> {
        let scope = story_media_scope(owner_user_id, authentication_generation, presentation_id)?;
        if !valid_uuid(session_token) {
            return Err(media_error());
        }
        let specifications = media_specifications(project)?;
        let current_filenames = specifications
            .iter()
            .map(|value| value.filename.as_str())
            .collect::<HashSet<_>>();
        let mut state = self.state.lock().map_err(|_| media_error())?;
        if state.closed_presentations.contains(&scope) {
            return Err("剧情创作页面已关闭，请重新打开后再试。".into());
        }
        state.open_presentations.insert(scope.clone());
        state.entries.retain(|_, entry| {
            entry.scope != scope
                || entry.project_id != project.id
                || current_filenames.contains(entry.filename.as_str())
        });

        let mut presented = HashMap::with_capacity(specifications.len());
        for specification in specifications {
            let existing = state.entries.values().find(|entry| {
                entry.scope == scope
                    && entry.project_id == project.id
                    && entry.filename == specification.filename
                    && entry.mime_type == specification.mime_type
                    && entry.maximum_bytes == specification.maximum_bytes
            });
            let token = existing
                .map(|entry| entry.token.clone())
                .unwrap_or_else(|| Uuid::new_v4().simple().to_string());
            state
                .entries
                .entry(token.clone())
                .or_insert_with(|| StoryMediaEntry {
                    scope: scope.clone(),
                    project_id: project.id.clone(),
                    filename: specification.filename.clone(),
                    mime_type: specification.mime_type,
                    maximum_bytes: specification.maximum_bytes,
                    token: token.clone(),
                });
            presented.insert(
                specification.filename,
                StoryMediaPresentation {
                    content_token: token.clone(),
                    preview_url: story_preview_url(session_token, &scope.presentation_id, &token),
                },
            );
        }
        Ok(presented)
    }

    fn resolve(
        &self,
        owner_hash: &str,
        authentication_generation: u64,
        presentation_id: &str,
        token: &str,
    ) -> Result<StoryMediaEntry, String> {
        if !valid_owner_hash(owner_hash) || !valid_content_token(token) {
            return Err(media_error());
        }
        let presentation_id = canonical_uuid(presentation_id)?;
        let state = self.state.lock().map_err(|_| media_error())?;
        state
            .entries
            .get(token)
            .filter(|entry| {
                entry.scope.owner_hash == owner_hash
                    && entry.scope.authentication_generation == authentication_generation
                    && entry.scope.presentation_id == presentation_id
                    && !state.closed_presentations.contains(&entry.scope)
            })
            .cloned()
            .ok_or_else(media_error)
    }

    fn close_presentation(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
    ) -> Result<(), String> {
        let scope = story_media_scope(owner_user_id, authentication_generation, presentation_id)?;
        let mut state = self.state.lock().map_err(|_| media_error())?;
        state.entries.retain(|_, entry| entry.scope != scope);
        state.open_presentations.remove(&scope);
        state.closed_presentations.insert(scope.clone());
        if state.closed_presentations.len() > MAXIMUM_CLOSED_PRESENTATIONS {
            state.closed_presentations.clear();
            state.closed_presentations.insert(scope);
        }
        Ok(())
    }

    fn require_open_presentation(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
    ) -> Result<(), String> {
        let scope = story_media_scope(owner_user_id, authentication_generation, presentation_id)?;
        let state = self.state.lock().map_err(|_| media_error())?;
        if state.open_presentations.contains(&scope) && !state.closed_presentations.contains(&scope)
        {
            Ok(())
        } else {
            Err("剧情创作页面已经变化，请重新打开后再试。".into())
        }
    }

    fn reset(&self) {
        if let Ok(mut state) = self.state.lock() {
            state.entries.clear();
            state.open_presentations.clear();
            state.closed_presentations.clear();
        }
    }
}

#[derive(Clone)]
struct StoryPreviewSession {
    owner_hash: String,
    authentication_generation: u64,
    token: String,
}

#[derive(Clone)]
pub(crate) struct StoryStudioManager {
    store: StoryProjectStore,
    media: StoryMediaVault,
    preview_session: Arc<Mutex<Option<StoryPreviewSession>>>,
    pub(super) planning_executions: StoryPlanningExecutionRegistry,
    pub(super) batch_executions: StoryMediaBatchExecutionRegistry,
}

impl StoryStudioManager {
    pub(crate) fn new(app_data_directory: PathBuf) -> Result<Self, String> {
        Ok(Self {
            store: StoryProjectStore::new(app_data_directory)?,
            media: StoryMediaVault::default(),
            preview_session: Arc::new(Mutex::new(None)),
            planning_executions: StoryPlanningExecutionRegistry::default(),
            batch_executions: StoryMediaBatchExecutionRegistry::default(),
        })
    }

    pub(crate) fn from_runtime() -> Result<Self, String> {
        let app_data_directory = dirs::data_local_dir()
            .ok_or_else(|| "无法定位应用数据目录。".to_owned())?
            .join("com.chatos.windows");
        Self::new(app_data_directory)
    }

    pub(crate) async fn cleanup_stale_temporaries(&self) -> usize {
        let store = self.store.clone();
        tauri::async_runtime::spawn_blocking(move || {
            store
                .cleanup_stale_temporaries()
                .saturating_add(super::video_tail::cleanup_stale_temporaries())
        })
        .await
        .unwrap_or_default()
    }

    pub(super) fn present_project(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        project_id: &str,
    ) -> Result<StoryProjectSnapshot, String> {
        let session = self.activate_session(owner_user_id, authentication_generation)?;
        let project = self.store.load_native_project(owner_user_id, project_id)?;
        self.project_snapshot(
            owner_user_id,
            authentication_generation,
            presentation_id,
            &session,
            &project,
        )
    }

    pub(super) fn present_page(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        after: Option<StoryProjectCursor>,
        limit: usize,
    ) -> Result<StoryProjectPage, String> {
        let session = self.activate_session(owner_user_id, authentication_generation)?;
        let page = self.store.load_native_page(owner_user_id, after, limit)?;
        let items = page
            .items
            .iter()
            .map(|project| {
                self.project_snapshot(
                    owner_user_id,
                    authentication_generation,
                    presentation_id,
                    &session,
                    project,
                )
            })
            .collect::<Result<Vec<_>, _>>()?;
        Ok(StoryProjectPage {
            items,
            next_cursor: page.next_cursor,
            unreadable_count: page.unreadable_count,
        })
    }

    pub(super) fn discard_presentation(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
    ) -> Result<(), String> {
        self.require_active_session(owner_user_id, authentication_generation, None)?;
        self.planning_executions.cancel_presentation(
            owner_user_id,
            authentication_generation,
            presentation_id,
        );
        self.media
            .close_presentation(owner_user_id, authentication_generation, presentation_id)
    }

    pub(crate) fn reset(&self) {
        self.planning_executions.reset();
        self.batch_executions.reset();
        if let Ok(mut session) = self.preview_session.lock() {
            *session = None;
        }
        self.media.reset();
    }

    pub(super) fn reset_session_if_matches(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
    ) {
        let Ok(owner_hash) = owner_hash(owner_user_id) else {
            return;
        };
        if let Ok(mut session) = self.preview_session.lock() {
            let matches = session.as_ref().is_some_and(|active| {
                active.owner_hash == owner_hash
                    && active.authentication_generation == authentication_generation
            });
            if matches {
                self.planning_executions
                    .cancel_session(owner_user_id, authentication_generation);
                *session = None;
                self.media.reset();
            }
        }
    }
}
