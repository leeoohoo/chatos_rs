mod process;
pub(crate) use process::*;
mod configuration;
pub(crate) use configuration::*;
mod authentication;
pub(crate) use authentication::*;
#[cfg(test)]
mod tests;

use super::models::{PresentedRemoteConnectionTestResult, RemoteCredentialBundle};
use crate::app_data_transaction::{ensure_owned_directory, replace_owned_file};
use crate::machine_resource_governor::{
    MachineResourceGovernor, MachineResourceKind, MachineResourcePermit, MachineResourcePriority,
};
use crate::terminal_runtime::process::ProcessTermination;
use chatos_local_agent_protocol::{
    LocalRemoteAuthenticationType, LocalRemoteConnectionSpec, LocalRemoteHostKeyPolicy,
};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    ffi::{OsStr, OsString},
    fs::{self, File, OpenOptions},
    future::Future,
    io::{Read, Write},
    path::{Path, PathBuf},
    pin::Pin,
    process::Stdio,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::{
    fs as tokio_fs,
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    process::Command,
    sync::{watch, Mutex, Notify},
    time::{interval, timeout, Instant, MissedTickBehavior},
};
use uuid::Uuid;

const ASKPASS_MODE_VARIABLE: &str = "CHATOS_SSH_ASKPASS_MODE";
const VERIFICATION_CODE_VARIABLE: &str = "CHATOS_SSH_VERIFICATION_CODE";
const TARGET_ALIAS: &str = "chatos-target";
const JUMP_ALIAS: &str = "chatos-jump";
const SUCCESS_MARKER: &str = "__CHATOS_REMOTE_OK__";
const DEFAULT_TEST_TIMEOUT: Duration = Duration::from_secs(15);
pub(super) const INTERACTIVE_SESSION_TIMEOUT: Duration = Duration::from_secs(5 * 60);
const TERMINATION_GRACE_PERIOD: Duration = Duration::from_secs(1);
const MAXIMUM_STDOUT_BYTES: usize = 64 * 1_024;
const MAXIMUM_DIAGNOSTIC_BYTES: usize = 1_024 * 1_024;
const MAXIMUM_PROMPT_BYTES: usize = 64 * 1_024;
const MAXIMUM_PRESENTED_PROMPT_CHARACTERS: usize = 1_000;

pub(super) type TestFuture<'a> =
    Pin<Box<dyn Future<Output = Result<PresentedRemoteConnectionTestResult, String>> + Send + 'a>>;
pub(super) type ResetFuture<'a> = Pin<Box<dyn Future<Output = ()> + Send + 'a>>;

#[derive(Debug)]
pub(super) enum SshProcessProgress {
    VerificationRequired(String),
    Completed(ProcessOutcome),
}

#[derive(Debug)]
pub(super) enum SshProcessInput {
    None,
    File {
        path: PathBuf,
        maximum_bytes: u64,
        expected_bytes: u64,
    },
}

#[derive(Debug)]
pub(super) enum SshProcessOutput {
    Capture { maximum_bytes: usize },
    File { path: PathBuf, maximum_bytes: u64 },
}

pub(super) trait RemoteConnectionTester: Send + Sync {
    fn test(
        &self,
        connection: SshConnectionMaterial,
        verification_code: Option<String>,
    ) -> TestFuture<'_>;
    fn reset(&self) -> ResetFuture<'_>;
}

#[derive(Clone)]
pub(super) struct SshConnectionMaterial {
    pub(super) spec: LocalRemoteConnectionSpec,
    pub(super) credentials: RemoteCredentialBundle,
    pub(super) jump_authentication_type: Option<LocalRemoteAuthenticationType>,
    pub(super) jump_credentials: Option<RemoteCredentialBundle>,
}

pub(super) struct NativeOpenSshTester {
    runtime_root: PathBuf,
    timeout: Duration,
    sessions: Arc<Mutex<HashMap<String, Arc<ActiveSshSession>>>>,
    resource_governor: Option<MachineResourceGovernor>,
}

impl NativeOpenSshTester {
    pub(super) fn new(app_data_directory: PathBuf) -> Self {
        Self {
            runtime_root: app_data_directory
                .join("remote-connections")
                .join("runtime"),
            timeout: DEFAULT_TEST_TIMEOUT,
            sessions: Arc::new(Mutex::new(HashMap::new())),
            resource_governor: None,
        }
    }

    pub(super) fn with_resource_governor(
        app_data_directory: PathBuf,
        resource_governor: MachineResourceGovernor,
    ) -> Self {
        Self {
            runtime_root: app_data_directory
                .join("remote-connections")
                .join("runtime"),
            timeout: DEFAULT_TEST_TIMEOUT,
            sessions: Arc::new(Mutex::new(HashMap::new())),
            resource_governor: Some(resource_governor),
        }
    }

    #[cfg(test)]
    fn with_timeout(runtime_root: PathBuf, timeout: Duration) -> Self {
        Self {
            runtime_root,
            timeout,
            sessions: Arc::new(Mutex::new(HashMap::new())),
            resource_governor: None,
        }
    }

    pub(super) fn prepare_terminal_launch(
        &self,
        connection: &SshConnectionMaterial,
        verification_code: Option<String>,
    ) -> Result<InteractiveSshLaunch, String> {
        validate_material(connection)?;
        let verification_code = normalize_verification_code(verification_code)?.unwrap_or_default();
        let prepared = Arc::new(PreparedSshSession::create(&self.runtime_root, connection)?);
        let executable = ssh_executable()?;
        let askpass =
            std::env::current_exe().map_err(|_| "无法定位 ChatOS SSH 凭据助手。".to_owned())?;
        validate_regular_executable(&askpass, "ChatOS SSH 凭据助手不可用。")?;
        let mut environment = inherited_ssh_environment();
        restrict_open_ssh_search_environment(&mut environment, &executable)?;
        environment.extend([
            (
                OsString::from("SSH_ASKPASS"),
                askpass.as_os_str().to_owned(),
            ),
            (
                OsString::from("SSH_ASKPASS_REQUIRE"),
                OsString::from("force"),
            ),
            (OsString::from(ASKPASS_MODE_VARIABLE), OsString::from("1")),
            (OsString::from("DISPLAY"), OsString::from("chatos:0")),
            (OsString::from("TERM"), OsString::from("xterm-256color")),
            (OsString::from("COLORTERM"), OsString::from("truecolor")),
            (
                OsString::from("CHATOS_SSH_PROMPT_LOG"),
                prepared.prompt_log.as_os_str().to_owned(),
            ),
            (
                OsString::from("CHATOS_SSH_VERIFICATION_FILE"),
                prepared.verification_response.as_os_str().to_owned(),
            ),
            (
                OsString::from(VERIFICATION_CODE_VARIABLE),
                OsString::from(verification_code),
            ),
            (
                OsString::from("CHATOS_SSH_TARGET_PASSWORD"),
                OsString::from(connection.credentials.password.as_deref().unwrap_or("")),
            ),
            (
                OsString::from("CHATOS_SSH_JUMP_PASSWORD"),
                OsString::from(prepared.jump_password.as_deref().unwrap_or("")),
            ),
            (
                OsString::from("CHATOS_SSH_JUMP_HOST"),
                OsString::from(connection.spec.jump_host.as_deref().unwrap_or("")),
            ),
            (
                OsString::from("CHATOS_SSH_JUMP_USER"),
                OsString::from(connection.spec.jump_username.as_deref().unwrap_or("")),
            ),
        ]);
        let mut arguments = vec![
            // Interactive bytes are projected to React. Suppress local SSH
            // diagnostics so config/key/runtime absolute paths cannot enter
            // the terminal stream; connection failures are represented by
            // the bounded native lifecycle and exit status instead.
            OsString::from("-q"),
            OsString::from("-tt"),
            OsString::from("-F"),
            prepared.config.as_os_str().to_owned(),
            OsString::from(TARGET_ALIAS),
        ];
        let initial_working_directory = terminal_working_directory(connection)?;
        if let Some(command) = remote_terminal_startup_command(&initial_working_directory) {
            arguments.push(OsString::from(command));
        }
        Ok(InteractiveSshLaunch {
            executable,
            arguments,
            environment,
            working_directory: prepared.directory.clone(),
            initial_working_directory,
            _prepared: prepared,
        })
    }

    async fn run_test(
        &self,
        connection: SshConnectionMaterial,
        verification_code: Option<String>,
    ) -> Result<PresentedRemoteConnectionTestResult, String> {
        let fingerprint = connection_fingerprint(&connection);
        match self
            .run_remote_command(
                format!("connection-test:{fingerprint}"),
                fingerprint,
                connection,
                format!("printf '{SUCCESS_MARKER} '; hostname"),
                verification_code,
                self.timeout,
                INTERACTIVE_SESSION_TIMEOUT,
                SshProcessInput::None,
                SshProcessOutput::Capture {
                    maximum_bytes: MAXIMUM_STDOUT_BYTES,
                },
            )
            .await?
        {
            SshProcessProgress::VerificationRequired(prompt) => {
                Ok(PresentedRemoteConnectionTestResult::verification(prompt))
            }
            SshProcessProgress::Completed(outcome) => finish_outcome(outcome),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn run_remote_command(
        &self,
        key: String,
        operation_fingerprint: String,
        connection: SshConnectionMaterial,
        remote_command: String,
        verification_code: Option<String>,
        request_timeout: Duration,
        process_lifetime: Duration,
        input: SshProcessInput,
        output: SshProcessOutput,
    ) -> Result<SshProcessProgress, String> {
        validate_material(&connection)?;
        let verification_code = normalize_verification_code(verification_code)?;
        let (session, submitted_prompt_count) = if let Some(code) = verification_code.as_deref() {
            let existing = self.sessions.lock().await.get(&key).cloned();
            if existing
                .as_ref()
                .is_some_and(|session| session.operation_fingerprint != operation_fingerprint)
            {
                self.discard(&key).await;
                return Err("SSH 二次验证操作已变化，请重新执行当前操作。".into());
            }
            let session = existing
                .ok_or_else(|| "SSH 二次验证会话已过期，请重新执行当前操作。".to_owned())?;
            let prompt_count = verification_prompts(&session.prompts()).len();
            session.write_verification_code(code)?;
            (session, Some(prompt_count))
        } else {
            self.discard(&key).await;
            let resource_permit = match &self.resource_governor {
                Some(governor) => Some(
                    governor
                        .acquire(
                            MachineResourceKind::CodeReadWorker,
                            MachineResourcePriority::Interactive,
                        )
                        .await?,
                ),
                None => None,
            };
            let session = self
                .start_session(
                    key.clone(),
                    operation_fingerprint,
                    connection,
                    remote_command,
                    process_lifetime,
                    input,
                    output,
                    resource_permit,
                )
                .await?;
            (session, None)
        };
        let mut cancellation_guard = SessionCancellationGuard::new(session.clone());
        let result = self
            .wait_for_process(
                key,
                session,
                verification_code.is_some(),
                submitted_prompt_count,
                request_timeout,
            )
            .await;
        cancellation_guard.disarm();
        result
    }

    #[allow(clippy::too_many_arguments)]
    async fn start_session(
        &self,
        key: String,
        operation_fingerprint: String,
        connection: SshConnectionMaterial,
        remote_command: String,
        process_timeout: Duration,
        input: SshProcessInput,
        output: SshProcessOutput,
        resource_permit: Option<MachineResourcePermit>,
    ) -> Result<Arc<ActiveSshSession>, String> {
        let prepared = Arc::new(PreparedSshSession::create(&self.runtime_root, &connection)?);
        let executable = ssh_executable()?;
        let askpass =
            std::env::current_exe().map_err(|_| "无法定位 ChatOS SSH 凭据助手。".to_owned())?;
        validate_regular_executable(&askpass, "ChatOS SSH 凭据助手不可用。")?;
        let mut environment = inherited_ssh_environment();
        restrict_open_ssh_search_environment(&mut environment, &executable)?;
        environment.extend([
            (
                OsString::from("SSH_ASKPASS"),
                askpass.as_os_str().to_owned(),
            ),
            (
                OsString::from("SSH_ASKPASS_REQUIRE"),
                OsString::from("force"),
            ),
            (OsString::from(ASKPASS_MODE_VARIABLE), OsString::from("1")),
            (OsString::from("DISPLAY"), OsString::from("chatos:0")),
            (
                OsString::from("CHATOS_SSH_PROMPT_LOG"),
                prepared.prompt_log.as_os_str().to_owned(),
            ),
            (
                OsString::from("CHATOS_SSH_VERIFICATION_FILE"),
                prepared.verification_response.as_os_str().to_owned(),
            ),
            (
                OsString::from("CHATOS_SSH_TARGET_PASSWORD"),
                OsString::from(connection.credentials.password.as_deref().unwrap_or("")),
            ),
            (
                OsString::from("CHATOS_SSH_JUMP_PASSWORD"),
                OsString::from(prepared.jump_password.as_deref().unwrap_or("")),
            ),
            (
                OsString::from("CHATOS_SSH_JUMP_HOST"),
                OsString::from(connection.spec.jump_host.as_deref().unwrap_or("")),
            ),
            (
                OsString::from("CHATOS_SSH_JUMP_USER"),
                OsString::from(connection.spec.jump_username.as_deref().unwrap_or("")),
            ),
        ]);
        let arguments = vec![
            OsString::from("-v"),
            OsString::from("-F"),
            prepared.config.as_os_str().to_owned(),
            OsString::from(TARGET_ALIAS),
            OsString::from(remote_command),
        ];
        let (cancel, cancellation) = watch::channel(false);
        let session = Arc::new(ActiveSshSession {
            operation_fingerprint,
            connection,
            prepared: prepared.clone(),
            cancel,
            completion: Mutex::new(None),
            changed: Notify::new(),
            _resource_permit: resource_permit,
        });
        {
            let mut sessions = self.sessions.lock().await;
            if let Some(previous) = sessions.insert(key.clone(), session.clone()) {
                previous.cancel();
            }
        }
        let task_session = session.clone();
        let task_sessions = self.sessions.clone();
        let task_key = key;
        tokio::spawn(async move {
            let result = run_isolated_process(
                &executable,
                &arguments,
                &environment,
                &prepared.prompt_log,
                cancellation,
                process_timeout,
                input,
                output,
            )
            .await;
            *task_session.completion.lock().await = Some(result);
            task_session.changed.notify_waiters();
            let mut sessions = task_sessions.lock().await;
            if sessions
                .get(&task_key)
                .is_some_and(|current| Arc::ptr_eq(current, &task_session))
            {
                sessions.remove(&task_key);
            }
        });
        Ok(session)
    }

    async fn wait_for_process(
        &self,
        key: String,
        session: Arc<ActiveSshSession>,
        verification_code_was_submitted: bool,
        submitted_prompt_count: Option<usize>,
        request_timeout: Duration,
    ) -> Result<SshProcessProgress, String> {
        let deadline = Instant::now() + request_timeout;
        let mut prompt_poll = interval(Duration::from_millis(100));
        prompt_poll.set_missed_tick_behavior(MissedTickBehavior::Skip);
        loop {
            if let Some(result) = session.completion.lock().await.take() {
                self.remove_if_current(&key, &session).await;
                return result.map(SshProcessProgress::Completed);
            }
            let prompts = session.prompts();
            let verification_prompts = verification_prompts(&prompts);
            if !verification_code_was_submitted {
                if let Some(prompt) = verification_prompts.first() {
                    self.schedule_expiration(key.clone(), session.clone());
                    return Ok(SshProcessProgress::VerificationRequired(
                        sanitize_verification_prompt(prompt, &session.connection),
                    ));
                }
            } else if let Some(submitted_prompt_count) = submitted_prompt_count {
                if verification_prompts.len() > submitted_prompt_count {
                    self.schedule_expiration(key.clone(), session.clone());
                    return Ok(SshProcessProgress::VerificationRequired(
                        sanitize_verification_prompt(
                            verification_prompts
                                .last()
                                .expect("new verification prompt"),
                            &session.connection,
                        ),
                    ));
                }
            }
            tokio::select! {
                _ = session.changed.notified() => {}
                _ = prompt_poll.tick() => {}
                _ = tokio::time::sleep_until(deadline) => {
                    self.remove_if_current(&key, &session).await;
                    session.cancel();
                    return Err(if prompts.trim().is_empty() {
                        "SSH 连接超时，请检查主机地址、端口和网络。".into()
                    } else {
                        "已连接到 SSH 服务器，但认证等待超时。请使用最新验证码后重试。".into()
                    });
                }
            }
        }
    }

    async fn discard(&self, fingerprint: &str) {
        if let Some(session) = self.sessions.lock().await.remove(fingerprint) {
            session.cancel();
        }
    }

    async fn remove_if_current(&self, fingerprint: &str, session: &Arc<ActiveSshSession>) {
        let mut sessions = self.sessions.lock().await;
        if sessions
            .get(fingerprint)
            .is_some_and(|current| Arc::ptr_eq(current, session))
        {
            sessions.remove(fingerprint);
        }
    }

    fn schedule_expiration(&self, fingerprint: String, session: Arc<ActiveSshSession>) {
        let sessions = self.sessions.clone();
        let session = Arc::downgrade(&session);
        tokio::spawn(async move {
            tokio::time::sleep(INTERACTIVE_SESSION_TIMEOUT).await;
            let Some(session) = session.upgrade() else {
                return;
            };
            let mut sessions = sessions.lock().await;
            if sessions
                .get(&fingerprint)
                .is_some_and(|current| Arc::ptr_eq(current, &session))
            {
                sessions.remove(&fingerprint);
                session.cancel();
            }
        });
    }

    async fn reset_sessions(&self) {
        let sessions = {
            let mut active = self.sessions.lock().await;
            active
                .drain()
                .map(|(_, session)| session)
                .collect::<Vec<_>>()
        };
        for session in &sessions {
            session.cancel();
        }
        for session in sessions {
            let _ = timeout(TERMINATION_GRACE_PERIOD * 2, async {
                loop {
                    let changed = session.changed.notified();
                    if session.completion.lock().await.is_some() {
                        return;
                    }
                    changed.await;
                }
            })
            .await;
        }
    }
}

pub(super) struct InteractiveSshLaunch {
    pub(super) executable: PathBuf,
    pub(super) arguments: Vec<OsString>,
    pub(super) environment: Vec<(OsString, OsString)>,
    pub(super) working_directory: PathBuf,
    pub(super) initial_working_directory: String,
    _prepared: Arc<PreparedSshSession>,
}

struct ActiveSshSession {
    operation_fingerprint: String,
    connection: SshConnectionMaterial,
    prepared: Arc<PreparedSshSession>,
    cancel: watch::Sender<bool>,
    completion: Mutex<Option<Result<ProcessOutcome, String>>>,
    changed: Notify,
    _resource_permit: Option<MachineResourcePermit>,
}

impl ActiveSshSession {
    fn prompts(&self) -> String {
        read_bounded_text(&self.prepared.prompt_log, MAXIMUM_PROMPT_BYTES)
    }

    fn write_verification_code(&self, code: &str) -> Result<(), String> {
        self.prepared.write_verification_code(code)
    }

    fn cancel(&self) {
        let _ = self.cancel.send(true);
    }
}

struct SessionCancellationGuard {
    session: Arc<ActiveSshSession>,
    armed: bool,
}

impl SessionCancellationGuard {
    fn new(session: Arc<ActiveSshSession>) -> Self {
        Self {
            session,
            armed: true,
        }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for SessionCancellationGuard {
    fn drop(&mut self) {
        if self.armed {
            self.session.cancel();
        }
    }
}

impl RemoteConnectionTester for NativeOpenSshTester {
    fn test(
        &self,
        connection: SshConnectionMaterial,
        verification_code: Option<String>,
    ) -> TestFuture<'_> {
        Box::pin(self.run_test(connection, verification_code))
    }

    fn reset(&self) -> ResetFuture<'_> {
        Box::pin(self.reset_sessions())
    }
}

struct PreparedSshSession {
    directory: PathBuf,
    config: PathBuf,
    prompt_log: PathBuf,
    verification_response: PathBuf,
    jump_password: Option<String>,
}

impl PreparedSshSession {
    fn create(root: &Path, material: &SshConnectionMaterial) -> Result<Self, String> {
        ensure_owned_directory(root).map_err(|_| runtime_error())?;
        reject_reparse_point(root)?;
        let directory = root.join(format!("connection-test-{}", Uuid::new_v4()));
        fs::create_dir(&directory).map_err(|_| runtime_error())?;
        set_private_directory_permissions(&directory)?;
        let config = directory.join("ssh_config");
        let prompt_log = directory.join("prompts.log");
        let verification_response = directory.join("verification-response");
        write_private_file(&config, ssh_config(material)?.as_bytes())?;
        write_private_file(&prompt_log, &[])?;
        write_private_file(&verification_response, &[])?;
        let jump_password = if material.spec.jump_enabled {
            if material.spec.jump_connection_id.is_some() {
                material
                    .jump_credentials
                    .as_ref()
                    .and_then(|credentials| credentials.password.clone())
            } else {
                material.credentials.jump_password.clone()
            }
        } else {
            None
        };
        Ok(Self {
            directory,
            config,
            prompt_log,
            verification_response,
            jump_password,
        })
    }

    fn write_verification_code(&self, code: &str) -> Result<(), String> {
        replace_owned_file(
            &self.directory,
            &self.verification_response,
            ".ssh-verification-",
            code.as_bytes(),
        )
        .map_err(|_| runtime_error())
    }
}

impl Drop for PreparedSshSession {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.directory);
    }
}

fn askpass_response(
    prompt: &str,
    target_password: &str,
    jump_password: &str,
    jump_host: &str,
    jump_user: &str,
    verification_code: &str,
    verification_file: Option<&Path>,
) -> String {
    if is_verification_prompt(prompt) {
        return if verification_code.is_empty() {
            verification_file
                .and_then(wait_for_verification_code)
                .unwrap_or_default()
        } else {
            verification_code.to_owned()
        };
    }
    if (!jump_host.is_empty() && prompt.contains(jump_host))
        || (!jump_user.is_empty() && prompt.contains(jump_user))
    {
        jump_password.to_owned()
    } else {
        target_password.to_owned()
    }
}

fn wait_for_verification_code(path: &Path) -> Option<String> {
    for _ in 0..1_200 {
        let metadata = fs::symlink_metadata(path).ok()?;
        if !metadata.is_file() || metadata.file_type().is_symlink() || is_reparse_point(&metadata) {
            return None;
        }
        if metadata.len() > 0 && metadata.len() <= 1_024 {
            let mut code = String::new();
            File::open(path)
                .ok()?
                .take(1_025)
                .read_to_string(&mut code)
                .ok()?;
            let code = code.trim();
            if !code.is_empty() && code.len() <= 1_024 && !code.contains(['\0', '\r', '\n']) {
                if let Some(parent) = path.parent() {
                    let _ = replace_owned_file(parent, path, ".ssh-verification-", &[]);
                }
                return Some(code.to_owned());
            }
            return None;
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    None
}
