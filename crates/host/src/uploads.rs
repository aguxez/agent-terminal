//! Photos and videos the phone uploads before the message that names them.
//!
//! A file is written as `<name>.part` chunk by chunk and renamed to `<name>`
//! once its last chunk arrived and its SHA-256 matches the id in its name, so
//! a name on disk always means a whole, checked file.

use std::path::{Path, PathBuf};

use anyhow::{anyhow, Result};
use at_proto::{upload_kind, MediaKind, UPLOAD_MAX};
use base64::Engine;
use sha2::{Digest, Sha256};
use tokio::io::AsyncWriteExt;

pub struct Uploads {
    dir: PathBuf,
}

impl Uploads {
    pub fn new(dir: PathBuf) -> Self {
        Self { dir }
    }

    /// `$XDG_STATE_HOME/agent-terminal/uploads`, else `~/.local/state/agent-terminal/uploads`.
    pub fn default_dir() -> Result<PathBuf> {
        let base = std::env::var_os("XDG_STATE_HOME")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/state")))
            .ok_or_else(|| anyhow!("neither XDG_STATE_HOME nor HOME is set"))?;
        Ok(base.join("agent-terminal").join("uploads"))
    }

    /// Writes one chunk and answers how many bytes the file now holds. A chunk
    /// that does not continue the file exactly drops what was there, so a
    /// retried upload starts clean at offset 0.
    pub async fn write(&self, name: &str, offset: u64, data: &str, last: bool) -> Result<u64, String> {
        if upload_kind(name).is_none() {
            return Err(format!("{name} is not an upload name"));
        }
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(data)
            .map_err(|error| format!("{name}: chunk is not base64: {error}"))?;
        let part = self.dir.join(format!("{name}.part"));
        if let Err(reason) = self.append(&part, offset, &bytes).await {
            let _ = tokio::fs::remove_file(&part).await;
            return Err(reason);
        }
        let received = offset + bytes.len() as u64;
        if last {
            if let Err(reason) = self.finish(name, &part).await {
                let _ = tokio::fs::remove_file(&part).await;
                return Err(reason);
            }
        }
        Ok(received)
    }

    async fn append(&self, part: &Path, offset: u64, bytes: &[u8]) -> Result<(), String> {
        if offset + bytes.len() as u64 > UPLOAD_MAX {
            return Err(format!("uploads stop at {} MB", UPLOAD_MAX / 1024 / 1024));
        }
        tokio::fs::create_dir_all(&self.dir)
            .await
            .map_err(|error| format!("creating {}: {error}", self.dir.display()))?;
        let have = match tokio::fs::metadata(part).await {
            Ok(meta) => meta.len(),
            Err(_) => 0,
        };
        if offset != 0 && offset != have {
            return Err(format!("chunk at {offset} does not follow the {have} bytes received"));
        }
        let mut file = tokio::fs::OpenOptions::new()
            .create(true)
            .write(true)
            .append(offset != 0)
            .truncate(offset == 0)
            .open(part)
            .await
            .map_err(|error| format!("opening {}: {error}", part.display()))?;
        file.write_all(bytes).await.map_err(|error| format!("writing {}: {error}", part.display()))?;
        file.flush().await.map_err(|error| format!("writing {}: {error}", part.display()))
    }

    async fn finish(&self, name: &str, part: &Path) -> Result<(), String> {
        let content = tokio::fs::read(part).await.map_err(|error| format!("reading {}: {error}", part.display()))?;
        let digest = Sha256::digest(&content);
        let actual: String = digest.iter().map(|byte| format!("{byte:02x}")).collect();
        let expected = name.split_once('.').map_or(name, |(id, _)| id);
        if actual != expected {
            return Err(format!("{name} arrived damaged (its content hashes to {actual})"));
        }
        tokio::fs::rename(part, self.dir.join(name))
            .await
            .map_err(|error| format!("keeping {name}: {error}"))
    }

    /// The finished upload a message names, as its path on this host.
    pub fn resolve(&self, name: &str) -> Result<(String, MediaKind), String> {
        let kind = upload_kind(name).ok_or_else(|| format!("{name} is not an upload name"))?;
        let path = self.dir.join(name);
        if !path.is_file() {
            return Err(format!("{name} was not received"));
        }
        Ok((path.to_string_lossy().into_owned(), kind))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn b64(bytes: &[u8]) -> String {
        base64::engine::general_purpose::STANDARD.encode(bytes)
    }

    fn id_of(bytes: &[u8]) -> String {
        Sha256::digest(bytes).iter().map(|byte| format!("{byte:02x}")).collect()
    }

    fn scratch(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-uploads-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir
    }

    #[tokio::test]
    async fn chunks_in_order_make_a_checked_file() {
        let dir = scratch("ok");
        let uploads = Uploads::new(dir.clone());
        let name = format!("{}.jpg", id_of(b"hello world"));
        assert_eq!(uploads.write(&name, 0, &b64(b"hello "), false).await, Ok(6));
        assert!(uploads.resolve(&name).is_err(), "not whole yet");
        assert_eq!(uploads.write(&name, 6, &b64(b"world"), true).await, Ok(11));
        let (path, kind) = uploads.resolve(&name).expect("finished");
        assert_eq!(kind, MediaKind::Photo);
        assert_eq!(std::fs::read(path).expect("read"), b"hello world");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_gap_or_a_wrong_hash_leaves_nothing_behind() {
        let dir = scratch("bad");
        let uploads = Uploads::new(dir.clone());
        let name = format!("{}.mp4", id_of(b"abc"));
        uploads.write(&name, 0, &b64(b"a"), false).await.expect("first");
        assert!(uploads.write(&name, 5, &b64(b"bc"), true).await.is_err());
        assert!(!dir.join(format!("{name}.part")).exists());
        let wrong = format!("{}.jpg", id_of(b"something else"));
        assert!(uploads.write(&wrong, 0, &b64(b"abc"), true).await.is_err());
        assert!(uploads.resolve(&wrong).is_err());
        assert!(uploads.write("../../x.jpg", 0, &b64(b"abc"), true).await.is_err());
        let _ = std::fs::remove_dir_all(dir);
    }
}
