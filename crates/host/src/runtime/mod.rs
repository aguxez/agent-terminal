//! The terminal runtime the host serves: the Herdr TUI server or herdr-core.
//!
//! The host talks to its runtime only through `Runtime`, and reads only the
//! host's own data (`RuntimeFleet`, `RuntimePane`, `RuntimeAgent`). Each
//! runtime maps its wire shapes into these, so no herdr type reaches the fleet
//! mapping or the gateway. `tui` owns what the Herdr TUI server needs, `core`
//! what herdr-core needs, and this module the shape they share.

use std::collections::BTreeMap;
use std::future::Future;
use std::pin::Pin;

use anyhow::Result;

use crate::board::Binding;

pub mod core;
#[cfg(test)]
pub(crate) mod fake;
pub mod mirror;
pub mod tui;

/// What a runtime says an agent is doing, in the host's own words.
///
/// `unknown`, a status the runtime cannot classify, reads as `idle`: the
/// gateway has no such state, and an agent that is present but unclassifiable
/// is not working.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    Working,
    Blocked,
    Done,
    Idle,
}

impl Status {
    /// herdr's status words, which `agent_status` carries as strings.
    pub fn of_word(word: &str) -> Self {
        match word {
            "working" => Status::Working,
            "blocked" => Status::Blocked,
            "done" => Status::Done,
            _ => Status::Idle,
        }
    }
}

/// The state change an answer has to name, so an answer to an older one is
/// refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct Episode(pub u64);

/// The refusal codes the host acts on, kept as data instead of a string.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Refusal {
    /// A name another agent took.
    AgentNameTaken,
    /// A fresh tab's shell that is not at its prompt yet.
    AgentPaneBusy,
    AgentNotFound,
    /// A code this host does not act on.
    Other(String),
}

impl Refusal {
    pub fn of_code(code: &str) -> Self {
        match code {
            "agent_name_taken" => Refusal::AgentNameTaken,
            "agent_pane_busy" => Refusal::AgentPaneBusy,
            "agent_not_found" => Refusal::AgentNotFound,
            other => Refusal::Other(other.to_owned()),
        }
    }
}

impl std::fmt::Display for Refusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Refusal::AgentNameTaken => f.write_str("agent_name_taken"),
            Refusal::AgentPaneBusy => f.write_str("agent_pane_busy"),
            Refusal::AgentNotFound => f.write_str("agent_not_found"),
            Refusal::Other(code) => f.write_str(code),
        }
    }
}

/// A refusal a runtime sent, with the sentence that runtime's own errors use.
#[derive(Debug, Clone)]
pub struct Refused {
    pub code: Refusal,
    text: String,
}

impl Refused {
    pub fn new(code: Refusal, text: String) -> Self {
        Self { code, text }
    }
}

impl std::fmt::Display for Refused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.text)
    }
}

impl std::error::Error for Refused {}

/// The code of a runtime's own refusal, when the error is one.
pub fn code_of(error: &anyhow::Error) -> Option<&Refusal> {
    error.downcast_ref::<Refused>().map(|refused| &refused.code)
}

/// Everything one read of a session's runtime says, in the host's own shape.
#[derive(Debug, Clone, Default)]
pub struct RuntimeFleet {
    pub workspaces: Vec<RuntimeWorkspace>,
    pub tabs: Vec<RuntimeTab>,
    pub panes: Vec<RuntimePane>,
    pub layouts: Vec<RuntimeLayout>,
    pub agents: Vec<RuntimeAgent>,
}

#[derive(Debug, Clone)]
pub struct RuntimeWorkspace {
    pub id: String,
    pub label: String,
    pub worktree: Option<RuntimeWorktree>,
}

/// The git checkout a workspace is: what the fleet shows and where a new tab starts.
#[derive(Debug, Clone)]
pub struct RuntimeWorktree {
    pub repo_key: String,
    pub checkout_path: String,
    pub linked: bool,
}

#[derive(Debug, Clone)]
pub struct RuntimeTab {
    pub id: String,
    pub workspace_id: String,
}

#[derive(Debug, Clone)]
pub struct RuntimePane {
    pub id: String,
    pub workspace_id: String,
    pub tab_id: String,
    /// The terminal that started this one, when the runtime records it: a
    /// worker carries its lead here. The TUI has no such relation.
    pub parent: Option<String>,
    pub cwd: Option<String>,
    pub foreground_cwd: Option<String>,
    pub label: Option<String>,
    /// The title with the agent's status glyph already cut off, when the
    /// runtime reports one.
    pub title: Option<String>,
    pub raw_title: Option<String>,
    pub display_agent: Option<String>,
    pub scroll: Option<Scroll>,
    /// The free-form labels the runtime carries for this pane; a board binding
    /// is one of them (`board=<profile>`, `channel=<path>`).
    pub labels: BTreeMap<String, String>,
}

/// The pane's scroll position, as the mirror applies it to a client's scrollback.
#[derive(Debug, Clone, Default)]
pub struct Scroll {
    pub offset_from_bottom: u64,
    pub max_offset_from_bottom: u64,
    pub viewport_rows: Option<u32>,
}

#[derive(Debug, Clone, Default)]
pub struct RuntimeLayout {
    pub panes: Vec<RuntimeLayoutPane>,
}

/// A pane's grid size, which the phone draws it at.
#[derive(Debug, Clone)]
pub struct RuntimeLayoutPane {
    pub pane_id: String,
    pub cols: u64,
    pub rows: u64,
}

#[derive(Debug, Clone)]
pub struct RuntimeAgent {
    pub pane_id: String,
    pub kind: Option<String>,
    pub name: Option<String>,
    pub status: Status,
    pub completion_seq: Option<u64>,
    pub episode: Episode,
    pub interactive_ready: bool,
    /// The harness's own session, when the runtime's integration reports it.
    pub session: Option<String>,
}

/// A future returned by [`Runtime`]; the trait is used as `Arc<dyn Runtime>`,
/// and `async fn` in a trait is not dyn-compatible.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// The terminal runtime the host serves. Everything the host does to a
/// terminal goes through this trait, so `serve` never names the runtime it
/// has and a third one can be added without touching it.
pub trait Runtime: Send + Sync {
    /// What an adapter is told the pane lives in: the herdr session, or the
    /// core's socket (agents in core carry it as `HC_TERMINAL_SOCKET`).
    fn scope(&self, session: &str) -> String;

    /// Whether any status comes from the host's own screen reads, which no
    /// runtime event announces.
    fn derives(&self) -> bool;

    /// Whether other sessions of the same runtime can be served by name.
    fn named_sessions(&self) -> bool;

    /// Whether the phone may size the pane itself.
    fn phone_sizing(&self, session: &str) -> bool;

    /// What a `mirror` child needs on top of `--session` to reach this pane.
    fn mirror_args(&self, session: &str) -> Vec<String>;

    fn snapshot<'a>(&'a self) -> BoxFuture<'a, Result<RuntimeFleet>>;

    fn pane<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<RuntimePane>>;

    fn agent<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<Option<RuntimeAgent>>>;

    /// The visible screen as plain text.
    fn screen<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<String>>;

    /// Bytes as they are, never wrapped in a bracketed paste.
    fn type_raw<'a>(&'a self, pane: &'a str, text: &'a str) -> BoxFuture<'a, Result<()>>;

    /// Text the program takes as input.
    fn type_input<'a>(&'a self, pane: &'a str, text: &'a str) -> BoxFuture<'a, Result<()>>;

    /// Named keys (`enter`, `esc`, `up`, ...).
    fn press<'a>(&'a self, pane: &'a str, keys: &'a [String]) -> BoxFuture<'a, Result<()>>;

    /// A prompt typed into the agent's composer and submitted.
    fn prompt<'a>(&'a self, pane: &'a str, text: &'a str) -> BoxFuture<'a, Result<()>>;

    /// Add or change the runtime's free-form labels on a pane. Only a runtime
    /// whose terminals carry labels supports this.
    fn label<'a>(&'a self, pane: &'a str, labels: &'a [(&'a str, &'a str)]) -> BoxFuture<'a, Result<()>>;

    /// A new tab with a shell in `cwd`, under `parent` when the runtime records
    /// a child terminal; returns the tab and its pane.
    fn create_tab<'a>(
        &'a self,
        workspace: &'a str,
        cwd: Option<&'a str>,
        label: &'a str,
        parent: Option<&'a str>,
    ) -> BoxFuture<'a, Result<(String, String)>>;

    /// A new tab running `argv` (a `redil agent` driver) in `cwd`, labelled
    /// with `labels` and its workspace, under `parent` when the runtime records
    /// a child terminal; returns the tab and its pane.
    fn open_driver<'a>(
        &'a self,
        workspace: &'a str,
        cwd: &'a str,
        argv: &'a [String],
        parent: Option<&'a str>,
        labels: &'a [(&'a str, &'a str)],
    ) -> BoxFuture<'a, Result<(String, String)>>;

    /// Start `kind` in the shell of `pane` under `name`, bound to `binding`
    /// when the runtime can carry one (a label, and the command's environment).
    /// `env` is a goal's access preset, which only a runtime that types the
    /// line itself can carry: one that cannot refuses rather than start the
    /// agent without the guard.
    fn start_agent<'a>(
        &'a self,
        name: &'a str,
        kind: &'a str,
        pane: &'a str,
        args: &'a [String],
        binding: Option<&'a Binding>,
        env: &'a [(String, String)],
    ) -> BoxFuture<'a, Result<()>>;

    fn create_workspace<'a>(&'a self, cwd: &'a str, label: Option<&'a str>) -> BoxFuture<'a, Result<String>>;

    /// A worktree on `branch` as a new workspace; returns it and its first pane.
    fn create_worktree<'a>(&'a self, workspace: &'a str, branch: &'a str, base: Option<&'a str>) -> BoxFuture<'a, Result<(String, String)>>;

    fn close_workspace<'a>(&'a self, workspace: &'a str) -> BoxFuture<'a, Result<()>>;

    fn close_tab<'a>(&'a self, tab: &'a str) -> BoxFuture<'a, Result<()>>;

    /// Ends the pane's program; a tab or workspace it leaves empty closes too.
    fn close_pane<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<()>>;

    /// Changes worth a fresh snapshot, including status changes of `panes`.
    fn subscribe<'a>(&'a self, panes: &'a [String]) -> BoxFuture<'a, Result<Box<dyn Events + Send>>>;
}

/// A live change feed; each item only says that something changed.
pub trait Events: Send {
    /// Waits for the next change. Errors when the runtime hangs up.
    fn next<'a>(&'a mut self) -> BoxFuture<'a, Result<()>>;
}

/// One argument for a POSIX shell line, quoted only when it has to be.
pub(crate) fn shell_word(arg: &str) -> String {
    let plain = !arg.is_empty() && arg.chars().all(|c| c.is_ascii_alphanumeric() || "-_./=:@%+,".contains(c));
    if plain {
        arg.to_owned()
    } else {
        format!("'{}'", arg.replace('\'', r"'\''"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn launcher_arguments_are_quoted_only_when_needed() {
        assert_eq!(shell_word("--tui"), "--tui");
        assert_eq!(shell_word("a b"), "'a b'");
        assert_eq!(shell_word("it's"), r"'it'\''s'");
        assert_eq!(shell_word(""), "''");
    }
}
