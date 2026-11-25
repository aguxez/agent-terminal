//! Where the board's event feed was left: the cursor of the last page the
//! glue handled, in `$XDG_STATE_HOME/redil/board-cursor`.
//!
//! Every deploy restarts the host. Read from the head, the feed starts after
//! whatever was posted while the host was down (board 0.54.0 answers
//! `/events` without `after` with no events and the newest cursor), so a goal
//! posted then would never open. A host that kept its cursor reads on from
//! it instead; one that has none starts at the head as before, so the first
//! start after this change replays nothing.

use std::io::Write as _;
use std::path::PathBuf;

use anyhow::{Context, Result};

/// The feed's cursor as the host last kept it.
#[derive(Debug, Clone)]
pub struct Cursor {
    path: PathBuf,
}

impl Cursor {
    pub fn at(path: PathBuf) -> Self {
        Self { path }
    }

    /// `$XDG_STATE_HOME/redil/board-cursor`, beside the ended record.
    pub fn default_path() -> Result<PathBuf> {
        crate::board::state_file("board-cursor")
    }

    /// The cursor kept, when there is one.
    pub fn load(&self) -> Option<String> {
        let text = std::fs::read_to_string(&self.path).ok()?;
        let cursor = text.trim();
        (!cursor.is_empty()).then(|| cursor.to_owned())
    }

    /// Keep `cursor`, through a file beside it so a crash mid-write leaves the
    /// last one whole.
    pub fn save(&self, cursor: &str) -> Result<()> {
        if let Some(folder) = self.path.parent() {
            std::fs::create_dir_all(folder).with_context(|| format!("making {}", folder.display()))?;
        }
        let fresh = self.path.with_extension("new");
        let mut file = crate::board::private_file().truncate(true).open(&fresh).with_context(|| format!("creating {}", fresh.display()))?;
        file.write_all(cursor.as_bytes()).with_context(|| format!("writing {}", fresh.display()))?;
        file.sync_data().with_context(|| format!("syncing {}", fresh.display()))?;
        std::fs::rename(&fresh, &self.path).with_context(|| format!("replacing {}", self.path.display()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_cursor_file_is_readable_by_its_owner_only() {
        use std::os::unix::fs::PermissionsExt as _;
        let dir = std::env::temp_dir().join(format!("at-board-cursor-mode-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let path = dir.join("redil").join("board-cursor");
        Cursor::at(path.clone()).save("288").expect("kept");
        assert_eq!(std::fs::metadata(&path).expect("the file").permissions().mode() & 0o777, 0o600);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_kept_cursor_reads_back_and_a_missing_one_is_none() {
        let dir = std::env::temp_dir().join(format!("at-board-cursor-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let cursor = Cursor::at(dir.join("redil").join("board-cursor"));
        assert_eq!(cursor.load(), None, "a host that never kept one");
        cursor.save("288").expect("kept");
        cursor.save("301").expect("kept again");
        assert_eq!(Cursor::at(dir.join("redil").join("board-cursor")).load().as_deref(), Some("301"));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
