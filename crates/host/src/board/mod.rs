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

pub mod as_profile;
pub mod channel;
pub mod channels;
pub mod client;
pub mod cursor;
pub mod direct;
pub mod doorbell;
pub mod drivers;
pub mod ended;
pub mod glue;
pub mod goals;
pub mod hardline;
pub mod leases;
pub mod links;
pub mod log;
pub mod notes;
pub mod receipt;
pub mod terms;
pub mod took;
#[cfg(test)]
pub mod served;
pub mod standing;
pub mod stuck;
pub mod summary;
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

/// The terminal label that marks a `redil agent` driver, carrying the unix
/// socket the host reaches it on. What a driver prints is a transcript, not a
/// harness TUI, so its screen is never read through an adapter.
pub const DRIVER_LABEL: &str = "driver";

/// Whether a terminal's labels mark it as a driver.
pub fn is_driver(labels: &BTreeMap<String, String>) -> bool {
    labels.get(DRIVER_LABEL).is_some_and(|socket| !socket.trim().is_empty())
}

/// When the host started a worker, in unix seconds: kept on its terminal so
/// the channel's `started` line outlives a host restart.
pub const STARTED_LABEL: &str = "started";

/// The task a worker was started for, kept on its terminal: when someone else
/// finishes that task (a lead that completes or cancels it) the worker still
/// counts as finished.
pub const TASK_LABEL: &str = "task";

/// Tell agents how to use the board when their tools cannot read the terminal's
/// environment. Hermes also needs the terminal's working folder.
#[cfg(test)]
pub fn introduction(profile: &str, url: &str, folder: Option<&str>) -> String {
    introduction_with_skill(profile, url, folder, None)
}

/// Like [`introduction`], replacing repeated board instructions with a reference
/// to `skill` when that skill is installed for the agent's harness.
pub fn introduction_with_skill(profile: &str, url: &str, folder: Option<&str>, skill: Option<&str>) -> String {
    if let Some(skill) = skill {
        let mut prompt = format!("Follow the {skill} skill. Profile: {profile}.");
        if let Some(folder) = folder {
            prompt.push_str(&format!(" Folder: {folder}."));
        }
        prompt.push_str(&format!(" Board: {url}."));
        return prompt;
    }
    let mut prompt = format!("You are board profile {profile}.");
    if let Some(folder) = folder {
        prompt.push_str(&format!(" Work in {folder}."));
    }
    prompt.push_str(&format!(" Pass --url {url} --as {profile} to every vb command."));
    prompt
}

/// How a lead reaches this host to hand work to its driver workers: the
/// host's own binary and lead socket. A lead's shell may find another
/// `redil` on its PATH, one that predates `a2a` or reaches another socket.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LeadCli {
    pub exe: std::path::PathBuf,
    pub socket: Option<std::path::PathBuf>,
}

impl LeadCli {
    /// `<exe> a2a --socket <socket>`, as a shell reads it.
    fn a2a(&self) -> String {
        let mut words = format!("{} a2a", shell_word(&self.exe.to_string_lossy()));
        if let Some(socket) = &self.socket {
            words.push_str(" --socket ");
            words.push_str(&shell_word(&socket.to_string_lossy()));
        }
        words
    }

    /// What a lead is told on top of its introduction when its workers are
    /// drivers: it hands them work through `redil a2a`, not the board's ring.
    pub fn hand_work(&self) -> String {
        let a2a = self.a2a();
        format!(
            "Delegate implementation tasks to your workers with `{a2a} send new \"<what to do>\" --wait 540` \
             instead of doing them yourself or using your own subagents; it returns the worker's reply, or a task id for `{a2a} wait <id>`. \
             Find related goals in this channel with `{a2a} goals` and link with `{a2a} link <goal-id>` so linked leads coordinate."
        )
    }
}

/// `word` as one shell word: as it is when nothing in it is special.
fn shell_word(word: &str) -> String {
    let plain = !word.is_empty() && word.chars().all(|c| c.is_ascii_alphanumeric() || "/._-+=:,@%".contains(c));
    if plain {
        word.to_owned()
    } else {
        format!("'{}'", word.replace('\'', "'\\''"))
    }
}

/// Compact summary of the worker role configured for a goal, e.g.
/// `claude (sonnet, effort medium)` or `codex`.
fn worker_summary(role: &crate::agents::Role) -> String {
    let mut details = Vec::new();
    if let Some(model) = &role.model {
        details.push(model.to_string());
    }
    if let Some(effort) = &role.effort {
        details.push(format!("effort {effort}"));
    }
    if details.is_empty() {
        role.harness.clone()
    } else {
        format!("{} ({})", role.harness, details.join(", "))
    }
}

/// A lead's introduction: [`introduction`], and with driver workers how to
/// hand them work.
#[cfg(test)]
pub fn lead_introduction(profile: &str, url: &str, folder: Option<&str>, drivers: Option<&LeadCli>) -> String {
    lead_introduction_with_skill(profile, url, folder, drivers, None, None)
}

/// Like [`lead_introduction`], replacing repeated lead and `a2a` instructions
/// with `skill` when installed for the lead's harness while still passing the
/// dynamic profile, folder, board URL, configured workers, and `a2a` command.
pub fn lead_introduction_with_skill(
    profile: &str,
    url: &str,
    folder: Option<&str>,
    drivers: Option<&LeadCli>,
    workers: Option<&crate::agents::Role>,
    skill: Option<&str>,
) -> String {
    let mut prompt = introduction_with_skill(profile, url, folder, skill);
    if let Some(role) = workers {
        let summary = worker_summary(role);
        if skill.is_some() {
            prompt.push_str(&format!(" Workers: {summary}."));
        } else {
            prompt.push_str(&format!(" Configured workers: {summary}."));
        }
    }
    if let Some(cli) = drivers {
        if skill.is_some() {
            prompt.push_str(&format!(" A2A: `{}`.", cli.a2a()));
        } else {
            prompt.push(' ');
            prompt.push_str(&cli.hand_work());
        }
    }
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
            [(PROFILE_LABEL.to_owned(), "codex-2".to_owned()), (CHANNEL_LABEL.to_owned(), "redil".to_owned())]
                .into_iter()
                .collect();
        assert_eq!(
            binding_of(&labels, "http://127.0.0.1:4100/api/board"),
            Some(Binding {
                url: "http://127.0.0.1:4100/api/board".into(),
                profile: "codex-2".into(),
                channel: "redil".into(),
            })
        );
    }

    #[test]
    fn a_lead_with_driver_workers_is_told_this_hosts_binary_and_socket() {
        let url = "http://127.0.0.1:4100/api/board";
        assert_eq!(lead_introduction("hermes-2", url, Some("/src/a"), None), introduction("hermes-2", url, Some("/src/a")));
        let cli = LeadCli { exe: "/opt/redil/bin/redil".into(), socket: Some("/run/user/1000/redil/a2a.sock".into()) };
        assert_eq!(
            lead_introduction("hermes-2", url, Some("/src/a"), Some(&cli)),
            "You are board profile hermes-2. Work in /src/a. Pass --url http://127.0.0.1:4100/api/board --as hermes-2 to every vb command. \
             Delegate implementation tasks to your workers with `/opt/redil/bin/redil a2a --socket /run/user/1000/redil/a2a.sock send new \"<what to do>\" --wait 540` \
             instead of doing them yourself or using your own subagents; it returns the worker's reply, or a task id for `/opt/redil/bin/redil a2a --socket /run/user/1000/redil/a2a.sock wait <id>`. \
             Find related goals in this channel with `/opt/redil/bin/redil a2a --socket /run/user/1000/redil/a2a.sock goals` and link with `/opt/redil/bin/redil a2a --socket /run/user/1000/redil/a2a.sock link <goal-id>` so linked leads coordinate."
        );
        let spaced = LeadCli { exe: "/home/o'neil/my bin/redil".into(), socket: None };
        assert_eq!(spaced.a2a(), "'/home/o'\\''neil/my bin/redil' a2a");
    }

    #[test]
    fn installed_skills_replace_inline_board_and_a2a_instructions() {
        let url = "http://127.0.0.1:4100/api/board";
        let cli = LeadCli { exe: "/opt/redil/bin/redil".into(), socket: Some("/run/user/1000/redil/a2a.sock".into()) };
        let claude = crate::agents::Role {
            harness: "claude".into(),
            model: Some(at_harness::models::Model { provider: None, id: "sonnet".into() }),
            effort: Some("medium".into()),
        };
        assert_eq!(
            introduction_with_skill("codex-2", url, Some("/src/a"), Some("$redil-worker")),
            "Follow the $redil-worker skill. Profile: codex-2. Folder: /src/a. Board: http://127.0.0.1:4100/api/board."
        );
        assert_eq!(
            lead_introduction_with_skill("hermes-2", url, Some("/src/a"), Some(&cli), None, Some("redil-lead")),
            "Follow the redil-lead skill. Profile: hermes-2. Folder: /src/a. Board: http://127.0.0.1:4100/api/board. \
             A2A: `/opt/redil/bin/redil a2a --socket /run/user/1000/redil/a2a.sock`."
        );
        assert_eq!(
            lead_introduction_with_skill("agy-2", url, Some("/src/a"), Some(&cli), Some(&claude), Some("redil-lead")),
            "Follow the redil-lead skill. Profile: agy-2. Folder: /src/a. Board: http://127.0.0.1:4100/api/board. \
             Workers: claude (sonnet, effort medium). \
             A2A: `/opt/redil/bin/redil a2a --socket /run/user/1000/redil/a2a.sock`."
        );
        assert_eq!(
            lead_introduction_with_skill("agy-2", url, Some("/src/a"), None, Some(&claude), None),
            "You are board profile agy-2. Work in /src/a. Pass --url http://127.0.0.1:4100/api/board --as agy-2 to every vb command. \
             Configured workers: claude (sonnet, effort medium)."
        );
    }

    #[test]
    fn worker_summary_formats_harness_model_provider_and_effort() {
        assert_eq!(
            worker_summary(&crate::agents::Role { harness: "codex".into(), model: None, effort: None }),
            "codex"
        );
        assert_eq!(
            worker_summary(&crate::agents::Role { harness: "codex".into(), model: None, effort: Some("high".into()) }),
            "codex (effort high)"
        );
        assert_eq!(
            worker_summary(&crate::agents::Role {
                harness: "hermes".into(),
                model: Some(at_harness::models::Model { provider: Some("anthropic".into()), id: "claude-sonnet-5-5".into() }),
                effort: Some("medium".into()),
            }),
            "hermes (anthropic · claude-sonnet-5-5, effort medium)"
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
