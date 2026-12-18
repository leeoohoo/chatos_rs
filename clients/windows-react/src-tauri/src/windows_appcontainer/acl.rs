use super::*;

pub(super) fn open_acl_handle(path: &Path) -> Result<LeaseTreeHandle, String> {
    let file = OpenOptions::new()
        .access_mode(READ_CONTROL | WRITE_DAC | FILE_READ_ATTRIBUTES)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
        .open(path)
        .map_err(|error| format!("Opening a workspace ACL tree handle failed: {error}"))?;
    let mut information: BY_HANDLE_FILE_INFORMATION = unsafe { zeroed() };
    if unsafe { GetFileInformationByHandle(file_handle(&file), &mut information) } == 0 {
        return Err(last_error("Inspecting a workspace ACL tree handle failed"));
    }
    if information.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
        return Err("The workspace ACL tree contains a reparse point.".to_owned());
    }
    let is_directory = information.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0;
    Ok(LeaseTreeHandle {
        path: path.to_owned(),
        is_directory,
        identity: FileIdentity {
            volume_serial_number: information.dwVolumeSerialNumber,
            file_index: ((information.nFileIndexHigh as u64) << 32)
                | information.nFileIndexLow as u64,
        },
        file,
    })
}

pub(super) fn file_handle(file: &File) -> HANDLE {
    file.as_raw_handle() as RawHandle as HANDLE
}

pub(super) fn final_path_from_handle(file: &File) -> Result<PathBuf, String> {
    let required = unsafe { GetFinalPathNameByHandleW(file_handle(file), null_mut(), 0, 0) };
    if required == 0 || required > 32_767 {
        return Err(last_error("Resolving a workspace ACL tree handle failed"));
    }
    let mut buffer = vec![0u16; required as usize + 1];
    let written = unsafe {
        GetFinalPathNameByHandleW(
            file_handle(file),
            buffer.as_mut_ptr(),
            buffer.len() as u32,
            0,
        )
    };
    if written == 0 || written as usize >= buffer.len() {
        return Err(last_error("Resolving a workspace ACL tree handle failed"));
    }
    buffer.truncate(written as usize);
    Ok(PathBuf::from(OsString::from_wide(&buffer)))
}

pub(super) fn is_reparse_point(metadata: &std::fs::Metadata) -> bool {
    metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0
}

#[cfg(test)]
pub(super) fn read_dacl_sddl(path: &Path) -> Result<String, String> {
    let path = wide_os(path.as_os_str());
    let mut descriptor = null_mut();
    let result = unsafe {
        GetNamedSecurityInfoW(
            path.as_ptr(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            null_mut(),
            null_mut(),
            null_mut(),
            null_mut(),
            &mut descriptor,
        )
    };
    if result != 0 || descriptor.is_null() {
        return Err(format!(
            "Reading a workspace ACL tree entry failed (Win32 error {result})."
        ));
    }
    let sddl = descriptor_to_sddl(descriptor);
    unsafe {
        LocalFree(descriptor.cast());
    }
    sddl
}

pub(super) fn read_dacl_sddl_handle(file: &File) -> Result<String, String> {
    let mut descriptor = null_mut();
    let result = unsafe {
        GetSecurityInfo(
            file_handle(file),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            null_mut(),
            null_mut(),
            null_mut(),
            null_mut(),
            &mut descriptor,
        )
    };
    if result != 0 || descriptor.is_null() {
        return Err(format!(
            "Reading a workspace ACL tree handle failed (Win32 error {result})."
        ));
    }
    let sddl = descriptor_to_sddl(descriptor);
    unsafe {
        LocalFree(descriptor.cast());
    }
    sddl
}

#[cfg(test)]
pub(super) fn grant_sid_access(
    path: &Path,
    sid: PSID,
    access: WorkspaceAccess,
    is_directory: bool,
) -> Result<(), String> {
    change_sid_access(path, sid, Some(access), is_directory, GRANT_ACCESS)
}

#[cfg(test)]
pub(super) fn change_sid_access(
    path: &Path,
    sid: PSID,
    access: Option<WorkspaceAccess>,
    is_directory: bool,
    mode: i32,
) -> Result<(), String> {
    let mut path = wide_os(path.as_os_str());
    let mut original_dacl = null_mut();
    let mut descriptor = null_mut();
    let read_result = unsafe {
        GetNamedSecurityInfoW(
            path.as_ptr(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            null_mut(),
            null_mut(),
            &mut original_dacl,
            null_mut(),
            &mut descriptor,
        )
    };
    if read_result != 0 || descriptor.is_null() {
        return Err(format!(
            "Reading a workspace ACL entry failed (Win32 error {read_result})."
        ));
    }
    let mut entry: EXPLICIT_ACCESS_W = unsafe { zeroed() };
    entry.grfAccessPermissions = match access {
        Some(WorkspaceAccess::ReadOnly) => FILE_GENERIC_READ | FILE_GENERIC_EXECUTE,
        Some(WorkspaceAccess::ReadWrite) => {
            FILE_GENERIC_READ | FILE_GENERIC_WRITE | FILE_GENERIC_EXECUTE | FILE_DELETE_CHILD
        }
        None => 0,
    };
    entry.grfAccessMode = mode;
    entry.grfInheritance = if is_directory {
        SUB_CONTAINERS_AND_OBJECTS_INHERIT
    } else {
        0
    };
    entry.Trustee.TrusteeForm = TRUSTEE_IS_SID;
    entry.Trustee.TrusteeType = TRUSTEE_IS_WELL_KNOWN_GROUP;
    entry.Trustee.ptstrName = sid.cast();
    let mut updated_dacl = null_mut();
    let update_result = unsafe { SetEntriesInAclW(1, &entry, original_dacl, &mut updated_dacl) };
    if update_result != 0 || updated_dacl.is_null() {
        unsafe {
            LocalFree(descriptor.cast());
        }
        return Err(format!(
            "Building a workspace ACL entry failed (Win32 error {update_result})."
        ));
    }
    let apply_result = unsafe {
        SetNamedSecurityInfoW(
            path.as_mut_ptr(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            null_mut(),
            null_mut(),
            updated_dacl,
            null(),
        )
    };
    unsafe {
        LocalFree(updated_dacl.cast());
        LocalFree(descriptor.cast());
    }
    if apply_result != 0 {
        Err(format!(
            "Applying a workspace ACL entry failed (Win32 error {apply_result})."
        ))
    } else {
        Ok(())
    }
}

pub(super) fn grant_sid_access_handle(
    file: &File,
    sid: PSID,
    access: WorkspaceAccess,
    is_directory: bool,
) -> Result<(), String> {
    change_sid_access_handle(file, sid, Some(access), is_directory, GRANT_ACCESS)
}

pub(super) fn grant_sid_traverse_access_handle(file: &File, sid: PSID) -> Result<(), String> {
    change_sid_access_handle_with_permissions(file, sid, FILE_TRAVERSE, 0, GRANT_ACCESS)
}

pub(super) fn revoke_sid_access_handle(
    file: &File,
    sid: PSID,
    is_directory: bool,
) -> Result<(), String> {
    change_sid_access_handle(file, sid, None, is_directory, REVOKE_ACCESS)
}

pub(super) fn change_sid_access_handle(
    file: &File,
    sid: PSID,
    access: Option<WorkspaceAccess>,
    is_directory: bool,
    mode: i32,
) -> Result<(), String> {
    let permissions = match access {
        Some(WorkspaceAccess::ReadOnly) => FILE_GENERIC_READ | FILE_GENERIC_EXECUTE,
        Some(WorkspaceAccess::ReadWrite) => {
            FILE_GENERIC_READ | FILE_GENERIC_WRITE | FILE_GENERIC_EXECUTE | FILE_DELETE_CHILD
        }
        None => 0,
    };
    let inheritance = if is_directory {
        SUB_CONTAINERS_AND_OBJECTS_INHERIT
    } else {
        0
    };
    change_sid_access_handle_with_permissions(file, sid, permissions, inheritance, mode)
}

pub(super) fn change_sid_access_handle_with_permissions(
    file: &File,
    sid: PSID,
    permissions: u32,
    inheritance: u32,
    mode: i32,
) -> Result<(), String> {
    let mut original_dacl = null_mut();
    let mut descriptor = null_mut();
    let read_result = unsafe {
        GetSecurityInfo(
            file_handle(file),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            null_mut(),
            null_mut(),
            &mut original_dacl,
            null_mut(),
            &mut descriptor,
        )
    };
    if read_result != 0 || descriptor.is_null() {
        return Err(format!(
            "Reading a workspace ACL handle failed (Win32 error {read_result})."
        ));
    }
    let mut entry: EXPLICIT_ACCESS_W = unsafe { zeroed() };
    entry.grfAccessPermissions = permissions;
    entry.grfAccessMode = mode;
    entry.grfInheritance = inheritance;
    entry.Trustee.TrusteeForm = TRUSTEE_IS_SID;
    entry.Trustee.TrusteeType = TRUSTEE_IS_WELL_KNOWN_GROUP;
    entry.Trustee.ptstrName = sid.cast();
    let mut updated_dacl = null_mut();
    let update_result = unsafe { SetEntriesInAclW(1, &entry, original_dacl, &mut updated_dacl) };
    if update_result != 0 || updated_dacl.is_null() {
        unsafe {
            LocalFree(descriptor.cast());
        }
        return Err(format!(
            "Building a workspace ACL handle failed (Win32 error {update_result})."
        ));
    }
    let apply_result = unsafe {
        SetSecurityInfo(
            file_handle(file),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            null_mut(),
            null_mut(),
            updated_dacl,
            null(),
        )
    };
    unsafe {
        LocalFree(updated_dacl.cast());
        LocalFree(descriptor.cast());
    }
    if apply_result != 0 {
        Err(format!(
            "Applying a workspace ACL handle failed (Win32 error {apply_result})."
        ))
    } else {
        Ok(())
    }
}

pub(super) fn sid_to_sddl(sid: PSID) -> Result<String, String> {
    let mut value = null_mut();
    if unsafe { ConvertSidToStringSidW(sid, &mut value) } == 0 || value.is_null() {
        return Err(last_error("Encoding the workspace ACL SID failed"));
    }
    let mut length = 0usize;
    while length < 256 && unsafe { *value.add(length) } != 0 {
        length += 1;
    }
    if length == 256 {
        unsafe {
            LocalFree(value.cast());
        }
        return Err("The workspace ACL SID is invalid.".to_owned());
    }
    let result = String::from_utf16(unsafe { std::slice::from_raw_parts(value, length) })
        .map_err(|_| "The workspace ACL SID is invalid.".to_owned());
    unsafe {
        LocalFree(value.cast());
    }
    result
}

pub(super) struct LocalSid(pub(super) PSID);

impl LocalSid {
    pub(super) fn from_sddl(value: &str) -> Result<Self, String> {
        if !value.starts_with("S-1-15-2-")
            || value.len() > 256
            || value[1..]
                .chars()
                .any(|character| !character.is_ascii_digit() && character != '-')
        {
            return Err("The workspace ACL SID is invalid.".to_owned());
        }
        let value = wide(value);
        let mut sid = null_mut();
        if unsafe { ConvertStringSidToSidW(value.as_ptr(), &mut sid) } == 0 || sid.is_null() {
            return Err(last_error("Decoding the workspace ACL SID failed"));
        }
        Ok(Self(sid))
    }
}

impl Drop for LocalSid {
    fn drop(&mut self) {
        unsafe {
            LocalFree(self.0.cast());
        }
    }
}

pub(super) fn descriptor_to_sddl(descriptor: PSECURITY_DESCRIPTOR) -> Result<String, String> {
    let mut value = null_mut();
    let mut length = 0;
    let converted = unsafe {
        ConvertSecurityDescriptorToStringSecurityDescriptorW(
            descriptor,
            SDDL_REVISION_1,
            DACL_SECURITY_INFORMATION,
            &mut value,
            &mut length,
        )
    };
    if converted == 0 || value.is_null() {
        return Err(last_error(
            "Converting the workspace ACL to a recovery journal failed",
        ));
    }
    let text = String::from_utf16(unsafe { std::slice::from_raw_parts(value, length as usize) })
        .map_err(|_| "The workspace ACL recovery descriptor is invalid UTF-16.".to_owned());
    unsafe {
        LocalFree(value.cast());
    }
    text
}

pub(super) fn restore_dacl_from_sddl(path: &Path, sddl: &str) -> Result<(), String> {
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
    let path = wide_os(path.as_os_str());
    let restored =
        unsafe { SetFileSecurityW(path.as_ptr(), DACL_SECURITY_INFORMATION, descriptor) };
    unsafe {
        LocalFree(descriptor.cast());
    }
    if restored == 0 {
        Err(last_error(
            "Restoring the workspace ACL from its journal failed",
        ))
    } else {
        Ok(())
    }
}
