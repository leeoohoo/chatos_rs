use super::invalid_git_output;
use crate::terminal_runtime::process::ProcessTermination;
use std::{
    path::Path,
    process::Stdio,
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt},
    process::Command,
    time::timeout,
};

const TERMINATION_GRACE_PERIOD: Duration = Duration::from_secs(1);

pub(super) struct GitProcessOutput {
    pub(super) exit_code: i32,
    pub(super) stdout: Vec<u8>,
}

pub(super) async fn run_git(
    arguments: &[String],
    directory: &Path,
    allowed_exit_codes: &[i32],
    duration: Duration,
    maximum_output_bytes: usize,
    failure_message: &'static str,
) -> Result<GitProcessOutput, String> {
    let mut command = Command::new("git");
    command
        .args(arguments)
        .current_dir(directory)
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GCM_INTERACTIVE", "Never")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(false);
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        command.as_std_mut().process_group(0);
    }
    let mut child = command
        .spawn()
        .map_err(|_| "无法启动本机 Git 进程。".to_owned())?;
    let termination = ProcessTermination::attach(&child).map_err(|_| {
        let _ = child.start_kill();
        "无法隔离本机 Git 进程。".to_owned()
    })?;
    let stdout = child.stdout.take().ok_or_else(invalid_git_output)?;
    let stderr = child.stderr.take().ok_or_else(invalid_git_output)?;
    let byte_count = Arc::new(AtomicUsize::new(0));
    let exceeded = Arc::new(AtomicBool::new(false));
    let stdout_task = tokio::spawn(read_bounded_pipe(
        stdout,
        byte_count.clone(),
        exceeded.clone(),
        maximum_output_bytes,
        true,
    ));
    let stderr_task = tokio::spawn(read_bounded_pipe(
        stderr,
        byte_count,
        exceeded.clone(),
        maximum_output_bytes,
        false,
    ));

    let status = match timeout(duration, child.wait()).await {
        Ok(result) => result.map_err(|_| failure_message.to_owned())?,
        Err(_) => {
            let _ = termination.terminate(false);
            if timeout(TERMINATION_GRACE_PERIOD, child.wait())
                .await
                .is_err()
            {
                let _ = termination.terminate(true);
                let _ = timeout(TERMINATION_GRACE_PERIOD, child.wait()).await;
            }
            let _ = stdout_task.await;
            let _ = stderr_task.await;
            return Err("Git 操作超时，相关进程已终止。".into());
        }
    };
    // Hooks and credential helpers can outlive Git while retaining its pipes. Closing the
    // isolated tree here ensures output collection cannot wait forever after Git exits.
    let _ = termination.terminate(true);
    let stdout = stdout_task
        .await
        .map_err(|_| invalid_git_output())?
        .map_err(|_| invalid_git_output())?;
    stderr_task
        .await
        .map_err(|_| invalid_git_output())?
        .map_err(|_| invalid_git_output())?;
    if exceeded.load(Ordering::SeqCst) {
        return Err("Git 输出超过安全上限。".into());
    }
    let exit_code = status.code().unwrap_or(-1);
    if !allowed_exit_codes.contains(&exit_code) {
        return Err(failure_message.into());
    }
    Ok(GitProcessOutput { exit_code, stdout })
}

async fn read_bounded_pipe(
    mut reader: impl AsyncRead + Unpin,
    byte_count: Arc<AtomicUsize>,
    exceeded: Arc<AtomicBool>,
    maximum: usize,
    retain: bool,
) -> std::io::Result<Vec<u8>> {
    let mut result = Vec::new();
    let mut buffer = [0_u8; 8 * 1_024];
    loop {
        let count = reader.read(&mut buffer).await?;
        if count == 0 {
            break;
        }
        let previous = byte_count.fetch_add(count, Ordering::SeqCst);
        if previous.saturating_add(count) > maximum {
            exceeded.store(true, Ordering::SeqCst);
        }
        if retain && previous < maximum {
            let retained = count.min(maximum - previous);
            result.extend_from_slice(&buffer[..retained]);
        }
    }
    Ok(result)
}
