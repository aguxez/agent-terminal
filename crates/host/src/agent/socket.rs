//! The driver's unix socket and the replies held while no host is connected.

use std::collections::VecDeque;
use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};

use anyhow::{bail, Context};
use at_a2a::FromDriver;
use tokio::net::UnixListener;

const CAP: usize = 256;

#[derive(Debug, Default)]
pub struct Outbox {
    held: VecDeque<FromDriver>,
}

impl Outbox {
    pub fn push(&mut self, msg: FromDriver) {
        if self.held.len() >= CAP {
            if let Some(i) = self
                .held
                .iter()
                .position(|m| matches!(m, FromDriver::Status { .. }))
            {
                self.held.remove(i);
            }
        }
        self.held.push_back(msg);
    }

    pub fn is_empty(&self) -> bool {
        self.held.is_empty()
    }

    pub fn drain(&mut self) -> Vec<FromDriver> {
        self.held.drain(..).collect()
    }
}

/// The file a socket path held when it was stamped. Removing by the stamp
/// leaves alone a file another driver bound on the same path since.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SocketStamp {
    path: PathBuf,
    id: (u64, u64),
}

impl SocketStamp {
    pub fn of(path: &Path) -> anyhow::Result<Self> {
        let meta =
            std::fs::symlink_metadata(path).with_context(|| format!("stat {}", path.display()))?;
        Ok(Self {
            path: path.to_path_buf(),
            id: (meta.dev(), meta.ino()),
        })
    }

    /// Remove the file, when it is still the one stamped.
    pub fn remove_if_unchanged(&self) {
        let ours = std::fs::symlink_metadata(&self.path)
            .is_ok_and(|meta| (meta.dev(), meta.ino()) == self.id);
        if ours {
            let _ = std::fs::remove_file(&self.path);
        }
    }
}

/// Removes the socket when the driver ends, so a host does not dial a dead driver. A driver
/// started later on the same path replaces the file, so only the file this one bound is removed.
pub struct SocketFile(SocketStamp);

impl SocketFile {
    pub fn new(path: &Path) -> anyhow::Result<Self> {
        SocketStamp::of(path).map(Self)
    }
}

impl Drop for SocketFile {
    fn drop(&mut self) {
        self.0.remove_if_unchanged();
    }
}

pub async fn listen(path: &Path) -> anyhow::Result<UnixListener> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_socket() => std::fs::remove_file(path)
            .with_context(|| format!("remove stale socket {}", path.display()))?,
        Ok(_) => bail!("{} exists and is not a socket", path.display()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e).with_context(|| format!("stat {}", path.display())),
    }
    let listener = UnixListener::bind(path).with_context(|| format!("bind {}", path.display()))?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
        .with_context(|| format!("chmod {}", path.display()))?;
    Ok(listener)
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use at_a2a::{StopReason, TaskId, TaskState};

    use super::*;

    fn status(n: usize) -> FromDriver {
        FromDriver::Status {
            task: TaskId(format!("t{n}")),
            state: TaskState::Working,
        }
    }

    #[test]
    fn outbox_keeps_turn_ended_when_full() {
        let mut outbox = Outbox::default();
        for n in 0..300 {
            outbox.push(status(n));
        }
        outbox.push(FromDriver::TurnEnded {
            task: TaskId("t".into()),
            stop: StopReason::EndTurn,
            reply: at_a2a::Message {
                message_id: "m".into(),
                task: TaskId("t".into()),
                role: at_a2a::Role::Agent,
                parts: vec![],
            },
        });
        let held = outbox.drain();
        assert_eq!(held.len(), 256);
        assert!(matches!(held.last(), Some(FromDriver::TurnEnded { .. })));
        assert!(outbox.drain().is_empty());
    }

    #[test]
    fn outbox_grows_rather_than_drop_an_answer() {
        let mut outbox = Outbox::default();
        for _ in 0..300 {
            outbox.push(FromDriver::Exited { reason: "x".into() });
        }
        assert_eq!(outbox.drain().len(), 300);
    }

    #[tokio::test]
    async fn socket_is_private() {
        let path = std::env::temp_dir().join(format!("redil-sock-{}-private", std::process::id()));
        let listener = tokio::time::timeout(Duration::from_secs(5), listen(&path))
            .await
            .expect("timeout")
            .expect("listen");
        let mode = std::fs::metadata(&path).expect("meta").permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
        drop(listener);
        std::fs::remove_file(&path).expect("cleanup");
    }

    #[tokio::test]
    async fn a_socket_another_driver_took_over_is_left_alone() {
        let path = std::env::temp_dir().join(format!("redil-sock-{}-owner", std::process::id()));
        let first = listen(&path).await.expect("listen");
        let ours = SocketFile::new(&path).expect("socket file");
        // The first listener stays open while the second binds, which pins its inode: ext4
        // hands a freed one straight to the next file, and the two would stamp alike.
        let second = listen(&path).await.expect("listen again");
        drop(first);
        drop(ours);
        assert!(std::fs::symlink_metadata(&path).is_ok());
        let theirs = SocketFile::new(&path).expect("socket file");
        drop(second);
        drop(theirs);
        assert!(std::fs::symlink_metadata(&path).is_err());
    }
}
