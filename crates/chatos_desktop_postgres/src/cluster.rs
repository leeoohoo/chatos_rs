// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

pub(super) struct Cluster {
    pub root: PathBuf,
    bin: PathBuf,
}

impl Cluster {
    pub fn locate() -> io::Result<Self> {
        let exe = env::current_exe()?;
        let base = exe
            .parent()
            .ok_or_else(|| io::Error::other("missing executable directory"))?;
        let mut candidates = vec![
            base.join("postgresql/bin"),
            base.join("../Resources/Tools/darwin-arm64/postgresql/bin"),
        ];
        if cfg!(debug_assertions) {
            if let Some(home) = env::var_os("CHATOS_POSTGRES_HOME") {
                candidates.insert(0, PathBuf::from(home).join("bin"));
            }
            candidates.push(
                PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                    .join("../../.build/desktop-postgres/18/bin"),
            );
            #[cfg(windows)]
            candidates.push(
                PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                    .join("../../clients/windows-react/src-tauri/resources/postgresql/bin"),
            );
            #[cfg(target_os = "linux")]
            candidates.push(PathBuf::from("/usr/lib/postgresql/18/bin"));
        }
        let server = format!("postgres{}", env::consts::EXE_SUFFIX);
        let bin = candidates.into_iter().find(|p| p.join(&server).is_file())
            .ok_or_else(|| io::Error::other(
                "PostgreSQL 18 runtime missing. Run scripts/prepare-desktop-postgres.py before building the client."
            ))?;
        #[cfg(windows)]
        let local = env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .or_else(dirs::data_local_dir);
        #[cfg(not(windows))]
        let local = dirs::data_local_dir();
        let mut root = local
            .ok_or_else(|| io::Error::other("no local application directory"))?
            .join("ChatOS/DesktopPostgres/18");
        if cfg!(debug_assertions) {
            root = env::var_os("CHATOS_POSTGRES_ROOT")
                .map(PathBuf::from)
                .unwrap_or_else(|| root.join("development"));
        }
        private_dir(&root)?;
        // Windows canonicalize produces verbatim paths, which PostgreSQL's
        // command-line tools cannot consistently handle as data directories.
        #[cfg(windows)]
        let cluster = Self {
            bin: std::path::absolute(bin)?,
            root: std::path::absolute(root)?,
        };
        #[cfg(not(windows))]
        let cluster = Self {
            bin: bin.canonicalize()?,
            root: root.canonicalize()?,
        };
        Ok(cluster)
    }
    pub fn gate(&self) -> io::Result<File> {
        let guard = lock(&self.root.join("lifecycle.lock"))?;
        FileExt::lock_exclusive(&guard)?;
        Ok(guard)
    }
    fn tool(&self, name: &str) -> Command {
        let mut cmd = command(&self.bin.join(format!("{name}{}", env::consts::EXE_SUFFIX)));
        cmd.current_dir(&self.root);
        cmd
    }
    #[cfg(unix)]
    pub fn socket(&self) -> io::Result<PathBuf> {
        let mut path = self.root.join("run");
        if path.as_os_str().len() > 82 {
            let digest = format!(
                "{:x}",
                Sha256::digest(self.root.as_os_str().as_encoded_bytes())
            );
            path = PathBuf::from("/tmp").join(format!("chatos-{}", &digest[..32]));
        }
        private_dir(&path)?;
        Ok(path)
    }
    fn data(&self) -> PathBuf {
        self.root.join("store/data")
    }
    pub fn initialize(&self) -> io::Result<()> {
        let store = self.root.join("store");
        if store.exists() {
            if fs::read_to_string(self.data().join("PG_VERSION"))?.trim() != "18" {
                return Err(io::Error::other(
                    "Local data directory requires PostgreSQL 18",
                ));
            }
            return Ok(());
        }
        let staging = tempfile::Builder::new()
            .prefix("init-")
            .tempdir_in(&self.root)?;
        private_dir(staging.path())?;
        let secret = staging.path().join("client.secret");
        let password = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&secret)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            file.set_permissions(fs::Permissions::from_mode(0o600))?;
        }
        writeln!(file, "{password}")?;
        file.sync_all()?;
        drop(file);
        let data = staging.path().join("data");
        let mut init = self.tool("initdb");
        init.arg("-D")
            .arg(&data)
            .args([
                "--username=postgres",
                "--encoding=UTF8",
                "--locale=C",
                "--data-checksums",
                "--auth-local=scram-sha-256",
                "--auth-host=scram-sha-256",
                "--pwfile",
            ])
            .arg(secret);
        checked(&mut init)?;
        // Bootstrap without a listener. The clients never receive a superuser login.
        let mut process = self
            .tool("postgres")
            .arg("--single")
            .arg("-D")
            .arg(&data)
            .args(["-c", "exit_on_error=on", "postgres"])
            .stdin(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        {
            let mut input = process
                .stdin
                .take()
                .ok_or_else(|| io::Error::other("no bootstrap input"))?;
            writeln!(input, "ALTER ROLE postgres NOLOGIN PASSWORD NULL;")?;
            writeln!(input, "CREATE ROLE chatos LOGIN PASSWORD '{password}';")?;
            writeln!(input, "GRANT CREATE ON DATABASE postgres TO chatos;")?;
        }
        if !process.wait()?.success() {
            return Err(io::Error::other("failed to create local database role"));
        }
        let mut conf = OpenOptions::new()
            .append(true)
            .open(data.join("postgresql.conf"))?;
        writeln!(conf,"\nshared_buffers='32MB'\nmax_connections=100\nfsync=on\nsynchronous_commit=on\nfull_page_writes=on\nlog_statement='none'\nlog_min_error_statement='panic'\nlog_parameter_max_length_on_error=0\nlog_error_verbosity='terse'")?;
        #[cfg(unix)]
        writeln!(conf, "listen_addresses=''\nunix_socket_permissions=0700")?;
        #[cfg(windows)]
        writeln!(conf, "listen_addresses='127.0.0.1'")?;
        conf.sync_all()?;
        drop(conf);
        fs::rename(staging.path(), store)?;
        Ok(())
    }
    fn control(&self, action: &str) -> Command {
        let mut cmd = self.tool("pg_ctl");
        cmd.arg("-D")
            .arg(self.data())
            .args(["-w", "-t", "45", action]);
        cmd
    }
    pub fn start(&self) -> io::Result<u16> {
        if !self.control("status").status()?.success() {
            #[cfg(windows)]
            let port = std::net::TcpListener::bind(("127.0.0.1", 0))?
                .local_addr()?
                .port();
            #[cfg(unix)]
            let port = 5432u16;
            let settings = format!("port = {port}\n");
            #[cfg(unix)]
            let settings = {
                let mut settings = settings;
                let dir = self.socket()?;
                let raw = dir
                    .to_str()
                    .ok_or_else(|| io::Error::other("invalid socket path"))?;
                if raw.contains(['\n', '\r', ',']) {
                    return Err(io::Error::other("invalid socket path"));
                }
                settings.push_str(&format!(
                    "unix_socket_directories = '{}'\n",
                    raw.replace('\\', "\\\\").replace('\'', "''")
                ));
                settings
            };
            fs::write(self.data().join("postgresql.auto.conf"), settings)?;
            let log = self.root.join("server.log");
            if log
                .metadata()
                .is_ok_and(|meta| meta.len() > 4 * 1024 * 1024)
            {
                fs::rename(&log, self.root.join("server.previous.log"))?;
            }
            checked(self.control("start").arg("-l").arg(log))?;
        }
        fs::read_to_string(self.data().join("postmaster.pid"))?
            .lines()
            .nth(3)
            .and_then(|s| s.parse().ok())
            .ok_or_else(|| io::Error::other("PostgreSQL port unavailable"))
    }
    pub fn stop(&self) -> io::Result<()> {
        checked(self.control("stop").args(["-m", "fast"]))
    }
}
