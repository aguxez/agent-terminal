//! The board the host's agents coordinate on: one client for its HTTP API, and
//! the pure rules the host runs over what it reads.
//!
//! `client` is the only module here that speaks Board HTTP. Everything else is
//! data in and data out: the doorbell decides who to ring, the leases decide
//! which claim to renew, the workers decide which ready task needs an agent
//! of its own, and `channel` turns a workspace into a channel path.
//! The board is experimental, so the version this was written against is named
//! here and checked at start if it changes.
//!
//! Only a board on loopback is supported: `vb serve` binds `127.0.0.1` and
//! mints its token for that URL, which no other machine can use.

pub mod channel;
pub mod channels;
pub mod client;
pub mod cursor;
pub mod doorbell;
pub mod ended;
pub mod glue;
pub mod goals;
pub mod leases;
pub mod log;
pub mod receipt;
pub mod terms;
#[cfg(test)]
pub mod served;
pub mod workers;
pub mod worktree;

use std::collections::BTreeMap;

/// A file the board glue keeps in the host's state folder:
/// `$XDG_STATE_HOME/redil/<name>`, else under `~/.local/state`.
pub fn state_file(name: &str) -> anyhow::Result<std::path::PathBuf> {
    let base = std::env::var_os("XDG_STATE_HOME")
        .filter(|value| !value.is_empty())
        .map(std::path::PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| std::path::PathBuf::from(home).join(".local/state")))
        .ok_or_else(|| anyhow::anyhow!("neither XDG_STATE_HOME nor HOME is set"))?;
    Ok(base.join("redil").join(name))
}

/// Options for a file in the host's state folder: readable by its owner only,
/// whatever the umask. Those files name channels, agents and goals.
pub fn private_file() -> std::fs::OpenOptions {
    use std::os::unix::fs::OpenOptionsExt as _;
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).mode(0o600);
    options
}

/// The Board version this module was written against (`@vercel/board` 0.54.0).
pub const WRITTEN_FOR: &str = "0.54.0";

/// The terminal label that carries the board profile an agent writes as.
pub const PROFILE_LABEL: &str = "board";

/// The terminal label that carries the channel the agent serves.
pub const CHANNEL_LABEL: &str = "channel";

/// The terminal label that says whether a bound terminal is its channel's
/// lead: `1` for the lead a join made, `0` for an agent that joined after one
/// existed. A bound terminal without it is a lead candidate (the host's own
/// starts, which predate the label), so an older channel keeps its lead.
pub const LEAD_LABEL: &str = "lead";

/// The board task label that names the harness a worker for that task runs
/// (`agent=codex`); a task without it is for a worker of the lead's kind.
pub const KIND_LABEL: &str = "agent";

/// The kind a task's labels ask for, when the label names one.
pub fn wanted_kind(labels: &BTreeMap<String, String>) -> Option<String> {
    labels.get(KIND_LABEL).map(|kind| kind.trim()).filter(|kind| !kind.is_empty()).map(str::to_owned)
}

/// What the host binds a terminal to: the board, the profile it writes as
/// there, and the channel its workspace is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Binding {
    pub url: String,
    pub profile: String,
    pub channel: String,
}

/// The binding a terminal carries, read back from its labels.
///
/// The doorbell reads this from the fleet rather than from what the host
/// remembers starting, so a terminal somebody started with the same labels is
/// bound too.
pub fn binding_of(labels: &BTreeMap<String, String>, url: &str) -> Option<Binding> {
    let profile = labels.get(PROFILE_LABEL).filter(|value| !value.is_empty())?;
    let channel = labels.get(CHANNEL_LABEL).filter(|value| !value.is_empty())?;
    Some(Binding { url: url.to_owned(), profile: profile.clone(), channel: channel.clone() })
}

/// When the host started a worker, in unix seconds: kept on its terminal so
/// the channel's `started` line outlives a host restart.
pub const STARTED_LABEL: &str = "started";

/// Tell agents how to use the board when their tools cannot read the terminal's
/// environment. Hermes also needs the terminal's working folder.
pub fn introduction(profile: &str, url: &str, folder: Option<&str>) -> String {
    let mut prompt = format!("You are board profile {profile}.");
    if let Some(folder) = folder {
        prompt.push_str(&format!(" Work in {folder}."));
    }
    prompt.push_str(&format!(" Pass --url {url} --as {profile} to every vb command."));
    prompt
}

/// A terminal's lead label: `Some(false)` for one a join marked as not the
/// lead, `Some(true)` for one a join made the lead, `None` for an unlabelled
/// terminal, which is a lead candidate.
pub fn lead_of_labels(labels: &BTreeMap<String, String>) -> Option<bool> {
    labels.get(LEAD_LABEL).map(|value| value.trim() != "0")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_terminal_carries_its_profile_and_channel_as_labels() {
        let labels: BTreeMap<String, String> =
            [(PROFILE_LABEL.to_owned(), "codex-2".to_owned()), (CHANNEL_LABEL.to_owned(), "agent-terminal".to_owned())]
                .into_iter()
                .collect();
        assert_eq!(
            binding_of(&labels, "http://127.0.0.1:4100/api/board"),
            Some(Binding {
                url: "http://127.0.0.1:4100/api/board".into(),
                profile: "codex-2".into(),
                channel: "agent-terminal".into(),
            })
        );
    }

    #[test]
    fn a_task_label_names_the_kind_a_worker_for_it_runs() {
        let labels: BTreeMap<String, String> = [(KIND_LABEL.to_owned(), "codex".to_owned())].into_iter().collect();
        assert_eq!(wanted_kind(&labels), Some("codex".to_owned()));
        let blank: BTreeMap<String, String> = [(KIND_LABEL.to_owned(), "  ".to_owned())].into_iter().collect();
        assert_eq!(wanted_kind(&blank), None);
        assert_eq!(wanted_kind(&BTreeMap::new()), None);
    }

    #[test]
    fn a_terminal_without_both_labels_is_not_bound() {
        let half: BTreeMap<String, String> = [(PROFILE_LABEL.to_owned(), "codex-2".to_owned())].into_iter().collect();
        assert_eq!(binding_of(&half, "http://127.0.0.1:4100/api/board"), None);
        let empty: BTreeMap<String, String> =
            [(PROFILE_LABEL.to_owned(), String::new()), (CHANNEL_LABEL.to_owned(), "x".to_owned())].into_iter().collect();
        assert_eq!(binding_of(&empty, "http://127.0.0.1:4100/api/board"), None);
        assert_eq!(binding_of(&BTreeMap::new(), "http://127.0.0.1:4100/api/board"), None);
    }
}
