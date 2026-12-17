use super::*;

#[derive(Debug)]
pub(crate) struct ProcessOutcome {
    pub(crate) exit_code: i32,
    pub(crate) stdout: Vec<u8>,
    pub(crate) stdout_bytes: u64,
    pub(crate) stderr: Vec<u8>,
    pub(crate) prompts: String,
    pub(crate) timed_out: bool,
    pub(crate) output_truncated: bool,
    pub(crate) output_file: Option<ProcessOutputFile>,
}

impl ProcessOutcome {
    pub(crate) fn take_output_file(&mut self) -> Option<PathBuf> {
        self.output_file.take().map(ProcessOutputFile::into_path)
    }
}

#[derive(Debug)]
pub(crate) struct ProcessOutputFile {
    path: PathBuf,
    created: Arc<AtomicBool>,
    retained: bool,
}

impl ProcessOutputFile {
    pub(crate) fn new(path: PathBuf, created: Arc<AtomicBool>) -> Self {
        Self {
            path,
            created,
            retained: false,
        }
    }

    pub(super) fn into_path(mut self) -> PathBuf {
        self.retained = true;
        self.path.clone()
    }
}

impl Drop for ProcessOutputFile {
    fn drop(&mut self) {
        if !self.retained && self.created.load(Ordering::SeqCst) {
            let _ = fs::remove_file(&self.path);
        }
    }
}

pub(super) async fn run_isolated_process(
    executable: &Path,
    arguments: &[OsString],
    environment: &[(OsString, OsString)],
    prompt_log: &Path,
    mut cancellation: watch::Receiver<bool>,
    duration: Duration,
    input: SshProcessInput,
    output: SshProcessOutput,
) -> Result<ProcessOutcome, String> {
    let working_directory = prompt_log.parent().ok_or_else(runtime_error)?;
    let has_input = !matches!(input, SshProcessInput::None);
    let output_created = Arc::new(AtomicBool::new(false));
    let output_file = match &output {
        SshProcessOutput::File { path, .. } => {
            Some(ProcessOutputFile::new(path.clone(), output_created.clone()))
        }
        SshProcessOutput::Capture { .. } => None,
    };
    let mut command = Command::new(executable);
    command
        .args(arguments)
        .env_clear()
        .envs(environment.iter().cloned())
        .current_dir(working_directory)
        .stdin(if has_input {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(false);
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        command.as_std_mut().process_group(0);
    }
    #[cfg(windows)]
    {
        const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        command.creation_flags(CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW);
    }
    let mut child = command
        .spawn()
        .map_err(|_| "无法启动 Windows OpenSSH。".to_owned())?;
    let termination = ProcessTermination::attach(&child).map_err(|_| {
        let _ = child.start_kill();
        "无法隔离 Windows OpenSSH 进程树。".to_owned()
    })?;
    let stdout = child.stdout.take().ok_or_else(runtime_error)?;
    let stderr = child.stderr.take().ok_or_else(runtime_error)?;
    let input_task = match input {
        SshProcessInput::None => None,
        SshProcessInput::File {
            path,
            maximum_bytes,
            expected_bytes,
        } => {
            let stdin = child.stdin.take().ok_or_else(runtime_error)?;
            Some(tokio::spawn(write_bounded_file_to_pipe(
                path,
                stdin,
                maximum_bytes,
                expected_bytes,
            )))
        }
    };
    let stdout_exceeded = Arc::new(AtomicBool::new(false));
    let stderr_exceeded = Arc::new(AtomicBool::new(false));
    let stdout_task = tokio::spawn(read_process_output(
        stdout,
        output,
        stdout_exceeded.clone(),
        output_created,
    ));
    let stderr_task = tokio::spawn(read_bounded_pipe(
        stderr,
        MAXIMUM_DIAGNOSTIC_BYTES,
        stderr_exceeded.clone(),
    ));
    let mut wait = Box::pin(child.wait());
    let deadline = Instant::now() + duration;
    let mut timed_out = false;
    let mut cancelled = false;
    let status = loop {
        tokio::select! {
            result = &mut wait => {
                break result.map_err(|_| "Windows OpenSSH 状态不可用。".to_owned())?;
            }
            changed = cancellation.changed() => {
                if changed.is_err() || *cancellation.borrow() {
                    cancelled = true;
                    let _ = termination.terminate(false);
                    break wait_after_termination(&termination, &mut wait).await;
                }
            }
            _ = tokio::time::sleep_until(deadline) => {
                timed_out = true;
                let _ = termination.terminate(false);
                break wait_after_termination(&termination, &mut wait).await;
            }
        }
    };
    drop(wait);
    // ProxyJump and AskPass descendants can retain stdout/stderr after ssh exits.
    // Closing the job/process group here guarantees bounded drain completion.
    let _ = termination.terminate(true);
    let stdout = join_output(stdout_task).await?;
    let stderr = join_pipe(stderr_task).await?;
    let input_result = match input_task {
        Some(task) => Some(join_input(task).await),
        None => None,
    };
    let prompts = read_bounded_text(prompt_log, MAXIMUM_PROMPT_BYTES);
    if cancelled {
        return Err("SSH 连接测试已取消。".into());
    }
    if status.success() && input_result.is_some_and(|result| result.is_err()) {
        return Err("无法完整读取已选择的本机文件。".into());
    }
    Ok(ProcessOutcome {
        exit_code: status.code().unwrap_or(-1),
        stdout: stdout.bytes,
        stdout_bytes: stdout.count,
        stderr,
        prompts,
        timed_out,
        output_truncated: stdout_exceeded.load(Ordering::SeqCst)
            || stderr_exceeded.load(Ordering::SeqCst),
        output_file,
    })
}

pub(super) struct CapturedOutput {
    pub(super) bytes: Vec<u8>,
    pub(super) count: u64,
}

pub(super) async fn read_process_output(
    reader: impl AsyncRead + Unpin,
    output: SshProcessOutput,
    exceeded: Arc<AtomicBool>,
    output_created: Arc<AtomicBool>,
) -> std::io::Result<CapturedOutput> {
    match output {
        SshProcessOutput::Capture { maximum_bytes } => {
            let bytes = read_bounded_pipe(reader, maximum_bytes, exceeded).await?;
            let count = bytes.len() as u64;
            Ok(CapturedOutput { bytes, count })
        }
        SshProcessOutput::File {
            path,
            maximum_bytes,
        } => {
            let parent = path
                .parent()
                .ok_or_else(|| std::io::Error::other("stream output parent is missing"))?;
            let parent_metadata = tokio_fs::symlink_metadata(parent).await?;
            if !parent_metadata.is_dir()
                || parent_metadata.file_type().is_symlink()
                || is_reparse_point(&parent_metadata)
            {
                return Err(std::io::Error::other(
                    "stream output parent is not a regular directory",
                ));
            }
            if path.file_name().is_none() {
                return Err(std::io::Error::other("stream output file name is missing"));
            }
            let mut options = tokio_fs::OpenOptions::new();
            options.write(true).create_new(true);
            #[cfg(windows)]
            {
                const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
                options
                    .share_mode(0)
                    .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
            }
            let mut file = options.open(path).await?;
            let metadata = file.metadata().await?;
            if !metadata.is_file()
                || metadata.file_type().is_symlink()
                || is_reparse_point(&metadata)
            {
                return Err(std::io::Error::other(
                    "stream output file is not a regular file",
                ));
            }
            output_created.store(true, Ordering::SeqCst);
            let count = copy_bounded(reader, &mut file, maximum_bytes, exceeded).await?;
            file.flush().await?;
            file.sync_all().await?;
            Ok(CapturedOutput {
                bytes: Vec::new(),
                count,
            })
        }
    }
}

pub(super) async fn write_bounded_file_to_pipe(
    path: PathBuf,
    mut writer: impl AsyncWrite + Unpin,
    maximum_bytes: u64,
    expected_bytes: u64,
) -> std::io::Result<()> {
    let metadata = tokio_fs::symlink_metadata(&path).await?;
    if !metadata.is_file() || metadata.file_type().is_symlink() || metadata.len() != expected_bytes
    {
        return Err(std::io::Error::other("selected file changed"));
    }
    if metadata.len() > maximum_bytes {
        return Err(std::io::Error::other("selected file too large"));
    }
    let file = tokio_fs::File::open(path).await?;
    let mut limited = file.take(maximum_bytes.saturating_add(1));
    let count = tokio::io::copy(&mut limited, &mut writer).await?;
    writer.shutdown().await?;
    if count > maximum_bytes || count != expected_bytes {
        return Err(std::io::Error::other("selected file changed"));
    }
    Ok(())
}

pub(super) async fn copy_bounded(
    mut reader: impl AsyncRead + Unpin,
    mut writer: impl AsyncWrite + Unpin,
    maximum_bytes: u64,
    exceeded: Arc<AtomicBool>,
) -> std::io::Result<u64> {
    let mut count = 0_u64;
    let mut buffer = [0_u8; 64 * 1_024];
    loop {
        let read = reader.read(&mut buffer).await?;
        if read == 0 {
            return Ok(count);
        }
        let next = count.saturating_add(read as u64);
        if next > maximum_bytes {
            exceeded.store(true, Ordering::SeqCst);
        }
        if count < maximum_bytes {
            let retained = read.min((maximum_bytes - count) as usize);
            writer.write_all(&buffer[..retained]).await?;
        }
        count = next;
    }
}

pub(super) async fn wait_after_termination<F>(
    termination: &ProcessTermination,
    wait: &mut Pin<Box<F>>,
) -> std::process::ExitStatus
where
    F: Future<Output = std::io::Result<std::process::ExitStatus>>,
{
    match timeout(TERMINATION_GRACE_PERIOD, wait.as_mut()).await {
        Ok(Ok(status)) => status,
        _ => {
            let _ = termination.terminate(true);
            timeout(TERMINATION_GRACE_PERIOD, wait.as_mut())
                .await
                .ok()
                .and_then(Result::ok)
                .unwrap_or_else(failed_exit_status)
        }
    }
}

pub(super) async fn join_pipe(
    mut task: tokio::task::JoinHandle<std::io::Result<Vec<u8>>>,
) -> Result<Vec<u8>, String> {
    match timeout(TERMINATION_GRACE_PERIOD, &mut task).await {
        Ok(Ok(Ok(bytes))) => Ok(bytes),
        Ok(_) => Err(runtime_error()),
        Err(_) => {
            task.abort();
            Err(runtime_error())
        }
    }
}

pub(super) async fn join_output(
    mut task: tokio::task::JoinHandle<std::io::Result<CapturedOutput>>,
) -> Result<CapturedOutput, String> {
    match timeout(Duration::from_secs(10), &mut task).await {
        Ok(Ok(Ok(output))) => Ok(output),
        Ok(_) => Err(runtime_error()),
        Err(_) => {
            task.abort();
            Err(runtime_error())
        }
    }
}

pub(super) async fn join_input(
    mut task: tokio::task::JoinHandle<std::io::Result<()>>,
) -> Result<(), String> {
    match timeout(Duration::from_secs(10), &mut task).await {
        Ok(Ok(Ok(()))) => Ok(()),
        Ok(_) => Err(runtime_error()),
        Err(_) => {
            task.abort();
            Err(runtime_error())
        }
    }
}

pub(super) async fn read_bounded_pipe(
    mut reader: impl AsyncRead + Unpin,
    maximum: usize,
    exceeded: Arc<AtomicBool>,
) -> std::io::Result<Vec<u8>> {
    let mut result = Vec::new();
    let mut buffer = [0_u8; 8 * 1_024];
    loop {
        let count = reader.read(&mut buffer).await?;
        if count == 0 {
            break;
        }
        if result.len().saturating_add(count) > maximum {
            exceeded.store(true, Ordering::SeqCst);
        }
        if result.len() < maximum {
            let retained = count.min(maximum - result.len());
            result.extend_from_slice(&buffer[..retained]);
        }
    }
    Ok(result)
}
