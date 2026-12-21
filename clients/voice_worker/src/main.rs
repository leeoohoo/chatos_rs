// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team
//! Private duplex pipe for a single call. No device access, sockets or account credentials.
mod moss;
mod recognition;
use anyhow::{ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD as BASE64, Engine};
use serde::Deserialize;
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{
    io::{self, BufRead, Read, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering},
        mpsc, Arc,
    },
    thread,
};

#[derive(Deserialize)]
struct Asset {
    pack: String,
    name: String,
    bytes: u64,
    sha256: String,
}
fn verify(dir: &Path, pack: &str) -> Result<()> {
    let files: Vec<Asset> = serde_json::from_str(include_str!("../models.json"))?;
    for f in files.into_iter().filter(|f| f.pack == pack) {
        let file = dir.join(&f.name);
        ensure!(file.symlink_metadata()?.is_file());
        let mut input = std::fs::File::open(file)?;
        ensure!(input.metadata()?.len() == f.bytes);
        let mut sha = Sha256::new();
        io::copy(&mut input, &mut sha)?;
        ensure!(format!("{:x}", sha.finalize()) == f.sha256);
    }
    Ok(())
}

#[derive(Clone)]
struct Events(String);
impl Events {
    fn send(&self, kind: &str, id: u64, value: &str) -> Result<()> {
        let mut out = io::stdout().lock();
        serde_json::to_writer(
            &mut out,
            &json!({"nonce":self.0,"kind":kind,"id":id,"value":value}),
        )?;
        out.write_all(b"\n")?;
        out.flush()?;
        Ok(())
    }
}

#[derive(Deserialize)]
struct Start {
    version: u32,
    nonce: String,
    directory: PathBuf,
    listen: bool,
    #[serde(default)]
    codes: Vec<i32>,
    #[serde(default)]
    reference: String,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Request {
    Audio { id: u64, value: String },
    Reset { id: u64 },
    Finish { id: u64 },
    Speak { id: u64, value: String },
    Stop,
    Close,
}
fn floats(encoded: &str) -> Result<Vec<f32>> {
    let raw = BASE64.decode(encoded)?;
    let (samples, remainder) = raw.as_chunks::<4>();
    ensure!(remainder.is_empty());
    Ok(samples.iter().copied().map(f32::from_le_bytes).collect())
}
fn read<T: serde::de::DeserializeOwned>(input: &mut impl BufRead, max: u64) -> Result<T> {
    let mut line = Vec::new();
    input.take(max).read_until(b'\n', &mut line)?;
    ensure!(line.last() == Some(&b'\n'));
    Ok(serde_json::from_slice(&line)?)
}

fn serve() -> Result<()> {
    let mut input = io::stdin().lock();
    let hello: Start = read(&mut input, 4_000_000)?;
    ensure!(hello.version == 1 && hello.nonce.len() == 36 && hello.directory.is_absolute());
    let events = Events(hello.nonce);
    let dir = &hello.directory;
    let mut ear = if hello.listen {
        verify(dir, "asr")?;
        Some(recognition::Ear::new(dir, events.clone())?)
    } else {
        None
    };
    let (tx, rx) = mpsc::sync_channel::<(u64, String)>(2);
    let current = Arc::new(AtomicU64::new(0));
    if !hello.codes.is_empty() || !hello.reference.is_empty() {
        verify(dir, "tts")?;
        let codes = if hello.reference.is_empty() {
            hello.codes
        } else {
            let codes = moss::encode(dir, floats(&hello.reference)?)?;
            events.send("codes", 0, &serde_json::to_string(&codes)?)?;
            codes
        };
        let mut tts = moss::Moss::new(dir, codes)?;
        let output = events.clone();
        let sequence = current.clone();
        thread::spawn(move || {
            while let Ok((id, text)) = rx.recv() {
                let stale = || sequence.load(Ordering::Acquire) != id;
                if stale() {
                    continue;
                }
                let result = tts.speak(&text, stale, |samples| {
                    let bytes: Vec<u8> = samples.into_iter().flat_map(f32::to_le_bytes).collect();
                    output.send("pcm", id, &BASE64.encode(bytes))
                });
                if !stale() {
                    if let Err(e) = &result {
                        eprintln!("Synthesis failed: {e}");
                    }
                    let _ = output.send(if result.is_ok() { "end" } else { "failed" }, id, "");
                }
            }
        });
    } else {
        ensure!(hello.listen);
    }
    events.send("ready", 0, "")?;
    loop {
        match read(&mut input, 128 * 1024)? {
            Request::Close => break,
            Request::Stop => current.store(0, Ordering::Release),
            Request::Speak { id, value } => {
                ensure!(id > 0 && !value.trim().is_empty() && value.chars().count() <= 200);
                current.store(id, Ordering::Release);
                if tx.try_send((id, value)).is_err() {
                    events.send("failed", id, "")?;
                }
            }
            Request::Audio { id, value } => ear
                .as_mut()
                .context("input disabled")?
                .accept(id, floats(&value)?)?,
            Request::Reset { id } => {
                if let Some(ear) = ear.as_mut() {
                    ear.reset(id)
                }
            }
            Request::Finish { id } => {
                if let Some(ear) = ear.as_mut() {
                    ear.finish()?;
                    ear.reset(id)
                }
            }
        }
    }
    Ok(())
}

fn main() -> Result<()> {
    let pid = std::env::args()
        .nth(1)
        .context("parent PID required")?
        .parse::<i32>()?;
    ensure!(pid > 1 && unsafe { libc::getppid() } == pid);
    thread::spawn(move || loop {
        thread::sleep(std::time::Duration::from_secs(1));
        if unsafe { libc::getppid() } != pid {
            std::process::exit(1)
        }
    });
    let bin = std::env::current_exe()?;
    let folder = bin.parent().context("no application path")?;
    let name = "libonnxruntime.1.24.4.dylib";
    let path = if folder.ends_with("MacOS") {
        folder.join("../Frameworks")
    } else {
        folder.to_owned()
    };
    ort::init_from(path.join(name))?.commit();
    serve()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_partial_oversized_or_unknown_commands() {
        for mut wire in [
            &b"{\"kind\":\"stop\"}"[..],
            &b"{\"kind\":\"close\"}       \n"[..],
            &b"{\"kind\":\"unknown\"}\n"[..],
        ] {
            assert!(read::<Request>(&mut wire, 20).is_err());
        }
        let mut wire = &b"{\"kind\":\"stop\"}\n{\"kind\":\"close\"}\n"[..];
        assert!(matches!(read(&mut wire, 20), Ok(Request::Stop)));
        assert!(matches!(read(&mut wire, 20), Ok(Request::Close)));
    }

    #[test]
    fn pcm_is_little_endian_and_frame_aligned() {
        assert_eq!(floats("AACAPwAAAL8=").unwrap(), vec![1., -0.5]);
        assert!(floats("AQI=").is_err());
        assert!(floats("invalid input").is_err());
    }
}
