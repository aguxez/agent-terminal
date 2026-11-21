//! The terminal runtime the host serves: the Herdr TUI server or herdr-core.
//!
//! The host talks to its runtime only through `Runtime`. The data it reads
//! (`Snapshot`, `PaneInfo`, `AgentInfo`) keeps herdr's shape, because the
//! fleet mapping was built on it; herdr-core's terminals are mapped into the
//! same shape (`hc::snapshot_of`).

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{bail, Result};
use at_harness::PaneView;

use crate::adapters;
use crate::hc::{self, Derived};
use crate::herdr::{self, EventStream};
pub use crate::herdr::{code_of, AgentInfo, PaneInfo, Snapshot, WorkspaceInfo, AGENT_NAME_TAKEN, AGENT_PANE_BUSY};

#[derive(Debug, Clone)]
pub enum Runtime {
    Tui(herdr::Client),
    Core(Core),
}

/// herdr-core plus what the host decided about agents that report no status.
#[derive(Debug, Clone)]
pub struct Core {
    client: hc::Client,
    derived: Arc<Mutex<BTreeMap<String, Derived>>>,
}

impl Core {
    pub fn new(client: hc::Client) -> Self {
        Self { client, derived: Arc::new(Mutex::new(BTreeMap::new())) }
    }

    /// Read the screen of every agent that reports no status and let its
    /// adapter say what it shows: a question, the working bar, or neither.
    async fn derive(&self, terminals: &[hc::Terminal]) -> BTreeMap<String, Derived> {
        let scope = self.client.socket().display().to_string();
        let mut words = Vec::new();
        for terminal in terminals.iter().filter(|terminal| terminal.status.is_none() && terminal.state != "finished") {
            let Some(adapter) = hc::agent_of(terminal).and_then(|agent| adapters::by_agent(&agent)) else {
                continue;
            };
            let Ok(screen) = self.client.screen(&terminal.address).await else {
                continue;
            };
            let cwd = terminal.foreground.as_ref().map_or(terminal.cwd.as_str(), |foreground| foreground.cwd.as_str());
            let view = PaneView {
                herdr_session: &scope,
                pane_id: &terminal.address,
                cwd,
                agent_name: terminal.name.as_deref(),
                session: None,
                title: &terminal.title,
                screen: &screen,
            };
            let seen = if adapter.question(&view, 0).is_some() {
                Some("blocked")
            } else if adapter.working(&view).is_some() {
                Some("working")
            } else {
                None
            };
            words.push((terminal.address.clone(), seen));
        }
        let now = now_ms();
        let Ok(mut derived) = self.derived.lock() else {
            return BTreeMap::new();
        };
        derived.retain(|address, _| words.iter().any(|(seen, _)| seen == address));
        for (address, seen) in words {
            let next = advance(derived.get(&address).copied(), seen, now);
            derived.insert(address, next);
        }
        derived.clone()
    }

    async fn snapshot(&self) -> Result<Snapshot> {
        let terminals = self.client.list().await?;
        let derived = self.derive(&terminals).await;
        Ok(hc::snapshot_of(&terminals, &derived))
    }

    async fn pane(&self, pane: &str) -> Result<PaneInfo> {
        let snapshot = self.snapshot().await?;
        match snapshot.panes.into_iter().find(|candidate| candidate.pane_id == pane) {
            Some(found) => Ok(found),
            None => bail!("no terminal {pane}"),
        }
    }

    async fn agent(&self, pane: &str) -> Result<Option<AgentInfo>> {
        Ok(self.snapshot().await?.agents.into_iter().find(|agent| agent.pane_id == pane))
    }

    async fn terminals_in(&self, workspace: &str) -> Result<Vec<String>> {
        Ok(self
            .client
            .list()
            .await?
            .into_iter()
            .filter(|terminal| hc::workspace_of(terminal) == workspace)
            .map(|terminal| terminal.address)
            .collect())
    }
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| u64::try_from(since.as_millis()).unwrap_or(u64::MAX))
}

/// What the host reports for a pane whose program says nothing itself, one
/// screen read at a time. A screen that stopped working without a question is
/// a finished turn: herdr reports `done` there and keeps it until the agent
/// works again, so `idle` (the app's resting) belongs to an agent that has not
/// run a turn yet.
fn advance(previous: Option<Derived>, seen: Option<&'static str>, now: u64) -> Derived {
    let word = match seen {
        Some("blocked") => "blocked",
        Some("working") => "working",
        _ => match previous {
            Some(last) if last.word == "working" || last.word == "done" => "done",
            _ => "idle",
        },
    };
    match previous {
        Some(last) if last.word == word => last,
        Some(last) => Derived { word, since_ms: now, turn: last.turn + u64::from(last.word == "working") },
        None => Derived { word, since_ms: now, turn: 0 },
    }
}

impl Runtime {
    /// What an adapter is told the pane lives in: the herdr session, or the
    /// core's socket (agents in core carry it as `HC_TERMINAL_SOCKET`).
    pub fn scope(&self, session: &str) -> String {
        match self {
            Runtime::Tui(_) => session.to_owned(),
            Runtime::Core(core) => core.client.socket().display().to_string(),
        }
    }

    /// Whether any status comes from the host's own screen reads, which no
    /// runtime event announces.
    pub fn derives(&self) -> bool {
        match self {
            Runtime::Tui(_) => false,
            Runtime::Core(core) => core.derived.lock().is_ok_and(|derived| !derived.is_empty()),
        }
    }

    pub async fn snapshot(&self) -> Result<Snapshot> {
        match self {
            Runtime::Tui(client) => client.snapshot().await,
            Runtime::Core(core) => core.snapshot().await,
        }
    }

    pub async fn pane(&self, pane: &str) -> Result<PaneInfo> {
        match self {
            Runtime::Tui(client) => client.pane(pane).await,
            Runtime::Core(core) => core.pane(pane).await,
        }
    }

    pub async fn agent(&self, pane: &str) -> Result<Option<AgentInfo>> {
        match self {
            Runtime::Tui(client) => client.agent(pane).await,
            Runtime::Core(core) => core.agent(pane).await,
        }
    }

    /// The visible screen as plain text.
    pub async fn screen(&self, pane: &str) -> Result<String> {
        match self {
            Runtime::Tui(client) => client.pane_text(pane).await,
            Runtime::Core(core) => core.client.screen(pane).await,
        }
    }

    /// Bytes as they are, never wrapped in a bracketed paste.
    pub async fn type_raw(&self, pane: &str, text: &str) -> Result<()> {
        match self {
            Runtime::Tui(client) => client.send_text(pane, text).await,
            Runtime::Core(core) => core.client.type_raw(pane, text.as_bytes()).await,
        }
    }

    /// Text the program takes as input. herdr pastes it when the program asked
    /// for paste mode; core types it as given (callers wrap pastes themselves).
    pub async fn type_input(&self, pane: &str, text: &str) -> Result<()> {
        match self {
            Runtime::Tui(client) => client.send_input(pane, text).await,
            Runtime::Core(core) => core.client.type_raw(pane, text.as_bytes()).await,
        }
    }

    /// Named keys (`enter`, `esc`, `up`, ...).
    pub async fn press(&self, pane: &str, keys: &[String]) -> Result<()> {
        match self {
            Runtime::Tui(client) => client.send_keys(pane, keys).await,
            Runtime::Core(core) => core.client.keys(pane, keys).await,
        }
    }

    /// A prompt typed into the agent's composer and submitted.
    pub async fn prompt(&self, pane: &str, text: &str) -> Result<()> {
        match self {
            Runtime::Tui(client) => client.prompt_agent(pane, text).await,
            Runtime::Core(core) => core.client.send(pane, text).await,
        }
    }

    /// A new tab with a shell in `cwd`; returns the tab and its pane. In core
    /// a tab is a terminal running the login shell, labelled with its workspace.
    pub async fn create_tab(&self, workspace: &str, cwd: Option<&str>, label: &str) -> Result<(String, String)> {
        match self {
            Runtime::Tui(client) => client.create_tab(workspace, cwd, label).await,
            Runtime::Core(core) => {
                let made = core.client.run(None, cwd, &[(hc::WORKSPACE_LABEL, workspace)]).await?;
                Ok((made.address.clone(), made.address))
            }
        }
    }

    /// Start `kind` in the shell of `pane` under `name`. In core the launcher
    /// line is typed into that shell, so the person's shell functions apply.
    pub async fn start_agent(&self, name: &str, kind: &str, pane: &str, args: &[String]) -> Result<()> {
        match self {
            Runtime::Tui(client) => client.start_agent(name, kind, pane, args).await,
            Runtime::Core(core) => {
                core.client.label(pane, &[(hc::AGENT_LABEL, kind), ("name", name)]).await?;
                let line: Vec<String> = std::iter::once(kind.to_owned()).chain(args.iter().map(|arg| shell_word(arg))).collect();
                core.client.send(pane, &line.join(" ")).await
            }
        }
    }

    pub async fn create_workspace(&self, cwd: &str, label: Option<&str>) -> Result<String> {
        match self {
            Runtime::Tui(client) => client.create_workspace(cwd, label).await,
            Runtime::Core(core) => {
                core.client.run(None, Some(cwd), &[(hc::WORKSPACE_LABEL, cwd)]).await?;
                Ok(cwd.to_owned())
            }
        }
    }

    /// A worktree on `branch` as a new workspace; returns it and its first pane.
    pub async fn create_worktree(&self, workspace: &str, branch: &str, base: Option<&str>) -> Result<(String, String)> {
        match self {
            Runtime::Tui(client) => client.create_worktree(workspace, branch, base).await,
            Runtime::Core(_) => bail!("this host runs on herdr-core, which has no worktrees yet"),
        }
    }

    pub async fn close_workspace(&self, workspace: &str) -> Result<()> {
        match self {
            Runtime::Tui(client) => client.close_workspace(workspace).await,
            Runtime::Core(core) => {
                for terminal in core.terminals_in(workspace).await? {
                    core.client.kill(&terminal).await?;
                }
                Ok(())
            }
        }
    }

    pub async fn close_tab(&self, tab: &str) -> Result<()> {
        match self {
            Runtime::Tui(client) => client.close_tab(tab).await,
            Runtime::Core(core) => core.client.kill(tab).await,
        }
    }

    /// Ends the pane's program; a tab or workspace it leaves empty closes too.
    pub async fn close_pane(&self, pane: &str) -> Result<()> {
        match self {
            Runtime::Tui(client) => client.close_pane(pane).await,
            Runtime::Core(core) => core.client.kill(pane).await,
        }
    }

    /// Changes worth a fresh snapshot, including status changes of `panes`.
    pub async fn subscribe(&self, panes: &[String]) -> Result<Events> {
        match self {
            Runtime::Tui(client) => Ok(Events::Tui(client.subscribe(herdr::subscription_set(panes)).await?)),
            Runtime::Core(core) => Ok(Events::Core(core.client.subscribe().await?)),
        }
    }
}

/// One argument for a POSIX shell line, quoted only when it has to be.
fn shell_word(arg: &str) -> String {
    let plain = !arg.is_empty() && arg.chars().all(|c| c.is_ascii_alphanumeric() || "-_./=:@%+,".contains(c));
    if plain {
        arg.to_owned()
    } else {
        format!("'{}'", arg.replace('\'', r"'\''"))
    }
}

/// A live change feed; each item only says that something changed.
pub enum Events {
    Tui(EventStream),
    Core(hc::EventStream),
}

impl Events {
    /// Waits for the next change. Errors when the runtime hangs up.
    pub async fn next(&mut self) -> Result<()> {
        match self {
            Events::Tui(stream) => stream.next().await.map(drop),
            Events::Core(stream) => loop {
                // A heartbeat every 15 s says nothing changed.
                if stream.next().await? != "heartbeat" {
                    return Ok(());
                }
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_core_with_derived_agents_needs_polling() {
        assert!(!Runtime::Tui(herdr::Client::new("/nowhere".into())).derives());
        let core = Core::new(hc::Client::new("/nowhere".into()));
        let runtime = Runtime::Core(core.clone());
        assert!(!runtime.derives(), "nothing derived yet");
        if let Ok(mut derived) = core.derived.lock() {
            derived.insert("t1".into(), Derived { word: "idle", since_ms: 1, turn: 0 });
        }
        assert!(runtime.derives());
    }

    #[test]
    fn a_derived_agent_that_stops_working_has_finished() {
        let now = 1_000;
        let resting = advance(None, None, now);
        assert_eq!((resting.word, resting.turn), ("idle", 0), "an agent that has not run a turn is resting");

        let working = advance(Some(resting), Some("working"), now + 1);
        assert_eq!((working.word, working.turn), ("working", 0));

        let finished = advance(Some(working), None, now + 2);
        assert_eq!((finished.word, finished.turn), ("done", 1), "the turn ended, which herdr reports as done");
        assert_eq!(finished.since_ms, now + 2, "a finished turn is a new episode");

        assert_eq!(advance(Some(finished), None, now + 3), finished, "done holds until the agent works again");
        assert_eq!(advance(Some(finished), Some("working"), now + 4).word, "working");
    }

    #[test]
    fn a_question_outranks_a_finished_turn() {
        let working = advance(None, Some("working"), 1);
        let finished = advance(Some(working), None, 2);
        assert_eq!(advance(Some(finished), Some("blocked"), 3).word, "blocked");
    }

    #[test]
    fn launcher_arguments_are_quoted_only_when_needed() {
        assert_eq!(shell_word("--tui"), "--tui");
        assert_eq!(shell_word("a b"), "'a b'");
        assert_eq!(shell_word("it's"), r"'it'\''s'");
        assert_eq!(shell_word(""), "''");
    }
}
