use super::*;

impl AttributeList {
    pub(super) fn new() -> Result<Self, String> {
        Self::with_capacity(1)
    }

    pub(super) fn with_capacity(attribute_count: u32) -> Result<Self, String> {
        let mut bytes = 0usize;
        unsafe {
            InitializeProcThreadAttributeList(null_mut(), attribute_count, 0, &mut bytes);
        }
        if bytes == 0 {
            return Err(last_error(
                "Sizing the Windows process attribute list failed",
            ));
        }
        let mut storage = vec![0u8; bytes];
        let pointer = storage.as_mut_ptr().cast();
        if unsafe { InitializeProcThreadAttributeList(pointer, attribute_count, 0, &mut bytes) }
            == 0
        {
            return Err(last_error(
                "Initializing the Windows process attribute list failed",
            ));
        }
        Ok(Self {
            _storage: storage,
            pointer,
        })
    }

    pub(super) fn set_security_capabilities(
        &mut self,
        capabilities: &SECURITY_CAPABILITIES,
    ) -> Result<(), String> {
        let updated = unsafe {
            UpdateProcThreadAttribute(
                self.pointer,
                0,
                PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES as usize,
                (capabilities as *const SECURITY_CAPABILITIES).cast::<c_void>(),
                size_of::<SECURITY_CAPABILITIES>(),
                null_mut(),
                null(),
            )
        };
        if updated == 0 {
            Err(last_error(
                "Attaching Windows AppContainer security capabilities failed",
            ))
        } else {
            Ok(())
        }
    }

    pub(super) fn set_inherited_handles(&mut self, handles: &mut [HANDLE]) -> Result<(), String> {
        let updated = unsafe {
            UpdateProcThreadAttribute(
                self.pointer,
                0,
                PROC_THREAD_ATTRIBUTE_HANDLE_LIST as usize,
                handles.as_mut_ptr().cast::<c_void>(),
                std::mem::size_of_val(handles),
                null_mut(),
                null(),
            )
        };
        if updated == 0 {
            Err(last_error(
                "Restricting inherited AppContainer process handles failed",
            ))
        } else {
            Ok(())
        }
    }
}

impl Drop for AttributeList {
    fn drop(&mut self) {
        unsafe {
            DeleteProcThreadAttributeList(self.pointer);
        }
    }
}

pub(super) struct ProcessHandles {
    pub(super) process: HANDLE,
    pub(super) thread: HANDLE,
}

unsafe impl Send for ProcessHandles {}

pub(super) struct OwnedHandle(pub(super) HANDLE);

unsafe impl Send for OwnedHandle {}

impl OwnedHandle {
    pub(super) fn into_file(mut self) -> File {
        let handle = self.0;
        self.0 = null_mut();
        unsafe { File::from_raw_handle(handle as RawHandle) }
    }
}

impl Drop for OwnedHandle {
    fn drop(&mut self) {
        unsafe {
            if !self.0.is_null() {
                CloseHandle(self.0);
            }
        }
    }
}

pub(super) struct InheritedPipe {
    pub(super) parent: OwnedHandle,
    pub(super) child: OwnedHandle,
}

impl InheritedPipe {
    pub(super) fn output() -> Result<Self, String> {
        create_inherited_pipe(false)
    }

    pub(super) fn input() -> Result<Self, String> {
        create_inherited_pipe(true)
    }
}

pub(super) fn create_inherited_pipe(child_reads: bool) -> Result<InheritedPipe, String> {
    let security = SECURITY_ATTRIBUTES {
        nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: null_mut(),
        bInheritHandle: 1,
    };
    let mut read = null_mut();
    let mut write = null_mut();
    if unsafe { CreatePipe(&mut read, &mut write, &security, 0) } == 0 {
        return Err(last_error("Creating AppContainer process pipe failed"));
    }
    let read = OwnedHandle(read);
    let write = OwnedHandle(write);
    let (parent, child) = if child_reads {
        (write, read)
    } else {
        (read, write)
    };
    if unsafe { SetHandleInformation(parent.0, HANDLE_FLAG_INHERIT, 0) } == 0 {
        return Err(last_error(
            "Protecting an AppContainer parent pipe handle failed",
        ));
    }
    Ok(InheritedPipe { parent, child })
}

pub(super) fn read_bounded_pipe(
    pipe: OwnedHandle,
    total: Arc<AtomicUsize>,
    exceeded: Arc<AtomicBool>,
    maximum_bytes: usize,
) -> Result<Vec<u8>, String> {
    let mut output = Vec::new();
    let mut buffer = [0u8; 16 * 1_024];
    loop {
        let mut read = 0u32;
        let succeeded = unsafe {
            ReadFile(
                pipe.0,
                buffer.as_mut_ptr(),
                buffer.len() as u32,
                &mut read,
                null_mut(),
            )
        };
        if succeeded == 0 {
            let error = unsafe { GetLastError() };
            if error == ERROR_BROKEN_PIPE {
                break;
            }
            return Err(format!(
                "Reading AppContainer process output failed (Win32 error {error})."
            ));
        }
        if read == 0 {
            break;
        }
        let read = read as usize;
        let previous = total.fetch_add(read, Ordering::AcqRel);
        let remaining = maximum_bytes.saturating_sub(previous);
        if read > remaining {
            exceeded.store(true, Ordering::Release);
        }
        output.extend_from_slice(&buffer[..read.min(remaining)]);
    }
    Ok(output)
}

impl ProcessHandles {
    pub(super) fn new(process: PROCESS_INFORMATION) -> Self {
        Self {
            process: process.hProcess,
            thread: process.hThread,
        }
    }
}

impl Drop for ProcessHandles {
    fn drop(&mut self) {
        unsafe {
            if !self.thread.is_null() {
                CloseHandle(self.thread);
            }
            if !self.process.is_null() {
                CloseHandle(self.process);
            }
        }
    }
}

pub(super) fn wide(value: &str) -> Vec<u16> {
    std::ffi::OsStr::new(value)
        .encode_wide()
        .chain(std::iter::once(0))
        .collect()
}

pub(super) fn build_windows_command_line(
    executable: &OsStr,
    arguments: &[String],
) -> Result<Vec<u16>, String> {
    let mut command_line = Vec::new();
    append_windows_argument(
        &mut command_line,
        &executable.encode_wide().collect::<Vec<_>>(),
    );
    for argument in arguments {
        if argument.encode_utf16().any(|unit| unit == 0) {
            return Err("The AppContainer command contains an invalid argument.".to_owned());
        }
        command_line.push(b' ' as u16);
        append_windows_argument(
            &mut command_line,
            &argument.encode_utf16().collect::<Vec<_>>(),
        );
    }
    command_line.push(0);
    if command_line.len() > 32_767 {
        return Err("The AppContainer command line exceeds its Windows limit.".to_owned());
    }
    Ok(command_line)
}

pub(super) fn append_windows_argument(command_line: &mut Vec<u16>, argument: &[u16]) {
    let quote = b'"' as u16;
    let slash = b'\\' as u16;
    let needs_quotes = argument.is_empty()
        || argument
            .iter()
            .any(|unit| *unit == quote || *unit == b' ' as u16 || *unit == b'\t' as u16);
    if !needs_quotes {
        command_line.extend_from_slice(argument);
        return;
    }
    command_line.push(quote);
    let mut backslashes = 0usize;
    for unit in argument {
        if *unit == slash {
            backslashes += 1;
            continue;
        }
        if *unit == quote {
            command_line.extend(std::iter::repeat_n(slash, backslashes * 2 + 1));
            command_line.push(quote);
        } else {
            command_line.extend(std::iter::repeat_n(slash, backslashes));
            command_line.push(*unit);
        }
        backslashes = 0;
    }
    command_line.extend(std::iter::repeat_n(slash, backslashes * 2));
    command_line.push(quote);
}

pub(super) fn build_environment_block(
    environment: &[(OsString, OsString)],
) -> Result<Vec<u16>, String> {
    let mut environment = environment.to_vec();
    environment.sort_by(|left, right| {
        left.0
            .to_string_lossy()
            .to_lowercase()
            .cmp(&right.0.to_string_lossy().to_lowercase())
    });
    let mut block = Vec::new();
    let mut names = HashSet::with_capacity(environment.len());
    for (name, value) in environment {
        if !names.insert(name.to_string_lossy().to_lowercase()) {
            return Err(
                "The AppContainer process environment contains duplicate names.".to_owned(),
            );
        }
        let name = name.encode_wide().collect::<Vec<_>>();
        let value = value.encode_wide().collect::<Vec<_>>();
        if name.is_empty()
            || name.contains(&0)
            || value.contains(&0)
            || name.contains(&(b'=' as u16))
        {
            return Err("The AppContainer process environment is invalid.".to_owned());
        }
        block.extend_from_slice(&name);
        block.push(b'=' as u16);
        block.extend_from_slice(&value);
        block.push(0);
    }
    block.push(0);
    if block.len() == 1 {
        block.push(0);
    }
    if block.len() > 32_767 {
        return Err("The AppContainer process environment exceeds its Windows limit.".to_owned());
    }
    Ok(block)
}

pub fn restricted_runtime_environment() -> Vec<(OsString, OsString)> {
    const ALLOWED: &[&str] = &[
        "ALLUSERSPROFILE",
        "APPDATA",
        "ComSpec",
        "HOME",
        "LANG",
        "LC_ALL",
        "LOCALAPPDATA",
        "PATH",
        "PATHEXT",
        "PROGRAMDATA",
        "ProgramFiles",
        "ProgramFiles(x86)",
        "SystemDrive",
        "SystemRoot",
        "TEMP",
        "TMP",
        "USERPROFILE",
        "WINDIR",
    ];
    ALLOWED
        .iter()
        .filter_map(|name| std::env::var_os(name).map(|value| (OsString::from(name), value)))
        .collect()
}

pub(super) fn wide_os(value: &std::ffi::OsStr) -> Vec<u16> {
    value.encode_wide().chain(std::iter::once(0)).collect()
}

pub(super) fn process_directory_wide(value: &Path) -> Result<Vec<u16>, String> {
    let mut encoded = value.as_os_str().encode_wide().collect::<Vec<_>>();
    let verbatim_prefix = [b'\\' as u16, b'\\' as u16, b'?' as u16, b'\\' as u16];
    if encoded.starts_with(&verbatim_prefix) {
        encoded.drain(..verbatim_prefix.len());
    }
    if encoded.len() < 3
        || !((b'A' as u16..=b'Z' as u16).contains(&encoded[0])
            || (b'a' as u16..=b'z' as u16).contains(&encoded[0]))
        || encoded[1] != b':' as u16
        || encoded[2] != b'\\' as u16
    {
        return Err(
            "The AppContainer process working directory must be on a local drive.".to_owned(),
        );
    }
    encoded.push(0);
    Ok(encoded)
}

pub(super) fn last_error(context: &str) -> String {
    let code = unsafe { GetLastError() };
    format!("{context} (Win32 error {code}).")
}
