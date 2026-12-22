// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! The native client and the worker share one private per-user cluster.
//! A gate serializes startup and shutdown. Each process holds a shared lease
//! until its last connection owner exits. No service registration is needed.
use fs2::FileExt;
use sha2::{Digest, Sha256};
use std::{
    env, fmt,
    fs::{self, File, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{Arc, Mutex, Weak},
};
use uuid::Uuid;

mod cluster;
use cluster::Cluster;

static CURRENT: Mutex<Weak<Session>> = Mutex::new(Weak::new());

struct Session {
    cluster: Cluster,
    lease: File,
    password: String,
    port: u16,
}

#[derive(Clone)]
pub struct DatabaseLease(Arc<Session>);

impl fmt::Debug for DatabaseLease {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DatabaseLease").finish_non_exhaustive()
    }
}

fn lock(path: &Path) -> io::Result<File> {
    OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
}

fn private_dir(path: &Path) -> io::Result<()> {
    fs::create_dir_all(path)?;
    if !fs::symlink_metadata(path)?.is_dir() {
        return Err(io::Error::other(
            "PostgreSQL directory must be a private directory",
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        // SAFETY: geteuid takes no arguments and cannot fail.
        if fs::symlink_metadata(path)?.uid() != unsafe { libc::geteuid() } {
            return Err(io::Error::other(
                "PostgreSQL directory belongs to a different user",
            ));
        }
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

fn command(exe: &Path) -> Command {
    let mut cmd = Command::new(exe);
    // Keep model provider credentials and libpq overrides out of the server.
    cmd.env_clear();
    for key in [
        "HOME",
        "USER",
        "TMPDIR",
        "TEMP",
        "TMP",
        "SystemRoot",
        "WINDIR",
        "ComSpec",
        "APPDATA",
        "LOCALAPPDATA",
        "USERPROFILE",
        "USERNAME",
        "PROGRAMDATA",
    ] {
        if let Some(value) = env::var_os(key) {
            cmd.env(key, value);
        }
    }
    #[cfg(unix)]
    cmd.env("PATH", "/usr/bin:/bin");
    #[cfg(windows)]
    if let Some(root) = env::var_os("SystemRoot") {
        let mut paths = vec![PathBuf::from(root).join("System32")];
        if let Some(bin) = exe.parent() {
            paths.insert(0, bin.to_owned());
        }
        if let Ok(value) = env::join_paths(paths) {
            cmd.env("PATH", value);
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000);
    }
    cmd.env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    cmd
}

fn checked(cmd: &mut Command) -> io::Result<()> {
    let output = cmd.output()?;
    if !output.status.success() {
        return Err(io::Error::other(format!(
            "{} failed ({}): {}",
            Path::new(cmd.get_program()).display(),
            output.status,
            String::from_utf8_lossy(&output.stderr).trim()
        )));
    }
    Ok(())
}

impl DatabaseLease {
    pub fn acquire() -> io::Result<Self> {
        let mut current = CURRENT
            .lock()
            .map_err(|_| io::Error::other("database lease poisoned"))?;
        if let Some(session) = current.upgrade() {
            return Ok(Self(session));
        }
        let cluster = Cluster::locate()?;
        let _gate = cluster.gate()?;
        cluster.initialize()?;
        let password = fs::read_to_string(cluster.root.join("store/client.secret"))?;
        let password = password.trim().to_owned();
        if password.len() != 64 || !password.bytes().all(|c| c.is_ascii_hexdigit()) {
            return Err(io::Error::other("invalid local PostgreSQL credential"));
        }
        let lease = lock(&cluster.root.join("users.lock"))?;
        FileExt::lock_shared(&lease)?;
        let port = cluster.start()?;
        let session = Arc::new(Session {
            cluster,
            lease,
            password,
            port,
        });
        *current = Arc::downgrade(&session);
        Ok(Self(session))
    }

    /// Credentials are strictly process-local. Never put this URL in arguments or logs.
    pub fn url(&self) -> io::Result<String> {
        let mut url = url::Url::parse("postgres://chatos@127.0.0.1/postgres?sslmode=disable")
            .map_err(io::Error::other)?;
        url.set_password(Some(&self.0.password))
            .map_err(|_| io::Error::other("database URL"))?;
        url.set_port(Some(self.0.port))
            .map_err(|_| io::Error::other("database port"))?;
        #[cfg(unix)]
        url.query_pairs_mut().append_pair(
            "host",
            self.0
                .cluster
                .socket()?
                .to_str()
                .ok_or_else(|| io::Error::other("invalid socket path"))?,
        );
        // libpq percent-decodes URI components but does not decode form "+" spaces.
        Ok(url.as_str().replace('+', "%20"))
    }
}

/// A database identifier names a schema. Its backing directory also owns
/// the related attachment files. No path component becomes SQL.
pub fn schema_name(path: &Path) -> io::Result<String> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    fs::create_dir_all(parent)?;
    let name = path
        .file_name()
        .ok_or_else(|| io::Error::other("missing store name"))?;
    let resolved = parent.canonicalize()?.join(name);
    let digest = format!(
        "{:x}",
        Sha256::digest(resolved.as_os_str().as_encoded_bytes())
    );
    Ok(format!("store_{}", &digest[..48]))
}

impl Drop for Session {
    fn drop(&mut self) {
        let Ok(_gate) = self.cluster.gate() else {
            return;
        };
        if FileExt::unlock(&self.lease).is_ok() && FileExt::try_lock_exclusive(&self.lease).is_ok()
        {
            if let Err(err) = self.cluster.stop() {
                eprintln!("Local PostgreSQL shutdown: {err}");
            }
        }
    }
}
