use super::*;

struct PipedProcess {
    pending: SuspendedProcess,
    termination: ProcessTermination,
    stdin: OwnedHandle,
    stdout: OwnedHandle,
    stderr: OwnedHandle,
}

impl AppContainerProfile {
    fn create_piped(
        &self,
        executable: &Path,
        command_line: &[u16],
        current_directory: &Path,
        network_access: NetworkAccess,
        environment: Option<&mut [u16]>,
        mode: &str,
    ) -> Result<PipedProcess, String> {
        let executable = wide_os(executable.as_os_str());
        let mut command_line = command_line.to_vec();
        if command_line.last().copied() != Some(0) {
            return Err(format!("The {mode} AppContainer command line is invalid."));
        }
        let current_directory = process_directory_wide(current_directory)?;
        let mut attribute_list = AttributeList::with_capacity(2)?;
        let mut capability_set = CapabilitySet::for_network_access(network_access)?;
        let capabilities = SECURITY_CAPABILITIES {
            AppContainerSid: self.sid,
            Capabilities: capability_set.pointer(),
            CapabilityCount: capability_set.attributes.len() as u32,
            Reserved: 0,
        };
        attribute_list.set_security_capabilities(&capabilities)?;

        let stdin_pipe = InheritedPipe::input()?;
        let stdout_pipe = InheritedPipe::output()?;
        let stderr_pipe = InheritedPipe::output()?;
        let mut inherited_handles = [stdin_pipe.child.0, stdout_pipe.child.0, stderr_pipe.child.0];
        attribute_list.set_inherited_handles(&mut inherited_handles)?;

        let mut startup: STARTUPINFOEXW = unsafe { zeroed() };
        startup.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
        startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        startup.StartupInfo.hStdInput = stdin_pipe.child.0;
        startup.StartupInfo.hStdOutput = stdout_pipe.child.0;
        startup.StartupInfo.hStdError = stderr_pipe.child.0;
        startup.lpAttributeList = attribute_list.pointer;
        let mut process: PROCESS_INFORMATION = unsafe { zeroed() };
        let environment_pointer = environment
            .as_ref()
            .map_or(null(), |block| block.as_ptr().cast::<c_void>());
        let environment_flag = if environment.is_some() {
            CREATE_UNICODE_ENVIRONMENT
        } else {
            0
        };
        let created = unsafe {
            CreateProcessW(
                executable.as_ptr(),
                command_line.as_mut_ptr(),
                null(),
                null(),
                1,
                EXTENDED_STARTUPINFO_PRESENT
                    | CREATE_NO_WINDOW
                    | CREATE_SUSPENDED
                    | environment_flag,
                environment_pointer,
                current_directory.as_ptr(),
                &startup.StartupInfo,
                &mut process,
            )
        };
        if created == 0 {
            return Err(last_error(&format!(
                "Windows {mode} AppContainer process creation failed"
            )));
        }
        let pending = SuspendedProcess::verify(process, &capability_set, mode)?;
        let termination = pending.isolate(mode)?;

        // Child ends close here, before a reader starts or a thread resumes.
        Ok(PipedProcess {
            pending,
            termination,
            stdin: stdin_pipe.parent,
            stdout: stdout_pipe.parent,
            stderr: stderr_pipe.parent,
        })
    }

    pub(super) fn run(
        &self,
        executable: &Path,
        command_line: &str,
        timeout: Duration,
    ) -> Result<u32, String> {
        self.run_with_network(executable, command_line, timeout, NetworkAccess::Disabled)
            .map(|result| result.exit_code)
    }

    pub(super) fn run_with_network(
        &self,
        executable: &Path,
        command_line: &str,
        timeout: Duration,
        network_access: NetworkAccess,
    ) -> Result<AppContainerProcessResult, String> {
        let executable = wide_os(executable.as_os_str());
        let mut command_line = wide(command_line);
        let mut attribute_list = AttributeList::new()?;
        let mut capability_set = CapabilitySet::for_network_access(network_access)?;
        let capabilities = SECURITY_CAPABILITIES {
            AppContainerSid: self.sid,
            Capabilities: capability_set.pointer(),
            CapabilityCount: capability_set.attributes.len() as u32,
            Reserved: 0,
        };
        attribute_list.set_security_capabilities(&capabilities)?;

        let mut startup: STARTUPINFOEXW = unsafe { zeroed() };
        startup.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
        startup.lpAttributeList = attribute_list.pointer;
        let mut process: PROCESS_INFORMATION = unsafe { zeroed() };
        let created = unsafe {
            CreateProcessW(
                executable.as_ptr(),
                command_line.as_mut_ptr(),
                null(),
                null(),
                0,
                EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW | CREATE_SUSPENDED,
                null(),
                null(),
                &startup.StartupInfo,
                &mut process,
            )
        };
        if created == 0 {
            return Err(last_error("Windows AppContainer process creation failed"));
        }
        let process =
            SuspendedProcess::verify(process, &capability_set, "probe")?.resume("verified")?;
        let timeout_ms = u32::try_from(timeout.as_millis()).unwrap_or(u32::MAX);
        match unsafe { WaitForSingleObject(process.process, timeout_ms) } {
            WAIT_OBJECT_0 => {}
            WAIT_TIMEOUT => {
                unsafe {
                    TerminateProcess(process.process, 124);
                    WaitForSingleObject(process.process, 5_000);
                }
                return Err("Windows AppContainer probe timed out.".into());
            }
            _ => {
                return Err(last_error(
                    "Waiting for Windows AppContainer process failed",
                ))
            }
        }
        let mut exit_code = 0;
        if unsafe { GetExitCodeProcess(process.process, &mut exit_code) } == 0 {
            return Err(last_error("Reading Windows AppContainer exit code failed"));
        }
        Ok(AppContainerProcessResult {
            exit_code,
            capability_policy_verified: true,
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn run_captured(
        &self,
        executable: &Path,
        command_line: &[u16],
        current_directory: &Path,
        timeout: Duration,
        network_access: NetworkAccess,
        environment: Option<&mut [u16]>,
        maximum_output_bytes: usize,
    ) -> Result<AppContainerCapturedProcessResult, String> {
        let PipedProcess {
            pending,
            termination,
            stdin,
            stdout,
            stderr,
        } = self.create_piped(
            executable,
            command_line,
            current_directory,
            network_access,
            environment,
            "captured",
        )?;
        drop(stdin);
        let total = Arc::new(AtomicUsize::new(0));
        let exceeded = Arc::new(AtomicBool::new(false));
        let stdout_total = total.clone();
        let stdout_exceeded = exceeded.clone();
        let stdout_reader = thread::spawn(move || {
            read_bounded_pipe(stdout, stdout_total, stdout_exceeded, maximum_output_bytes)
        });
        let stderr_total = total;
        let stderr_exceeded = exceeded.clone();
        let stderr_reader = thread::spawn(move || {
            read_bounded_pipe(stderr, stderr_total, stderr_exceeded, maximum_output_bytes)
        });

        let process = match pending.resume("captured") {
            Ok(process) => process,
            Err(error) => {
                let _ = stdout_reader.join();
                let _ = stderr_reader.join();
                return Err(error);
            }
        };
        let timeout_ms = u32::try_from(timeout.as_millis()).unwrap_or(u32::MAX);
        let wait_error = match unsafe { WaitForSingleObject(process.process, timeout_ms) } {
            WAIT_OBJECT_0 => None,
            WAIT_TIMEOUT => {
                let _ = termination.terminate(true);
                unsafe { WaitForSingleObject(process.process, 5_000) };
                Some("The captured AppContainer process timed out.".to_owned())
            }
            _ => Some(last_error(
                "Waiting for the captured AppContainer process failed",
            )),
        };
        let _ = termination.terminate(true);
        let stdout = stdout_reader
            .join()
            .map_err(|_| "The AppContainer stdout reader terminated unexpectedly.".to_owned())??;
        let stderr = stderr_reader
            .join()
            .map_err(|_| "The AppContainer stderr reader terminated unexpectedly.".to_owned())??;
        if let Some(error) = wait_error {
            return Err(error);
        }
        if exceeded.load(Ordering::Acquire) {
            return Err("The captured AppContainer process output exceeded its limit.".to_owned());
        }
        let mut exit_code = 0;
        if unsafe { GetExitCodeProcess(process.process, &mut exit_code) } == 0 {
            return Err(last_error(
                "Reading the captured AppContainer process exit code failed",
            ));
        }
        Ok(AppContainerCapturedProcessResult {
            exit_code,
            stdout,
            stderr,
            capability_policy_verified: true,
        })
    }

    pub(super) fn spawn_interactive(
        &self,
        executable: &Path,
        command_line: &[u16],
        current_directory: &Path,
        network_access: NetworkAccess,
        environment: Option<&mut [u16]>,
    ) -> Result<AppContainerInteractiveProcess, String> {
        let PipedProcess {
            pending,
            termination,
            stdin,
            stdout,
            stderr,
        } = self.create_piped(
            executable,
            command_line,
            current_directory,
            network_access,
            environment,
            "interactive",
        )?;
        let stdin = stdin.into_file();
        let stdout = stdout.into_file();
        let stderr = stderr.into_file();

        let process = pending.resume("interactive")?;
        Ok(AppContainerInteractiveProcess {
            termination,
            process,
            stdin,
            stdout,
            stderr,
        })
    }
}

/// Own the child until every required check and setup step has succeeded.
/// Any early return must terminate the suspended child before closing its handles.
struct SuspendedProcess(Option<ProcessHandles>);

impl SuspendedProcess {
    fn verify(
        raw: PROCESS_INFORMATION,
        policy: &CapabilitySet,
        mode: &str,
    ) -> Result<Self, String> {
        let pending = Self(Some(ProcessHandles::new(raw)));
        if !process_capabilities_match(raw.hProcess, &policy.expected_sids())? {
            return Err(format!(
                "The {mode} AppContainer process capability policy did not match."
            ));
        }
        Ok(pending)
    }

    fn handles(&self) -> Result<&ProcessHandles, String> {
        self.0
            .as_ref()
            .ok_or_else(|| "Missing suspended AppContainer process.".to_owned())
    }

    fn isolate(&self, mode: &str) -> Result<ProcessTermination, String> {
        let handles = self.handles()?;
        ProcessTermination::attach_raw_handle(handles.process as RawHandle).map_err(|error| {
            format!("Isolating the {mode} AppContainer process tree failed: {error}")
        })
    }

    fn resume(mut self, mode: &str) -> Result<ProcessHandles, String> {
        let handles = self.handles()?;
        if unsafe { ResumeThread(handles.thread) } == u32::MAX {
            return Err(last_error(&format!(
                "Resuming the {mode} AppContainer process failed"
            )));
        }
        self.0
            .take()
            .ok_or_else(|| "Missing resumed AppContainer process.".to_owned())
    }
}

impl Drop for SuspendedProcess {
    fn drop(&mut self) {
        if let Some(handles) = &self.0 {
            terminate_suspended_process(handles);
        }
    }
}
