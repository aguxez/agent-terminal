//! The host's own state folder, and the one way a file in it is written.
//!
//! `$XDG_STATE_HOME/redil`, else `~/.local/state/redil`.
//! Everything below it is this account's alone: the folders are 0700 and a file
//! is 0600 from its first byte, because a push registration holds an FCM/APNs
//! token, which is a capability to send to that phone.

use std::fs;
use std::io::{self, Write};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

/// Names each write's temporary, so two writers never share one and an existing
/// name (which could be a link planted in the folder) is never opened.
static TEMPS: AtomicU64 = AtomicU64::new(0);

/// A mutex's guard, taken whether or not a panicking holder poisoned it: every
/// lock in the host guards plain data that stays whole across a panic.
pub fn lock<T>(mutex: &std::sync::Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// The folder every host file lives in.
pub fn dir() -> io::Result<PathBuf> {
    let base = std::env::var_os("XDG_STATE_HOME")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/state")))
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "neither XDG_STATE_HOME nor HOME is set"))?;
    Ok(base.join("redil"))
}

/// Makes `folder` this account's: created if it is not there, and 0700 even when
/// an earlier version of the host made it readable by others.
pub fn make_private_dir(folder: &Path) -> io::Result<()> {
    fs::create_dir_all(folder)?;
    fs::set_permissions(folder, fs::Permissions::from_mode(0o700))
}

/// Writes `bytes` to `path` whole or not at all: a new 0600 temporary beside it,
/// fsynced, then renamed over the name, so a reader never sees half a file and a
/// crash leaves the old one. The temporary is removed if anything fails.
pub fn write_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let folder = path.parent().filter(|folder| !folder.as_os_str().is_empty()).ok_or_else(|| {
        io::Error::new(io::ErrorKind::InvalidInput, format!("{} has no folder", path.display()))
    })?;
    let name = path.file_name().map_or_else(|| "state".into(), |name| name.to_string_lossy());
    let temp = folder.join(format!(
        ".{name}.{}.{}.tmp",
        std::process::id(),
        TEMPS.fetch_add(1, Ordering::Relaxed)
    ));
    let written = fill_then_rename(&temp, path, bytes);
    if written.is_err() {
        let _ = fs::remove_file(&temp);
    }
    written
}

fn fill_then_rename(temp: &Path, path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(temp)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    fs::rename(temp, path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::MetadataExt;

    fn scratch(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-state-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        dir
    }

    fn mode_of(path: &Path) -> u32 {
        fs::symlink_metadata(path).expect("stat").mode() & 0o777
    }

    #[test]
    fn a_file_lands_whole_and_only_this_account_can_read_it() {
        let folder = scratch("write");
        make_private_dir(&folder).expect("a private folder");
        let path = folder.join("push.json");
        write_atomic(&path, b"{\"v\":1}").expect("written");
        assert_eq!(fs::read(&path).expect("it reads"), b"{\"v\":1}");
        assert_eq!(mode_of(&path), 0o600);
        assert_eq!(mode_of(&folder), 0o700);
        let left: Vec<PathBuf> = fs::read_dir(&folder)
            .expect("the folder reads")
            .filter_map(|entry| Some(entry.ok()?.path()))
            .collect();
        assert_eq!(left, vec![path], "no temporary is left behind");
        fs::remove_dir_all(&folder).ok();
    }

    #[test]
    fn a_second_write_replaces_what_was_there() {
        let folder = scratch("replace");
        make_private_dir(&folder).expect("a private folder");
        let path = folder.join("push.json");
        write_atomic(&path, b"first").expect("written");
        write_atomic(&path, b"second").expect("replaced");
        assert_eq!(fs::read(&path).expect("it reads"), b"second");
        fs::remove_dir_all(&folder).ok();
    }

    #[test]
    fn a_folder_made_readable_by_others_is_made_private() {
        let folder = scratch("fixmode");
        fs::create_dir_all(&folder).expect("created");
        fs::set_permissions(&folder, fs::Permissions::from_mode(0o775)).expect("chmod");
        make_private_dir(&folder).expect("made private");
        assert_eq!(mode_of(&folder), 0o700);
        fs::remove_dir_all(&folder).ok();
    }

    #[test]
    fn a_failed_write_leaves_nothing_behind() {
        let folder = scratch("nowhere");
        make_private_dir(&folder).expect("a private folder");
        let unwritable = folder.join("missing");
        assert!(write_atomic(&unwritable.join("push.json"), b"x").is_err());
        assert!(fs::read_dir(&folder).expect("the folder reads").next().is_none(), "no temporary is left behind");
        fs::remove_dir_all(&folder).ok();
    }

    #[test]
    fn the_state_folder_is_the_xdg_one() {
        let path = dir().expect("a state folder");
        assert!(path.ends_with("redil"), "{}", path.display());
    }
}
