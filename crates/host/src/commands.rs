//! Reads each harness's slash list for the composer's autocomplete.

use std::process::Stdio;
use std::time::Duration;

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
    ]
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
