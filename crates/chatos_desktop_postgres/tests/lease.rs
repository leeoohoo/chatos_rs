// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

// Only debug binaries honor CHATOS_POSTGRES_ROOT. Never test against a user's cluster.
#![cfg(debug_assertions)]

use std::{
    fs,
    io::{BufRead, BufReader},
    path::Path,
    process::{Child, Command, Stdio},
};

fn helper(root: &Path) -> Child {
    Command::new(env!("CARGO_BIN_EXE_chatos_desktop_postgres"))
        .arg("--lease-stdio")
        .env("CHATOS_POSTGRES_ROOT", root)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap()
}

fn ready(child: &mut Child) -> String {
    let mut uri = String::new();
    BufReader::new(child.stdout.take().unwrap())
        .read_line(&mut uri)
        .unwrap();
    assert!(uri.starts_with("postgres://chatos:"));
    assert!(!uri.contains('+'));
    uri
}

fn release(mut child: Child) {
    drop(child.stdin.take());
    assert!(child.wait().unwrap().success());
}

#[test]
fn simultaneous_clients_share_one_cluster_and_only_the_last_one_stops_it() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("Application Support+");
    let pid = root.join("store/data/postmaster.pid");
    let mut first = helper(&root);
    let mut second = helper(&root);
    let uri = ready(&mut first);
    assert!(uri == ready(&mut second));
    let server = fs::read_to_string(&pid).unwrap();
    release(first);
    assert_eq!(server, fs::read_to_string(&pid).unwrap());
    release(second);
    assert!(!pid.exists());

    let secret = fs::read(root.join("store/client.secret")).unwrap();
    let mut restart = helper(&root);
    ready(&mut restart);
    assert!(secret == fs::read(root.join("store/client.secret")).unwrap());
    release(restart);
    assert!(!pid.exists());
}

#[test]
fn unsupported_store_is_left_untouched() {
    let root = tempfile::tempdir().unwrap();
    let data = root.path().join("store/data");
    fs::create_dir_all(&data).unwrap();
    fs::write(data.join("PG_VERSION"), "17").unwrap();
    let result = helper(root.path()).wait_with_output().unwrap();
    assert!(!result.status.success());
    assert!(result.stdout.is_empty());
    assert_eq!(fs::read_to_string(data.join("PG_VERSION")).unwrap(), "17");
}
