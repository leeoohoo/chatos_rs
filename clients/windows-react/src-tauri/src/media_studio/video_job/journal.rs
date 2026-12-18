use super::super::video_history::read_private_file;
use super::*;
use crate::app_data_transaction::{ensure_owned_directory, replace_owned_file};
use crate::secure_file::single_link_regular_file;
use serde::Deserialize;
use std::{fs, io::ErrorKind, path::PathBuf, sync::Weak};

const JOURNAL_ERROR: &str = "无法安全读写本机视频任务记录。";
const MAX_BYTES: usize = 16 * 1024 * 1024;
const MAX_RECORDS: usize = 512;
const BUSY: &str = "视频任务正在另一个客户端进程中执行，请稍后再试。";
pub(in crate::media_studio) const UNCERTAIN: &str =
    "上次视频提交结果尚未确认。为避免重复计费，客户端不会自动重发。";

/// Only ordinary studio jobs are recoverable here. The process-wide registry
/// serializes all read/modify/write operations, including late POST responses.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    id: String,
    owner_hash: String,
    client_request_id: String,
    model_config_id: String,
    endpoint_hash: String,
    prompt: String,
    provider_id: Option<String>,
    retries: u32,
    failed: bool,
    cancellation_requested: bool,
}

fn endpoint_hash(runtime: &ResolvedVideoModel) -> String {
    owner_hash(&format!("{}\n{}", runtime.base_url, runtime.model_name))
}

#[derive(Clone)]
pub(super) struct Journal(PathBuf);
impl Journal {
    pub(super) fn new(root: PathBuf) -> Self {
        Self(root.join("MediaStudio").join("VideoJobs"))
    }

    // All records for one account are committed together. Independent managers
    // must not read a pending POST as an abandoned submission or overwrite it.
    fn lease(&self, state: &mut VideoJobState, owner: &str) -> Result<Arc<fs::File>, String> {
        if let Some(held) = state.writers.get(owner).and_then(Weak::upgrade) {
            return Ok(held);
        }
        state.writers.retain(|_, file| file.strong_count() > 0);
        ensure_owned_directory(&self.0).map_err(|_| JOURNAL_ERROR)?;
        let path = self.0.join(format!("{owner}.lock"));
        let mut options = fs::OpenOptions::new();
        options.read(true).write(true).create(true).truncate(false);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        }
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            options.custom_flags(
                windows_sys::Win32::Storage::FileSystem::FILE_FLAG_OPEN_REPARSE_POINT,
            );
        }
        let file = Arc::new(options.open(path).map_err(|_| JOURNAL_ERROR)?);
        let meta = file.metadata().map_err(|_| JOURNAL_ERROR)?;
        if !meta.is_file() || crate::secure_file::is_windows_reparse_point(&meta) {
            return Err(JOURNAL_ERROR.into());
        }
        file.try_lock().map_err(|_| BUSY)?;
        state
            .writers
            .insert(owner.to_owned(), Arc::downgrade(&file));
        Ok(file)
    }

    fn load(&self, owner: &str) -> Result<Vec<Record>, String> {
        ensure_owned_directory(&self.0).map_err(|_| JOURNAL_ERROR)?;
        let path = self.0.join(format!("{owner}.json"));
        match fs::symlink_metadata(&path) {
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
            Ok(meta) if single_link_regular_file(&path, &meta) => (),
            _ => return Err(JOURNAL_ERROR.into()),
        }
        let data = read_private_file(&path, MAX_BYTES).map_err(|_| JOURNAL_ERROR)?;
        let records: Vec<Record> = serde_json::from_slice(&data).map_err(|_| JOURNAL_ERROR)?;
        if records.len() > MAX_RECORDS
            || records.iter().any(|r| {
                r.owner_hash != owner
                    || !valid_job_id(&r.id)
                    || r.prompt.len() > 100_000
                    || r.provider_id
                        .as_ref()
                        .is_some_and(|id| id.trim().is_empty() || id.len() > 1024)
            })
        {
            return Err(JOURNAL_ERROR.into());
        }
        Ok(records)
    }

    fn save(&self, owner: &str, records: &[Record]) -> Result<(), String> {
        let data = serde_json::to_vec(records).map_err(|_| JOURNAL_ERROR)?;
        if data.len() > MAX_BYTES {
            return Err(JOURNAL_ERROR.into());
        }
        replace_owned_file(
            &self.0,
            &self.0.join(format!("{owner}.json")),
            ".video-jobs-",
            &data,
        )
        .map_err(|_| JOURNAL_ERROR.to_owned())
    }

    fn update(
        &self,
        owner: &str,
        id: &str,
        change: impl FnOnce(&mut Record),
    ) -> Result<(), String> {
        let mut records = self.load(owner)?;
        let index = records
            .iter()
            .position(|r| r.id == id)
            .ok_or(JOURNAL_ERROR)?;
        let mut record = records.remove(index);
        change(&mut record);
        if !record.failed || record.retries < 3 {
            records.push(record);
        }
        self.save(owner, &records)
    }

    pub(super) fn finish(&self, entry: &VideoJobEntry, status: &str) -> Result<(), String> {
        let Some(id) = entry.record_id.as_deref() else {
            return Ok(());
        };
        let owner = &entry.scope.owner_hash;
        match status {
            "completed" => {
                let mut records = self.load(owner)?;
                records.retain(|r| r.id != id);
                self.save(owner, &records)
            }
            "cancelled" => self.update(owner, id, |r| r.cancellation_requested = true),
            _ => self.update(owner, id, |r| r.failed = true),
        }
    }
}

// Weak reservations release capacity even if the submitting future is dropped.
// A dropped future does not erase a potentially billable submission.
pub(in crate::media_studio) struct Reservation {
    pub(super) scope: VideoJobScope,
    pub(super) record_id: Option<String>,
    pub(super) epoch: u64,
    pub(super) writer: Option<Arc<fs::File>>,
}

impl VideoJobState {
    pub(super) fn reserve(
        &mut self,
        scope: VideoJobScope,
        record_id: Option<String>,
        writer: Option<Arc<fs::File>>,
    ) -> Result<Arc<Reservation>, String> {
        if self.closed_presentations.contains(&scope) {
            return Err("视频创作页面已关闭，请重新打开后生成。".into());
        }
        self.pending.retain(|p| p.strong_count() > 0);
        let pending = self
            .pending
            .iter()
            .filter_map(Weak::upgrade)
            .filter(|p| p.scope.owner_hash == scope.owner_hash)
            .count();
        let active = self
            .jobs
            .values()
            .filter(|e| !e.snapshot.terminal && e.scope.owner_hash == scope.owner_hash)
            .count();
        if active + pending >= MAXIMUM_ACTIVE_JOBS_PER_OWNER {
            return Err("当前账号正在生成的视频过多，请等待已有任务完成。".into());
        }
        prune_terminal_jobs(self);
        if self.jobs.values().filter(|e| !e.snapshot.terminal).count() + self.pending.len()
            >= MAXIMUM_RETAINED_JOBS
        {
            return Err("当前视频生成任务过多，请稍后重试。".into());
        }
        let reservation = Arc::new(Reservation {
            scope,
            record_id,
            epoch: self.epoch,
            writer,
        });
        self.pending.push(Arc::downgrade(&reservation));
        Ok(reservation)
    }

    fn busy(&self, id: &str) -> bool {
        self.jobs
            .values()
            .any(|e| !e.snapshot.terminal && e.record_id.as_deref() == Some(id))
            || self
                .pending
                .iter()
                .filter_map(Weak::upgrade)
                .any(|p| p.record_id.as_deref() == Some(id))
    }
}

pub(in crate::media_studio) struct Recovery {
    record: Record,
    reservation: Arc<Reservation>,
}

impl MediaStudioVideoJobSnapshot {
    pub(in crate::media_studio) fn review(client_request_id: String, message: &str) -> Self {
        Self {
            job_id: Uuid::new_v4().to_string(),
            client_request_id,
            status: "submission_uncertain".into(),
            percent: None,
            provider_job_id: None,
            result: None,
            error_message: Some(message.into()),
            terminal: true,
            revision: 1,
        }
    }
}

impl Recovery {
    pub(in crate::media_studio) fn review(&self) -> Option<MediaStudioVideoJobSnapshot> {
        self.record.provider_id.is_none().then(|| {
            MediaStudioVideoJobSnapshot::review(
                self.record.client_request_id.clone(),
                "上次提交结果尚未确认。为避免重复计费，客户端不会自动重发。",
            )
        })
    }

    pub(in crate::media_studio) fn model_id(&self) -> &str {
        &self.record.model_config_id
    }
}

impl MediaStudioVideoJobRegistry {
    pub(in crate::media_studio) fn prepare(
        &self,
        owner: &str,
        generation: u64,
        page: &str,
        request: &VideoGenerationRequest,
        runtime: &ResolvedVideoModel,
    ) -> Result<Arc<Reservation>, String> {
        let scope = scope(owner, generation, page)?;
        let mut state = self.state()?;
        let writer = self.journal.lease(&mut state, &scope.owner_hash)?;
        let mut records = self.journal.load(&scope.owner_hash)?;
        if records
            .iter()
            .any(|r| r.client_request_id == request.client_request_id)
        {
            return Err("视频任务已经提交，请勿重复提交。".into());
        }
        if records.len() >= MAX_RECORDS {
            return Err("待核对的视频任务过多，请先处理已有任务。".into());
        }
        let id = Uuid::new_v4().to_string();
        let reservation = state.reserve(scope, Some(id.clone()), Some(writer))?;
        records.push(Record {
            id,
            owner_hash: reservation.scope.owner_hash.clone(),
            client_request_id: request.client_request_id.clone(),
            model_config_id: request.model_config_id.clone(),
            endpoint_hash: endpoint_hash(runtime),
            prompt: request.prompt.trim().into(),
            provider_id: None,
            retries: 0,
            failed: false,
            cancellation_requested: false,
        });
        self.journal.save(&reservation.scope.owner_hash, &records)?;
        Ok(reservation)
    }

    // Always record acceptance before checking if the originating page still exists.
    pub(in crate::media_studio) fn accepted(
        &self,
        reservation: &Reservation,
        job: &ProviderVideoJob,
    ) -> Result<(), String> {
        let _guard = self.state()?;
        let id = reservation.record_id.as_deref().ok_or(JOURNAL_ERROR)?;
        self.journal.update(&reservation.scope.owner_hash, id, |r| {
            r.provider_id = Some(job.id.clone());
            r.failed = job.is_failed();
        })
    }

    pub(in crate::media_studio) fn recover(
        &self,
        owner: &str,
        generation: u64,
        page: &str,
    ) -> Result<Option<Recovery>, String> {
        let scope = scope(owner, generation, page)?;
        let mut state = self.state()?;
        let writer = self.journal.lease(&mut state, &scope.owner_hash)?;
        let Some(record) = self.journal.load(&scope.owner_hash)?.pop() else {
            return Ok(None);
        };
        if state.busy(&record.id) {
            return Err(BUSY.into());
        }
        let reservation = state.reserve(scope, Some(record.id.clone()), Some(writer))?;
        Ok(Some(Recovery {
            record,
            reservation,
        }))
    }

    pub(in crate::media_studio) fn resume(
        &self,
        recovery: Recovery,
        runtime: ResolvedVideoModel,
    ) -> Result<MediaStudioVideoJobSnapshot, String> {
        let Recovery {
            record,
            reservation,
        } = recovery;
        if record.model_config_id != runtime.model_config_id
            || endpoint_hash(&runtime) != record.endpoint_hash
        {
            return Err("视频模型配置已更改，无法恢复原任务。".into());
        }
        let provider_job = ProviderVideoJob {
            id: record.provider_id.ok_or(UNCERTAIN)?,
            status: "queued".into(),
            progress: None,
            model_name: None,
            error_message: None,
            content_url: None,
        };
        {
            let _guard = self.state()?;
            self.journal
                .update(&reservation.scope.owner_hash, &record.id, |r| {
                    r.retries = r.retries.saturating_add(1);
                    r.failed = false;
                    r.cancellation_requested = false;
                })?;
        }
        self.attach(
            reservation,
            record.client_request_id,
            record.prompt,
            runtime,
            provider_job,
        )
    }
}
