//! Every herdr session one host serves (Open Design decision AX).
//!
//! The session the host was started for is always served. Any other running
//! session is served while a phone has it open: the first connection that asks
//! for it starts its reads, and the last one to leave stops them, so a session
//! nobody looks at costs nothing. Only the Herdr TUI runtime has named sessions
//! to switch between; a herdr-core host serves its own alone.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use at_proto::{AgentStatus, Fleet, PaneKind, Revision, SessionSummary};
use tokio::task::{JoinHandle, JoinSet};

use crate::fleet::{self, Seen};
use crate::runtime::tui::herdr::{self, Client as Herdr};
use crate::runtime::tui::{fleet_of, TuiRuntime};
use crate::serve::{self, Host};

/// How long a listed session may take to answer its snapshot. herdr answers
/// from memory, so a slower one is not serving and is left out of the list.
const LIST_PATIENCE: Duration = Duration::from_secs(2);

pub struct Sessions {
    primary: Arc<Host>,
    /// Whether other sessions can be named at all (the TUI runtime).
    named: bool,
    others: Mutex<HashMap<String, Served>>,
}

struct Served {
    host: Arc<Host>,
    clients: usize,
    pumps: Vec<JoinHandle<()>>,
}

impl Drop for Served {
    fn drop(&mut self) {
        for pump in &self.pumps {
            pump.abort();
        }
    }
}

/// One connection's hold on the session it serves; dropping it lets the
/// session's reads stop when nobody else holds it.
pub struct Lease {
    sessions: Arc<Sessions>,
    other: Option<String>,
    pub host: Arc<Host>,
}

impl Drop for Lease {
    fn drop(&mut self) {
        if let Some(name) = self.other.take() {
            self.sessions.release(&name);
        }
    }
}

impl Sessions {
    pub fn new(primary: Arc<Host>, named: bool) -> Self {
        Self { primary, named, others: Mutex::new(HashMap::new()) }
    }

    pub fn primary(&self) -> &Arc<Host> {
        &self.primary
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<String, Served>> {
        self.others.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Every host now served, the primary first.
    pub fn served(&self) -> Vec<Arc<Host>> {
        let mut hosts = vec![self.primary.clone()];
        hosts.extend(self.lock().values().map(|served| served.host.clone()));
        hosts
    }

    /// The session a connection asked for, or the host's own when it named none,
    /// named one this runtime can't switch to, or one that is not answering.
    pub async fn attach(self: &Arc<Self>, asked: Option<&str>) -> Lease {
        let primary = || Lease { sessions: self.clone(), other: None, host: self.primary.clone() };
        let Some(name) = asked.filter(|name| *name != self.primary.session()) else { return primary() };
        if !self.named || !herdr::is_session_name(name) {
            eprintln!("agent-terminal-host: a client asked for session {name:?}, which this host can't serve");
            return primary();
        }
        if let Some(host) = self.hold(name) {
            return Lease { sessions: self.clone(), other: Some(name.to_owned()), host };
        }
        let host = match TuiRuntime::for_session(name) {
            Ok(runtime) => Arc::new(self.primary.sibling(Arc::new(runtime), name.to_owned())),
            Err(error) => {
                eprintln!("agent-terminal-host: session {name}: {error:#}");
                return primary();
            }
        };
        if let Err(error) = host.refresh().await {
            eprintln!("agent-terminal-host: session {name} is not answering, serving {} instead: {error:#}", self.primary.session());
            return primary();
        }
        let mut others = self.lock();
        // another connection may have started it while this one read herdr
        if let Some(served) = others.get_mut(name) {
            served.clients += 1;
            return Lease { sessions: self.clone(), other: Some(name.to_owned()), host: served.host.clone() };
        }
        eprintln!("agent-terminal-host: serving session {name} while a phone has it open");
        others.insert(name.to_owned(), Served { host: host.clone(), clients: 1, pumps: serve::spawn_pumps(&host) });
        Lease { sessions: self.clone(), other: Some(name.to_owned()), host }
    }

    fn hold(&self, name: &str) -> Option<Arc<Host>> {
        let mut others = self.lock();
        let served = others.get_mut(name)?;
        served.clients += 1;
        Some(served.host.clone())
    }

    fn release(&self, name: &str) {
        let mut others = self.lock();
        let Some(served) = others.get_mut(name) else { return };
        served.clients = served.clients.saturating_sub(1);
        if served.clients == 0 {
            others.remove(name);
            eprintln!("agent-terminal-host: no phone has session {name} open; stopped reading it");
        }
    }

    /// The running sessions, by name. A served session is counted from the
    /// fleet its phones see; any other from one snapshot read now.
    pub async fn list(&self) -> Vec<SessionSummary> {
        if !self.named {
            return vec![summary(self.primary.session(), &self.primary.fleet().await)];
        }
        let names = match herdr::session_names() {
            Ok(names) => names,
            Err(error) => {
                eprintln!("listing herdr sessions failed: {error:#}");
                vec![self.primary.session().to_owned()]
            }
        };
        let served: HashMap<String, Arc<Host>> =
            self.served().into_iter().map(|host| (host.session().to_owned(), host)).collect();
        let mut reads = JoinSet::new();
        for name in names {
            match served.get(&name) {
                Some(host) => {
                    let host = host.clone();
                    reads.spawn(async move { Some(summary(&name, &host.fleet().await)) });
                }
                None => {
                    reads.spawn(async move {
                        let client = Herdr::for_session(&name).ok()?;
                        let snapshot = tokio::time::timeout(LIST_PATIENCE, client.snapshot()).await.ok()?.ok()?;
                        Some(summary(&name, &fleet::build(&fleet_of(&snapshot), &Seen::default(), Revision(0))))
                    });
                }
            }
        }
        let mut sessions: Vec<SessionSummary> = reads.join_all().await.into_iter().flatten().collect();
        sessions.sort_by(|a, b| a.name.cmp(&b.name));
        sessions
    }
}

/// What a session holds, counted as Home counts it.
fn summary(name: &str, fleet: &Fleet) -> SessionSummary {
    let statuses: Vec<AgentStatus> = fleet
        .workspaces
        .iter()
        .flat_map(|workspace| &workspace.panes)
        .filter_map(|pane| match &pane.kind {
            PaneKind::Agent { status, .. } => Some(*status),
            PaneKind::Shell => None,
        })
        .collect();
    SessionSummary {
        name: name.to_owned(),
        workspaces: count(fleet.workspaces.len()),
        agents: count(statuses.len()),
        blocked: count(statuses.iter().filter(|status| **status == AgentStatus::Blocked).count()),
    }
}

fn count(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::{Harness, Pane, PaneId, Workspace, WorkspaceId};

    fn pane(id: &str, kind: PaneKind) -> Pane {
        Pane { id: PaneId(id.into()), tab: 1, kind, title: String::new(), size: None, seen: false, subagents: 0, member: None }
    }

    fn agent(status: AgentStatus) -> PaneKind {
        PaneKind::Agent { harness: Harness::Hermes, status, completion_seq: 0, state_change_seq: 0 }
    }

    #[test]
    fn a_summary_counts_workspaces_agents_and_the_ones_waiting() {
        let fleet = Fleet {
            revision: Revision(1),
            workspaces: vec![
                Workspace {
                    id: WorkspaceId("w1".into()),
                    label: "nails".into(),
                    repo: None,
                    linked_worktree: false,
                    path: None,
                    panes: vec![
                        pane("w1:p1", PaneKind::Shell),
                        pane("w1:p2", agent(AgentStatus::Blocked)),
                        pane("w1:p3", agent(AgentStatus::Working)),
                    ],
                    channel: None,
                },
                Workspace {
                    id: WorkspaceId("w2".into()),
                    label: "notes".into(),
                    repo: None,
                    linked_worktree: false,
                    path: None,
                    panes: vec![pane("w2:p1", PaneKind::Shell)],
                    channel: None,
                },
            ],
        };
        assert_eq!(summary("pi", &fleet), SessionSummary { name: "pi".into(), workspaces: 2, agents: 2, blocked: 1 });
    }
}
