//! Reads each harness's slash list for the composer's autocomplete.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::{Duration, SystemTime};

use anyhow::{anyhow, Context, Result};
use at_proto::{Harness, SlashCommand};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;

/// Every harness's slash list the host can read, in launcher order. A list
/// that cannot be read is left out with the reason.
pub async fn all() -> Vec<(Harness, Result<Vec<SlashCommand>>)> {
    vec![
        (Harness::Hermes, hermes().await),
        (Harness::Claude, claude().await),
        (Harness::Codex, Ok(at_codex::slash_commands())),
        (Harness::Antigravity, Ok(at_antigravity::slash_commands())),
    ]
}

/// A file or folder one of the lists is read from, as it looked when checked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Input {
    path: PathBuf,
    modified: Option<SystemTime>,
    len: u64,
}

impl Input {
    fn read(path: &Path) -> Option<Self> {
        let meta = std::fs::metadata(path).ok()?;
        Some(Self { path: path.to_path_buf(), modified: meta.modified().ok(), len: meta.len() })
    }
}

/// What the lists are read from: each harness binary, resolved through `PATH`
/// and through symlinks the way the readers run it, and the folders a harness
/// scans for commands and skills. Reading a list costs a `claude -p` and two
/// Hermes imports, so a caller compares these to decide whether anything could
/// have changed instead of running them on a timer.
pub fn inputs() -> Vec<Input> {
    let mut inputs = Vec::new();
    for program in ["hermes", "claude"] {
        if let Some(input) = on_path(program).and_then(|path| Input::read(&path)) {
            inputs.push(input);
        }
    }
    if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
        for folder in [".hermes/skills", ".hermes/plugins", ".claude/skills", ".claude/commands"] {
            if let Some(input) = Input::read(&home.join(folder)) {
                inputs.push(input);
            }
        }
    }
    inputs
}

/// Where a program on `PATH` really lives: a version bump rewrites the symlink's
/// target, not the name the readers spawn.
fn on_path(program: &str) -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    let found = std::env::split_paths(&path).map(|dir| dir.join(program)).find(|candidate| candidate.is_file())?;
    found.canonicalize().ok()
}

/// Hermes imports its whole CLI to build the catalog; a second or two is normal.
const CATALOG_TIMEOUT: Duration = Duration::from_secs(30);

/// Hermes's commands and skills, as its TUI would complete them in the host's home folder.
pub async fn hermes() -> Result<Vec<SlashCommand>> {
    let runtime = output(Command::new("hermes").args(["--print-runtime-command", "--module", at_hermes::RUNTIME_MODULE]))
        .await
        .context("asking hermes for its runtime command")?;
    let argv = at_hermes::catalog_argv(&runtime).ok_or_else(|| anyhow!("unknown hermes runtime command: {runtime}"))?;
    let (program, args) = argv.split_first().ok_or_else(|| anyhow!("empty hermes runtime command"))?;
    let mut catalog = Command::new(program);
    catalog.args(args);
    if let Some(home) = std::env::var_os("HOME") {
        catalog.current_dir(home);
    }
    let dump = output(&mut catalog).await.context("reading the hermes command catalog")?;
    at_hermes::slash_commands(&dump).ok_or_else(|| anyhow!("hermes printed no command catalog"))
}

/// Claude Code's commands and skills, from an SDK `initialize` in the host's
/// home folder; the process is killed once it answered.
pub async fn claude() -> Result<Vec<SlashCommand>> {
    let (program, args) = at_claude::CATALOG_ARGV.split_first().ok_or_else(|| anyhow!("empty claude argv"))?;
    let mut command = Command::new(program);
    command.args(args).arg(at_claude::CATALOG_VERBOSE);
    if let Some(home) = std::env::var_os("HOME") {
        command.current_dir(home);
    }
    command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).kill_on_drop(true);
    let mut child = command.spawn().context("starting claude")?;
    let mut stdin = child.stdin.take().ok_or_else(|| anyhow!("claude has no stdin"))?;
    stdin.write_all(format!("{}\n", at_claude::CATALOG_REQUEST).as_bytes()).await.context("asking claude")?;
    let stdout = child.stdout.take().ok_or_else(|| anyhow!("claude has no stdout"))?;
    let read = async {
        let mut lines = BufReader::new(stdout).lines();
        while let Some(line) = lines.next_line().await? {
            if let Some(commands) = at_claude::slash_commands(&line) {
                return Ok(commands);
            }
        }
        Err(anyhow!("claude ended without answering"))
    };
    let answer = tokio::time::timeout(CATALOG_TIMEOUT, read)
        .await
        .map_err(|_| anyhow!("timed out after {}s", CATALOG_TIMEOUT.as_secs()))?;
    drop(stdin);
    if let Err(error) = child.kill().await {
        eprintln!("stopping the claude catalog read failed: {error}");
    }
    answer
}

async fn output(command: &mut Command) -> Result<String> {
    command.stdin(Stdio::null()).stderr(Stdio::null()).kill_on_drop(true);
    let out = tokio::time::timeout(CATALOG_TIMEOUT, command.output())
        .await
        .map_err(|_| anyhow!("timed out after {}s", CATALOG_TIMEOUT.as_secs()))??;
    if !out.status.success() {
        return Err(anyhow!("exited with {}", out.status));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-commands-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    fn touch(path: &Path, len: usize, modified: SystemTime) {
        let file = std::fs::File::options().create(true).write(true).truncate(true).open(path).expect("open");
        file.set_len(len as u64).expect("size");
        file.set_times(std::fs::FileTimes::new().set_modified(modified)).expect("mtime");
    }

    #[test]
    fn a_rewritten_binary_is_a_different_input() {
        let path = scratch("binary").join("claude");
        touch(&path, 4, SystemTime::UNIX_EPOCH + Duration::from_secs(1_700_000_000));
        let before = Input::read(&path).expect("stamp");
        let same = Input::read(&path).expect("stamp");
        assert_eq!(before, same, "an untouched binary reads the same");
        touch(&path, 5, SystemTime::UNIX_EPOCH + Duration::from_secs(1_700_000_100));
        assert_ne!(before, Input::read(&path).expect("stamp"), "a replaced binary reads differently");
    }

    #[test]
    fn an_installed_skill_is_a_different_input() {
        let folder = scratch("skills");
        let before = Input::read(&folder).expect("stamp");
        std::fs::create_dir_all(folder.join("new-skill")).expect("skill dir");
        std::fs::File::open(&folder)
            .expect("open the folder")
            .set_times(std::fs::FileTimes::new().set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(1_700_000_200)))
            .expect("mtime");
        assert_ne!(before, Input::read(&folder).expect("stamp"), "a new folder entry reads differently");
    }

    #[test]
    fn a_path_lookup_follows_a_version_symlink() {
        let dir = scratch("path");
        let version = dir.join("versions").join("2.1.323");
        std::fs::create_dir_all(version.parent().expect("parent")).expect("versions");
        touch(&version, 3, SystemTime::UNIX_EPOCH + Duration::from_secs(1_700_000_300));
        let link = dir.join("claude");
        std::os::unix::fs::symlink(&version, &link).expect("symlink");
        let path = std::env::join_paths([dir.as_path()]).expect("path");
        let saved = std::env::var_os("PATH");
        std::env::set_var("PATH", &path);
        let resolved = on_path("claude").expect("resolved");
        match saved {
            Some(saved) => std::env::set_var("PATH", saved),
            None => std::env::remove_var("PATH"),
        }
        assert_eq!(resolved, version.canonicalize().expect("canonical"), "the target, not the link");
    }
}
