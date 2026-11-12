//! Reads each harness's slash list for the composer's autocomplete.

use std::process::Stdio;
use std::time::Duration;

use anyhow::{anyhow, Context, Result};
use at_proto::SlashCommand;
use tokio::process::Command;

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
