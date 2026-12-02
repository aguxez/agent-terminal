//! A runtime a test writes: the fleet it answers with, the calls it saw, and no
//! socket behind either.
//!
//! A serve test whose point is what the host does with a fleet uses this and
//! asserts on calls; a test whose point is a herdr wire exchange keeps driving
//! the fake TUI socket.

use std::collections::BTreeMap;
use std::sync::Mutex;

use anyhow::{bail, Result};

use crate::board::Binding;
use crate::runtime::{
    BoxFuture, Events, Runtime, RuntimeAgent, RuntimeFleet, RuntimeLayout, RuntimePane, RuntimeTab, RuntimeWorkspace,
    RuntimeWorktree,
};

/// One call the host made, in order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Call {
    Snapshot,
    Pane(String),
    Agent(String),
    Screen(String),
    TypeRaw { pane: String, text: String },
    TypeInput { pane: String, text: String },
    Press { pane: String, keys: Vec<String> },
    Prompt { pane: String, text: String },
    Label { pane: String, labels: BTreeMap<String, String> },
    CreateTab { workspace: String, cwd: Option<String>, label: String, parent: Option<String> },
    StartAgent { name: String, kind: String, pane: String, args: Vec<String>, binding: Option<Binding>, env: Vec<(String, String)> },
    OpenDriver { workspace: String, cwd: String, argv: Vec<String>, parent: Option<String>, labels: BTreeMap<String, String> },
    CreateWorkspace { cwd: String, label: Option<String> },
    CreateWorktree { workspace: String, branch: String, base: Option<String> },
    CloseWorkspace(String),
    CloseTab(String),
    ClosePane(String),
    Subscribe(Vec<String>),
}

pub(crate) struct FakeRuntime {
    fleet: Mutex<RuntimeFleet>,
    /// The workspace and first pane a worktree makes, when one may be made.
    worktree: Mutex<Option<(String, String)>>,
    /// The tab and pane `create_tab` opens, when it may open one.
    /// The tabs `create_tab` opens, in order; the last one is opened again
    /// once the others are used.
    tabs: Mutex<Vec<(String, String)>>,
    /// Why `start_agent` refuses, when it should.
    start_refusal: Mutex<Option<String>>,
    /// What `screen` reads for a pane; empty when none was given.
    screens: Mutex<BTreeMap<String, String>>,
    /// Whether `snapshot` fails, as herdr-core does when it does not answer.
    unreadable: Mutex<bool>,
    calls: Mutex<Vec<Call>>,
}

impl FakeRuntime {
    pub(crate) fn new(fleet: RuntimeFleet) -> Self {
        Self {
            fleet: Mutex::new(fleet),
            worktree: Mutex::new(None),
            tabs: Mutex::new(Vec::new()),
            start_refusal: Mutex::new(None),
            screens: Mutex::new(BTreeMap::new()),
            unreadable: Mutex::new(false),
            calls: Mutex::new(Vec::new()),
        }
    }

    /// The fleet as it is now, labels included.
    pub(crate) fn fleet_now(&self) -> RuntimeFleet {
        self.fleet.lock().map(|fleet| fleet.clone()).unwrap_or_default()
    }

    /// Give `pane` a screen to read.
    pub(crate) fn set_screen(&self, pane: &str, text: &str) {
        if let Ok(mut screens) = self.screens.lock() {
            screens.insert(pane.to_owned(), text.to_owned());
        }
    }

    /// Make `snapshot` fail from now on, or answer again.
    pub(crate) fn set_unreadable(&self, unreadable: bool) {
        if let Ok(mut flag) = self.unreadable.lock() {
            *flag = unreadable;
        }
    }

    /// Let `create_tab` open `tab` with `pane` as its first one.
    pub(crate) fn with_tab(self, tab: &str, pane: &str) -> Self {
        if let Ok(mut opened) = self.tabs.lock() {
            opened.push((tab.to_owned(), pane.to_owned()));
        }
        self
    }

    /// Let `create_worktree` make `workspace` with `pane` as its first one.
    pub(crate) fn with_worktree(self, workspace: &str, pane: &str) -> Self {
        if let Ok(mut worktree) = self.worktree.lock() {
            *worktree = Some((workspace.to_owned(), pane.to_owned()));
        }
        self
    }

    pub(crate) fn refusing_start(self, reason: &str) -> Self {
        if let Ok(mut refusal) = self.start_refusal.lock() {
            *refusal = Some(reason.to_owned());
        }
        self
    }

    /// Put `agent` in the fleet, in place of the one its pane had: a turn
    /// starting or ending under a test.
    pub(crate) fn set_agent(&self, agent: RuntimeAgent) {
        if let Ok(mut fleet) = self.fleet.lock() {
            fleet.agents.retain(|known| known.pane_id != agent.pane_id);
            fleet.agents.push(agent);
        }
    }

    fn next_tab(&self) -> Option<(String, String)> {
        self.tabs.lock().ok().and_then(|mut tabs| match tabs.len() {
            0 => None,
            1 => tabs.first().cloned(),
            _ => Some(tabs.remove(0)),
        })
    }

    pub(crate) fn calls(&self) -> Vec<Call> {
        self.calls.lock().map(|calls| calls.clone()).unwrap_or_default()
    }

    pub(crate) fn record(&self, call: Call) {
        if let Ok(mut calls) = self.calls.lock() {
            calls.push(call);
        }
    }
}

impl Runtime for FakeRuntime {
    fn scope(&self, session: &str) -> String {
        session.to_owned()
    }

    fn derives(&self) -> bool {
        false
    }

    fn named_sessions(&self) -> bool {
        false
    }

    fn phone_sizing(&self, _session: &str) -> bool {
        true
    }

    fn mirror_args(&self, _session: &str) -> Vec<String> {
        Vec::new()
    }

    fn snapshot<'a>(&'a self) -> BoxFuture<'a, Result<RuntimeFleet>> {
        Box::pin(async move {
            self.record(Call::Snapshot);
            if self.unreadable.lock().is_ok_and(|flag| *flag) {
                anyhow::bail!("the runtime did not answer terminal.list");
            }
            self.fleet.lock().map(|fleet| fleet.clone()).map_err(|_| anyhow::anyhow!("the fake fleet was poisoned"))
        })
    }

    fn pane<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<RuntimePane>> {
        Box::pin(async move {
            self.record(Call::Pane(pane.to_owned()));
            let fleet = self.fleet.lock().map_err(|_| anyhow::anyhow!("the fake fleet was poisoned"))?;
            match fleet.panes.iter().find(|candidate| candidate.id == pane) {
                Some(found) => Ok(found.clone()),
                None => bail!("no terminal {pane}"),
            }
        })
    }

    fn agent<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<Option<RuntimeAgent>>> {
        Box::pin(async move {
            self.record(Call::Agent(pane.to_owned()));
            let fleet = self.fleet.lock().map_err(|_| anyhow::anyhow!("the fake fleet was poisoned"))?;
            Ok(fleet.agents.iter().find(|agent| agent.pane_id == pane).cloned())
        })
    }

    fn screen<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<String>> {
        Box::pin(async move {
            self.record(Call::Screen(pane.to_owned()));
            Ok(self.screens.lock().ok().and_then(|screens| screens.get(pane).cloned()).unwrap_or_default())
        })
    }

    fn type_raw<'a>(&'a self, pane: &'a str, text: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            self.record(Call::TypeRaw { pane: pane.to_owned(), text: text.to_owned() });
            Ok(())
        })
    }

    fn type_input<'a>(&'a self, pane: &'a str, text: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            self.record(Call::TypeInput { pane: pane.to_owned(), text: text.to_owned() });
            Ok(())
        })
    }

    fn press<'a>(&'a self, pane: &'a str, keys: &'a [String]) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            self.record(Call::Press { pane: pane.to_owned(), keys: keys.to_vec() });
            Ok(())
        })
    }

    fn prompt<'a>(&'a self, pane: &'a str, text: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            self.record(Call::Prompt { pane: pane.to_owned(), text: text.to_owned() });
            Ok(())
        })
    }

    /// The labels land on the fleet's pane now, as a runtime's would.
    fn label<'a>(&'a self, pane: &'a str, labels: &'a [(&'a str, &'a str)]) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            let map: BTreeMap<String, String> =
                labels.iter().map(|(key, value)| ((*key).to_owned(), (*value).to_owned())).collect();
            self.record(Call::Label { pane: pane.to_owned(), labels: map.clone() });
            let mut fleet = self.fleet.lock().map_err(|_| anyhow::anyhow!("the fake fleet was poisoned"))?;
            let Some(found) = fleet.panes.iter_mut().find(|candidate| candidate.id == pane) else {
                bail!("no terminal {pane}")
            };
            found.labels.extend(map);
            Ok(())
        })
    }

    fn create_tab<'a>(
        &'a self,
        workspace: &'a str,
        cwd: Option<&'a str>,
        label: &'a str,
        parent: Option<&'a str>,
    ) -> BoxFuture<'a, Result<(String, String)>> {
        Box::pin(async move {
            self.record(Call::CreateTab {
                workspace: workspace.to_owned(),
                cwd: cwd.map(str::to_owned),
                label: label.to_owned(),
                parent: parent.map(str::to_owned),
            });
            let Some((tab, opened_pane)) = self.next_tab() else {
                bail!("a fake runtime opens no tabs")
            };
            if let Ok(mut fleet) = self.fleet.lock() {
                let mut made = pane(&opened_pane, workspace, cwd);
                made.parent = parent.map(str::to_owned);
                fleet.panes.push(made);
            }
            Ok((tab, opened_pane))
        })
    }

    /// The driver's pane opens with its labels and its agent already in it,
    /// idle and ready, as a driver that has reported its first status.
    fn open_driver<'a>(
        &'a self,
        workspace: &'a str,
        cwd: &'a str,
        argv: &'a [String],
        parent: Option<&'a str>,
        labels: &'a [(&'a str, &'a str)],
    ) -> BoxFuture<'a, Result<(String, String)>> {
        Box::pin(async move {
            let labels: BTreeMap<String, String> =
                labels.iter().map(|(key, value)| ((*key).to_owned(), (*value).to_owned())).collect();
            self.record(Call::OpenDriver {
                workspace: workspace.to_owned(),
                cwd: cwd.to_owned(),
                argv: argv.to_vec(),
                parent: parent.map(str::to_owned),
                labels: labels.clone(),
            });
            let Some((tab, opened_pane)) = self.next_tab() else {
                bail!("a fake runtime opens no tabs")
            };
            if let Ok(mut fleet) = self.fleet.lock() {
                let mut made = pane(&opened_pane, workspace, Some(cwd));
                made.parent = parent.map(str::to_owned);
                let kind = labels.get(crate::runtime::core::hc::AGENT_LABEL).cloned();
                made.labels = labels;
                fleet.panes.push(made);
                fleet.agents.push(RuntimeAgent {
                    pane_id: opened_pane.clone(),
                    kind,
                    name: None,
                    status: crate::runtime::Status::Idle,
                    completion_seq: None,
                    episode: crate::runtime::Episode(1),
                    interactive_ready: true,
                    session: None,
                });
            }
            Ok((tab, opened_pane))
        })
    }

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
            self.record(Call::StartAgent {
                name: name.to_owned(),
                kind: kind.to_owned(),
                pane: pane.to_owned(),
                args: args.to_vec(),
                binding: binding.cloned(),
                env: env.to_vec(),
            });
            if let Some(reason) = self.start_refusal.lock().ok().and_then(|refusal| refusal.clone()) {
                bail!("{reason}")
            }
            // herdr detects the agent in the tab's pane a moment later, ready
            // for input: a start's readiness wait is over then.
            if let Ok(mut fleet) = self.fleet.lock() {
                // Core labels the terminal with the binding it starts it under.
                if let (Some(binding), Some(found)) = (binding, fleet.panes.iter_mut().find(|candidate| candidate.id == pane)) {
                    found.labels.insert(crate::board::PROFILE_LABEL.to_owned(), binding.profile.clone());
                    found.labels.insert(crate::board::CHANNEL_LABEL.to_owned(), binding.channel.clone());
                }
                if fleet.panes.iter().any(|candidate| candidate.id == pane) && !fleet.agents.iter().any(|agent| agent.pane_id == pane) {
                    fleet.agents.push(RuntimeAgent {
                        pane_id: pane.to_owned(),
                        kind: Some(kind.to_owned()),
                        name: Some(name.to_owned()),
                        status: crate::runtime::Status::Idle,
                        completion_seq: None,
                        episode: crate::runtime::Episode(1),
                        interactive_ready: true,
                        session: None,
                    });
                }
            }
            Ok(())
        })
    }

    fn create_workspace<'a>(&'a self, cwd: &'a str, label: Option<&'a str>) -> BoxFuture<'a, Result<String>> {
        Box::pin(async move {
            self.record(Call::CreateWorkspace { cwd: cwd.to_owned(), label: label.map(str::to_owned) });
            Ok(cwd.to_owned())
        })
    }

    /// A made worktree shows up in the next fleet, as a runtime's does.
    fn create_worktree<'a>(&'a self, workspace: &'a str, branch: &'a str, base: Option<&'a str>) -> BoxFuture<'a, Result<(String, String)>> {
        Box::pin(async move {
            self.record(Call::CreateWorktree {
                workspace: workspace.to_owned(),
                branch: branch.to_owned(),
                base: base.map(str::to_owned),
            });
            let made = self.worktree.lock().ok().and_then(|worktree| worktree.clone());
            let Some((made, pane)) = made else {
                bail!("a fake runtime has no worktrees")
            };
            if let Ok(mut fleet) = self.fleet.lock() {
                fleet.workspaces.push(RuntimeWorkspace {
                    id: made.clone(),
                    label: branch.to_owned(),
                    worktree: Some(RuntimeWorktree {
                        repo_key: "repo".to_owned(),
                        checkout_path: format!("/worktrees/{made}"),
                        linked: true,
                    }),
                });
                fleet.tabs.push(RuntimeTab { id: format!("{made}:t1"), workspace_id: made.clone() });
                fleet.panes.push(RuntimePane {
                    id: pane.clone(),
                    workspace_id: made.clone(),
                    tab_id: format!("{made}:t1"),
                    parent: None,
                    cwd: Some(format!("/worktrees/{made}")),
                    foreground_cwd: None,
                    label: None,
                    title: None,
                    raw_title: None,
                    display_agent: None,
                    scroll: None,
                    labels: BTreeMap::new(),
                });
                fleet.layouts.push(RuntimeLayout::default());
            }
            Ok((made, pane))
        })
    }

    fn close_workspace<'a>(&'a self, workspace: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            self.record(Call::CloseWorkspace(workspace.to_owned()));
            Ok(())
        })
    }

    fn close_tab<'a>(&'a self, tab: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            self.record(Call::CloseTab(tab.to_owned()));
            Ok(())
        })
    }

    fn close_pane<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            self.record(Call::ClosePane(pane.to_owned()));
            // The program ends and its pane goes with it, as a runtime's does.
            if let Ok(mut fleet) = self.fleet.lock() {
                fleet.panes.retain(|candidate| candidate.id != pane);
                fleet.agents.retain(|agent| agent.pane_id != pane);
            }
            Ok(())
        })
    }

    fn subscribe<'a>(&'a self, panes: &'a [String]) -> BoxFuture<'a, Result<Box<dyn Events + Send>>> {
        Box::pin(async move {
            self.record(Call::Subscribe(panes.to_vec()));
            bail!("a fake runtime has no events")
        })
    }
}

/// One workspace with one pane, the shape a fleet-only test needs.
pub(crate) fn fleet_with(workspaces: Vec<RuntimeWorkspace>, panes: Vec<RuntimePane>, agents: Vec<RuntimeAgent>) -> RuntimeFleet {
    RuntimeFleet { workspaces, panes, agents, tabs: Vec::new(), layouts: Vec::new() }
}

/// A pane of `workspace`, on a tab of its own, in `cwd`.
pub(crate) fn pane(id: &str, workspace: &str, cwd: Option<&str>) -> RuntimePane {
    RuntimePane {
        id: id.to_owned(),
        workspace_id: workspace.to_owned(),
        tab_id: format!("{workspace}:t-{id}"),
        parent: None,
        cwd: cwd.map(str::to_owned),
        foreground_cwd: None,
        label: None,
        title: None,
        raw_title: None,
        display_agent: None,
        scroll: None,
        labels: BTreeMap::new(),
    }
}

/// A workspace, with the checkout the fleet shows when it is a repo's.
pub(crate) fn workspace(id: &str, label: &str, checkout: Option<(&str, bool)>) -> RuntimeWorkspace {
    RuntimeWorkspace {
        id: id.to_owned(),
        label: label.to_owned(),
        worktree: checkout.map(|(path, linked)| RuntimeWorktree {
            repo_key: "repo".to_owned(),
            checkout_path: path.to_owned(),
            linked,
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::tui::TuiRuntime;

    #[tokio::test]
    async fn a_driver_opens_labelled_with_its_agent_ready() {
        let runtime = FakeRuntime::new(fleet_with(vec![workspace("w1", "a", None)], Vec::new(), Vec::new())).with_tab("w1:t2", "w1:p2");
        let argv = ["/usr/bin/redil".to_owned(), "agent".to_owned(), "hermes".to_owned()];
        let labels = [("agent", "hermes"), (crate::board::DRIVER_LABEL, "/run/redil/w1-p2.sock")];
        let opened = runtime.open_driver("w1", "/src/a", &argv, Some("w1:p1"), &labels).await.expect("the driver opens");
        assert_eq!(opened, ("w1:t2".to_owned(), "w1:p2".to_owned()));
        let fleet = runtime.snapshot().await.expect("the fleet");
        let pane = fleet.panes.iter().find(|pane| pane.id == "w1:p2").expect("the driver's pane");
        assert!(crate::board::is_driver(&pane.labels));
        assert_eq!(pane.parent.as_deref(), Some("w1:p1"));
        let agent = fleet.agents.iter().find(|agent| agent.pane_id == "w1:p2").expect("the driver's agent");
        assert_eq!((agent.kind.as_deref(), agent.status, agent.interactive_ready), (Some("hermes"), crate::runtime::Status::Idle, true));
        assert!(runtime.calls().iter().any(|call| matches!(call, Call::OpenDriver { argv: seen, .. } if seen == &argv)));
    }

    #[tokio::test]
    async fn the_herdr_tui_opens_no_drivers() {
        let refused = TuiRuntime::at("/nowhere".into()).open_driver("w1", "/src/a", &[], None, &[]).await;
        assert!(refused.is_err_and(|error| error.to_string().contains("drivers need herdr-core")));
    }
}
