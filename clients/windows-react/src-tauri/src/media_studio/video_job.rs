mod journal;
#[cfg(test)]
mod tests;
use journal::Journal;
pub(super) use journal::{Reservation, UNCERTAIN};
use serde::Serialize;
use std::{
    collections::{HashMap, HashSet},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
};
use uuid::Uuid;

use super::{
    history::owner_hash,
    video_history::VideoHistoryItem,
    video_provider::{ProviderVideoJob, ResolvedVideoModel, VideoGenerationRequest},
};

const MAXIMUM_ACTIVE_JOBS_PER_OWNER: usize = 4;
const MAXIMUM_RETAINED_JOBS: usize = 64;
const MAXIMUM_POLL_COUNT: u16 = 180;
const MAXIMUM_CLOSED_PRESENTATIONS: usize = 64;

#[derive(Clone, Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct MediaStudioVideoJobSnapshot {
    pub job_id: String,
    pub client_request_id: String,
    pub status: String,
    pub percent: Option<f64>,
    pub provider_job_id: Option<String>,
    pub result: Option<VideoHistoryItem>,
    pub error_message: Option<String>,
    pub terminal: bool,
    pub revision: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct VideoJobScope {
    owner_hash: String,
    authentication_generation: u64,
    presentation_id: String,
}

struct VideoJobEntry {
    sequence: u64,
    scope: VideoJobScope,
    prompt: String,
    record_id: Option<String>,
    writer: Option<Arc<std::fs::File>>,
    runtime: ResolvedVideoModel,
    provider_job: ProviderVideoJob,
    snapshot: MediaStudioVideoJobSnapshot,
    poll_count: u16,
    in_flight: bool,
    lease: u64,
    cancelled: Arc<AtomicBool>,
}

#[derive(Default)]
struct VideoJobState {
    writers: HashMap<String, std::sync::Weak<std::fs::File>>,
    epoch: u64,
    pending: Vec<std::sync::Weak<Reservation>>,
    sequence: u64,
    jobs: HashMap<String, VideoJobEntry>,
    closed_presentations: HashSet<VideoJobScope>,
}

#[derive(Clone)]
pub(super) struct MediaStudioVideoJobRegistry {
    state: Arc<Mutex<VideoJobState>>,
    journal: Journal,
}

pub(super) enum VideoPollStart {
    Snapshot(Box<MediaStudioVideoJobSnapshot>),
    Work(Box<VideoPollWork>),
}

#[derive(Clone)]
pub(super) struct VideoPollWork {
    pub job_id: String,
    pub lease: u64,
    pub prompt: String,
    pub record_id: String,
    pub runtime: ResolvedVideoModel,
    pub provider_job: ProviderVideoJob,
    pub cancelled: Arc<AtomicBool>,
}

impl MediaStudioVideoJobRegistry {
    pub(super) fn new(root: std::path::PathBuf) -> Self {
        Self {
            state: Arc::new(Mutex::new(VideoJobState::default())),
            journal: Journal::new(root),
        }
    }

    pub(super) fn reserve_workflow(
        &self,
        owner: &str,
        generation: u64,
        page: &str,
    ) -> Result<Arc<Reservation>, String> {
        self.state()?
            .reserve(scope(owner, generation, page)?, None, None)
    }

    pub(super) fn attach(
        &self,
        reservation: Arc<Reservation>,
        client_request_id: String,
        prompt: String,
        runtime: ResolvedVideoModel,
        provider_job: ProviderVideoJob,
    ) -> Result<MediaStudioVideoJobSnapshot, String> {
        let scope = reservation.scope.clone();
        let mut state = self.state()?;
        if state.epoch != reservation.epoch || state.closed_presentations.contains(&scope) {
            return Err("视频创作页面已关闭，请重新打开后生成。".into());
        }
        prune_terminal_jobs(&mut state);
        state.sequence = state.sequence.wrapping_add(1);
        let sequence = state.sequence;
        let job_id = Uuid::new_v4().to_string();
        let failed = provider_job.is_failed();
        let snapshot = MediaStudioVideoJobSnapshot {
            job_id: job_id.clone(),
            client_request_id,
            status: if failed {
                "failed".into()
            } else {
                provider_job.status.clone()
            },
            percent: provider_job.progress,
            provider_job_id: Some(provider_job.id.clone()),
            result: None,
            error_message: failed.then(|| provider_failure_message(&provider_job)),
            terminal: failed,
            revision: 1,
        };
        state.jobs.insert(
            job_id,
            VideoJobEntry {
                sequence,
                scope,
                prompt,
                record_id: reservation.record_id.clone(),
                writer: if failed {
                    None
                } else {
                    reservation.writer.clone()
                },
                runtime,
                provider_job,
                snapshot: snapshot.clone(),
                poll_count: 0,
                in_flight: false,
                lease: 0,
                cancelled: Arc::new(AtomicBool::new(false)),
            },
        );
        Ok(snapshot)
    }

    pub(super) fn begin_poll(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        job_id: &str,
    ) -> Result<VideoPollStart, String> {
        let expected = scope(owner_user_id, authentication_generation, presentation_id)?;
        let mut state = self.state()?;
        let entry = scoped_entry_mut(&mut state, &expected, job_id)?;
        if entry.snapshot.terminal || entry.in_flight {
            return Ok(VideoPollStart::Snapshot(Box::new(entry.snapshot.clone())));
        }
        if entry.poll_count >= MAXIMUM_POLL_COUNT {
            let saved = self.journal.finish(entry, "failed");
            entry.snapshot.status = "failed".into();
            entry.snapshot.error_message = Some("视频生成等待超时，可以稍后重新尝试。".into());
            entry.writer = None;
            entry.snapshot.terminal = true;
            entry.snapshot.revision = entry.snapshot.revision.wrapping_add(1);
            saved?;
            return Ok(VideoPollStart::Snapshot(Box::new(entry.snapshot.clone())));
        }
        entry.poll_count += 1;
        entry.in_flight = true;
        entry.lease = entry.lease.wrapping_add(1);
        Ok(VideoPollStart::Work(Box::new(VideoPollWork {
            job_id: job_id.to_owned(),
            lease: entry.lease,
            prompt: entry.prompt.clone(),
            record_id: entry.record_id.clone().unwrap_or_else(|| job_id.to_owned()),
            runtime: entry.runtime.clone(),
            provider_job: entry.provider_job.clone(),
            cancelled: Arc::clone(&entry.cancelled),
        })))
    }

    pub(super) fn update_waiting(
        &self,
        work: &VideoPollWork,
        provider_job: ProviderVideoJob,
    ) -> Result<MediaStudioVideoJobSnapshot, String> {
        let mut state = self.state()?;
        let entry = leased_entry_mut(&mut state, work)?;
        entry.provider_job = provider_job.clone();
        entry.snapshot.status = provider_job.status;
        entry.snapshot.percent = provider_job.progress;
        entry.snapshot.provider_job_id = Some(provider_job.id);
        entry.snapshot.revision = entry.snapshot.revision.wrapping_add(1);
        entry.in_flight = false;
        Ok(entry.snapshot.clone())
    }

    pub(super) fn begin_download(
        &self,
        work: &VideoPollWork,
        provider_job: ProviderVideoJob,
    ) -> Result<MediaStudioVideoJobSnapshot, String> {
        let mut state = self.state()?;
        let entry = leased_entry_mut(&mut state, work)?;
        entry.provider_job = provider_job.clone();
        entry.snapshot.status = "downloading".into();
        entry.snapshot.percent = provider_job.progress.or(Some(100.0));
        entry.snapshot.provider_job_id = Some(provider_job.id);
        entry.snapshot.revision = entry.snapshot.revision.wrapping_add(1);
        Ok(entry.snapshot.clone())
    }

    pub(super) fn begin_saving(
        &self,
        work: &VideoPollWork,
    ) -> Result<MediaStudioVideoJobSnapshot, String> {
        let mut state = self.state()?;
        let entry = leased_entry_mut(&mut state, work)?;
        entry.snapshot.status = "saving".into();
        entry.snapshot.revision = entry.snapshot.revision.wrapping_add(1);
        Ok(entry.snapshot.clone())
    }

    pub(super) fn complete(
        &self,
        work: &VideoPollWork,
        result: VideoHistoryItem,
    ) -> Result<MediaStudioVideoJobSnapshot, String> {
        let mut state = self.state()?;
        let entry = leased_entry_mut(&mut state, work)?;
        self.journal.finish(entry, "completed")?;
        entry.snapshot.status = "completed".into();
        entry.snapshot.percent = Some(100.0);
        entry.snapshot.result = Some(result);
        entry.snapshot.error_message = None;
        entry.writer = None;
        entry.snapshot.terminal = true;
        entry.snapshot.revision = entry.snapshot.revision.wrapping_add(1);
        entry.in_flight = false;
        Ok(entry.snapshot.clone())
    }

    pub(super) fn fail(
        &self,
        work: &VideoPollWork,
        error_message: String,
    ) -> Result<MediaStudioVideoJobSnapshot, String> {
        let mut state = self.state()?;
        let entry = leased_entry_mut(&mut state, work)?;
        let saved = self.journal.finish(entry, "failed");
        entry.snapshot.status = "failed".into();
        entry.snapshot.error_message = Some(bounded_error(error_message));
        entry.writer = None;
        entry.snapshot.terminal = true;
        entry.snapshot.revision = entry.snapshot.revision.wrapping_add(1);
        entry.in_flight = false;
        saved?;
        Ok(entry.snapshot.clone())
    }

    pub(super) fn cancel(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        job_id: &str,
    ) -> Result<(), String> {
        let expected = scope(owner_user_id, authentication_generation, presentation_id)?;
        let mut state = self.state()?;
        let entry = scoped_entry_mut(&mut state, &expected, job_id)?;
        if entry.snapshot.terminal {
            return Ok(());
        }
        let saved = self.journal.finish(entry, "cancelled");
        entry.cancelled.store(true, Ordering::Release);
        entry.snapshot.status = "cancelled".into();
        entry.snapshot.error_message = None;
        entry.writer = None;
        entry.snapshot.terminal = true;
        entry.snapshot.revision = entry.snapshot.revision.wrapping_add(1);
        entry.in_flight = false;
        entry.lease = entry.lease.wrapping_add(1);
        saved
    }

    pub(super) fn discard_presentation(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
    ) -> Result<(), String> {
        let expected = scope(owner_user_id, authentication_generation, presentation_id)?;
        let mut state = self.state()?;
        state.closed_presentations.insert(expected.clone());
        if state.closed_presentations.len() > MAXIMUM_CLOSED_PRESENTATIONS {
            state.closed_presentations.clear();
            state.closed_presentations.insert(expected.clone());
        }
        for entry in state
            .jobs
            .values_mut()
            .filter(|entry| entry.scope == expected)
        {
            entry.cancelled.store(true, Ordering::Release);
            entry.snapshot.status = "cancelled".into();
            entry.snapshot.error_message = None;
            entry.writer = None;
            entry.snapshot.terminal = true;
            entry.snapshot.revision = entry.snapshot.revision.wrapping_add(1);
            entry.in_flight = false;
            entry.lease = entry.lease.wrapping_add(1);
        }
        Ok(())
    }

    pub(super) fn reset(&self) {
        if let Ok(mut state) = self.state.lock() {
            for entry in state.jobs.values() {
                entry.cancelled.store(true, Ordering::Release);
            }
            state.epoch = state.epoch.wrapping_add(1);
            state.jobs.clear();
            state.closed_presentations.clear();
            state.sequence = state.sequence.wrapping_add(1);
        }
    }

    fn state(&self) -> Result<std::sync::MutexGuard<'_, VideoJobState>, String> {
        self.state
            .lock()
            .map_err(|_| "视频生成任务状态不可用。".to_owned())
    }
}

fn scope(
    owner_user_id: &str,
    authentication_generation: u64,
    presentation_id: &str,
) -> Result<VideoJobScope, String> {
    let parsed = Uuid::parse_str(presentation_id).map_err(|_| "视频创作页面标识无效。")?;
    if parsed.to_string() != presentation_id {
        return Err("视频创作页面标识无效。".into());
    }
    Ok(VideoJobScope {
        owner_hash: owner_hash(owner_user_id),
        authentication_generation,
        presentation_id: presentation_id.to_owned(),
    })
}

fn scoped_entry_mut<'a>(
    state: &'a mut VideoJobState,
    expected: &VideoJobScope,
    job_id: &str,
) -> Result<&'a mut VideoJobEntry, String> {
    if !valid_job_id(job_id) {
        return Err("视频生成任务标识无效。".into());
    }
    state
        .jobs
        .get_mut(job_id)
        .filter(|entry| entry.scope == *expected)
        .ok_or_else(|| "视频生成任务不存在或已失效。".to_owned())
}

fn leased_entry_mut<'a>(
    state: &'a mut VideoJobState,
    work: &VideoPollWork,
) -> Result<&'a mut VideoJobEntry, String> {
    let entry = state
        .jobs
        .get_mut(&work.job_id)
        .filter(|entry| {
            entry.in_flight
                && entry.lease == work.lease
                && !entry.cancelled.load(Ordering::Acquire)
                && !entry.snapshot.terminal
        })
        .ok_or_else(|| "视频生成任务已取消或被替换。".to_owned())?;
    Ok(entry)
}

fn prune_terminal_jobs(state: &mut VideoJobState) {
    if state.jobs.len() < MAXIMUM_RETAINED_JOBS {
        return;
    }
    let mut terminal = state
        .jobs
        .iter()
        .filter(|(_, entry)| entry.snapshot.terminal)
        .map(|(id, entry)| (id.clone(), entry.sequence))
        .collect::<Vec<_>>();
    terminal.sort_by_key(|(_, sequence)| *sequence);
    let remove_count = state.jobs.len().saturating_sub(MAXIMUM_RETAINED_JOBS - 1);
    for (id, _) in terminal.into_iter().take(remove_count) {
        state.jobs.remove(&id);
    }
}

fn provider_failure_message(job: &ProviderVideoJob) -> String {
    format!(
        "视频生成失败：{}",
        job.error_message
            .as_deref()
            .filter(|value| !value.trim().is_empty())
            .unwrap_or("模型未提供失败原因")
    )
}

fn bounded_error(value: String) -> String {
    value
        .chars()
        .filter(|character| !character.is_control() || matches!(character, '\n' | '\r' | '\t'))
        .take(2_000)
        .collect::<String>()
}

fn valid_job_id(value: &str) -> bool {
    Uuid::parse_str(value)
        .map(|uuid| uuid.to_string() == value)
        .unwrap_or(false)
}
