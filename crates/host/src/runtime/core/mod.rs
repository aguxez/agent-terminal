//! herdr-core as a runtime: its client, the status the host derives from
//! screens for agents that report none, and the core half of the mirror.

pub mod hc;
pub mod mirror;

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{bail, Result};
use at_harness::PaneView;

use crate::adapters;
use crate::board::Binding;
use crate::runtime::core::hc::Derived;
use crate::runtime::{BoxFuture, Events, Runtime, RuntimeAgent, RuntimeFleet, RuntimePane, Status};

/// herdr-core plus what the host decided about agents that report no status.
#[derive(Debug, Clone)]
pub struct CoreRuntime {
    client: hc::Client,
    derived: Arc<Mutex<BTreeMap<String, Derived>>>,
    hermes_home: Option<hc::HermesHome>,
}

impl CoreRuntime {
    pub fn new(client: hc::Client) -> Self {
        Self { client, derived: Arc::new(Mutex::new(BTreeMap::new())), hermes_home: None }
    }

    /// Start every Hermes agent on this home and gateway lock directory.
    pub fn with_hermes_home(mut self, hermes_home: Option<hc::HermesHome>) -> Self {
        self.hermes_home = hermes_home;
        self
    }

    /// Read the screen of every agent that reports no status and let its
    /// adapter say what it shows: a question, the working bar, or neither.
    async fn derive(&self, terminals: &[hc::Terminal]) -> BTreeMap<String, Derived> {
        let scope = self.client.socket().display().to_string();
        let mut words = Vec::new();
        let mut unread = Vec::new();
        for terminal in terminals.iter().filter(|terminal| screen_derived(terminal)) {
            let Some(adapter) = hc::agent_of(terminal).and_then(|agent| adapters::by_agent(&agent)) else {
                continue;
            };
            let Ok(screen) = self.client.screen(&terminal.address).await else {
                unread.push(terminal.address.clone());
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
                Some(Status::Blocked)
            } else if adapter.working(&view).is_some() {
                Some(Status::Working)
            } else {
                None
            };
            words.push((terminal.address.clone(), seen));
        }
        let Ok(mut derived) = self.derived.lock() else {
            return BTreeMap::new();
        };
        *derived = updated(&derived, words, &unread, now_ms());
        derived.clone()
    }

    async fn fleet(&self) -> Result<RuntimeFleet> {
        let terminals = self.client.list().await?;
        let derived = self.derive(&terminals).await;
        Ok(hc::fleet_of(&terminals, &derived))
    }

    async fn pane(&self, pane: &str) -> Result<RuntimePane> {
        let fleet = self.fleet().await?;
        match fleet.panes.into_iter().find(|candidate| candidate.id == pane) {
            Some(found) => Ok(found),
            None => bail!("no terminal {pane}"),
        }
    }

    async fn agent(&self, pane: &str) -> Result<Option<RuntimeAgent>> {
        Ok(self.fleet().await?.agents.into_iter().find(|agent| agent.pane_id == pane))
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

/// Whether the host reads a terminal's status off its screen: a live one that
/// reports none through 7501, unless it is a driver, whose screen is a
/// transcript no adapter reads.
fn screen_derived(terminal: &hc::Terminal) -> bool {
    terminal.status.is_none() && terminal.state != "finished" && !crate::board::is_driver(&terminal.labels)
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| u64::try_from(since.as_millis()).unwrap_or(u64::MAX))
}

/// The derived words after one pass: a screen that was read moves its word on,
/// one whose read failed keeps the last word it had (a failed read says
/// nothing, and dropping the word would report the agent idle), and a
/// terminal not looked at is forgotten.
fn updated(derived: &BTreeMap<String, Derived>, words: Vec<(String, Option<Status>)>, unread: &[String], now: u64) -> BTreeMap<String, Derived> {
    let mut next: BTreeMap<String, Derived> =
        derived.iter().filter(|(address, _)| unread.contains(address)).map(|(address, last)| (address.clone(), *last)).collect();
    for (address, seen) in words {
        let moved = advance(derived.get(&address).copied(), seen, now);
        next.insert(address, moved);
    }
    next
}

/// What the host reports for a pane whose program says nothing itself, one
/// screen read at a time. A screen that stopped working without a question is
/// a finished turn: herdr reports `done` there and keeps it until the agent
/// works again, so `idle` (the app's resting) belongs to an agent that has not
/// run a turn yet.
fn advance(previous: Option<Derived>, seen: Option<Status>, now: u64) -> Derived {
    let word = match seen {
        Some(Status::Blocked) => Status::Blocked,
        Some(Status::Working) => Status::Working,
        _ => match previous {
            Some(last) if last.word == Status::Working || last.word == Status::Done => Status::Done,
            _ => Status::Idle,
        },
    };
    match previous {
        Some(last) if last.word == word => last,
        Some(last) => Derived { word, since_ms: now, turn: last.turn + u64::from(last.word == Status::Working) },
        None => Derived { word, since_ms: now, turn: 0 },
    }
}

impl Runtime for CoreRuntime {
    fn scope(&self, _session: &str) -> String {
        self.client.socket().display().to_string()
    }

    fn derives(&self) -> bool {
        self.derived.lock().is_ok_and(|derived| !derived.is_empty())
    }

    fn named_sessions(&self) -> bool {
        false
    }

    /// The mirror is the terminal's only viewer, so what the phone asks for is
    /// the size the program gets.
    fn phone_sizing(&self, _session: &str) -> bool {
        true
    }

    fn mirror_args(&self, session: &str) -> Vec<String> {
        vec!["--runtime".to_owned(), "core".to_owned(), "--socket".to_owned(), self.scope(session)]
    }

    fn snapshot<'a>(&'a self) -> BoxFuture<'a, Result<RuntimeFleet>> {
        Box::pin(async move { CoreRuntime::fleet(self).await })
    }

    fn pane<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<RuntimePane>> {
        Box::pin(async move { CoreRuntime::pane(self, pane).await })
    }

    fn agent<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<Option<RuntimeAgent>>> {
        Box::pin(async move { CoreRuntime::agent(self, pane).await })
    }

    fn screen<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<String>> {
        Box::pin(async move { self.client.screen(pane).await })
    }

    fn type_raw<'a>(&'a self, pane: &'a str, text: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { self.client.type_raw(pane, text.as_bytes()).await })
    }

    /// Core types the text as given; callers wrap pastes themselves.
    fn type_input<'a>(&'a self, pane: &'a str, text: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { self.client.type_raw(pane, text.as_bytes()).await })
    }

    fn press<'a>(&'a self, pane: &'a str, keys: &'a [String]) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { self.client.keys(pane, keys).await })
    }

    fn prompt<'a>(&'a self, pane: &'a str, text: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { self.client.send(pane, text).await })
    }

    fn label<'a>(&'a self, pane: &'a str, labels: &'a [(&'a str, &'a str)]) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { self.client.label(pane, labels).await })
    }

    /// In core a tab is a terminal running the login shell, labelled with its
    /// workspace and, for a worker, a child of its lead.
    fn create_tab<'a>(
        &'a self,
        workspace: &'a str,
        cwd: Option<&'a str>,
        _label: &'a str,
        parent: Option<&'a str>,
    ) -> BoxFuture<'a, Result<(String, String)>> {
        Box::pin(async move {
            let made = self.client.run(None, cwd, &[(hc::WORKSPACE_LABEL, workspace)], parent).await?;
            Ok((made.address.clone(), made.address))
        })
    }

    /// In core a driver is a terminal running `argv` itself, labelled with its
    /// workspace on top of what the caller gives it.
    fn open_driver<'a>(
        &'a self,
        workspace: &'a str,
        cwd: &'a str,
        argv: &'a [String],
        parent: Option<&'a str>,
        labels: &'a [(&'a str, &'a str)],
    ) -> BoxFuture<'a, Result<(String, String)>> {
        Box::pin(async move {
            let mut all = labels.to_vec();
            all.push((hc::WORKSPACE_LABEL, workspace));
            let made = self.client.run(Some(argv), Some(cwd), &all, parent).await?;
            Ok((made.address.clone(), made.address))
        })
    }

    /// In core the launcher line is typed into that shell, so the person's
    /// shell functions apply.
    fn start_agent<'a>(
        &'a self,
        name: &'a str,
        kind: &'a str,
        pane: &'a str,
        args: &'a [String],
        binding: Option<&'a Binding>,
        env: &'a [(String, String)],
    ) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            let mut labels = vec![(hc::AGENT_LABEL, kind), (hc::NAME_LABEL, name)];
            if let Some(binding) = binding {
                labels.push((crate::board::PROFILE_LABEL, binding.profile.as_str()));
                labels.push((crate::board::CHANNEL_LABEL, binding.channel.as_str()));
            }
            self.client.label(pane, &labels).await?;
            self.client.send(pane, &hc::agent_line(kind, args, binding, self.hermes_home.as_ref(), env)).await
        })
    }

    fn create_workspace<'a>(&'a self, cwd: &'a str, _label: Option<&'a str>) -> BoxFuture<'a, Result<String>> {
        Box::pin(async move {
            self.client.run(None, Some(cwd), &[(hc::WORKSPACE_LABEL, cwd)], None).await?;
            Ok(cwd.to_owned())
        })
    }

    fn create_worktree<'a>(&'a self, _workspace: &'a str, _branch: &'a str, _base: Option<&'a str>) -> BoxFuture<'a, Result<(String, String)>> {
        Box::pin(async move { bail!("this host runs on herdr-core, which has no worktrees yet") })
    }

    fn close_workspace<'a>(&'a self, workspace: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            for terminal in self.terminals_in(workspace).await? {
                self.client.kill(&terminal).await?;
            }
            Ok(())
        })
    }

    fn close_tab<'a>(&'a self, tab: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { self.client.kill(tab).await })
    }

    fn close_pane<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { self.client.kill(pane).await })
    }

    fn subscribe<'a>(&'a self, _panes: &'a [String]) -> BoxFuture<'a, Result<Box<dyn Events + Send>>> {
        Box::pin(async move {
            let stream = self.client.subscribe().await?;
            Ok(Box::new(stream) as Box<dyn Events + Send>)
        })
    }
}

impl Events for hc::EventStream {
    fn next<'a>(&'a mut self) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            loop {
                // A heartbeat every 15 s says nothing changed.
                if hc::EventStream::next(self).await? != "heartbeat" {
                    return Ok(());
                }
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::tui::TuiRuntime;

    #[test]
    fn only_a_core_with_derived_agents_needs_polling() {
        assert!(!TuiRuntime::at("/nowhere".into()).derives());
        let core = CoreRuntime::new(hc::Client::new("/nowhere".into()));
        assert!(!core.derives(), "nothing derived yet");
        if let Ok(mut derived) = core.derived.lock() {
            derived.insert("t1".into(), Derived { word: Status::Idle, since_ms: 1, turn: 0 });
        }
        assert!(core.derives());
    }

    #[test]
    fn a_derived_agent_that_stops_working_has_finished() {
        let now = 1_000;
        let resting = advance(None, None, now);
        assert_eq!((resting.word, resting.turn), (Status::Idle, 0), "an agent that has not run a turn is resting");

        let working = advance(Some(resting), Some(Status::Working), now + 1);
        assert_eq!((working.word, working.turn), (Status::Working, 0));

        let finished = advance(Some(working), None, now + 2);
        assert_eq!((finished.word, finished.turn), (Status::Done, 1), "the turn ended, which herdr reports as done");
        assert_eq!(finished.since_ms, now + 2, "a finished turn is a new episode");

        assert_eq!(advance(Some(finished), None, now + 3), finished, "done holds until the agent works again");
        assert_eq!(advance(Some(finished), Some(Status::Working), now + 4).word, Status::Working);
    }

    #[test]
    fn a_screen_that_could_not_be_read_keeps_its_last_word() {
        let working = Derived { word: Status::Working, since_ms: 5, turn: 2 };
        let before: BTreeMap<String, Derived> = [("t3".to_owned(), working), ("t4".to_owned(), working), ("t9".to_owned(), working)].into();
        let after = updated(&before, vec![("t4".to_owned(), None)], &["t3".to_owned()], 10);
        assert_eq!(after.get("t3"), Some(&working), "its read failed: still working, not idle");
        assert_eq!(after.get("t4").map(|derived| derived.word), Some(Status::Done), "read, and it stopped");
        assert_eq!(after.get("t9"), None, "gone from the list");
    }

    #[test]
    fn a_driver_terminal_is_not_read_off_the_screen() {
        let terminal = |labels: serde_json::Value| -> hc::Terminal {
            serde_json::from_value(serde_json::json!({ "address": "t1", "cwd": "/w", "state": "live", "argv": ["redil"], "labels": labels }))
                .expect("terminal record")
        };
        let driver = terminal(serde_json::json!({ "agent": "hermes", "driver": "/run/redil/w1.sock" }));
        let tui = terminal(serde_json::json!({ "agent": "hermes" }));
        assert!(!screen_derived(&driver), "a driver prints a transcript, not a TUI an adapter can read");
        assert!(screen_derived(&tui), "a Hermes TUI with no 7501 is still read");
    }

    #[test]
    fn a_question_outranks_a_finished_turn() {
        let working = advance(None, Some(Status::Working), 1);
        let finished = advance(Some(working), None, 2);
        assert_eq!(advance(Some(finished), Some(Status::Blocked), 3).word, Status::Blocked);
    }
}
