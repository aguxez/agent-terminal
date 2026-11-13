//! `serve`: herdr client, gateway server and pairing server.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};
use at_harness::{with_hints, Adapter, AnswerError, KeyAction, PaneView};
use at_proto::{
    encode_line, AgentStatus, Answer, Busy, ClientMsg, Fleet, Harness, Media, Pane, PaneId, PaneKind, Question,
    Revision, ServerMsg, SlashCommand, Subagents, Turn, WorkspaceId, PROTO_VERSION,
};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, RwLock};

use crate::adapters;
use crate::fleet::{self, Seen};
use crate::launch;
use crate::herdr::{AgentInfo, Client as Herdr, Snapshot};
use crate::pairing::{HostIdentity, Pairing};
use crate::sent_media::SentMedia;
use crate::failures::{Failures, Read};
use crate::stops::{self, Stops};
use crate::uploads::Uploads;
use crate::waiting::{self, Waiting};

/// how long a burst of herdr events is folded into one snapshot refresh
const REFRESH_DEBOUNCE: Duration = Duration::from_millis(80);
/// zen turns are re-read at most this often per client
const TURNS_INTERVAL: Duration = Duration::from_millis(300);
/// pause before resubscribing when herdr's event stream drops
const RECONNECT_DELAY: Duration = Duration::from_millis(500);
/// Hermes usually reads input within a few seconds; herdr's own launch timeout is 30s.
const START_READY_TIMEOUT: Duration = Duration::from_secs(30);
const START_READY_POLL: Duration = Duration::from_millis(300);
const SHELL_READY_TIMEOUT: Duration = Duration::from_secs(10);
/// A skill installed meanwhile shows up in the phone's slash list within this long.
const COMMANDS_INTERVAL: Duration = Duration::from_secs(300);
/// How often every agent pane is read for its subagents, which no herdr event announces.
const SUBAGENTS_INTERVAL: Duration = Duration::from_secs(3);

#[derive(Debug, Clone)]
pub struct ServeOptions {
    pub session: String,
    pub host_name: String,
    pub gateway_port: u16,
    pub pair_port: u16,
    /// osewa server address carried in the pairing code.
    pub addr: String,
    pub pair_url: String,
    pub socket: Option<PathBuf>,
    pub mint_socket: Option<PathBuf>,
    pub osewa_bin: Option<PathBuf>,
    pub server_key: Option<String>,
    /// Marks this host's enrollments as test devices, e.g. `at-dev-`.
    pub device_prefix: Option<String>,
}

/// What the host read off a pane's screen, owned so it can cross awaits.
struct Screen {
    herdr_session: String,
    pane_id: String,
    cwd: String,
    agent_name: Option<String>,
    session: Option<String>,
    title: String,
    text: String,
}

impl Screen {
    fn view(&self) -> PaneView<'_> {
        PaneView {
            herdr_session: &self.herdr_session,
            pane_id: &self.pane_id,
            cwd: &self.cwd,
            agent_name: self.agent_name.as_deref(),
            session: self.session.as_deref(),
            title: &self.title,
            screen: &self.text,
        }
    }
}

struct State {
    snapshot: Snapshot,
    fleet: Fleet,
    /// panes a question was already published for, with its episode
    asked: HashMap<PaneId, u64>,
}

impl Default for State {
    fn default() -> Self {
        Self {
            snapshot: Snapshot::default(),
            fleet: Fleet { revision: Revision(0), workspaces: Vec::new() },
            asked: HashMap::new(),
        }
    }
}

pub struct Host {
    herdr: Herdr,
    session: String,
    host_name: String,
    mirror_argv: Vec<String>,
    revision: AtomicU64,
    seen: Mutex<Seen>,
    state: RwLock<State>,
    /// the Hermes waiting fallback: panes shown blocked while herdr says working
    waiting: Mutex<Waiting>,
    /// one refresh at a time, so two pumps cannot read or publish the same change twice
    refreshing: tokio::sync::Mutex<()>,
    events: broadcast::Sender<ServerMsg>,
    stops: Mutex<Stops>,
    failures: Mutex<Failures>,
    sent_media: Mutex<SentMedia>,
    /// Hermes's slash list, once it has been read.
    /// The last slash list read per harness.
    commands: RwLock<Vec<(Harness, Vec<SlashCommand>)>>,
    uploads: Uploads,
    /// live subagents per agent pane, as last read; a pane with none is absent
    subagents: Mutex<HashMap<PaneId, u32>>,
}

impl Host {
    fn new(herdr: Herdr, session: String, host_name: String, uploads: Uploads) -> Self {
        let (events, _) = broadcast::channel(256);
        Self {
            herdr,
            mirror_argv: mirror_argv(&session),
            session,
            host_name,
            revision: AtomicU64::new(0),
            seen: Mutex::new(Seen::default()),
            state: RwLock::new(State::default()),
            waiting: Mutex::new(Waiting::default()),
            refreshing: tokio::sync::Mutex::new(()),
            events,
            stops: Mutex::new(Stops::default()),
            failures: Mutex::new(Failures::default()),
            sent_media: Mutex::new(SentMedia::default()),
            commands: RwLock::new(Vec::new()),
            uploads,
            subagents: Mutex::new(HashMap::new()),
        }
    }

    fn next_revision(&self) -> Revision {
        Revision(self.revision.fetch_add(1, Ordering::SeqCst) + 1)
    }

    fn publish(&self, message: ServerMsg) {
        let _ = self.events.send(message);
    }

    fn seen_snapshot(&self) -> Seen {
        self.seen.lock().map(|seen| seen.clone()).unwrap_or_default()
    }

    fn mark_opened(&self, pane: &PaneId, completion_seq: u64) {
        if let Ok(mut seen) = self.seen.lock() {
            seen.opened(pane.clone(), completion_seq);
        }
    }

    /// Read a pane into something an adapter can look at.
    async fn screen(&self, pane_id: &str) -> Result<Screen> {
        let pane = self.herdr.pane(pane_id).await?;
        let text = self.herdr.pane_text(pane_id).await?;
        let (agent_name, session) = {
            let state = self.state.read().await;
            let agent = state.snapshot.agents.iter().find(|agent| agent.pane_id == pane_id);
            (
                agent.and_then(|agent| agent.name.clone()),
                agent.and_then(|agent| agent.agent_session.as_ref()).map(|session| session.value.clone()),
            )
        };
        let cwd = pane.foreground_cwd.or(pane.cwd).unwrap_or_default();
        let title = pane
            .terminal_title_stripped
            .or(pane.terminal_title)
            .or(pane.label)
            .unwrap_or_default();
        Ok(Screen { herdr_session: self.session.clone(), pane_id: pane.pane_id, cwd, agent_name, session, title, text })
    }

    async fn fleet(&self) -> Fleet {
        self.state.read().await.fleet.clone()
    }

    /// The pane as the fleet currently shows it, with its workspace.
    async fn pane(&self, pane_id: &PaneId) -> Option<(Pane, WorkspaceId)> {
        let state = self.state.read().await;
        find_pane(&state.fleet, pane_id)
    }

    /// Fetch a snapshot, rebuild the fleet, publish deltas, questions and resolutions.
    pub async fn refresh(&self) -> Result<()> {
        let _guard = self.refreshing.lock().await;
        let snapshot = self.herdr.snapshot().await?;
        let revision = self.next_revision();
        let mut built = fleet::build(&snapshot, &self.seen_snapshot(), revision);

        // herdr keeps the detection manifest it started with (DECISIONS 9), so a
        // Hermes pane waiting on a panel still reads `working`: ask the adapter.
        let fallback = self.probe_waiting(&built).await;
        {
            let waiting = self.lock_waiting();
            waiting::apply(&mut built, waiting.overrides());
        }
        apply_subagents(&mut built, &self.lock_subagents());

        let (deltas, renamed, resolved, blocked, asked_by_fallback) = {
            let mut state = self.state.write().await;
            let previous = state.fleet.clone();
            let deltas = fleet::diff(&previous, &built, revision);
            let renamed = fleet::changed_workspaces(&previous, &built);
            let resolved = resolved_questions(&state.asked, &built);
            let blocked = blocked_panes(&built)
                .into_iter()
                .filter(|(pane, episode, _)| state.asked.get(pane).is_none_or(|asked| asked != episode))
                .collect::<Vec<_>>();
            let asked_by_fallback = fallback
                .into_iter()
                .filter(|(pane, episode, _)| state.asked.get(pane) != Some(episode))
                .collect::<Vec<_>>();
            for (pane, _) in &resolved {
                state.asked.remove(pane);
            }
            for (pane, episode, _) in &asked_by_fallback {
                state.asked.insert(pane.clone(), *episode);
            }
            state.snapshot = snapshot;
            state.fleet = built.clone();
            (deltas, renamed, resolved, blocked, asked_by_fallback)
        };

        for delta in deltas {
            match delta {
                fleet::Delta::Changed { workspace, pane } => {
                    self.publish(ServerMsg::Changed { revision, workspace, pane });
                }
                fleet::Delta::Gone { pane } => self.publish(ServerMsg::Gone { revision, pane }),
            }
        }
        for workspace_id in renamed {
            let panes = built
                .workspaces
                .iter()
                .find(|workspace| workspace.id == workspace_id)
                .map(|workspace| workspace.panes.clone())
                .unwrap_or_default();
            for pane in panes {
                self.publish(ServerMsg::Changed {
                    revision,
                    workspace: workspace_id.clone(),
                    pane,
                });
            }
        }
        for (pane, episode) in resolved {
            self.publish(ServerMsg::Resolved { pane, episode });
        }
        for (_, _, question) in asked_by_fallback {
            self.publish(ServerMsg::Asked(question));
        }
        for (pane, episode, adapter) in blocked {
            let Ok(screen) = self.screen(&pane.0).await else { continue };
            let Some(question) = adapter.question(&screen.view(), episode) else { continue };
            self.publish(ServerMsg::Asked(question));
            self.state.write().await.asked.insert(pane, episode);
        }
        Ok(())
    }

    fn lock_waiting(&self) -> std::sync::MutexGuard<'_, Waiting> {
        self.waiting.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Read every working Hermes pane the fallback is due to look at, so a pane
    /// hidden behind a panel shows as blocked. Returns the questions it found.
    async fn probe_waiting(&self, fleet: &Fleet) -> Vec<(PaneId, u64, Question)> {
        let due = {
            let mut waiting = self.lock_waiting();
            waiting.retain(fleet);
            waiting.due(fleet, Instant::now())
        };
        let mut asked = Vec::new();
        for (pane, episode) in due {
            let Some(adapter) = find_pane(fleet, &pane).and_then(|(found, _)| adapters::for_pane(&found.kind)) else {
                continue;
            };
            let question = match self.screen(&pane.0).await {
                Ok(screen) => adapter.question(&screen.view(), episode),
                Err(error) => {
                    eprintln!("waiting fallback: could not read {}: {error:#}", pane.0);
                    continue;
                }
            };
            match self.lock_waiting().record(&pane, episode, question) {
                waiting::Decision::Asked { pane, episode, question } => {
                    eprintln!(
                        "waiting fallback: {} is waiting on a panel but herdr says working; showing it blocked in episode {episode}",
                        pane.0
                    );
                    asked.push((pane, episode, question));
                }
                waiting::Decision::Silent { .. } => {}
            }
        }
        asked
    }

    /// Whether a working Hermes pane still needs the fallback's periodic read.
    async fn waiting_in_use(&self) -> bool {
        let fleet = self.fleet().await;
        let waiting = self.lock_waiting();
        !waiting.overrides().is_empty() || waiting.any_due(&fleet, Instant::now())
    }

    /// Questions a freshly connected client should see straight away.
    async fn current_questions(&self) -> Vec<Question> {
        let blocked = {
            let state = self.state.read().await;
            blocked_panes(&state.fleet)
        };
        let mut questions = Vec::new();
        for (pane, episode, adapter) in blocked {
            let Ok(screen) = self.screen(&pane.0).await else { continue };
            if let Some(question) = adapter.question(&screen.view(), episode) {
                questions.push(question);
            }
        }
        questions
    }

    async fn run_actions(&self, pane: &PaneId, actions: Vec<KeyAction>) -> Result<()> {
        for action in actions {
            match action {
                KeyAction::Text(text) => self.herdr.send_text(&pane.0, &text).await?,
                KeyAction::Keys(keys) => self.herdr.send_keys(&pane.0, &keys).await?,
                KeyAction::Paste(text) => self.herdr.send_input(&pane.0, &format!("\x1b[200~{text}\x1b[201~")).await?,
                KeyAction::Wait(pause) => tokio::time::sleep(pause).await,
            }
        }
        Ok(())
    }

    /// Answer a blocked agent, but only if it is still blocked in that episode.
    async fn answer(&self, pane: &PaneId, episode: u64, answer: &Answer) -> Result<(), String> {
        let Some((current, _)) = self.pane(pane).await else {
            return Err(format!("{} is not in this session", pane.0));
        };
        if !is_blocked_episode(&current.kind, episode) {
            return Err(format!("{} is not blocked in episode {episode} any more", pane.0));
        }
        let adapter = adapters::for_pane(&current.kind).ok_or_else(|| format!("{} has no adapter to answer it", pane.0))?;
        let screen = self
            .screen(&pane.0)
            .await
            .map_err(|error| format!("could not read {}: {error}", pane.0))?;
        let actions = adapter.answer(&screen.view(), answer).map_err(|error| match error {
            AnswerError::NoQuestion => format!("no question readable on {} in episode {episode}", pane.0),
            AnswerError::Mismatch => format!("that answer does not fit the question on {}", pane.0),
        })?;
        self.run_actions(pane, actions)
            .await
            .map_err(|error| format!("sending the answer failed: {error}"))?;
        self.publish(ServerMsg::Resolved { pane: pane.clone(), episode });
        self.state.write().await.asked.remove(pane);
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after an answer failed: {error:#}");
        }
        Ok(())
    }

    async fn send(&self, pane: &PaneId, text: &str, media: &[String]) -> Result<()> {
        let files = media
            .iter()
            .map(|name| self.uploads.resolve(name))
            .collect::<Result<Vec<_>, String>>()
            .map_err(|reason| anyhow!(reason))?;
        let kind = self.pane(pane).await.map(|(pane, _)| pane.kind);
        match kind {
            Some(kind @ PaneKind::Agent { .. }) => match adapters::for_pane(&kind) {
                Some(adapter) if files.is_empty() => self.run_actions(pane, adapter.prompt(text)).await,
                Some(adapter) => {
                    self.run_actions(pane, adapter.prompt_with_media(text, &files)).await?;
                    let sent: Vec<Media> = media
                        .iter()
                        .zip(&files)
                        .filter_map(|(name, (_, kind))| Some(Media { id: name.split_once('.')?.0.to_owned(), kind: *kind }))
                        .collect();
                    self.lock_sent_media().sent(pane, text, &sent);
                    Ok(())
                }
                None => self.herdr.prompt_agent(&pane.0, &with_hints(text, &files)).await,
            },
            Some(PaneKind::Shell) | None => {
                self.herdr.send_text(&pane.0, &with_hints(text, &files)).await?;
                self.herdr.send_keys(&pane.0, &["enter".to_owned()]).await
            }
        }
    }

    fn lock_sent_media(&self) -> std::sync::MutexGuard<'_, SentMedia> {
        self.sent_media.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn lock_failures(&self) -> std::sync::MutexGuard<'_, Failures> {
        self.failures.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn lock_stops(&self) -> std::sync::MutexGuard<'_, Stops> {
        self.stops.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn lock_subagents(&self) -> std::sync::MutexGuard<'_, HashMap<PaneId, u32>> {
        self.subagents.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Read every agent pane's subagents; refresh the fleet when a count moved.
    async fn read_subagents(&self) -> Result<()> {
        let panes: Vec<(PaneId, &'static dyn Adapter)> = {
            let state = self.state.read().await;
            state
                .fleet
                .workspaces
                .iter()
                .flat_map(|workspace| &workspace.panes)
                .filter_map(|pane| Some((pane.id.clone(), adapters::for_pane(&pane.kind)?)))
                .collect()
        };
        let mut counts = HashMap::new();
        for (pane, adapter) in panes {
            let Ok(screen) = self.screen(&pane.0).await else { continue };
            let live = adapter.subagents(&screen.view()).live;
            if live > 0 {
                counts.insert(pane, live);
            }
        }
        if *self.lock_subagents() == counts {
            return Ok(());
        }
        *self.lock_subagents() = counts;
        self.refresh().await
    }

    /// The zen turns, the status rule and the subagents, from one read of the pane.
    async fn read_zen(&self, pane: &PaneId) -> Option<(Vec<Turn>, Option<Busy>, Subagents)> {
        let adapter = adapters::for_pane(&self.pane(pane).await?.0.kind)?;
        let screen = self.screen(&pane.0).await.ok()?;
        let view = screen.view();
        let queued = adapter.queued(&view);
        let read = Read { session: adapter.session_id(&view), failure: adapter.failure(&view), at: crate::pairing::now_secs() };
        let turns = self.lock_failures().apply(pane, adapter.turns(&view)?, queued, read);
        let turns = self.lock_sent_media().apply(pane, turns);
        let busy = adapter.working(&view);
        let turns = self.lock_stops().apply(pane, turns, queued, busy.as_ref());
        Some((turns, busy, adapter.subagents(&view)))
    }

    /// Interrupt a running turn with its adapter's keys. Anything else is
    /// refused: the keys mean something else to an idle agent or a shell.
    async fn stop(&self, pane: &PaneId, elapsed: Option<u32>) -> Result<(), String> {
        let Some((found, _)) = self.pane(pane).await else {
            return Err(format!("{} is not in this session", pane.0));
        };
        let Some(interrupt) = adapters::for_pane(&found.kind).and_then(|adapter| adapter.interrupt()) else {
            return Err(format!("{} has no stop the host knows", pane.0));
        };
        if !matches!(found.kind, PaneKind::Agent { status: AgentStatus::Working, .. }) {
            return Err(format!("{} is not running a turn", pane.0));
        }
        self.run_actions(pane, interrupt.keys)
            .await
            .map_err(|error| format!("stopping {} failed: {error}", pane.0))?;
        self.lock_stops().sent(pane, interrupt.label, elapsed);
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a stop failed: {error:#}");
        }
        Ok(())
    }

    /// Close an agent's pane. Shells are refused: Home never offers them, so a
    /// shell here means the phone's picture is stale.
    async fn terminate(&self, pane: &PaneId) -> Result<(), String> {
        terminable(self.pane(pane).await.map(|(found, _)| found.kind).as_ref(), pane)?;
        self.herdr
            .close_pane(&pane.0)
            .await
            .map_err(|error| format!("closing {} failed: {error:#}", pane.0))?;
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a terminate failed: {error:#}");
        }
        Ok(())
    }

    async fn close_workspace(&self, workspace: &WorkspaceId) -> Result<(), String> {
        self.herdr.close_workspace(&workspace.0).await
            .map_err(|error| format!("closing {} failed: {error:#}", workspace.0))?;
        self.refresh().await.map_err(|error| format!("refresh after closing {} failed: {error:#}", workspace.0))?;
        Ok(())
    }

    /// Open a workspace at a folder the phone typed. The folder must exist here:
    /// herdr would quietly open anything else in its own folder.
    async fn create_workspace(&self, cwd: &str, label: Option<&str>) -> Result<WorkspaceId, String> {
        let home = std::env::var_os("HOME").map(PathBuf::from);
        let folder = workspace_folder(cwd, home.as_deref(), &self.host_name)?;
        let label = label.map(str::trim).filter(|label| !label.is_empty());
        let id = self
            .herdr
            .create_workspace(&folder.to_string_lossy(), label)
            .await
            .map_err(|error| format!("{error:#}"))?;
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a workspace create failed: {error:#}");
        }
        Ok(WorkspaceId(id))
    }

    async fn commands(&self) -> Vec<ServerMsg> {
        self.commands
            .read()
            .await
            .iter()
            .map(|(harness, commands)| ServerMsg::Commands { harness: harness.clone(), commands: commands.clone() })
            .collect()
    }

    fn welcome(&self) -> ServerMsg {
        ServerMsg::Welcome {
            proto: PROTO_VERSION,
            host: self.host_name.clone(),
            session: self.session.clone(),
            mirror_argv: self.mirror_argv.clone(),
            launchers: adapters::launchers(),
        }
    }

    /// Start a launcher's agent in a new tab at the workspace's folder; returns its pane.
    async fn start(&self, workspace: &WorkspaceId, kind: &str) -> Result<PaneId, String> {
        let launcher = launch::find(kind).ok_or_else(|| format!("{kind} is not an agent this host starts"))?;
        let (path, taken) = {
            let state = self.state.read().await;
            let found = state
                .fleet
                .workspaces
                .iter()
                .find(|candidate| &candidate.id == workspace)
                .ok_or_else(|| format!("workspace {} is not in this session", workspace.0))?;
            let taken: Vec<String> = state.snapshot.agents.iter().filter_map(|agent| agent.name.clone()).collect();
            (found.path.clone(), taken)
        };
        let name = launch::free_name(kind, taken.iter().map(String::as_str));
        let (tab, pane) = self
            .herdr
            .create_tab(&workspace.0, path.as_deref(), kind)
            .await
            .map_err(|error| format!("could not open a tab: {error:#}"))?;
        if let Err(error) = self.start_when_shell_ready(&name, kind, &pane, &launcher.args).await {
            // an empty tab left behind would read as a stray shell on Home
            if let Err(close) = self.herdr.close_tab(&tab).await {
                eprintln!("closing tab {tab} after a failed start failed: {close:#}");
            }
            return Err(format!("{kind} did not start: {error:#}"));
        }
        self.wait_ready(&pane, kind).await?;
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a start failed: {error:#}");
        }
        Ok(PaneId(pane))
    }

    /// A new tab's shell needs a moment to reach its prompt; until then herdr
    /// answers `agent_pane_busy`, so only that error is retried.
    async fn start_when_shell_ready(&self, name: &str, kind: &str, pane: &str, args: &[String]) -> Result<()> {
        let deadline = Instant::now() + SHELL_READY_TIMEOUT;
        loop {
            match self.herdr.start_agent(name, kind, pane, args).await {
                Err(error) if format!("{error:#}").contains("agent_pane_busy") && Instant::now() < deadline => {
                    tokio::time::sleep(START_READY_POLL).await;
                }
                result => return result,
            }
        }
    }

    /// herdr answers `agent.start` before the agent runs. Opening the pane earlier
    /// would show a shell, so wait until herdr detects the agent ready for input,
    /// or asking something before it is (a folder trust or update prompt).
    async fn wait_ready(&self, pane: &str, kind: &str) -> Result<(), String> {
        let deadline = Instant::now() + START_READY_TIMEOUT;
        loop {
            let ready = self
                .herdr
                .snapshot()
                .await
                .ok()
                .is_some_and(|snapshot| snapshot.agents.iter().any(|agent| launched(agent, pane, kind)));
            if ready {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(format!(
                    "{kind} was not ready after {}s; its tab stays open in case it is only slow",
                    START_READY_TIMEOUT.as_secs()
                ));
            }
            tokio::time::sleep(START_READY_POLL).await;
        }
    }
}

/// The started agent can take input, or waits on a question the phone can answer.
fn launched(agent: &AgentInfo, pane: &str, kind: &str) -> bool {
    agent.pane_id == pane && agent.agent.as_deref() == Some(kind) && (agent.interactive_ready || agent.agent_status == "blocked")
}

fn find_pane(state: &Fleet, pane_id: &PaneId) -> Option<(Pane, WorkspaceId)> {
    state.workspaces.iter().find_map(|workspace| {
        workspace
            .panes
            .iter()
            .find(|pane| &pane.id == pane_id)
            .map(|pane| (pane.clone(), workspace.id.clone()))
    })
}

/// `~/x` and absolute paths, as long as they name a directory on this host.
fn workspace_folder(typed: &str, home: Option<&std::path::Path>, host: &str) -> Result<PathBuf, String> {
    let typed = typed.trim();
    if typed.is_empty() {
        return Err("no folder given".into());
    }
    let path = match (typed.strip_prefix('~'), home) {
        (Some(rest), Some(home)) if rest.is_empty() || rest.starts_with('/') => home.join(rest.trim_start_matches('/')),
        (Some(_), _) => return Err(format!("{typed} can't be read on {host}")),
        (None, _) => PathBuf::from(typed),
    };
    if !path.is_absolute() {
        return Err(format!("{typed} is not a full path; start it with ~/ or /"));
    }
    match std::fs::metadata(&path) {
        Ok(meta) if meta.is_dir() => Ok(path),
        Ok(_) => Err(format!("{typed} is a file, not a folder")),
        Err(_) => Err(format!("no folder {typed} on {host}")),
    }
}

fn terminable(kind: Option<&PaneKind>, pane: &PaneId) -> Result<(), String> {
    match kind {
        Some(PaneKind::Agent { .. }) => Ok(()),
        Some(PaneKind::Shell) => Err(format!("{} is a shell, not an agent", pane.0)),
        None => Err(format!("{} is not in this session", pane.0)),
    }
}

fn is_blocked_episode(kind: &PaneKind, episode: u64) -> bool {
    matches!(
        kind,
        PaneKind::Agent { status: AgentStatus::Blocked, state_change_seq, .. } if *state_change_seq == episode
    )
}

/// Blocked agents whose adapter can read their question, with the episode.
fn blocked_panes(state: &Fleet) -> Vec<(PaneId, u64, &'static dyn Adapter)> {
    state
        .workspaces
        .iter()
        .flat_map(|workspace| workspace.panes.iter())
        .filter_map(|pane| match &pane.kind {
            PaneKind::Agent { status: AgentStatus::Blocked, state_change_seq, .. } => {
                Some((pane.id.clone(), *state_change_seq, adapters::for_pane(&pane.kind)?))
            }
            _ => None,
        })
        .collect()
}

fn apply_subagents(fleet: &mut Fleet, counts: &HashMap<PaneId, u32>) {
    for pane in fleet.workspaces.iter_mut().flat_map(|workspace| workspace.panes.iter_mut()) {
        pane.subagents = counts.get(&pane.id).copied().unwrap_or(0);
    }
}

/// Published questions whose pane left that blocked episode, or left the session.
fn resolved_questions(asked: &HashMap<PaneId, u64>, state: &Fleet) -> Vec<(PaneId, u64)> {
    asked
        .iter()
        .filter(|(pane, episode)| match find_pane(state, pane) {
            Some((pane, _)) => !is_blocked_episode(&pane.kind, **episode),
            None => true,
        })
        .map(|(pane, episode)| (pane.clone(), *episode))
        .collect()
}

/// osewa runs sessions with a minimal PATH, so the mirror argv is absolute.
fn mirror_argv(session: &str) -> Vec<String> {
    let exe = std::env::current_exe()
        .map(|path| path.display().to_string())
        .unwrap_or_else(|_| "agent-terminal-host".to_owned());
    vec![exe, "mirror".to_owned(), "{pane}".to_owned(), "--session".to_owned(), session.to_owned()]
}

/// One subscription set: workspace and pane topology for the session, plus a
/// status stream per pane (herdr wants an explicit pane on that event).
pub fn subscription_set(pane_ids: &[String]) -> Vec<Value> {
    let mut subscriptions: Vec<Value> = [
        "workspace.created",
        "workspace.updated",
        "workspace.closed",
        "workspace.renamed",
        "workspace.moved",
        "workspace.reordered",
        "tab.created",
        "tab.closed",
        "tab.renamed",
        "tab.moved",
        "pane.created",
        "pane.closed",
        "pane.updated",
        "pane.moved",
        "pane.exited",
        "pane.agent_detected",
    ]
    .iter()
    .map(|event| json!({ "type": event }))
    .collect();
    for pane_id in pane_ids {
        subscriptions.push(json!({ "type": "pane.agent_status_changed", "pane_id": pane_id }));
    }
    subscriptions
}

/// Keep one event subscription alive and resync when the pane set changes.
async fn pump_events(host: Arc<Host>) {
    loop {
        let subscribed: HashSet<String> = {
            let state = host.state.read().await;
            state.snapshot.panes.iter().map(|pane| pane.pane_id.clone()).collect()
        };
        let subscriptions = subscription_set(&subscribed.iter().cloned().collect::<Vec<_>>());
        let stream = match host.herdr.subscribe(subscriptions).await {
            Ok(stream) => stream,
            Err(error) => {
                eprintln!("herdr subscribe failed: {error:#}");
                tokio::time::sleep(RECONNECT_DELAY).await;
                continue;
            }
        };
        if let Err(error) = host.refresh().await {
            eprintln!("herdr resync failed: {error:#}");
        }
        let mut stream = stream;
        loop {
            match stream.next().await {
                Ok(_event) => {
                    // Fold a burst of events into one refresh.
                    tokio::time::sleep(REFRESH_DEBOUNCE).await;
                    if let Err(error) = host.refresh().await {
                        eprintln!("herdr refresh failed: {error:#}");
                        break;
                    }
                    let current: HashSet<String> = {
                        let state = host.state.read().await;
                        state.snapshot.panes.iter().map(|pane| pane.pane_id.clone()).collect()
                    };
                    if current != subscribed {
                        break;
                    }
                }
                Err(error) => {
                    eprintln!("herdr event stream ended: {error:#}");
                    break;
                }
            }
        }
        tokio::time::sleep(RECONNECT_DELAY).await;
    }
}

/// The fallback only learns from what it reads, so a silent waiting pane needs a
/// nudge: refresh at the fallback's own pace while any Hermes pane is working.
async fn pump_waiting(host: Arc<Host>) {
    let mut ticker = tokio::time::interval(waiting::POLL_INTERVAL);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        ticker.tick().await;
        if !host.waiting_in_use().await {
            continue;
        }
        if let Err(error) = host.refresh().await {
            eprintln!("waiting fallback refresh failed: {error:#}");
        }
    }
}

/// Subagents change with no herdr event (the parent may sit idle), so poll them.
async fn pump_subagents(host: Arc<Host>) {
    let mut ticker = tokio::time::interval(SUBAGENTS_INTERVAL);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        ticker.tick().await;
        if let Err(error) = host.read_subagents().await {
            eprintln!("subagents refresh failed: {error:#}");
        }
    }
}

/// Rereads every harness's slash list now and then and tells every client
/// about each one that changed.
async fn pump_commands(host: Arc<Host>) {
    let mut ticker = tokio::time::interval(COMMANDS_INTERVAL);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        ticker.tick().await;
        for (harness, read) in crate::commands::all().await {
            let commands = match read {
                Ok(commands) => commands,
                Err(error) => {
                    eprintln!("{harness:?} slash list unavailable: {error:#}");
                    continue;
                }
            };
            let mut known = host.commands.write().await;
            match known.iter_mut().find(|(known_harness, _)| known_harness == &harness) {
                Some((_, current)) if *current == commands => continue,
                Some((_, current)) => *current = commands.clone(),
                None => known.push((harness.clone(), commands.clone())),
            }
            drop(known);
            host.publish(ServerMsg::Commands { harness, commands });
        }
    }
}

/// Run the gateway and pairing servers against one herdr session.
pub async fn run(options: ServeOptions) -> Result<()> {
    let herdr = match &options.socket {
        Some(socket) => Herdr::new(socket.clone()),
        None => Herdr::for_session(&options.session)?,
    };
    let server_key = match options.server_key.clone() {
        Some(key) => key,
        None => crate::pairing::server_key(&crate::pairing::osewa_key_path()?)?,
    };
    let osewa_bin = options
        .osewa_bin
        .clone()
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/bin/osewa")))
        .ok_or_else(|| anyhow!("HOME is not set; pass --osewa-bin"))?;
    if let Some(prefix) = &options.device_prefix {
        crate::enroll_name::validate_prefix(prefix)
            .with_context(|| format!("checking device name prefix {prefix:?}"))?;
    }
    let identity = HostIdentity {
        host: options.host_name.clone(),
        session: options.session.clone(),
        addr: options.addr.clone(),
        pair_url: options.pair_url.clone(),
        gateway_port: options.gateway_port,
        server_key,
        osewa_bin,
        device_prefix: options.device_prefix.clone(),
    };
    let pairing = Arc::new(Pairing::new(identity));

    let uploads = Uploads::new(Uploads::default_dir()?);
    let host = Arc::new(Host::new(herdr, options.session.clone(), options.host_name.clone(), uploads));
    host.refresh()
        .await
        .with_context(|| format!("reading herdr session {}", options.session))?;

    let listener = TcpListener::bind(("127.0.0.1", options.gateway_port))
        .await
        .with_context(|| format!("binding 127.0.0.1:{} for the gateway", options.gateway_port))?;
    let mint_socket = match options.mint_socket.clone() {
        Some(path) => path,
        None => crate::pairing::mint_socket_path()?,
    };
    crate::pairing::serve(pairing, options.pair_port, mint_socket.clone()).await?;

    eprintln!(
        "agent-terminal-host: session {} | gateway 127.0.0.1:{} | pair 127.0.0.1:{} | mint {}",
        options.session,
        options.gateway_port,
        options.pair_port,
        mint_socket.display()
    );

    tokio::spawn(pump_events(host.clone()));
    tokio::spawn(pump_waiting(host.clone()));
    tokio::spawn(pump_commands(host.clone()));
    tokio::spawn(pump_subagents(host.clone()));

    loop {
        match listener.accept().await {
            Ok((stream, _)) => {
                let host = host.clone();
                tokio::spawn(async move {
                    if let Err(error) = handle_client(stream, host).await {
                        eprintln!("gateway client ended: {error:#}");
                    }
                });
            }
            Err(error) => eprintln!("gateway accept failed: {error}"),
        }
    }
}

async fn handle_client(stream: TcpStream, host: Arc<Host>) -> Result<()> {
    stream.set_nodelay(true).ok();
    let (read, mut write) = stream.into_split();
    let mut lines = BufReader::new(read).lines();

    let hello = tokio::time::timeout(Duration::from_secs(15), lines.next_line())
        .await
        .map_err(|_| anyhow!("no Hello within 15s"))?
        .context("reading Hello")?;
    let Some(hello) = hello else { return Ok(()) };
    let message: ClientMsg = match at_proto::decode_line(&hello) {
        Ok(message) => message,
        // A port scan or a health check is not a gateway client; close quietly.
        Err(_) if !hello.trim_start().starts_with('{') => return Ok(()),
        Err(error) => bail!("decoding Hello: {error}"),
    };
    match message {
        ClientMsg::Hello { proto, .. } if proto != PROTO_VERSION => {
            bail!("client speaks proto {proto}, this host speaks {PROTO_VERSION}");
        }
        ClientMsg::Hello { .. } => {}
        // not `{other:?}`: an Answer can carry a secret, and this goes to the journal
        _ => bail!("expected Hello first"),
    }

    write_message(&mut write, &host.welcome()).await?;
    write_message(&mut write, &ServerMsg::Fleet(host.fleet().await)).await?;
    for question in host.current_questions().await {
        write_message(&mut write, &ServerMsg::Asked(question)).await?;
    }
    for commands in host.commands().await {
        write_message(&mut write, &commands).await?;
    }

    let mut events = host.events.subscribe();
    // starts run off this loop: an agent takes seconds to come up, and turns must keep flowing meanwhile
    let (started_tx, mut started_rx) = tokio::sync::mpsc::unbounded_channel::<(u32, Result<PaneId, String>)>();
    let mut watched: Vec<PaneId> = Vec::new();
    let mut last_turns: HashMap<PaneId, Vec<at_proto::Turn>> = HashMap::new();
    let mut last_working: HashMap<PaneId, (Option<Busy>, Instant)> = HashMap::new();
    let mut last_subagents: HashMap<PaneId, Subagents> = HashMap::new();
    let mut ticker = tokio::time::interval(TURNS_INTERVAL);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        tokio::select! {
            broadcast = events.recv() => {
                match broadcast {
                    Ok(message) => write_message(&mut write, &message).await?,
                    Err(broadcast::error::RecvError::Lagged(skipped)) => {
                        eprintln!("gateway client lagged {skipped} messages; resending the fleet");
                        write_message(&mut write, &ServerMsg::Fleet(host.fleet().await)).await?;
                    }
                    Err(broadcast::error::RecvError::Closed) => return Ok(()),
                }
            }
            line = lines.next_line() => {
                let Some(line) = line.context("reading a client message")? else { return Ok(()) };
                let message: ClientMsg = match at_proto::decode_line(&line) {
                    Ok(message) => message,
                    Err(error) => {
                        write_message(&mut write, &ServerMsg::Refused {
                            reason: format!("unreadable message: {error}"),
                        }).await?;
                        continue;
                    }
                };
                match message {
                    ClientMsg::Hello { .. } => {}
                    ClientMsg::Watch { pane } => {
                        // A Watch asks for the whole conversation, even one
                        // already watched: the phone can't tell what it missed.
                        last_turns.remove(&pane);
                        last_working.remove(&pane);
                        last_subagents.remove(&pane);
                        if !watched.contains(&pane) {
                            watched.push(pane);
                        }
                    }
                    ClientMsg::Unwatch { pane } => {
                        watched.retain(|candidate| candidate != &pane);
                        last_turns.remove(&pane);
                        last_working.remove(&pane);
                        last_subagents.remove(&pane);
                    }
                    ClientMsg::Opened { pane, completion_seq } => {
                        host.mark_opened(&pane, completion_seq);
                        if let Err(error) = host.refresh().await {
                            eprintln!("refresh after Opened failed: {error:#}");
                        }
                    }
                    ClientMsg::Upload { name, offset, data, last } => {
                        let message = match host.uploads.write(&name, offset, &data, last).await {
                            Ok(bytes) => ServerMsg::Received { name, bytes },
                            Err(reason) => ServerMsg::UploadFailed { name, reason },
                        };
                        write_message(&mut write, &message).await?;
                    }
                    ClientMsg::Send { pane, text, media } => {
                        if let Err(error) = host.send(&pane, &text, &media).await {
                            write_message(&mut write, &ServerMsg::Refused {
                                reason: format!("sending to {} failed: {error}", pane.0),
                            }).await?;
                        }
                    }
                    ClientMsg::Start { request, workspace, kind } => {
                        let host = Arc::clone(&host);
                        let started_tx = started_tx.clone();
                        tokio::spawn(async move {
                            let result = host.start(&workspace, &kind).await;
                            let _ = started_tx.send((request, result));
                        });
                    }
                    ClientMsg::Stop { pane } => {
                        let elapsed = stops::elapsed_now(last_working.get(&pane), Instant::now());
                        if let Err(reason) = host.stop(&pane, elapsed).await {
                            write_message(&mut write, &ServerMsg::Refused { reason }).await?;
                        }
                    }
                    ClientMsg::Terminate { request, pane } => match host.terminate(&pane).await {
                        Ok(()) => {
                            // the fleet goes first, so the phone has already dropped the icon
                            write_message(&mut write, &ServerMsg::Fleet(host.fleet().await)).await?;
                            write_message(&mut write, &ServerMsg::Terminated { request, pane }).await?;
                        }
                        Err(reason) => write_message(&mut write, &ServerMsg::TerminateFailed { request, reason }).await?,
                    },
                    ClientMsg::CloseWorkspace { request, workspace } => match host.close_workspace(&workspace).await {
                        Ok(()) => {
                            write_message(&mut write, &ServerMsg::Fleet(host.fleet().await)).await?;
                            write_message(&mut write, &ServerMsg::WorkspaceClosed { request, workspace }).await?;
                        }
                        Err(reason) => write_message(&mut write, &ServerMsg::CloseWorkspaceFailed { request, reason }).await?,
                    },
                    ClientMsg::CreateWorkspace { request, cwd, label } => {
                        match host.create_workspace(&cwd, label.as_deref()).await {
                            Ok(workspace) => {
                                // the fleet goes first, so the phone already holds the row it shows
                                write_message(&mut write, &ServerMsg::Fleet(host.fleet().await)).await?;
                                write_message(&mut write, &ServerMsg::WorkspaceCreated { request, workspace }).await?;
                            }
                            Err(reason) => {
                                write_message(&mut write, &ServerMsg::CreateWorkspaceFailed { request, reason }).await?;
                            }
                        }
                    }
                    ClientMsg::Answer { pane, episode, answer } => {
                        if let Err(reason) = host.answer(&pane, episode, &answer).await {
                            write_message(&mut write, &ServerMsg::Refused { reason }).await?;
                        }
                    }
                }
            }
            Some((request, result)) = started_rx.recv() => {
                match result {
                    Ok(pane) => {
                        // the fleet goes first, so the phone already knows the pane it opens
                        write_message(&mut write, &ServerMsg::Fleet(host.fleet().await)).await?;
                        write_message(&mut write, &ServerMsg::Started { request, pane }).await?;
                    }
                    Err(reason) => write_message(&mut write, &ServerMsg::StartFailed { request, reason }).await?,
                }
            }
            _ = ticker.tick(), if !watched.is_empty() => {
                for pane in watched.clone() {
                    let Some((turns, busy, subagents)) = host.read_zen(&pane).await else { continue };
                    // the first read goes out even when empty, so a Watch always learns the list
                    if last_subagents.get(&pane) != Some(&subagents) {
                        write_message(&mut write, &ServerMsg::Subagents { pane: pane.clone(), subagents: subagents.clone() }).await?;
                        last_subagents.insert(pane.clone(), subagents);
                    }
                    let now = Instant::now();
                    if stops::working_changed(last_working.get(&pane), &busy, now) {
                        write_message(&mut write, &ServerMsg::Working { pane: pane.clone(), busy: busy.clone() }).await?;
                        last_working.insert(pane.clone(), (busy, now));
                    }
                    // An empty list goes out too: `/clear` starts a session with nothing in it.
                    if last_turns.get(&pane) != Some(&turns) {
                        write_message(&mut write, &ServerMsg::Turns {
                            pane: pane.clone(),
                            from: 0,
                            turns: turns.clone(),
                        }).await?;
                    }
                    last_turns.insert(pane, turns);
                }
            }
        }
    }
}

async fn write_message(write: &mut tokio::net::tcp::OwnedWriteHalf, message: &ServerMsg) -> Result<()> {
    let line = encode_line(message)?;
    write.write_all(line.as_bytes()).await?;
    write.flush().await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_start_is_done_once_the_agent_takes_input_or_asks_first() {
        let agent = |status: &str, ready: bool| -> AgentInfo {
            serde_json::from_value(serde_json::json!({
                "pane_id": "w1:p4", "agent": "codex", "agent_status": status, "interactive_ready": ready
            }))
            .expect("agent")
        };
        assert!(launched(&agent("idle", true), "w1:p4", "codex"));
        assert!(launched(&agent("blocked", false), "w1:p4", "codex"), "a trust or update prompt");
        assert!(!launched(&agent("working", false), "w1:p4", "codex"), "still starting");
        assert!(!launched(&agent("idle", true), "w1:p5", "codex"));
        assert!(!launched(&agent("idle", true), "w1:p4", "claude"));
    }

    #[test]
    fn mirror_argv_is_absolute_and_names_the_pane_slot() {
        let argv = mirror_argv("at-test");
        assert!(argv[0].starts_with('/'), "{}", argv[0]);
        assert_eq!(argv[1], "mirror");
        assert_eq!(argv[2], "{pane}");
        assert_eq!(argv[3], "--session");
        assert_eq!(argv[4], "at-test");
    }

    #[test]
    fn subscriptions_include_every_pane_status_stream() {
        let subscriptions = subscription_set(&["w1:p1".into(), "w1:p2".into()]);
        let status: Vec<&Value> = subscriptions
            .iter()
            .filter(|value| value["type"] == json!("pane.agent_status_changed"))
            .collect();
        assert_eq!(status.len(), 2);
        assert_eq!(status[0]["pane_id"], json!("w1:p1"));
    }

    #[test]
    fn a_new_workspace_needs_a_folder_that_exists_here() {
        let dir = std::env::temp_dir().join(format!("at-wsfolder-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("proj")).expect("mkdir");
        std::fs::write(dir.join("note"), b"x").expect("write");
        let home = Some(dir.as_path());
        assert_eq!(workspace_folder("~/proj", home, "devbox"), Ok(dir.join("proj")));
        assert_eq!(workspace_folder("~", home, "devbox"), Ok(dir.clone()));
        let absolute = dir.join("proj").to_string_lossy().into_owned();
        assert_eq!(workspace_folder(&absolute, home, "devbox"), Ok(dir.join("proj")));
        assert_eq!(workspace_folder("~/nope", home, "devbox"), Err("no folder ~/nope on devbox".into()));
        assert_eq!(workspace_folder("~/note", home, "devbox"), Err("~/note is a file, not a folder".into()));
        assert_eq!(workspace_folder("proj", home, "devbox"), Err("proj is not a full path; start it with ~/ or /".into()));
        assert_eq!(workspace_folder("~bob/x", home, "devbox"), Err("~bob/x can't be read on devbox".into()));
        assert_eq!(workspace_folder("  ", home, "devbox"), Err("no folder given".into()));
        std::fs::remove_dir_all(&dir).expect("cleanup");
    }

    #[test]
    fn only_an_agent_pane_can_be_terminated() {
        let pane = PaneId("w1:p2".into());
        let agent = PaneKind::Agent {
            harness: Harness::Other("claude".into()),
            status: AgentStatus::Idle,
            completion_seq: 0,
            state_change_seq: 0,
        };
        assert_eq!(terminable(Some(&agent), &pane), Ok(()));
        assert_eq!(terminable(Some(&PaneKind::Shell), &pane), Err("w1:p2 is a shell, not an agent".into()));
        assert_eq!(terminable(None, &pane), Err("w1:p2 is not in this session".into()));
    }

    #[test]
    fn a_blocked_agent_only_matches_its_own_episode() {
        let kind = PaneKind::Agent {
            harness: Harness::Hermes,
            status: AgentStatus::Blocked,
            completion_seq: 3,
            state_change_seq: 7,
        };
        assert!(is_blocked_episode(&kind, 7));
        assert!(!is_blocked_episode(&kind, 8));
        let idle = PaneKind::Agent {
            harness: Harness::Hermes,
            status: AgentStatus::Idle,
            completion_seq: 3,
            state_change_seq: 7,
        };
        assert!(!is_blocked_episode(&idle, 7));
        assert!(!is_blocked_episode(&PaneKind::Shell, 7));
    }

    #[test]
    fn a_published_question_resolves_when_the_pane_leaves_the_episode() {
        let blocked = Fleet {
            revision: Revision(1),
            workspaces: vec![at_proto::Workspace {
                id: WorkspaceId("w1".into()),
                label: "at".into(),
                repo: None,
                linked_worktree: false,
                path: None,
                panes: vec![Pane {
                    id: PaneId("w1:p1".into()),
                    tab: 1,
                    kind: PaneKind::Agent {
                        harness: Harness::Hermes,
                        status: AgentStatus::Blocked,
                        completion_seq: 4,
                        state_change_seq: 9,
                    },
                    title: "task".into(),
                    size: None,
                    seen: true,
                    subagents: 0,
                }],
            }],
        };
        let mut asked = HashMap::new();
        asked.insert(PaneId("w1:p1".into()), 9_u64);
        assert!(resolved_questions(&asked, &blocked).is_empty(), "still blocked in 9");

        let mut idle = blocked.clone();
        if let PaneKind::Agent { status, .. } = &mut idle.workspaces[0].panes[0].kind {
            *status = AgentStatus::Idle;
        }
        assert_eq!(resolved_questions(&asked, &idle), vec![(PaneId("w1:p1".into()), 9)]);

        let gone = Fleet { revision: Revision(2), workspaces: Vec::new() };
        assert_eq!(resolved_questions(&asked, &gone).len(), 1, "a closed pane resolves its question");
    }
}
