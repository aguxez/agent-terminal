//! Photos, videos and files the phone uploads before the message that names them.
//!
//! A file is written as `<name>.part` chunk by chunk and renamed to `<name>`
//! once its last chunk arrived and its SHA-256 matches the id in its name, so
//! a name on disk always means a whole, checked file. The folder is private to
//! the host's user, and a part is only ever opened as the regular file this
//! process writes, never through a symlink or a folder.

use std::collections::HashMap;
use std::io::ErrorKind;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use anyhow::{anyhow, Result};
use at_proto::{is_upload_name, UPLOAD_CHUNK, UPLOAD_MAX};
use base64::Engine;
use sha2::{Digest, Sha256};
use tokio::fs::OpenOptions;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{Mutex, OwnedMutexGuard};

/// A `.part` nobody has written to for this long belongs to a dropped upload.
const PART_STALE: Duration = Duration::from_secs(10 * 60);
/// Finished uploads outlive the turns that name them; see `docs/DECISIONS.md` 29.
const UPLOAD_RETAIN: Duration = Duration::from_secs(7 * 24 * 60 * 60);
/// How often stale parts and expired uploads are swept.
const PRUNE_INTERVAL: Duration = Duration::from_secs(10 * 60);

/// New uploads are refused once the folder holds this much.
const UPLOAD_TOTAL_MAX: u64 = 1024 * 1024 * 1024;
/// Base64 characters one chunk of `UPLOAD_CHUNK` bytes can need, with room for
/// a chunk that pads differently: checked before decoding, so an oversized
/// line never becomes a gigabyte of bytes.
const CHUNK_DATA_MAX: usize = UPLOAD_CHUNK.div_ceil(3) * 4 + 16;

#[derive(Clone)]
pub struct Uploads {
    inner: Arc<Inner>,
}

struct Inner {
    dir: PathBuf,
    /// One lock per name, so two clients' chunks for one file cannot interleave.
    slots: Mutex<HashMap<String, Arc<Mutex<()>>>>,
}

impl Uploads {
    pub fn new(dir: PathBuf) -> Self {
        Self {
            inner: Arc::new(Inner { dir, slots: Mutex::new(HashMap::new()) }),
        }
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
    /// that starts at 0 replaces whatever was there, so a retried upload starts
    /// clean; a chunk that lands at the wrong offset is refused and leaves the
    /// part alone, because the bytes already in it may be another client's.
    pub async fn write(&self, name: &str, offset: u64, data: &str, last: bool) -> Result<u64, String> {
        if !is_upload_name(name) {
            return Err(format!("{name} is not an upload name"));
        }
        if data.len() > CHUNK_DATA_MAX {
            return Err(format!(
                "{name}: {} bytes in one chunk is past the {CHUNK_DATA_MAX} a chunk carries",
                data.len()
            ));
        }
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(data)
            .map_err(|error| format!("{name}: chunk is not base64: {error}"))?;
        let part = self.inner.dir.join(format!("{name}.part"));
        let slot = self.slot(name).await;
        let guard: OwnedMutexGuard<()> = Arc::clone(&slot).lock_owned().await;
        let outcome = self.write_chunk(name, &part, offset, &bytes, last).await;
        drop(guard);
        self.release(name, &slot).await;
        outcome
    }

    async fn write_chunk(
        &self,
        name: &str,
        part: &Path,
        offset: u64,
        bytes: &[u8],
        last: bool,
    ) -> Result<u64, String> {
        self.append(part, offset, bytes).await?;
        let received = offset + bytes.len() as u64;
        if last {
            self.finish(name, part).await?;
        }
        Ok(received)
    }

    /// The finished upload a message names, as its path on this host.
    pub fn resolve(&self, name: &str) -> Result<(String, u64), String> {
        if !is_upload_name(name) {
            return Err(format!("{name} is not an upload name"));
        }
        let path = self.inner.dir.join(name);
        match std::fs::symlink_metadata(&path) {
            Ok(meta) if meta.is_file() => Ok((path.to_string_lossy().into_owned(), meta.len())),
            _ => Err(format!("{name} was not received")),
        }
    }

    async fn append(&self, part: &Path, offset: u64, bytes: &[u8]) -> Result<(), String> {
        if offset + bytes.len() as u64 > UPLOAD_MAX {
            return Err(format!("uploads stop at {} MB", UPLOAD_MAX / 1024 / 1024));
        }
        self.prepare_dir().await?;
        self.clear_stray(part).await?;
        if offset == 0 {
            self.check_room(bytes.len() as u64).await?;
        }
        let mut options = OpenOptions::new();
        options.write(true).mode(0o600).custom_flags(libc::O_NOFOLLOW);
        if offset == 0 {
            options.create(true).truncate(true);
        } else {
            options.append(true);
        }
        let mut file = match options.open(part).await {
            Ok(file) => file,
            Err(error) if offset != 0 && error.kind() == ErrorKind::NotFound => {
                return Err(format!("chunk at {offset} does not follow the 0 bytes received"));
            }
            Err(error) => return Err(format!("opening {}: {error}", part.display())),
        };
        let have = file
            .metadata()
            .await
            .map_err(|error| format!("reading {}: {error}", part.display()))?
            .len();
        if offset != 0 && offset != have {
            return Err(format!("chunk at {offset} does not follow the {have} bytes received"));
        }
        file.write_all(bytes).await.map_err(|error| format!("writing {}: {error}", part.display()))?;
        file.flush().await.map_err(|error| format!("writing {}: {error}", part.display()))
    }

    /// Creates the folder private to this user and takes group/other access off
    /// one an earlier host made 0775, so no other account can read it or plant
    /// files in it.
    async fn prepare_dir(&self) -> Result<(), String> {
        let dir = &self.inner.dir;
        tokio::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)
            .await
            .map_err(|error| format!("creating {}: {error}", dir.display()))?;
        let meta = tokio::fs::symlink_metadata(dir)
            .await
            .map_err(|error| format!("reading {}: {error}", dir.display()))?;
        if !meta.is_dir() {
            return Err(format!("{} is not a folder", dir.display()));
        }
        if meta.permissions().mode() & 0o077 != 0 {
            tokio::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
                .await
                .map_err(|error| format!("making {} private: {error}", dir.display()))?;
        }
        Ok(())
    }

    /// A `.part` this process did not write (a symlink, a folder, a socket) is
    /// removed rather than opened: truncating through a link would let one
    /// upload reach a file outside the folder.
    async fn clear_stray(&self, part: &Path) -> Result<(), String> {
        match tokio::fs::symlink_metadata(part).await {
            Ok(meta) if meta.is_file() => Ok(()),
            Ok(_) => tokio::fs::remove_file(part)
                .await
                .map_err(|error| format!("removing {}: {error}", part.display())),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
            Err(error) => Err(format!("reading {}: {error}", part.display())),
        }
    }

    /// Sweeps abandoned parts and finished uploads no harness can still be
    /// reading: a part untouched for `PART_STALE`, a whole file past
    /// `UPLOAD_RETAIN` (see `docs/DECISIONS.md` 29).
    pub async fn prune(&self) -> Result<(), String> {
        let dir = &self.inner.dir;
        let mut entries = match tokio::fs::read_dir(dir).await {
            Ok(entries) => entries,
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(format!("reading {}: {error}", dir.display())),
        };
        let now = SystemTime::now();
        while let Some(entry) = entries
            .next_entry()
            .await
            .map_err(|error| format!("reading {}: {error}", dir.display()))?
        {
            let file_name = entry.file_name();
            let Some(name) = file_name.to_str() else { continue };
            let Ok(meta) = entry.metadata().await else { continue };
            let limit = if name.ends_with(".part") {
                PART_STALE
            } else if is_upload_name(name) {
                UPLOAD_RETAIN
            } else {
                continue;
            };
            let fresh = meta
                .modified()
                .ok()
                .and_then(|at| now.duration_since(at).ok())
                .is_some_and(|age| age < limit);
            if !(meta.is_file() && fresh) {
                let _ = tokio::fs::remove_file(entry.path()).await;
            }
        }
        Ok(())
    }

    /// Sweeps on a timer for the life of the host, so a folder nothing writes to
    /// is still cleaned up.
    pub async fn prune_forever(self) {
        loop {
            if let Err(reason) = self.prune().await {
                eprintln!("pruning uploads failed: {reason}");
            }
            tokio::time::sleep(PRUNE_INTERVAL).await;
        }
    }

    /// Refuses a new upload while the folder's finished files and parts already
    /// hold `UPLOAD_TOTAL_MAX`, so a phone left sending cannot fill the disk.
    async fn check_room(&self, incoming: u64) -> Result<(), String> {
        let mut entries = match tokio::fs::read_dir(&self.inner.dir).await {
            Ok(entries) => entries,
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(format!("reading {}: {error}", self.inner.dir.display())),
        };
        let mut used = 0u64;
        while let Some(entry) = entries
            .next_entry()
            .await
            .map_err(|error| format!("reading {}: {error}", self.inner.dir.display()))?
        {
            if let Ok(meta) = entry.metadata().await {
                used = used.saturating_add(meta.len());
            }
        }
        if used.saturating_add(incoming) > UPLOAD_TOTAL_MAX {
            return Err(format!(
                "the upload folder holds {} MB of {} MB; no room for more photos or videos yet",
                used / 1024 / 1024,
                UPLOAD_TOTAL_MAX / 1024 / 1024
            ));
        }
        Ok(())
    }

    async fn finish(&self, name: &str, part: &Path) -> Result<(), String> {
        let mut file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(part)
            .await
            .map_err(|error| format!("opening {}: {error}", part.display()))?;
        let mut hasher = Sha256::new();
        let mut buffer = vec![0u8; 64 * 1024];
        loop {
            let read = file
                .read(&mut buffer)
                .await
                .map_err(|error| format!("reading {}: {error}", part.display()))?;
            if read == 0 {
                break;
            }
            hasher.update(&buffer[..read]);
        }
        let actual: String = hasher.finalize().iter().map(|byte| format!("{byte:02x}")).collect();
        let expected = name.split_once('.').map_or(name, |(id, _)| id);
        if actual != expected {
            // the part hashes to something else: nothing a retry can build on
            self.discard(part).await;
            return Err(format!("{name} arrived damaged (its content hashes to {actual})"));
        }
        // rename replaces a finished file of the same name and never follows it
        tokio::fs::rename(part, self.inner.dir.join(name))
            .await
            .map_err(|error| format!("keeping {name}: {error}"))
    }

    async fn discard(&self, part: &Path) {
        let _ = tokio::fs::remove_file(part).await;
    }

    /// The lock that serialises every chunk of one name: two clients uploading
    /// the same file at once would otherwise append to one `.part` and lose both.
    async fn slot(&self, name: &str) -> Arc<Mutex<()>> {
        let mut slots = self.inner.slots.lock().await;
        Arc::clone(slots.entry(name.to_owned()).or_default())
    }

    /// Drops the map entry once the last writer of that name is done, so a long
    /// run of uploads keeps no mutex per file it has ever seen.
    async fn release(&self, name: &str, slot: &Arc<Mutex<()>>) {
        let mut slots = self.inner.slots.lock().await;
        if let Some(held) = slots.get(name) {
            // only the map and this caller hold it: nobody else is waiting
            if Arc::ptr_eq(held, slot) && Arc::strong_count(held) == 2 {
                slots.remove(name);
            }
        }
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

    fn mode_of(path: &Path) -> u32 {
        std::fs::symlink_metadata(path).expect("stat").permissions().mode() & 0o777
    }

    fn scratch(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-uploads-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir
    }

    fn age(path: &Path, age: Duration) {
        let at = SystemTime::now() - age;
        std::fs::File::options()
            .write(true)
            .open(path)
            .expect("open")
            .set_modified(at)
            .expect("mtime");
    }

    #[tokio::test]
    async fn chunks_in_order_make_a_checked_file() {
        let dir = scratch("ok");
        let uploads = Uploads::new(dir.clone());
        let name = format!("{}.jpg", id_of(b"hello world"));
        assert_eq!(uploads.write(&name, 0, &b64(b"hello "), false).await, Ok(6));
        assert!(uploads.resolve(&name).is_err(), "not whole yet");
        assert_eq!(uploads.write(&name, 6, &b64(b"world"), true).await, Ok(11));
        let (path, bytes) = uploads.resolve(&name).expect("finished");
        assert_eq!(bytes, 11);
        assert_eq!(std::fs::read(path).expect("read"), b"hello world");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_file_of_any_extension_is_written_resolved_and_pruned_like_a_photo() {
        let dir = scratch("file");
        let uploads = Uploads::new(dir.clone());
        let name = format!("{}.log", id_of(b"crash"));
        assert_eq!(uploads.write(&name, 0, &b64(b"crash"), true).await, Ok(5));
        assert_eq!(uploads.resolve(&name).map(|(_, bytes)| bytes), Ok(5));
        assert!(uploads.write("notes.log", 0, &b64(b"x"), true).await.is_err(), "a name that is no upload");
        let expired = dir.join(format!("{}.log", id_of(b"old")));
        std::fs::write(&expired, b"x").expect("file");
        age(&expired, UPLOAD_RETAIN + Duration::from_secs(60));
        uploads.prune().await.expect("prune");
        assert!(dir.join(&name).exists(), "a recent file was pruned");
        assert!(!expired.exists(), "an expired file was kept");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn the_folder_is_private_and_so_are_the_files() {
        let dir = scratch("mode");
        let uploads = Uploads::new(dir.clone());
        let name = format!("{}.png", id_of(b"private"));
        uploads.write(&name, 0, &b64(b"private"), true).await.expect("upload");
        assert_eq!(mode_of(&dir), 0o700);
        assert_eq!(mode_of(&dir.join(&name)), 0o600);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_world_readable_folder_is_made_private() {
        let dir = scratch("fixmode");
        std::fs::create_dir_all(&dir).expect("create");
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o775)).expect("chmod");
        let uploads = Uploads::new(dir.clone());
        uploads.write(&format!("{}.jpg", id_of(b"x")), 0, &b64(b"x"), true).await.expect("upload");
        assert_eq!(mode_of(&dir), 0o700);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_planted_part_symlink_is_removed_not_written_through() {
        let dir = scratch("partlink");
        let uploads_dir = dir.join("uploads");
        std::fs::create_dir_all(&uploads_dir).expect("create");
        let marker = dir.join("marker");
        std::fs::write(&marker, b"untouched").expect("marker");
        let uploads = Uploads::new(uploads_dir.clone());
        let name = format!("{}.jpg", id_of(b"picture"));
        std::os::unix::fs::symlink(&marker, uploads_dir.join(format!("{name}.part"))).expect("link");

        assert_eq!(uploads.write(&name, 0, &b64(b"picture"), true).await, Ok(7));
        assert_eq!(std::fs::read(&marker).expect("marker kept"), b"untouched");
        assert_eq!(std::fs::read(uploads_dir.join(&name)).expect("upload"), b"picture");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_planted_finished_symlink_is_not_resolved() {
        let dir = scratch("finishedlink");
        std::fs::create_dir_all(&dir).expect("create");
        let marker = dir.join("marker");
        std::fs::write(&marker, b"untouched").expect("marker");
        let uploads = Uploads::new(dir.clone());
        let name = format!("{}.jpg", id_of(b"elsewhere"));
        std::os::unix::fs::symlink(&marker, dir.join(&name)).expect("link");
        assert!(uploads.resolve(&name).is_err(), "a link is not a received upload");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_chunk_past_the_protocol_size_is_refused_before_it_is_decoded() {
        let dir = scratch("chunk");
        let uploads = Uploads::new(dir.clone());
        let name = format!("{}.jpg", id_of(b"abc"));
        let oversized = "not base64 at all ".repeat(CHUNK_DATA_MAX / 8 + 1);
        let reason = uploads.write(&name, 0, &oversized, false).await.expect_err("refused");
        assert!(reason.contains("past the"), "{reason}");
        assert!(!reason.contains("base64"), "decoded before it was measured: {reason}");
        assert!(!dir.join(format!("{name}.part")).exists());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_new_upload_is_refused_when_the_folder_is_full() {
        let dir = scratch("full");
        std::fs::create_dir_all(&dir).expect("create");
        let full = dir.join(format!("{}.jpg", "0".repeat(64)));
        std::fs::File::create(&full).expect("file").set_len(UPLOAD_TOTAL_MAX).expect("size");
        let uploads = Uploads::new(dir.clone());
        let name = format!("{}.jpg", id_of(b"new"));
        let reason = uploads.write(&name, 0, &b64(b"new"), false).await.expect_err("refused");
        assert!(reason.contains("no room"), "{reason}");
        assert!(!dir.join(format!("{name}.part")).exists());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn pruning_drops_abandoned_parts_and_expired_uploads_only() {
        let dir = scratch("prune");
        std::fs::create_dir_all(&dir).expect("create");
        let uploads = Uploads::new(dir.clone());
        let keep = dir.join(format!("{}.jpg", id_of(b"keep")));
        let expired = dir.join(format!("{}.jpg", id_of(b"expired")));
        let abandoned = dir.join(format!("{}.part", id_of(b"abandoned")));
        let in_flight = dir.join(format!("{}.part", id_of(b"in-flight")));
        for path in [&keep, &expired, &abandoned, &in_flight] {
            std::fs::write(path, b"x").expect("file");
        }
        age(&expired, UPLOAD_RETAIN + Duration::from_secs(60));
        age(&abandoned, PART_STALE + Duration::from_secs(60));

        uploads.prune().await.expect("prune");
        assert!(keep.exists(), "a recent upload was pruned");
        assert!(!expired.exists(), "an expired upload was kept");
        assert!(!abandoned.exists(), "an abandoned part was kept");
        assert!(in_flight.exists(), "a part being written was pruned");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_wrong_offset_keeps_the_part_and_a_restart_replaces_it() {
        let dir = scratch("offset");
        let uploads = Uploads::new(dir.clone());
        let name = format!("{}.mp4", id_of(b"abc"));
        uploads.write(&name, 0, &b64(b"a"), false).await.expect("first");
        let part = dir.join(format!("{name}.part"));
        assert!(uploads.write(&name, 5, &b64(b"bc"), true).await.is_err());
        assert_eq!(
            std::fs::read(&part).expect("part kept"),
            b"a",
            "a stale offset threw away another client's part"
        );
        assert_eq!(uploads.write(&name, 0, &b64(b"abc"), true).await, Ok(3));
        assert!(uploads.resolve(&name).is_ok());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_wrong_hash_leaves_nothing_behind() {
        let dir = scratch("hash");
        let uploads = Uploads::new(dir.clone());
        let wrong = format!("{}.jpg", id_of(b"something else"));
        assert!(uploads.write(&wrong, 0, &b64(b"abc"), true).await.is_err());
        assert!(!dir.join(format!("{wrong}.part")).exists());
        assert!(uploads.resolve(&wrong).is_err());
        assert!(uploads.write("../../x.jpg", 0, &b64(b"abc"), true).await.is_err());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn concurrent_uploads_of_one_name_all_land_whole() {
        let dir = scratch("turns");
        let uploads = Uploads::new(dir.clone());
        let bytes = b"the same picture, sent twice at once";
        let name = format!("{}.jpg", id_of(bytes));
        let data = b64(bytes);
        let mut tasks = Vec::new();
        for _ in 0..16 {
            let uploads = uploads.clone();
            let name = name.clone();
            let data = data.clone();
            tasks.push(tokio::spawn(async move { uploads.write(&name, 0, &data, true).await }));
        }
        for task in tasks {
            assert_eq!(task.await.expect("task"), Ok(bytes.len() as u64), "a racing upload of one name failed");
        }
        assert_eq!(std::fs::read(dir.join(&name)).expect("finished file"), bytes);
        let _ = std::fs::remove_dir_all(dir);
    }
}
