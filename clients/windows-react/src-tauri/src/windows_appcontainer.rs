// The Host also loads this file via #[path]. Resolve children relative to
// this file in both crates, regardless of the parent module name.
#[path = "windows_appcontainer/probe.rs"]
mod probe;
#[path = "windows_appcontainer/workspace.rs"]
mod workspace;
#[cfg(test)]
use probe::*;
#[path = "windows_appcontainer/launch.rs"]
mod launch;
#[path = "windows_appcontainer/leases.rs"]
mod leases;
use leases::*;
#[path = "windows_appcontainer/recovery.rs"]
mod recovery;
use recovery::*;
#[path = "windows_appcontainer/acl.rs"]
mod acl;
use acl::*;
#[path = "windows_appcontainer/handles.rs"]
mod handles;
pub use handles::*;

use std::{
    collections::{HashMap, HashSet},
    ffi::{c_void, OsStr, OsString},
    fs::{File, OpenOptions},
    io::{Read, Write},
    mem::{size_of, zeroed},
    net::TcpListener,
    os::windows::{
        ffi::{OsStrExt, OsStringExt},
        fs::{MetadataExt, OpenOptionsExt},
        io::{AsRawHandle, FromRawHandle, RawHandle},
    },
    path::{Path, PathBuf},
    ptr::{null, null_mut},
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Arc, Condvar, Mutex, OnceLock,
    },
    thread,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use windows_sys::Win32::{
    Foundation::{
        CloseHandle, GetLastError, LocalFree, SetHandleInformation, ERROR_BROKEN_PIPE, HANDLE,
        HANDLE_FLAG_INHERIT, WAIT_OBJECT_0, WAIT_TIMEOUT,
    },
    Security::{
        Authorization::{
            ConvertSecurityDescriptorToStringSecurityDescriptorW, ConvertSidToStringSidW,
            ConvertStringSecurityDescriptorToSecurityDescriptorW, ConvertStringSidToSidW,
            GetSecurityInfo, SetEntriesInAclW, SetSecurityInfo, EXPLICIT_ACCESS_W, GRANT_ACCESS,
            REVOKE_ACCESS, SDDL_REVISION_1, SE_FILE_OBJECT, TRUSTEE_IS_SID,
            TRUSTEE_IS_WELL_KNOWN_GROUP,
        },
        CreateWellKnownSid, FreeSid, GetSecurityDescriptorDacl, GetTokenInformation,
        Isolation::{CreateAppContainerProfile, DeleteAppContainerProfile},
        SetFileSecurityW, TokenCapabilities, WinCapabilityInternetClientServerSid,
        WinCapabilityInternetClientSid, WinCapabilityPrivateNetworkClientServerSid,
        DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR, PSID, SECURITY_ATTRIBUTES,
        SECURITY_CAPABILITIES, SECURITY_MAX_SID_SIZE, SID_AND_ATTRIBUTES,
        SUB_CONTAINERS_AND_OBJECTS_INHERIT, TOKEN_GROUPS, TOKEN_QUERY,
    },
    Storage::FileSystem::{
        GetFileInformationByHandle, GetFinalPathNameByHandleW, ReadFile,
        BY_HANDLE_FILE_INFORMATION, FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT,
        FILE_DELETE_CHILD, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT,
        FILE_GENERIC_EXECUTE, FILE_GENERIC_READ, FILE_GENERIC_WRITE, FILE_READ_ATTRIBUTES,
        FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE, FILE_TRAVERSE, READ_CONTROL,
        WRITE_DAC,
    },
    System::Pipes::CreatePipe,
    System::Threading::{
        CreateProcessW, DeleteProcThreadAttributeList, GetExitCodeProcess,
        InitializeProcThreadAttributeList, OpenProcessToken, ResumeThread, TerminateProcess,
        UpdateProcThreadAttribute, WaitForSingleObject, CREATE_NO_WINDOW, CREATE_SUSPENDED,
        CREATE_UNICODE_ENVIRONMENT, EXTENDED_STARTUPINFO_PRESENT, LPPROC_THREAD_ATTRIBUTE_LIST,
        PROCESS_INFORMATION, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
        PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES, STARTF_USESTDHANDLES, STARTUPINFOEXW,
    },
};

use crate::{
    app_data_maintenance::try_remove_stale_owned_directory_tree,
    app_data_transaction::{create_owned_file, ensure_owned_directory},
    terminal_runtime::process::ProcessTermination,
};

#[cfg(test)]
use windows_sys::Win32::Security::Authorization::{GetNamedSecurityInfoW, SetNamedSecurityInfoW};

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AppContainerProbe {
    pub filesystem_denied: bool,
    pub network_denied: bool,
    pub workspace_lease_verified: bool,
    pub workspace_recovery_verified: bool,
    pub workspace_permission_tiers_verified: bool,
    pub nonempty_workspace_tree_verified: bool,
    pub network_capability_policy_verified: bool,
    pub runtime_launcher_verified: bool,
}

static PROBE: OnceLock<Result<AppContainerProbe, String>> = OnceLock::new();

pub(crate) fn probe_isolation() -> Result<AppContainerProbe, String> {
    PROBE.get_or_init(probe::run_probe).clone()
}

static FIXED_PROFILE_IN_USE: Mutex<bool> = Mutex::new(false);
static FIXED_PROFILE_AVAILABLE: Condvar = Condvar::new();
const MAXIMUM_LEASE_TREE_ENTRIES: usize = 100_000;
const MAXIMUM_LEASE_JOURNAL_BYTES: usize = 64 * 1_024 * 1_024;
const MAXIMUM_LEASE_JOURNAL_ENTRIES: usize = 1_024;
// Generated and dependency trees are intentionally outside the project workspace lease.
// They are already excluded from project search and are commonly much larger than the
// source tree; skipping them keeps the bounded ACL journal usable for real repositories
// without granting access to package-manager or build output contents.
const IGNORED_WORKSPACE_LEASE_DIRECTORIES: &[&str] = &[
    ".build",
    ".cache",
    ".next",
    ".vscode",
    "DerivedData",
    "Pods",
    "build",
    "dist",
    "node_modules",
    "target",
    "vendor",
];
const WORKSPACE_JOURNAL_TEMPORARY_PREFIX: &str = ".appcontainer-workspace-";
const PROFILE_JOURNAL_TEMPORARY_PREFIX: &str = ".appcontainer-profile-";
const PROBE_TEMPORARY_PREFIX: &str = "chatos-appcontainer-probe-";
const PROBE_TEMPORARY_AGE: Duration = Duration::from_secs(24 * 60 * 60);
const MAXIMUM_PROBE_TEMPORARY_DIRECTORY_ENTRIES: usize = 20_000;
const MAXIMUM_PROBE_TEMPORARY_TREE_ENTRIES: usize = 20_000;

#[derive(Debug, Clone, Copy, serde::Deserialize, serde::Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum WorkspaceAccess {
    ReadOnly,
    ReadWrite,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum NetworkAccess {
    Disabled,
    Loopback,
    Controlled,
}

impl NetworkAccess {
    fn from_policy(value: &str) -> Result<Self, String> {
        match value {
            "disabled" => Ok(Self::Disabled),
            "loopback" => Ok(Self::Loopback),
            "controlled" => Ok(Self::Controlled),
            _ => Err("The AppContainer network access policy is unsupported.".to_owned()),
        }
    }
}

struct CapabilitySet {
    _sid_storage: Vec<Box<[u8]>>,
    attributes: Vec<SID_AND_ATTRIBUTES>,
}

impl CapabilitySet {
    fn for_network_access(access: NetworkAccess) -> Result<Self, String> {
        match access {
            NetworkAccess::Disabled => Ok(Self {
                _sid_storage: Vec::new(),
                attributes: Vec::new(),
            }),
            NetworkAccess::Loopback | NetworkAccess::Controlled => {
                let capability_types = match access {
                    NetworkAccess::Loopback => vec![
                        WinCapabilityPrivateNetworkClientServerSid,
                        WinCapabilityInternetClientServerSid,
                    ],
                    NetworkAccess::Controlled => vec![
                        WinCapabilityInternetClientSid,
                        WinCapabilityPrivateNetworkClientServerSid,
                    ],
                    NetworkAccess::Disabled => unreachable!(),
                };
                let mut sid_storage = Vec::with_capacity(capability_types.len());
                for capability_type in capability_types {
                    let mut storage = vec![0u8; SECURITY_MAX_SID_SIZE as usize];
                    let mut sid_size = storage.len() as u32;
                    let created = unsafe {
                        CreateWellKnownSid(
                            capability_type,
                            null_mut(),
                            storage.as_mut_ptr().cast(),
                            &mut sid_size,
                        )
                    };
                    if created == 0 {
                        return Err(last_error(
                            "Creating the Windows network capability SID failed",
                        ));
                    }
                    storage.truncate(sid_size as usize);
                    sid_storage.push(storage.into_boxed_slice());
                }
                let attributes = sid_storage
                    .iter_mut()
                    .map(|storage| SID_AND_ATTRIBUTES {
                        Sid: storage.as_mut_ptr().cast(),
                        Attributes: 0x4,
                    })
                    .collect();
                Ok(Self {
                    _sid_storage: sid_storage,
                    attributes,
                })
            }
        }
    }

    fn pointer(&mut self) -> *mut SID_AND_ATTRIBUTES {
        if self.attributes.is_empty() {
            null_mut()
        } else {
            self.attributes.as_mut_ptr()
        }
    }

    fn expected_sids(&self) -> Vec<PSID> {
        self.attributes.iter().map(|entry| entry.Sid).collect()
    }
}

struct AppContainerProcessResult {
    exit_code: u32,
    capability_policy_verified: bool,
}

struct AppContainerCapturedProcessResult {
    exit_code: u32,
    stdout: Vec<u8>,
    stderr: Vec<u8>,
    capability_policy_verified: bool,
}

struct AppContainerInteractiveProcess {
    termination: ProcessTermination,
    process: ProcessHandles,
    stdin: File,
    stdout: File,
    stderr: File,
}

#[derive(Debug)]
pub struct SandboxedCommandOutput {
    pub exit_code: i32,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

pub struct SandboxedChild {
    termination: ProcessTermination,
    process: ProcessHandles,
    stdin: Option<File>,
    stdout: Option<File>,
    stderr: Option<File>,
    leases: Vec<DirectoryLease>,
    _profile: AppContainerProfile,
}

impl SandboxedChild {
    pub fn take_stdin(&mut self) -> Option<File> {
        self.stdin.take()
    }

    pub fn take_stdout(&mut self) -> Option<File> {
        self.stdout.take()
    }

    pub fn take_stderr(&mut self) -> Option<File> {
        self.stderr.take()
    }

    pub fn terminate(&self) -> Result<(), String> {
        self.termination.terminate(true).map_err(|error| {
            format!("Terminating the interactive AppContainer process failed: {error}")
        })
    }

    pub(crate) fn try_wait(&self) -> Result<Option<i32>, String> {
        let result = unsafe { WaitForSingleObject(self.process.process, 0) };
        if result == WAIT_TIMEOUT {
            return Ok(None);
        }
        if result != WAIT_OBJECT_0 {
            return Err(last_error(
                "Waiting for the interactive AppContainer process failed",
            ));
        }
        let mut exit_code = 0;
        if unsafe { GetExitCodeProcess(self.process.process, &mut exit_code) } == 0 {
            return Err(last_error(
                "Reading the interactive AppContainer process exit code failed",
            ));
        }
        Ok(Some(i32::try_from(exit_code).unwrap_or(-1)))
    }

    pub(crate) fn restore(mut self) -> Result<(), String> {
        restore_directory_leases(std::mem::take(&mut self.leases))
    }

    pub fn wait(mut self, timeout: Duration) -> Result<i32, String> {
        drop(self.stdin.take());
        let timeout_ms = u32::try_from(timeout.as_millis()).unwrap_or(u32::MAX);
        let process_result = match unsafe { WaitForSingleObject(self.process.process, timeout_ms) }
        {
            WAIT_OBJECT_0 => {
                let _ = self.termination.terminate(true);
                let mut exit_code = 0;
                if unsafe { GetExitCodeProcess(self.process.process, &mut exit_code) } == 0 {
                    Err(last_error(
                        "Reading the interactive AppContainer process exit code failed",
                    ))
                } else {
                    Ok(i32::try_from(exit_code).unwrap_or(-1))
                }
            }
            WAIT_TIMEOUT => {
                let _ = self.termination.terminate(true);
                unsafe { WaitForSingleObject(self.process.process, 5_000) };
                Err("The interactive AppContainer process timed out.".to_owned())
            }
            _ => {
                let error = last_error("Waiting for the interactive AppContainer process failed");
                let _ = self.termination.terminate(true);
                unsafe { WaitForSingleObject(self.process.process, 5_000) };
                Err(error)
            }
        };
        let restored = restore_directory_leases(std::mem::take(&mut self.leases));
        match (process_result, restored) {
            (Ok(exit_code), Ok(())) => Ok(exit_code),
            (Err(process), Ok(())) => Err(process),
            (Ok(_), Err(restore)) => Err(format!(
                "Restoring the interactive AppContainer workspace failed: {restore}"
            )),
            (Err(process), Err(restore)) => Err(format!(
                "{process} Restoring the interactive AppContainer workspace also failed: {restore}"
            )),
        }
    }
}

pub struct WorkspaceLeaseManager {
    journal_root: PathBuf,
    profile_journal_root: PathBuf,
    active_workspaces: Arc<Mutex<HashSet<PathBuf>>>,
}

impl WorkspaceLeaseManager {
    pub fn open(app_data_directory: &Path) -> Result<Self, String> {
        let journal_root = app_data_directory
            .join("local-agent")
            .join("appcontainer-workspace-leases");
        ensure_owned_directory(&journal_root).map_err(|error| {
            format!("Creating the AppContainer workspace lease directory failed: {error}")
        })?;
        let journal_root = std::fs::canonicalize(&journal_root).map_err(|error| {
            format!("Resolving the AppContainer workspace lease directory failed: {error}")
        })?;
        let profile_journal_root = app_data_directory
            .join("local-agent")
            .join("appcontainer-profile-leases");
        ensure_owned_directory(&profile_journal_root).map_err(|error| {
            format!("Creating the AppContainer profile lease directory failed: {error}")
        })?;
        let profile_journal_root =
            std::fs::canonicalize(&profile_journal_root).map_err(|error| {
                format!("Resolving the AppContainer profile lease directory failed: {error}")
            })?;
        let manager = Self {
            journal_root,
            profile_journal_root,
            active_workspaces: Arc::new(Mutex::new(HashSet::new())),
        };
        manager.recover_all()?;
        manager.recover_profiles()?;
        Ok(manager)
    }

    #[cfg(test)]
    fn journal_count(&self) -> usize {
        std::fs::read_dir(&self.journal_root)
            .map(|entries| entries.filter_map(Result::ok).count())
            .unwrap_or(usize::MAX)
    }

    #[cfg(test)]
    fn profile_journal_count(&self) -> usize {
        std::fs::read_dir(&self.profile_journal_root)
            .map(|entries| entries.count())
            .unwrap_or(usize::MAX)
    }
}

struct AppContainerProfile {
    _fixed_name_permit: Option<FixedProfilePermit>,
    name: Vec<u16>,
    sid: PSID,
    journal_path: Option<PathBuf>,
    delete_on_drop: bool,
}

unsafe impl Send for AppContainerProfile {}

struct FixedProfilePermit;

impl FixedProfilePermit {
    fn acquire() -> Self {
        let mut in_use = FIXED_PROFILE_IN_USE
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        while *in_use {
            in_use = FIXED_PROFILE_AVAILABLE
                .wait(in_use)
                .unwrap_or_else(std::sync::PoisonError::into_inner);
        }
        *in_use = true;
        Self
    }
}

impl Drop for FixedProfilePermit {
    fn drop(&mut self) {
        let mut in_use = FIXED_PROFILE_IN_USE
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *in_use = false;
        FIXED_PROFILE_AVAILABLE.notify_one();
    }
}

impl AppContainerProfile {
    fn create(name: &str) -> Result<Self, String> {
        let permit = FixedProfilePermit::acquire();
        let encoded_name = wide(name);
        unsafe {
            // A process termination can bypass Rust destructors. The deterministic probe
            // identity lets the next run remove a stale profile before recreating it.
            DeleteAppContainerProfile(encoded_name.as_ptr());
        }
        Self::create_named(name, None, Some(permit))
    }

    fn create_journaled(journal_root: &Path) -> Result<Self, String> {
        let id = uuid::Uuid::new_v4();
        let name = format!("ChatOS.AppContainer.Runtime.{}", id.simple());
        let journal_path = journal_root.join(format!("{id}.json"));
        write_profile_journal(&journal_path, &name)?;
        match Self::create_named(&name, Some(journal_path.clone()), None) {
            Ok(profile) => Ok(profile),
            Err(error) => {
                let _ = std::fs::remove_file(journal_path);
                Err(error)
            }
        }
    }

    fn create_named(
        name: &str,
        journal_path: Option<PathBuf>,
        fixed_name_permit: Option<FixedProfilePermit>,
    ) -> Result<Self, String> {
        let name = wide(name);
        let display_name = wide("ChatOS AppContainer Probe");
        let description = wide("Temporary ChatOS Windows isolation capability probe");
        let mut sid = null_mut();
        let result = unsafe {
            CreateAppContainerProfile(
                name.as_ptr(),
                display_name.as_ptr(),
                description.as_ptr(),
                null(),
                0,
                &mut sid,
            )
        };
        if result < 0 || sid.is_null() {
            return Err(format!(
                "Windows AppContainer profile creation failed (HRESULT 0x{:08X}).",
                result as u32
            ));
        }
        Ok(Self {
            _fixed_name_permit: fixed_name_permit,
            name,
            sid,
            journal_path,
            delete_on_drop: true,
        })
    }

    #[cfg(test)]
    fn abandon_for_recovery(mut self) {
        self.delete_on_drop = false;
    }
}

fn terminate_suspended_process(process: &ProcessHandles) {
    unsafe {
        TerminateProcess(process.process, 125);
        WaitForSingleObject(process.process, 5_000);
    }
}

fn process_capabilities_match(process: HANDLE, expected: &[PSID]) -> Result<bool, String> {
    let mut token = null_mut();
    if unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) } == 0 {
        return Err(last_error("Opening the AppContainer process token failed"));
    }
    let token = OwnedHandle(token);
    let mut required = 0;
    unsafe {
        GetTokenInformation(token.0, TokenCapabilities, null_mut(), 0, &mut required);
    }
    if required < size_of::<u32>() as u32 {
        return Err(last_error("Sizing AppContainer token capabilities failed"));
    }
    let buffer_size = required.max(size_of::<TOKEN_GROUPS>() as u32);
    let words = (buffer_size as usize).div_ceil(size_of::<usize>());
    let mut storage = vec![0usize; words];
    if unsafe {
        GetTokenInformation(
            token.0,
            TokenCapabilities,
            storage.as_mut_ptr().cast(),
            buffer_size,
            &mut required,
        )
    } == 0
    {
        return Err(last_error("Reading AppContainer token capabilities failed"));
    }
    let groups = unsafe { &*storage.as_ptr().cast::<TOKEN_GROUPS>() };
    let count = groups.GroupCount as usize;
    if count == 0 {
        return Ok(expected.is_empty());
    }
    let groups_offset = std::mem::offset_of!(TOKEN_GROUPS, Groups);
    let required_bytes = groups_offset
        .checked_add(count.saturating_mul(size_of::<SID_AND_ATTRIBUTES>()))
        .ok_or_else(|| "The AppContainer token capability list is invalid.".to_owned())?;
    if required_bytes > required as usize || count > 64 {
        return Err("The AppContainer token capability list is invalid.".to_owned());
    }
    let entries = unsafe {
        std::slice::from_raw_parts(
            storage
                .as_ptr()
                .cast::<u8>()
                .add(groups_offset)
                .cast::<SID_AND_ATTRIBUTES>(),
            count,
        )
    };
    if entries.len() != expected.len() {
        return Ok(false);
    }
    Ok(expected.iter().all(|expected_sid| {
        entries.iter().any(|entry| unsafe {
            windows_sys::Win32::Security::EqualSid(entry.Sid, *expected_sid) != 0
        })
    }))
}

fn restore_dacl_from_sddl_handle(file: &File, sddl: &str) -> Result<(), String> {
    let sddl = wide(sddl);
    let mut descriptor = null_mut();
    let converted = unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl.as_ptr(),
            SDDL_REVISION_1,
            &mut descriptor,
            null_mut(),
        )
    };
    if converted == 0 || descriptor.is_null() {
        return Err(last_error(
            "Reading the workspace ACL recovery descriptor failed",
        ));
    }
    let mut dacl_present = 0;
    let mut dacl = null_mut();
    let mut dacl_defaulted = 0;
    let read_dacl = unsafe {
        GetSecurityDescriptorDacl(
            descriptor,
            &mut dacl_present,
            &mut dacl,
            &mut dacl_defaulted,
        )
    };
    if read_dacl == 0 || dacl_present == 0 {
        unsafe {
            LocalFree(descriptor.cast());
        }
        return Err(last_error("Reading the workspace ACL recovery DACL failed"));
    }
    let restored = unsafe {
        SetSecurityInfo(
            file_handle(file),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            null_mut(),
            null_mut(),
            dacl,
            null(),
        )
    };
    unsafe {
        LocalFree(descriptor.cast());
    }
    if restored != 0 {
        Err(format!(
            "Restoring the workspace ACL handle from its journal failed (Win32 error {restored})."
        ))
    } else {
        Ok(())
    }
}

fn write_profile_journal(journal_path: &Path, profile_name: &str) -> Result<(), String> {
    if !valid_runtime_profile_name(profile_name) {
        return Err("The AppContainer runtime profile name is invalid.".to_owned());
    }
    let payload = serde_json::to_vec(&ProfileLeaseJournal {
        version: 1,
        profile_name: profile_name.to_owned(),
    })
    .map_err(|error| format!("Encoding the AppContainer profile lease failed: {error}"))?;
    let directory = journal_path
        .parent()
        .ok_or_else(|| "The AppContainer profile lease has no parent directory.".to_owned())?;
    create_owned_file(
        directory,
        journal_path,
        PROFILE_JOURNAL_TEMPORARY_PREFIX,
        &payload,
    )
    .map_err(|error| format!("Publishing the AppContainer profile lease failed: {error}"))
}

fn recover_profile_journal(journal_path: &Path) -> Result<(), String> {
    let mut bytes = Vec::with_capacity(1_025);
    File::open(journal_path)
        .map_err(|error| format!("Reading the AppContainer profile lease failed: {error}"))?
        .take(1_025)
        .read_to_end(&mut bytes)
        .map_err(|error| format!("Reading the AppContainer profile lease failed: {error}"))?;
    if bytes.len() > 1_024 {
        return Err("The AppContainer profile lease exceeds its safety limit.".to_owned());
    }
    let journal: ProfileLeaseJournal = serde_json::from_slice(&bytes)
        .map_err(|error| format!("Parsing the AppContainer profile lease failed: {error}"))?;
    if journal.version != 1 || !valid_runtime_profile_name(&journal.profile_name) {
        return Err("The AppContainer profile lease is invalid.".to_owned());
    }
    let name = wide(&journal.profile_name);
    let deleted = unsafe { DeleteAppContainerProfile(name.as_ptr()) };
    let error_code = deleted as u32 & 0xffff;
    if deleted < 0 && error_code != 2 && error_code != 1_168 {
        return Err(format!(
            "Recovering the AppContainer profile lease failed (HRESULT 0x{:08X}).",
            deleted as u32
        ));
    }
    std::fs::remove_file(journal_path)
        .map_err(|error| format!("Removing the AppContainer profile lease failed: {error}"))
}

fn valid_runtime_profile_name(value: &str) -> bool {
    let Some(suffix) = value.strip_prefix("ChatOS.AppContainer.Runtime.") else {
        return false;
    };
    suffix.len() == 32
        && suffix
            .chars()
            .all(|character| character.is_ascii_hexdigit())
}

fn write_lease_journal(journal_path: &Path, journal: &DirectoryLeaseJournal) -> Result<(), String> {
    let parent = journal_path
        .parent()
        .ok_or_else(|| "The workspace ACL journal has no parent directory.".to_owned())?;
    ensure_owned_directory(parent)
        .map_err(|error| format!("Creating the workspace ACL journal directory failed: {error}"))?;
    let payload = serde_json::to_vec(journal)
        .map_err(|error| format!("Encoding the workspace ACL journal failed: {error}"))?;
    if payload.len() > MAXIMUM_LEASE_JOURNAL_BYTES {
        return Err("The workspace ACL journal exceeds its safety limit.".to_owned());
    }
    create_owned_file(
        parent,
        journal_path,
        WORKSPACE_JOURNAL_TEMPORARY_PREFIX,
        &payload,
    )
    .map_err(|error| format!("Publishing the workspace ACL journal failed: {error}"))
}

fn canonical_uuid_name(name: &OsStr, prefix: &str, suffix: &str) -> bool {
    let Some(value) = name
        .to_str()
        .and_then(|value| value.strip_prefix(prefix))
        .and_then(|value| value.strip_suffix(suffix))
    else {
        return false;
    };
    uuid::Uuid::parse_str(value).is_ok_and(|uuid| uuid.to_string() == value)
}

impl Drop for AppContainerProfile {
    fn drop(&mut self) {
        unsafe {
            if !self.sid.is_null() {
                FreeSid(self.sid);
            }
        }
        if self.delete_on_drop {
            let deleted = unsafe { DeleteAppContainerProfile(self.name.as_ptr()) };
            if deleted >= 0 {
                if let Some(journal_path) = self.journal_path.as_ref() {
                    let _ = std::fs::remove_file(journal_path);
                }
            }
        }
    }
}

struct AttributeList {
    _storage: Vec<u8>,
    pointer: LPPROC_THREAD_ATTRIBUTE_LIST,
}

#[cfg(test)]
#[path = "windows_appcontainer/tests.rs"]
mod tests;
