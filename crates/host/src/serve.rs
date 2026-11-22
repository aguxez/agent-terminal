//! `serve`: herdr client, gateway server and pairing server.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};
use at_harness::{with_hints, Adapter, AnswerError, KeyAction, PaneView};
use at_proto::{
    encode_line, AgentStatus, Answer, Busy, ClientMsg, Fleet, Harness, Pane, PaneId, PaneKind, Question,
    Processes, Revision, SentFile, ServerMsg, SlashCommand, Subagents, Turn, WorkspaceId, PROTO_VERSION,
};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, RwLock, Semaphore};

use crate::adapters;
use crate::attachments;
use crate::asked::Asked;
use crate::checkout::Checkouts;
use crate::fleet::{self, Seen};
use crate::launch;
use crate::runtime::core::{hc, CoreRuntime};
use crate::runtime::tui::TuiRuntime;
use crate::runtime::{code_of, Refusal, Runtime, RuntimeAgent, RuntimeFleet, Status};
use crate::pairing::{HostIdentity, Pairing};
use crate::sent_media::SentMedia;
use crate::failures::{Failures, Read};
use crate::follow::Follow;
use crate::stops::{self, Stops};
use crate::uploads::Uploads;
use crate::runtime::tui::sessions::Sessions;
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
/// How long a sent message may sit in the composer before Enter is pressed
/// again, and how often the composer is read meanwhile.
const SUBMIT_PATIENCE: Duration = Duration::from_millis(1500);
const SUBMIT_POLL: Duration = Duration::from_millis(200);
/// How long an answered pane is watched for its next question, and how often.
const FOLLOW_PATIENCE: Duration = Duration::from_millis(1500);
const FOLLOW_POLL: Duration = Duration::from_millis(150);
const SHELL_READY_TIMEOUT: Duration = Duration::from_secs(10);
/// A slash list older than this is re-read while a phone is connected, so a skill
/// installed meanwhile shows up without the host reading one on a timer.
const COMMANDS_STALE: Duration = Duration::from_secs(300);
/// How often the harness binaries and skill folders are checked for a change.
const COMMANDS_CHECK: Duration = Duration::from_secs(30);
/// herdr's unit can start after this one, so a missing socket is retried with a
/// backoff up to this gap; an outage is reported this often, not per attempt.
const HERDR_RETRY_MAX: Duration = Duration::from_secs(15);
const HERDR_REPORT: Duration = Duration::from_secs(30);
/// What runs beside a watched pane's agent, sent to zen as one message.
type Background = (Subagents, Processes);

/// How often every agent pane is read for its subagents, which no herdr event announces.
const SUBAGENTS_INTERVAL: Duration = Duration::from_secs(3);
/// A gateway line is one message, and the largest message the contract has is
/// an `Upload` carrying a whole `UPLOAD_CHUNK` as base64 (4 bytes per 3) plus
/// its JSON. Anything longer is not a message and is never buffered.
const MAX_LINE: usize = at_proto::UPLOAD_CHUNK / 3 * 4 + 64 * 1024;
/// Before `Hello` the only legal line is a two-word JSON object, so a bigger
/// one is a scanner or a broken client, not a phone.
const MAX_HELLO_LINE: usize = 4 * 1024;
/// Panes one connection may watch: the zen ticker re-reads each of them every
/// `TURNS_INTERVAL`, and a phone opens a handful of terminals, not dozens.
const MAX_WATCHED: usize = 64;
/// Gateway clients served at once; each one holds a socket and its fd.
const MAX_CLIENTS: usize = 64;

/// A start's name is unique per session; after this many collisions the next
/// start is left for the phone to retry rather than renamed forever.
const NAME_ATTEMPTS: usize = 8;

/// The harness whose tools run in its own gateway process, so it never sees the
/// folder or the environment the runtime started its terminal with.
const HERMES: &str = "hermes";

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
    /// The session lives in herdr-core rather than the Herdr TUI server.
    pub core: bool,
    pub mint_socket: Option<PathBuf>,
    pub osewa_bin: Option<PathBuf>,
    pub server_key: Option<String>,
    /// Marks this host's enrollments as test devices, e.g. `at-dev-`.
    pub device_prefix: Option<String>,
    /// The local Board this host binds agents to, if any.
    pub board_url: Option<String>,
    /// The Board CLI used to renew claims (`vb` when not given).
    pub board_cli: Option<PathBuf>,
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
    snapshot: RuntimeFleet,
    fleet: Fleet,
    asked: Asked,
}

impl Default for State {
    fn default() -> Self {
        Self {
            snapshot: RuntimeFleet::default(),
            fleet: Fleet { revision: Revision(0), workspaces: Vec::new() },
            asked: Asked::default(),
        }
    }
}

/// The last slash list read per harness, shared by every session a host serves.
type SlashLists = Arc<RwLock<Vec<(Harness, Vec<SlashCommand>)>>>;

pub struct Host {
    runtime: Arc<dyn Runtime>,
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
    /// one start at a time until herdr took a name, so two cannot pick the same one
    starting: tokio::sync::Mutex<()>,
    events: broadcast::Sender<ServerMsg>,
    stops: Mutex<Stops>,
    failures: Mutex<Failures>,
    /// whether each watched pane's turns keep up with its agent
    follow: Mutex<Follow>,
    sent_media: Mutex<SentMedia>,
    /// The last slash list read per harness; one list for every session served.
    commands: SlashLists,
    uploads: Uploads,
    /// live subagents per agent pane, as last read; a pane with none is absent
    subagents: Mutex<HashMap<PaneId, u32>>,
    /// git's answer for the folders herdr names no checkout for
    checkouts: Checkouts,
    /// The board the agents this host starts are bound to, when one is set.
    board: Option<crate::board::client::Client>,
}

impl Host {
    fn new(
        runtime: Arc<dyn Runtime>,
        session: String,
        host_name: String,
        uploads: Uploads,
        commands: SlashLists,
        board: Option<crate::board::client::Client>,
    ) -> Self {
        let (events, _) = broadcast::channel(256);
        Self {
            mirror_argv: mirror_argv(&session, &*runtime),
            runtime,
            session,
            host_name,
            revision: AtomicU64::new(0),
            seen: Mutex::new(Seen::default()),
            state: RwLock::new(State::default()),
            waiting: Mutex::new(Waiting::default()),
            refreshing: tokio::sync::Mutex::new(()),
            starting: tokio::sync::Mutex::new(()),
            events,
            stops: Mutex::new(Stops::default()),
            failures: Mutex::new(Failures::default()),
            follow: Mutex::new(Follow::default()),
            sent_media: Mutex::new(SentMedia::default()),
            commands,
            uploads,
            subagents: Mutex::new(HashMap::new()),
            checkouts: Checkouts::default(),
            board,
        }
    }

    /// Another session on the same host machine, sharing the uploads folder and the slash lists.
    pub(crate) fn sibling(&self, runtime: Arc<dyn Runtime>, session: String) -> Self {
        Self::new(
            runtime,
            session,
            self.host_name.clone(),
            self.uploads.clone(),
            self.commands.clone(),
            self.board.clone(),
        )
    }

    pub(crate) fn session(&self) -> &str {
        &self.session
    }

    /// The terminals as the runtime reports them, labels included, for the
    /// board's glue. A terminal somebody started by hand is in here too.
    pub(crate) async fn runtime_fleet(&self) -> Result<RuntimeFleet> {
        self.runtime.snapshot().await
    }

    /// Type one line into an agent's composer the way the phone's composer does:
    /// through its harness's adapter, refused while it asks a question, with
    /// Enter pressed again when the harness drops it (Hermes does, right after
    /// it starts).
    pub(crate) async fn ring(&self, pane: &str, line: &str) -> Result<()> {
        self.send(&PaneId(pane.to_owned()), line, &[], &[]).await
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
        let pane = self.runtime.pane(pane_id).await?;
        let text = self.runtime.screen(pane_id).await?;
        let (agent_name, session) = {
            let state = self.state.read().await;
            let agent = state.snapshot.agents.iter().find(|agent| agent.pane_id == pane_id);
            (agent.and_then(|agent| agent.name.clone()), agent.and_then(|agent| agent.session.clone()))
        };
        let cwd = pane.foreground_cwd.or(pane.cwd).unwrap_or_default();
        let title = pane.title.or(pane.raw_title).or(pane.label).unwrap_or_default();
        Ok(Screen { herdr_session: self.runtime.scope(&self.session), pane_id: pane.id, cwd, agent_name, session, title, text })
    }

    pub(crate) async fn fleet(&self) -> Fleet {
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
        let snapshot = self.runtime.snapshot().await?;
        let revision = self.next_revision();
        let mut built = fleet::build(&snapshot, &self.seen_snapshot(), revision);
        self.checkouts.fill(&mut built).await;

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
            let blocked = blocked_panes(&built);
            for (pane, _) in &resolved {
                state.asked.remove(pane);
            }
            let now = Instant::now();
            let asked_by_fallback = fallback
                .into_iter()
                .filter(|(_, _, question)| state.asked.is_new(question, now))
                .collect::<Vec<_>>();
            for (_, _, question) in &asked_by_fallback {
                state.asked.show(question.clone());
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
        // every blocked pane is read, not only new episodes: a batch of questions
        // moves on to the next one while herdr stays in the same blocked episode
        for (pane, episode, adapter) in blocked {
            let Ok(screen) = self.screen(&pane.0).await else { continue };
            let Some(question) = adapter.question(&screen.view(), episode) else { continue };
            {
                let mut state = self.state.write().await;
                if !state.asked.is_new(&question, Instant::now()) {
                    continue;
                }
                state.asked.show(question.clone());
            }
            self.publish(ServerMsg::Asked(question));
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

    /// Whether a working Hermes pane still needs the fallback's periodic read,
    /// or a blocked pane may move on to its next question.
    async fn waiting_in_use(&self) -> bool {
        let fleet = self.fleet().await;
        if !blocked_panes(&fleet).is_empty() {
            return true;
        }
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
                KeyAction::Text(text) => self.runtime.type_raw(&pane.0, &text).await?,
                KeyAction::Keys(keys) => self.runtime.press(&pane.0, &keys).await?,
                KeyAction::Paste(text) => self.runtime.type_input(&pane.0, &format!("\x1b[200~{text}\x1b[201~")).await?,
                KeyAction::Wait(pause) => tokio::time::sleep(pause).await,
            }
        }
        Ok(())
    }

    /// Answer a blocked agent, but only if it is still blocked in that episode.
    /// herdr is asked again rather than trusted from the last snapshot: a
    /// question the phone answered from a stale fleet would otherwise take the
    /// keys of an agent that has moved on.
    async fn answer(&self, pane: &PaneId, episode: u64, answer: &Answer) -> Result<(), String> {
        let kind = self.live_kind(pane).await?;
        if !is_blocked_episode(&kind, episode) {
            return Err(format!("{} is not blocked in episode {episode} any more", pane.0));
        }
        let adapter = adapters::for_pane(&kind).ok_or_else(|| format!("{} has no adapter to answer it", pane.0))?;
        let screen = self
            .screen(&pane.0)
            .await
            .map_err(|error| format!("could not read {}: {error}", pane.0))?;
        // the keys go to whatever the screen asks now, so an answer to a question
        // the pane has moved past would land on the next one
        let on_screen = adapter.question(&screen.view(), episode);
        let moved_on = {
            let state = self.state.read().await;
            state
                .asked
                .current(pane)
                .is_some_and(|shown| shown.episode == episode && on_screen.as_ref().is_some_and(|read| read != shown))
        };
        if moved_on {
            if let Err(error) = self.refresh().await {
                eprintln!("refresh after a stale answer failed: {error:#}");
            }
            return Err(format!("the question on {} changed before the answer arrived", pane.0));
        }
        let actions = adapter.answer(&screen.view(), answer).map_err(|error| match error {
            AnswerError::NoQuestion => format!("no question readable on {} in episode {episode}", pane.0),
            AnswerError::Mismatch => format!("that answer does not fit the question on {}", pane.0),
        })?;
        self.run_actions(pane, actions)
            .await
            .map_err(|error| format!("sending the answer failed: {error}"))?;
        self.publish(ServerMsg::Resolved { pane: pane.clone(), episode });
        self.state.write().await.asked.answered(pane, Instant::now());
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after an answer failed: {error:#}");
        }
        Ok(())
    }

    /// Watch a just-answered pane until its screen leaves that question, then
    /// refresh, so the next question of a batch shows without waiting for the
    /// periodic read.
    async fn follow_answer(&self, pane: &PaneId) {
        let Some(answered) = self.state.read().await.asked.current(pane).cloned() else { return };
        let Some(adapter) = self.pane(pane).await.and_then(|(found, _)| adapters::for_pane(&found.kind)) else {
            return;
        };
        let deadline = Instant::now() + FOLLOW_PATIENCE;
        while Instant::now() < deadline {
            tokio::time::sleep(FOLLOW_POLL).await;
            let Ok(screen) = self.screen(&pane.0).await else { return };
            if adapter.question(&screen.view(), answered.episode).as_ref() != Some(&answered) {
                break;
            }
        }
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after following an answer failed: {error:#}");
        }
    }

    /// Type a message into an agent. A shell, a pane this session no longer
    /// has, or an agent waiting on a question is refused: the phone opens
    /// shells raw and answers questions with `Answer`, so any of those here is
    /// a stale picture, and typing into it would run a chat message as shell
    /// commands or press Enter on the ask.
    async fn send(&self, pane: &PaneId, text: &str, media: &[String], files: &[SentFile]) -> Result<()> {
        let attached = attachments::attached(&self.uploads, media, files).map_err(|reason| anyhow!(reason))?;
        let kind = self.live_kind(pane).await.map_err(|reason| anyhow!(reason))?;
        if let PaneKind::Agent { status: AgentStatus::Blocked, .. } = kind {
            bail!("{} is waiting on a question; answer it instead of sending", pane.0);
        }
        match adapters::for_pane(&kind) {
            Some(adapter) if attached.is_empty() => {
                self.run_actions(pane, adapter.prompt(text)).await?;
                self.confirm_sent(pane, adapter, text).await
            }
            Some(adapter) => {
                self.run_actions(pane, adapter.prompt_with_media(text, &attached)).await?;
                self.confirm_sent(pane, adapter, &attachments::unsent_text(text, &attached)).await?;
                let sent = attachments::sent(media, &attached);
                self.lock_sent_media().sent(pane, text, &sent);
                Ok(())
            }
            None => self.runtime.prompt(&pane.0, &with_hints(text, &attached)).await,
        }
    }

    /// A harness can drop an Enter without a sign (a TUI busy closing a turn,
    /// a caption it has not taken in yet), which leaves the message in its
    /// composer while the phone waits for it. Reads the composer back, presses
    /// Enter once more, then gives up and says so. A composer the adapter
    /// cannot read counts as sent.
    async fn confirm_sent(&self, pane: &PaneId, adapter: &dyn Adapter, text: &str) -> Result<()> {
        for again in [true, false] {
            let deadline = Instant::now() + SUBMIT_PATIENCE;
            loop {
                tokio::time::sleep(SUBMIT_POLL).await;
                let Ok(screen) = self.screen(&pane.0).await else { return Ok(()) };
                match adapter.unsent(&screen.view(), text) {
                    None | Some(false) => return Ok(()),
                    Some(true) if Instant::now() < deadline => {}
                    Some(true) => break,
                }
            }
            if again {
                self.runtime.press(&pane.0, &["enter".to_owned()]).await?;
            }
        }
        bail!("the message is still in {}'s composer: the agent did not take Enter", pane.0)
    }

    /// The pane's kind as herdr reports it now, not as the last snapshot did.
    /// Refusals name what herdr has instead, because the phone shows the reason.
    async fn live_kind(&self, pane: &PaneId) -> Result<PaneKind, String> {
        match self.runtime.agent(&pane.0).await {
            Ok(Some(agent)) => Ok(fleet::kind_of(&agent)),
            Ok(None) => Err(match self.runtime.pane(&pane.0).await {
                Ok(_) => format!("{} is a shell, not an agent; shells open raw", pane.0),
                Err(_) => format!("{} is not in this session", pane.0),
            }),
            Err(error) => Err(format!("could not read {}: {error:#}", pane.0)),
        }
    }

    fn lock_sent_media(&self) -> std::sync::MutexGuard<'_, SentMedia> {
        self.sent_media.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn lock_failures(&self) -> std::sync::MutexGuard<'_, Failures> {
        self.failures.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn lock_follow(&self) -> std::sync::MutexGuard<'_, Follow> {
        self.follow.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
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

    /// The zen turns, the status rule, the subagents and the background
    /// processes, from one read of the pane.
    async fn read_zen(&self, pane: &PaneId) -> Option<(Vec<Turn>, Option<Busy>, Background)> {
        let kind = self.pane(pane).await?.0.kind;
        let adapter = adapters::for_pane(&kind)?;
        let working = matches!(kind, PaneKind::Agent { status: AgentStatus::Working, .. });
        let screen = self.screen(&pane.0).await.ok()?;
        let view = screen.view();
        let queued = adapter.queued(&view);
        // Both store reads are SQLite over a file the user's Hermes is writing,
        // and a big transcript takes hundreds of milliseconds: keep them off
        // this task's worker, and read the pane's process once for both.
        let (screen_text, herdr_session, pane_id, cwd, title) =
            (view.screen.to_owned(), view.herdr_session.to_owned(), view.pane_id.to_owned(), view.cwd.to_owned(), view.title.to_owned());
        let (agent_name, session) = (view.agent_name.map(str::to_owned), view.session.map(str::to_owned));
        let (session, turns, processes) = tokio::task::spawn_blocking(move || {
            let view = PaneView {
                herdr_session: &herdr_session,
                pane_id: &pane_id,
                cwd: &cwd,
                agent_name: agent_name.as_deref(),
                session: session.as_deref(),
                title: &title,
                screen: &screen_text,
            };
            (adapter.session_id(&view), adapter.turns(&view), adapter.processes(&view))
        })
        .await
        .ok()?;
        let read_session = session.clone();
        let read = Read { session, failure: adapter.failure(&view), at: crate::pairing::now_secs() };
        let turns = self.lock_failures().apply(pane, turns?, queued, read);
        let turns = self.lock_sent_media().apply(pane, turns);
        let busy = adapter.working(&view);
        let turns = self.lock_stops().apply(pane, turns, queued, busy.as_ref());
        let (turns, behind) = self.lock_follow().apply(pane, turns, queued, working, Instant::now());
        if behind {
            eprintln!(
                "zen behind: {} ({:?}, session {}) worked a turn that left its turns unchanged; the chat now says so",
                pane.0,
                adapter.harness(),
                read_session.as_deref().unwrap_or("unknown"),
            );
        }
        Some((turns, busy, (adapter.subagents(&view), processes)))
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
        self.runtime
            .close_pane(&pane.0)
            .await
            .map_err(|error| format!("closing {} failed: {error:#}", pane.0))?;
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a terminate failed: {error:#}");
        }
        Ok(())
    }

    async fn close_workspace(&self, workspace: &WorkspaceId) -> Result<(), String> {
        self.runtime.close_workspace(&workspace.0).await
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
            .runtime
            .create_workspace(&folder.to_string_lossy(), label)
            .await
            .map_err(|error| format!("{error:#}"))?;
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a workspace create failed: {error:#}");
        }
        Ok(WorkspaceId(id))
    }

    /// Branch a project's main checkout into a new worktree, and with `start`
    /// launch that agent in the worktree's first pane. The worktree stays when
    /// the agent does not come up: it is made, and its shell is still useful.
    async fn create_worktree(
        &self,
        workspace: &WorkspaceId,
        branch: &str,
        base: Option<&str>,
        start: Option<&str>,
    ) -> Result<WorktreeMade, String> {
        let branch = branch.trim();
        if branch.is_empty() {
            return Err("no branch given".into());
        }
        let base = base.map(str::trim).filter(|base| !base.is_empty());
        let launcher = match start {
            Some(kind) => Some(launch::find(kind).ok_or_else(|| format!("{kind} is not an agent this host starts"))?),
            None => None,
        };
        {
            let state = self.state.read().await;
            let found = state
                .fleet
                .workspaces
                .iter()
                .find(|candidate| &candidate.id == workspace)
                .ok_or_else(|| format!("workspace {} is not in this session", workspace.0))?;
            if found.repo.is_none() || found.linked_worktree {
                return Err(format!("{} is not a project's main git checkout", found.label));
            }
        }
        let (made, pane) = self
            .runtime
            .create_worktree(&workspace.0, branch, base)
            .await
            .map_err(|error| format!("{error:#}"))?;
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a worktree create failed: {error:#}");
        }
        let made = WorkspaceId(made);
        let Some(launcher) = launcher else {
            return Ok(WorktreeMade { workspace: made, pane: None, start_failed: None });
        };
        let kind = launcher.kind.as_str();
        let channel = self.channel_of(&made).await;
        let launched = {
            let _serial = self.starting.lock().await;
            let taken = self.taken_names().await;
            self.start_when_shell_ready(kind, &pane, &launcher.args, taken, channel.as_deref(), None)
                .await
                .map_err(|error| format!("{kind} did not start: {error:#}"))
        };
        let ready = match launched {
            Ok(name) => {
                let ready = self.wait_ready(&pane, kind).await;
                if ready.is_ok() {
                    self.greet(&pane, kind, self.binding_for(&name, channel.as_deref())).await;
                }
                ready
            }
            Err(error) => Err(error),
        };
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after starting in a worktree failed: {error:#}");
        }
        Ok(match ready {
            Ok(()) => WorktreeMade { workspace: made, pane: Some(PaneId(pane)), start_failed: None },
            Err(reason) => WorktreeMade { workspace: made, pane: None, start_failed: Some(reason) },
        })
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
            phone_sizing: self.runtime.phone_sizing(&self.session),
            launchers: adapters::launchers(),
        }
    }

    /// Start a launcher's agent in a new tab at the workspace's folder; returns its pane.
    async fn start(&self, workspace: &WorkspaceId, kind: &str) -> Result<PaneId, String> {
        let channel = self.channel_of(workspace).await;
        let path = {
            let state = self.state.read().await;
            state
                .fleet
                .workspaces
                .iter()
                .find(|candidate| &candidate.id == workspace)
                .map(|found| found.path.clone())
                .ok_or_else(|| format!("workspace {} is not in this session", workspace.0))?
        };
        let launched = self
            .open_agent(kind, &workspace.0, path.as_deref(), channel.as_deref(), None, None)
            .await?;
        if let Err(error) = self.wait_ready(&launched.pane, kind).await {
            // The tab stays: herdr may only be slow, and closing it would end an
            // agent that is starting. The refresh puts it in this client's fleet,
            // so the phone holds the pane the answer says it left open.
            if let Err(refresh) = self.refresh().await {
                eprintln!("refresh after a slow start failed: {refresh:#}");
            }
            return Err(error);
        }
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a start failed: {error:#}");
        }
        self.greet(&launched.pane, kind, self.binding_for(&launched.name, channel.as_deref())).await;
        Ok(PaneId(launched.pane))
    }

    /// Start a board worker under its lead, in the tree the host made for it.
    ///
    /// Its labels are the tree (a workspace of its own in the fleet) and the
    /// lead's channel — never a channel derived from its folder — and its
    /// profile is fixed by its branch. Once it is idle the doorbell rings it
    /// for the task like any other terminal.
    pub(crate) async fn start_worker(
        &self,
        lead: &str,
        kind: &str,
        channel: &str,
        tree: &crate::board::worktree::Made,
    ) -> Result<PaneId, String> {
        let launched = self
            .open_agent(kind, &tree.path, Some(&tree.path), Some(channel), Some(lead), Some(&tree.profile))
            .await?;
        if let Err(error) = self.wait_ready(&launched.pane, kind).await {
            // A boot the host stopped watching is not a boot that failed: the
            // pane and its tree stay, and the next refresh shows it if it comes.
            if let Err(refresh) = self.refresh().await {
                eprintln!("refresh after a slow worker start failed: {refresh:#}");
            }
            return Err(error);
        }
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a worker start failed: {error:#}");
        }
        self.greet(&launched.pane, kind, self.binding_for(&launched.name, Some(channel))).await;
        Ok(PaneId(launched.pane))
    }

    /// Open a tab at `cwd` in `workspace` and start `kind` in it, under the
    /// `starting` serial. `profile` fixes the agent's name: a worker's branch
    /// already carries it, so a name the runtime has taken is an error there
    /// rather than a rename.
    async fn open_agent(
        &self,
        kind: &str,
        workspace: &str,
        cwd: Option<&str>,
        channel: Option<&str>,
        parent: Option<&str>,
        profile: Option<&str>,
    ) -> Result<Launched, String> {
        let launcher = launch::find(kind).ok_or_else(|| format!("{kind} is not an agent this host starts"))?;
        // Agent names are unique per session and two phones can start at once:
        // hold the serial until herdr took a name, which is also when the name
        // stops being free. Readiness is waited for outside it, so two starts
        // in different workspaces still come up together.
        let _serial = self.starting.lock().await;
        let taken = self.taken_names().await;
        let (tab, pane) = self
            .runtime
            .create_tab(workspace, cwd, kind, parent)
            .await
            .map_err(|error| format!("could not open a tab: {error:#}"))?;
        match self.start_when_shell_ready(kind, &pane, &launcher.args, taken, channel, profile).await {
            Ok(name) => Ok(Launched { pane, name }),
            Err(error) => {
                // an empty tab left behind would read as a stray shell on Home
                if let Err(close) = self.runtime.close_tab(&tab).await {
                    eprintln!("closing tab {tab} after a failed start failed: {close:#}");
                }
                Err(format!("{kind} did not start: {error:#}"))
            }
        }
    }

    /// The binding the runtime was told to start `profile` with, so the same
    /// thing can be said to a harness that cannot read it off its terminal.
    fn binding_for(&self, profile: &str, channel: Option<&str>) -> Option<crate::board::Binding> {
        let board = self.board.as_ref()?;
        let channel = channel?;
        Some(crate::board::Binding { url: board.url().to_owned(), profile: profile.to_owned(), channel: channel.to_owned() })
    }

    /// Say what a harness whose tools run outside its terminal cannot see: its
    /// board profile and the folder to work in (`first_prompt`). One prompt,
    /// once the agent is ready to take it.
    async fn greet(&self, pane: &str, kind: &str, binding: Option<crate::board::Binding>) {
        if kind != HERMES {
            return;
        }
        let Some(binding) = binding else { return };
        let folder = match self.runtime.pane(pane).await {
            Ok(terminal) => terminal.foreground_cwd.or(terminal.cwd).unwrap_or_default(),
            Err(error) => {
                eprintln!("reading {pane} for its folder failed: {error:#}");
                return;
            }
        };
        if folder.is_empty() {
            return;
        }
        if let Err(error) = self.ring(pane, &first_prompt(&binding, &folder)).await {
            eprintln!("telling {kind} in {pane} its board profile failed: {error:#}");
        }
    }

    /// Every agent name in the session, as herdr has them now.
    pub(crate) async fn taken_names(&self) -> Vec<String> {
        self.runtime
            .snapshot()
            .await
            .map(|snapshot| snapshot.agents.iter().filter_map(|agent| agent.name.clone()).collect())
            .unwrap_or_default()
    }

    /// The channel the agents in `workspace` serve, when a board is set.
    async fn channel_of(&self, workspace: &WorkspaceId) -> Option<String> {
        self.board.as_ref()?;
        let state = self.state.read().await;
        let found = state.fleet.workspaces.iter().find(|candidate| &candidate.id == workspace)?;
        Some(crate::board::channel::of(found.repo.as_deref(), &found.label, found.path.as_deref()))
    }

    /// A new tab's shell needs a moment to reach its prompt, so herdr answers
    /// `agent_pane_busy` for a while, and a name another start took meanwhile
    /// comes back as `agent_name_taken`: only those two are retried, the second
    /// with the next free name unless `profile` fixed one.
    async fn start_when_shell_ready(
        &self,
        kind: &str,
        pane: &str,
        args: &[String],
        mut taken: Vec<String>,
        channel: Option<&str>,
        profile: Option<&str>,
    ) -> Result<String> {
        let deadline = Instant::now() + SHELL_READY_TIMEOUT;
        let mut collisions = 0;
        loop {
            let name = match profile {
                Some(profile) => profile.to_owned(),
                None => launch::free_name(kind, taken.iter().map(String::as_str)),
            };
            // The profile is the name herdr gives this agent, so `codex`, then
            // `codex-2`: two workers in a channel must not write as one.
            let binding = self.board.as_ref().zip(channel).map(|(board, channel)| crate::board::Binding {
                url: board.url().to_owned(),
                profile: name.clone(),
                channel: channel.to_owned(),
            });
            match self.runtime.start_agent(&name, kind, pane, args, binding.as_ref()).await {
                Ok(()) => return Ok(name),
                Err(error) if code_of(&error) == Some(&Refusal::AgentPaneBusy) && Instant::now() < deadline => {
                    tokio::time::sleep(START_READY_POLL).await;
                }
                Err(error) if profile.is_none() && code_of(&error) == Some(&Refusal::AgentNameTaken) && collisions < NAME_ATTEMPTS => {
                    collisions += 1;
                    taken.push(name);
                    taken.extend(self.taken_names().await);
                }
                Err(error) => return Err(error),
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
                .runtime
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

/// A tab the host opened with an agent starting in it, and the name the
/// runtime took for that agent (which is its board profile).
struct Launched {
    pane: String,
    name: String,
}

/// A worktree herdr made, and the agent started in it when one was asked for.
#[derive(Debug, Clone, PartialEq, Eq)]
struct WorktreeMade {
    workspace: WorkspaceId,
    pane: Option<PaneId>,
    start_failed: Option<String>,
}

/// The started agent can take input, or waits on a question the phone can answer.
fn launched(agent: &RuntimeAgent, pane: &str, kind: &str) -> bool {
    agent.pane_id == pane && agent.kind.as_deref() == Some(kind) && (agent.interactive_ready || agent.status == Status::Blocked)
}

/// What a Hermes agent is told once it is ready, and no other harness: Hermes
/// runs its tools in its own gateway process, so its terminal's folder and the
/// `BOARD_PROFILE` the runtime started it with never reach it. Every other
/// harness inherits both from the terminal it runs in.
fn first_prompt(binding: &crate::board::Binding, folder: &str) -> String {
    format!(
        "You are board profile {}. Work in {folder}. The board is at {}; pass --as {} to every vb command.",
        binding.profile, binding.url, binding.profile
    )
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
fn resolved_questions(asked: &Asked, state: &Fleet) -> Vec<(PaneId, u64)> {
    asked
        .episodes()
        .filter(|(pane, episode)| match find_pane(state, pane) {
            Some((pane, _)) => !is_blocked_episode(&pane.kind, *episode),
            None => true,
        })
        .map(|(pane, episode)| (pane.clone(), episode))
        .collect()
}

/// osewa runs sessions with a minimal PATH, so the mirror argv is absolute.
fn mirror_argv(session: &str, runtime: &dyn Runtime) -> Vec<String> {
    let exe = std::env::current_exe()
        .map(|path| path.display().to_string())
        .unwrap_or_else(|_| "agent-terminal-host".to_owned());
    let mut argv = vec![exe, "mirror".to_owned(), "{pane}".to_owned(), "--session".to_owned(), session.to_owned()];
    argv.extend(runtime.mirror_args(session));
    argv
}

/// Reconnect pacing for the event stream. A herdr that stops answering must
/// cost one attempt and at most one log line every half minute, not two of
/// each per second.
struct Reconnect {
    delay: Duration,
    failures: u32,
    logged_at: Option<Instant>,
}

impl Reconnect {
    const FIRST: Duration = Duration::from_millis(500);
    const LONGEST: Duration = Duration::from_secs(4);
    const LOG_EVERY: Duration = Duration::from_secs(30);

    fn new() -> Self {
        Self { delay: Self::FIRST, failures: 0, logged_at: None }
    }

    /// Count a failed attempt: the pause before the next one, and how many
    /// failures there have been when this one is worth a line.
    fn failed(&mut self, at: Instant) -> (Duration, Option<u32>) {
        self.failures += 1;
        let due = self.logged_at.is_none_or(|logged| at.saturating_duration_since(logged) >= Self::LOG_EVERY);
        let note = if due {
            self.logged_at = Some(at);
            Some(self.failures)
        } else {
            None
        };
        let delay = self.delay;
        self.delay = (self.delay * 2).min(Self::LONGEST);
        (delay, note)
    }

    /// A subscription that came up: how many failures it ends, if any.
    fn recovered(&mut self) -> Option<u32> {
        let failures = std::mem::take(&mut self.failures);
        self.delay = Self::FIRST;
        self.logged_at = None;
        (failures > 0).then_some(failures)
    }
}

/// Keep one event subscription alive and resync when the pane set changes.
async fn pump_events(host: Arc<Host>) {
    let mut reconnect = Reconnect::new();
    loop {
        let subscribed: HashSet<String> = {
            let state = host.state.read().await;
            state.snapshot.panes.iter().map(|pane| pane.id.clone()).collect()
        };
        let stream = match host.runtime.subscribe(&subscribed.iter().cloned().collect::<Vec<_>>()).await {
            Ok(stream) => stream,
            Err(error) => {
                // The set came from the last snapshot: a pane that closed
                // meanwhile makes herdr refuse the whole set, and retrying that
                // same set forever would freeze the fleet (no changed, no
                // resolved, ghost panes), so the snapshot is read again first.
                if let Err(refresh) = host.refresh().await {
                    eprintln!("herdr resync after a refused subscribe failed: {refresh:#}");
                }
                let (delay, note) = reconnect.failed(Instant::now());
                if let Some(failures) = note {
                    eprintln!("herdr subscribe failed ({failures} in a row): {error:#}");
                }
                tokio::time::sleep(delay).await;
                continue;
            }
        };
        if let Some(failures) = reconnect.recovered() {
            eprintln!("herdr events are back after {failures} failed subscribe(s)");
        }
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
                        state.snapshot.panes.iter().map(|pane| pane.id.clone()).collect()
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
/// A blocked pane gets the same, since its next question comes with no herdr event.
async fn pump_waiting(host: Arc<Host>) {
    let mut ticker = tokio::time::interval(waiting::POLL_INTERVAL);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        ticker.tick().await;
        // On herdr-core a status the host derives from the screen changes with
        // no event at all, so it is read at this pace whatever it says.
        if !host.waiting_in_use().await && !host.runtime.derives() {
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

/// The reads that keep one session's fleet current: herdr's events, the waiting
/// fallback and subagents. Aborting the handles stops them.
pub(crate) fn spawn_pumps(host: &Arc<Host>) -> Vec<tokio::task::JoinHandle<()>> {
    vec![
        tokio::spawn(pump_events(host.clone())),
        tokio::spawn(pump_waiting(host.clone())),
        tokio::spawn(pump_subagents(host.clone())),
    ]
}

/// Reads every harness's slash list and tells every client about each one that
/// changed. A read costs a `claude -p` (about 270 MB) and two Hermes imports, so
/// it runs once at startup and then only when it could say something new: a
/// harness binary or skill folder moved, or the cached lists are old and a phone
/// is connected. An idle host reads nothing. The lists are the same in every
/// session, so one pump serves them all.
async fn pump_commands(sessions: Arc<Sessions>) {
    let mut catalog = read_commands(&sessions).await;
    let mut ticker = tokio::time::interval(COMMANDS_CHECK);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        ticker.tick().await;
        let connected = sessions.served().iter().any(|host| host.events.receiver_count() > 0);
        let dated = catalog.at.elapsed() >= COMMANDS_STALE && connected;
        if !dated && crate::commands::inputs() == catalog.inputs {
            continue;
        }
        catalog = read_commands(&sessions).await;
    }
}

/// The slash lists as last read, with the inputs they were read from.
struct Catalog {
    at: Instant,
    inputs: Vec<crate::commands::Input>,
}

async fn read_commands(sessions: &Sessions) -> Catalog {
    let host = sessions.primary();
    let inputs = crate::commands::inputs();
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
        for served in sessions.served() {
            served.publish(ServerMsg::Commands { harness: harness.clone(), commands: commands.clone() });
        }
    }
    Catalog { at: Instant::now(), inputs }
}

/// Run the gateway and pairing servers against one herdr session.
pub async fn run(options: ServeOptions) -> Result<()> {
    let runtime: Arc<dyn Runtime> = match (&options.socket, options.core) {
        (Some(socket), false) => Arc::new(TuiRuntime::at(socket.clone())),
        (None, false) => Arc::new(TuiRuntime::for_session(&options.session)?),
        (Some(socket), true) => Arc::new(CoreRuntime::new(hc::Client::new(socket.clone()))),
        (None, true) => Arc::new(CoreRuntime::new(hc::Client::new(hc::socket_path(&options.session)?))),
    };
    // Channels are terminals the host starts and rings on core; the TUI has
    // neither the labels nor the guarded send they need. A board whose URL is
    // wrong, down or tokenless is a startup error at `Client::open`, not a host
    // that looks healthy and never rings.
    let board = match options.board_url.as_deref() {
        None => None,
        Some(url) => {
            if !options.core {
                bail!("--board-url needs --runtime core: board channels run on herdr-core");
            }
            let opened = crate::board::client::Client::open(url, None).await?;
            if let Some(note) = opened.note {
                eprintln!("agent-terminal-host: {note}");
            }
            eprintln!("agent-terminal-host: board {} as {}", opened.client.url(), opened.client.principal());
            Some(opened.client)
        }
    };
    // osewa writes its key on the first enrollment or on its own start, so a
    // host that starts before either runs has none yet: the pairing code then
    // carries an empty key and the phone takes the one the enroll answer names.
    let key_path = crate::pairing::osewa_key_path()?;
    let server_key = match options.server_key.clone() {
        Some(key) => Some(key),
        None => crate::pairing::optional_server_key(&key_path)?,
    };
    if server_key.is_none() {
        eprintln!(
            "osewa has no server key at {} yet; pairing codes carry an empty key until osewa writes one",
            key_path.display()
        );
    }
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
        key_path,
        osewa_bin,
        device_prefix: options.device_prefix.clone(),
    };
    let pairing = Arc::new(Pairing::new(identity));

    let uploads = Uploads::new(Uploads::default_dir()?);
    tokio::spawn(uploads.clone().prune_forever());
    let named = runtime.named_sessions();
    let glue = board.clone().map(|client| {
        Arc::new(crate::board::glue::Glue::new(
            client.clone(),
            options.board_cli.clone().unwrap_or_else(|| PathBuf::from("vb")),
        ))
    });
    let host = Arc::new(Host::new(
        runtime,
        options.session.clone(),
        options.host_name.clone(),
        uploads,
        Arc::default(),
        board,
    ));
    let sessions = Arc::new(Sessions::new(host.clone(), named));

    // Bind before reading herdr. herdr is its own unit and may still be coming up,
    // and a start that exited because its socket was a second late would restart
    // this host under Restart=on-failure until systemd gave up. A port another
    // process holds is still fatal, because no amount of waiting frees it.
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

    let (signalled, mut stopping) = tokio::sync::watch::channel(false);
    tokio::spawn(async move {
        shutdown_signal().await;
        let _ = signalled.send(true);
    });

    // Gateway clients are held in the listen backlog until herdr answers: proto has
    // no "fleet unknown" message, so an accepted client would be told an empty
    // Fleet and the app would read that as a session with no workspaces.
    if !wait_for_herdr(&host, &options.session, &mut stopping).await? {
        return stop_serving(&mint_socket).await;
    }

    // the host's own session is read for as long as it runs
    drop(spawn_pumps(&host));
    tokio::spawn(pump_commands(sessions.clone()));
    if let Some(glue) = glue {
        tokio::spawn(glue.run(host.clone(), stopping.clone()));
    }

    let clients = Arc::new(Semaphore::new(MAX_CLIENTS));
    let mut backoff = crate::accept::AcceptBackoff::new("gateway");
    let mut dropped = DroppedClients::new();
    loop {
        tokio::select! {
            _ = stopping.changed() => break,
            accepted = listener.accept() => match accepted {
                Ok((stream, _)) => {
                    backoff.accepted();
                    let Ok(permit) = clients.clone().try_acquire_owned() else {
                        // One socket over the cap, dropped without a task of its
                        // own: otherwise a flood of connections holds every fd the
                        // process has and the pair server cannot bind or write.
                        drop(stream);
                        if let Some(line) = dropped.note(Instant::now()) {
                            eprintln!("{line}");
                        }
                        continue;
                    };
                    let sessions = sessions.clone();
                    tokio::spawn(async move {
                        if let Err(error) = handle_client(stream, sessions).await {
                            eprintln!("gateway client ended: {error:#}");
                        }
                        drop(permit);
                    });
                }
                Err(error) => backoff.pause(&error).await,
            },
        }
    }
    stop_serving(&mint_socket).await
}

/// SIGTERM (`systemctl stop`) or SIGINT ends the host.
async fn shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        match signal(SignalKind::terminate()) {
            Ok(mut terminate) => {
                tokio::select! {
                    _ = terminate.recv() => {}
                    _ = tokio::signal::ctrl_c() => {}
                }
                return;
            }
            Err(error) => eprintln!("agent-terminal-host: cannot listen for SIGTERM: {error}"),
        }
    }
    let _ = tokio::signal::ctrl_c().await;
}

/// Reads the session until herdr answers, retrying with a capped backoff and
/// reporting an outage every [`HERDR_REPORT`] instead of per attempt. Answers
/// whether herdr is known, so a signal during the wait still stops the host.
async fn wait_for_herdr(
    host: &Host,
    session: &str,
    stopping: &mut tokio::sync::watch::Receiver<bool>,
) -> Result<bool> {
    let started = Instant::now();
    let mut delay = Duration::from_millis(250);
    let mut attempts = 0u32;
    let mut reported: Option<Instant> = None;
    loop {
        attempts += 1;
        match host.refresh().await {
            Ok(()) => {
                if attempts > 1 {
                    eprintln!(
                        "agent-terminal-host: herdr session {session} answered after {}s",
                        started.elapsed().as_secs()
                    );
                }
                return Ok(true);
            }
            Err(error) => {
                let now = Instant::now();
                if reported.is_none_or(|last| now.duration_since(last) >= HERDR_REPORT) {
                    eprintln!(
                        "agent-terminal-host: herdr session {session} is not answering yet, serving and \
                         waiting for it: {error:#}"
                    );
                    reported = Some(now);
                }
            }
        }
        tokio::select! {
            _ = tokio::time::sleep(delay) => {}
            _ = stopping.changed() => return Ok(false),
        }
        delay = (delay * 2).min(HERDR_RETRY_MAX);
    }
}

/// Removes the mint socket this host bound. A file left behind is worse than no
/// file: `pair` would connect to nothing, and the next start would have to guess
/// whether the path is live.
async fn stop_serving(mint_socket: &std::path::Path) -> Result<()> {
    match tokio::fs::remove_file(mint_socket).await {
        Ok(()) => eprintln!("agent-terminal-host: stopped; removed {}", mint_socket.display()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            eprintln!("agent-terminal-host: stopped; {} was already gone", mint_socket.display())
        }
        Err(error) => {
            eprintln!("agent-terminal-host: stopped; could not remove {}: {error}", mint_socket.display())
        }
    }
    Ok(())
}

/// Counts the connections the client cap turned away, one line per window.
struct DroppedClients {
    count: u64,
    logged_at: Option<Instant>,
}

impl DroppedClients {
    fn new() -> Self {
        Self { count: 0, logged_at: None }
    }

    fn note(&mut self, now: Instant) -> Option<String> {
        self.count += 1;
        if !crate::accept::log_window_due(&mut self.logged_at, now) {
            return None;
        }
        let line = format!("gateway is serving {MAX_CLIENTS} clients; dropped {} connections", self.count);
        self.count = 0;
        Some(line)
    }
}

/// A line long enough that the connection is dropped instead of buffering it.
#[derive(Debug, Clone, Copy)]
struct LineTooLong;

impl std::fmt::Display for LineTooLong {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "a gateway line is one message, and this one is longer than any message")
    }
}

impl std::error::Error for LineTooLong {}

/// Reads one `\n`-terminated message at a time, refusing a line longer than the
/// caller's cap: `BufReader::lines()` buffers a newline-free flood whole, which
/// is 2.9 GB of RSS for a client that sends 2.8 GB before its first newline.
struct Lines<R> {
    reader: BufReader<R>,
    line: Vec<u8>,
}

impl<R: tokio::io::AsyncRead + Unpin> Lines<R> {
    fn new(reader: R) -> Self {
        Self { reader: BufReader::new(reader), line: Vec::new() }
    }

    /// Cancel-safe: a call dropped mid-line (the gateway reads inside `select!`)
    /// keeps the bytes it consumed in `line`, and the next call goes on from them.
    async fn next(&mut self, max: usize) -> Result<Option<String>> {
        loop {
            let available = self.reader.fill_buf().await.context("reading a gateway line")?;
            if available.is_empty() {
                return match self.line.is_empty() {
                    true => Ok(None),
                    false => Ok(Some(take_utf8(std::mem::take(&mut self.line))?)),
                };
            }
            let Some(end) = available.iter().position(|byte| *byte == b'\n') else {
                if self.line.len() + available.len() > max {
                    return Err(anyhow::Error::new(LineTooLong));
                }
                let taken = available.len();
                self.line.extend_from_slice(available);
                self.reader.consume(taken);
                continue;
            };
            if self.line.len() + end > max {
                return Err(anyhow::Error::new(LineTooLong));
            }
            self.line.extend_from_slice(&available[..end]);
            self.reader.consume(end + 1);
            return Ok(Some(take_utf8(std::mem::take(&mut self.line))?));
        }
    }
}

fn take_utf8(bytes: Vec<u8>) -> Result<String> {
    String::from_utf8(bytes).context("a gateway line arrived as something other than UTF-8")
}

/// Panes one connection watches, in the order they were asked for.
///
/// A repeat `Watch` only keeps its place: the caller clears `last_turns`
/// either way, so the pane is resent whole, which is the app's resync (`Unwatch`
/// then `Watch`). The set stops at `MAX_WATCHED` so one connection cannot make
/// the ticker pay an unbounded read every `TURNS_INTERVAL`.
fn watch_pane(watched: &mut Vec<PaneId>, pane: &PaneId) -> std::result::Result<(), String> {
    if watched.contains(pane) {
        return Ok(());
    }
    if watched.len() >= MAX_WATCHED {
        return Err(format!("this connection already watches {MAX_WATCHED} panes"));
    }
    watched.push(pane.clone());
    Ok(())
}

/// A socket nobody writes to or closes keeps its fd until TCP gives up, which
/// on this box is over an hour; keepalive reaps a phone that dropped off the
/// network in about a minute, without an app-level timeout that would also
/// close a phone that is simply quiet.
fn keepalive(stream: &TcpStream) {
    let keepalive = socket2::TcpKeepalive::new()
        .with_time(Duration::from_secs(30))
        .with_interval(Duration::from_secs(10));
    if let Err(error) = socket2::SockRef::from(stream).set_tcp_keepalive(&keepalive) {
        eprintln!("gateway keepalive: {error}");
    }
}

async fn handle_client(stream: TcpStream, sessions: Arc<Sessions>) -> Result<()> {
    stream.set_nodelay(true).ok();
    keepalive(&stream);
    let (read, mut write) = stream.into_split();
    let mut lines = Lines::new(read);

    let hello = tokio::time::timeout(Duration::from_secs(15), lines.next(MAX_HELLO_LINE))
        .await
        .map_err(|_| anyhow!("no Hello within 15s"))?;
    let hello = match hello {
        Ok(line) => line,
        // a port scan that never ends a line is not a client to answer
        Err(error) if error.downcast_ref::<LineTooLong>().is_some() => return Ok(()),
        Err(error) => return Err(error),
    };
    let Some(hello) = hello else { return Ok(()) };
    let message: ClientMsg = match at_proto::decode_line(&hello) {
        Ok(message) => message,
        // A port scan or a health check is not a gateway client; close quietly.
        Err(_) if !hello.trim_start().starts_with('{') => return Ok(()),
        Err(error) => bail!("decoding Hello: {error}"),
    };
    let asked = match message {
        ClientMsg::Hello { proto, .. } if proto != PROTO_VERSION => {
            // Answering names the mismatch, so the phone can say which end is
            // old instead of redialling a version this host will never speak.
            write_message(
                &mut write,
                &ServerMsg::Refused {
                    reason: format!("this host speaks proto {PROTO_VERSION}, the client speaks proto {proto}"),
                },
            )
            .await?;
            return Ok(());
        }
        ClientMsg::Hello { session, .. } => session,
        // not `{other:?}`: an Answer can carry a secret, and this goes to the journal
        _ => bail!("expected Hello first"),
    };
    // held until the connection ends: the session's reads stop once nobody holds it
    let lease = sessions.attach(asked.as_deref()).await;
    let host = lease.host.clone();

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
    let (worktree_tx, mut worktree_rx) = tokio::sync::mpsc::unbounded_channel::<(u32, Result<WorktreeMade, String>)>();
    let mut watched: Vec<PaneId> = Vec::new();
    let mut last_turns: HashMap<PaneId, Vec<at_proto::Turn>> = HashMap::new();
    let mut last_working: HashMap<PaneId, (Option<Busy>, Instant)> = HashMap::new();
    let mut last_background: HashMap<PaneId, Background> = HashMap::new();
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
            line = lines.next(MAX_LINE) => {
                let line = match line {
                    Ok(line) => line,
                    // The cap is what keeps a flood out of memory; a real client
                    // that hits it hears why before the socket closes.
                    Err(error) if error.downcast_ref::<LineTooLong>().is_some() => {
                        write_message(&mut write, &ServerMsg::Refused {
                            reason: format!("a gateway message is at most {MAX_LINE} bytes, one per line"),
                        }).await?;
                        return Ok(());
                    }
                    Err(error) => return Err(error.context("reading a client message")),
                };
                let Some(line) = line else { return Ok(()) };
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
                    ClientMsg::ListSessions => {
                        write_message(&mut write, &ServerMsg::Sessions { sessions: sessions.list().await }).await?;
                    }
                    ClientMsg::Watch { pane } => {
                        // A pane the fleet does not hold would be watched
                        // forever: the ticker would pay a read for it every
                        // TURNS_INTERVAL and never have anything to send.
                        if host.pane(&pane).await.is_none() {
                            write_message(&mut write, &ServerMsg::Refused {
                                reason: format!("{} is not in this session", pane.0),
                            }).await?;
                            continue;
                        }
                        // A Watch asks for the whole conversation, even one
                        // already watched: the phone can't tell what it missed.
                        last_turns.remove(&pane);
                        last_working.remove(&pane);
                        last_background.remove(&pane);
                        if let Err(reason) = watch_pane(&mut watched, &pane) {
                            write_message(&mut write, &ServerMsg::Refused { reason }).await?;
                        }
                    }
                    ClientMsg::Unwatch { pane } => {
                        watched.retain(|candidate| candidate != &pane);
                        last_turns.remove(&pane);
                        last_working.remove(&pane);
                        last_background.remove(&pane);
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
                    ClientMsg::Send { pane, text, media, files, request } => {
                        if let Err(error) = host.send(&pane, &text, &media, &files).await {
                            // the reason only: the text is the user's message
                            eprintln!("send to {} failed: {error:#}", pane.0);
                            let reason = format!("{error:#}");
                            let message = match request {
                                Some(request) => ServerMsg::SendFailed { pane, request, reason },
                                None => ServerMsg::Refused { reason: format!("sending to {} failed: {reason}", pane.0) },
                            };
                            write_message(&mut write, &message).await?;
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
                    ClientMsg::CreateWorktree { request, workspace, branch, base, start } => {
                        let host = Arc::clone(&host);
                        let worktree_tx = worktree_tx.clone();
                        tokio::spawn(async move {
                            let result = host.create_worktree(&workspace, &branch, base.as_deref(), start.as_deref()).await;
                            let _ = worktree_tx.send((request, result));
                        });
                    }
                    ClientMsg::Answer { pane, episode, answer } => match host.answer(&pane, episode, &answer).await {
                        Ok(()) => {
                            let host = Arc::clone(&host);
                            tokio::spawn(async move { host.follow_answer(&pane).await });
                        }
                        Err(reason) => write_message(&mut write, &ServerMsg::Refused { reason }).await?,
                    },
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
            Some((request, result)) = worktree_rx.recv() => {
                match result {
                    Ok(WorktreeMade { workspace, pane, start_failed }) => {
                        // the fleet goes first, so the phone already holds the row and the pane it opens
                        write_message(&mut write, &ServerMsg::Fleet(host.fleet().await)).await?;
                        write_message(&mut write, &ServerMsg::WorktreeCreated { request, workspace, pane, start_failed }).await?;
                    }
                    Err(reason) => write_message(&mut write, &ServerMsg::CreateWorktreeFailed { request, reason }).await?,
                }
            }
            _ = ticker.tick(), if !watched.is_empty() => {
                for pane in watched.clone() {
                    let Some((turns, busy, background)) = host.read_zen(&pane).await else { continue };
                    // the first read goes out even when empty, so a Watch always learns the list
                    if last_background.get(&pane) != Some(&background) {
                        let (subagents, processes) = background.clone();
                        write_message(&mut write, &ServerMsg::Subagents { pane: pane.clone(), subagents, processes }).await?;
                        last_background.insert(pane.clone(), background);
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
    use crate::runtime::fake::{fleet_with, pane as fake_pane, workspace as fake_workspace, Call, FakeRuntime};
    use crate::runtime::tui::fake_herdr::{FakeHerdr, Reply};
    use std::sync::atomic::AtomicBool;
    use serde_json::{json, Value};

    fn host_with(fake: &FakeHerdr) -> Host {
        host_with_runtime(Arc::new(TuiRuntime::at(fake.client().socket().to_owned())))
    }

    fn host_with_runtime(runtime: Arc<dyn Runtime>) -> Host {
        Host::new(
            runtime,
            "at-hh".into(),
            "devbox".into(),
            Uploads::new(std::env::temp_dir().join("at-hh-test-uploads")),
            Arc::default(),
            None,
        )
    }

    /// One workspace, one pane, and the agent herdr reports in it.
    fn snapshot_with(agent: Option<Value>) -> Value {
        json!({ "snapshot": {
            "protocol": 22,
            "workspaces": [{ "workspace_id": "w1", "label": "ws", "number": 1 }],
            "tabs": [{ "tab_id": "w1:t1", "workspace_id": "w1", "number": 1 }],
            "panes": [{ "pane_id": "w1:p1", "workspace_id": "w1", "tab_id": "w1:t1" }],
            "agents": agent.into_iter().collect::<Vec<Value>>(),
        }})
    }

    fn hermes_agent(status: &str, episode: u64) -> Value {
        json!({
            "pane_id": "w1:p1",
            "agent": "hermes",
            "agent_status": status,
            "completion_seq": episode,
            "state_change_seq": episode,
        })
    }

    fn pane() -> PaneId {
        PaneId("w1:p1".into())
    }

    #[tokio::test]
    async fn a_started_agent_is_bound_to_a_profile_and_its_workspaces_channel() {
        use crate::runtime::{RuntimeWorktree, RuntimeWorkspace};

        let fleet = fleet_with(
            vec![RuntimeWorkspace {
                id: "w1".into(),
                label: "agent-terminal".into(),
                worktree: Some(RuntimeWorktree {
                    repo_key: "/home/u/src/agent-terminal/.git".into(),
                    checkout_path: "/home/u/src/agent-terminal".into(),
                    linked: false,
                }),
            }],
            vec![fake_pane("w1:p1", "w1", Some("/home/u/src/agent-terminal"))],
            Vec::new(),
        );
        let runtime = Arc::new(FakeRuntime::new(fleet));
        let host = Host::new(
            runtime.clone(),
            "at-hh".into(),
            "devbox".into(),
            Uploads::new(std::env::temp_dir().join("at-hh-test-uploads")),
            Arc::default(),
            Some(crate::board::client::Client::for_test("http://127.0.0.1:4100/api/board", "local:user:ada")),
        );
        host.refresh().await.expect("the workspace is in the fleet");
        assert_eq!(host.channel_of(&WorkspaceId("w1".into())).await.as_deref(), Some("agent-terminal"));

        let name = host
            .start_when_shell_ready("codex", "w1:p1", &["--tui".to_owned()], Vec::new(), Some("agent-terminal"), None)
            .await
            .expect("codex starts");
        assert_eq!(name, "codex");
        let calls = runtime.calls();
        let binding = calls.iter().find_map(|call| match call {
            Call::StartAgent { binding, .. } => binding.clone(),
            _ => None,
        });
        assert_eq!(
            binding,
            Some(crate::board::Binding {
                url: "http://127.0.0.1:4100/api/board".into(),
                profile: "codex".into(),
                channel: "agent-terminal".into(),
            }),
            "{calls:?}"
        );
    }

    #[tokio::test]
    async fn a_host_with_no_board_starts_an_agent_unbound() {
        let fleet = fleet_with(
            vec![fake_workspace("w1", "agent-terminal", Some(("/home/u/src/agent-terminal", false)))],
            vec![fake_pane("w1:p1", "w1", Some("/home/u/src/agent-terminal"))],
            Vec::new(),
        );
        let runtime = Arc::new(FakeRuntime::new(fleet));
        let host = host_with_runtime(runtime.clone());
        host.refresh().await.expect("the workspace is in the fleet");
        assert_eq!(host.channel_of(&WorkspaceId("w1".into())).await, None);
        host.start_when_shell_ready("codex", "w1:p1", &[], Vec::new(), None, None).await.expect("codex starts");
        let calls = runtime.calls();
        assert!(
            calls.iter().any(|call| matches!(call, Call::StartAgent { binding: None, .. })),
            "no board, no binding: {calls:?}"
        );
    }

    #[tokio::test]
    async fn a_worker_starts_in_its_tree_under_its_lead_in_the_leads_channel() {
        let (host, runtime) = host_that_starts_into_w1(true).await;
        let tree = crate::board::worktree::Made {
            profile: "codex-2".into(),
            branch: "board/codex-2".into(),
            path: "/home/u/src/agent-terminal-codex-2".into(),
        };
        let pane = host
            .start_worker("w1:p1", "codex", "agent-terminal", &tree)
            .await
            .expect("the worker starts");
        assert_eq!(pane, PaneId("w1:p2".into()));

        let calls = runtime.calls();
        assert!(
            calls.iter().any(|call| matches!(
                call,
                Call::CreateTab { workspace, cwd, parent, .. }
                    if workspace == "/home/u/src/agent-terminal-codex-2"
                        && cwd.as_deref() == Some("/home/u/src/agent-terminal-codex-2")
                        && parent.as_deref() == Some("w1:p1")
            )),
            "the tree is the tab's workspace and its folder, under the lead: {calls:?}"
        );
        assert!(
            calls.iter().any(|call| matches!(
                call,
                Call::StartAgent { name, kind, pane, binding: Some(binding), .. }
                    if name == "codex-2"
                        && kind == "codex"
                        && pane == "w1:p2"
                        && binding.profile == "codex-2"
                        && binding.channel == "agent-terminal"
            )),
            "the profile is the branch's, and the channel is the lead's: {calls:?}"
        );
    }

    /// A host ready to start an agent into `w1` (the agent-terminal checkout),
    /// with a board when `board`, and a runtime that opens the tab `w1:t2` and
    /// puts the pane `w1:p2` in it.
    async fn host_that_starts_into_w1(board: bool) -> (Host, Arc<FakeRuntime>) {
        let fleet = fleet_with(
            vec![fake_workspace("w1", "agent-terminal", Some(("/home/u/src/agent-terminal", false)))],
            vec![fake_pane("w1:p1", "w1", Some("/home/u/src/agent-terminal"))],
            Vec::new(),
        );
        let runtime = Arc::new(FakeRuntime::new(fleet).with_tab("w1:t2", "w1:p2"));
        let host = Host::new(
            runtime.clone(),
            "at-hh".into(),
            "devbox".into(),
            Uploads::new(std::env::temp_dir().join("at-hh-test-uploads")),
            Arc::default(),
            board.then(|| crate::board::client::Client::for_test("http://127.0.0.1:4100/api/board", "local:user:ada")),
        );
        host.refresh().await.expect("the workspace is in the fleet");
        (host, runtime)
    }

    /// The lines typed into `pane` and entered, however the harness takes them.
    fn prompts_to(runtime: &FakeRuntime, pane: &str) -> Vec<String> {
        let calls = runtime.calls();
        calls
            .iter()
            .enumerate()
            .filter_map(|(at, call)| match call {
                Call::Prompt { pane: to, text } if to == pane => Some(text.clone()),
                Call::TypeRaw { pane: to, text } if to == pane => calls[at + 1..]
                    .iter()
                    .any(|later| matches!(later, Call::Press { pane: to, keys } if to == pane && keys.iter().any(|key| key == "enter")))
                    .then(|| text.clone()),
                _ => None,
            })
            .collect()
    }

    #[tokio::test]
    async fn a_bound_hermes_is_told_its_folder_and_profile_in_one_prompt() {
        let (host, runtime) = host_that_starts_into_w1(true).await;
        let pane = host.start(&WorkspaceId("w1".into()), "hermes").await.expect("hermes starts");
        assert_eq!(pane, PaneId("w1:p2".into()));
        assert_eq!(
            prompts_to(&runtime, "w1:p2"),
            vec!["You are board profile hermes. Work in /home/u/src/agent-terminal. The board is at http://127.0.0.1:4100/api/board; pass --as hermes to every vb command.".to_owned()],
            "its tools never see the terminal's folder or BOARD_PROFILE"
        );
    }

    #[tokio::test]
    async fn an_unbound_hermes_and_a_bound_codex_are_told_nothing() {
        for (board, kind) in [(false, "hermes"), (true, "codex")] {
            let (host, runtime) = host_that_starts_into_w1(board).await;
            host.start(&WorkspaceId("w1".into()), kind).await.expect("it starts");
            assert_eq!(prompts_to(&runtime, "w1:p2"), Vec::<String>::new(), "board {board}, {kind}: {:?}", runtime.calls());
        }
    }

    #[tokio::test]
    async fn a_ring_is_typed_into_the_agent_and_entered() {
        use crate::runtime::{RuntimeWorktree, RuntimeWorkspace};

        let mut pane = fake_pane("t1", "w1", Some("/home/u/src/agent-terminal"));
        pane.labels.insert(crate::board::PROFILE_LABEL.into(), "codex".into());
        pane.labels.insert(crate::board::CHANNEL_LABEL.into(), "agent-terminal".into());
        let fleet = fleet_with(
            vec![RuntimeWorkspace {
                id: "w1".into(),
                label: "agent-terminal".into(),
                worktree: Some(RuntimeWorktree {
                    repo_key: "/home/u/src/agent-terminal/.git".into(),
                    checkout_path: "/home/u/src/agent-terminal".into(),
                    linked: false,
                }),
            }],
            vec![pane],
            vec![crate::runtime::RuntimeAgent {
                pane_id: "t1".into(),
                kind: Some("codex".into()),
                name: Some("codex".into()),
                status: Status::Idle,
                completion_seq: None,
                episode: crate::runtime::Episode(9),
                interactive_ready: true,
                session: None,
            }],
        );
        let runtime = Arc::new(FakeRuntime::new(fleet));
        let host = host_with_runtime(runtime.clone());
        let line = crate::board::doorbell::Note::Ready {
            id: "12".into(),
            channel: "agent-terminal".into(),
            assigned: None,
            wanted: None,
        }
        .line();
        host.ring("t1", &line).await.expect("the agent takes the line");
        assert_eq!(prompts_to(&runtime, "t1"), vec![line], "a ring is one entered line: {:?}", runtime.calls());
    }

    #[tokio::test]
    async fn a_message_is_never_typed_into_a_shell() {
        let fake = FakeHerdr::start(Arc::new(|method, _| match method {
            "agent.get" => Reply::Refused { code: "agent_not_found", message: "agent target w1:p1 not found" },
            "pane.get" => Reply::Result(json!({ "pane": { "pane_id": "w1:p1" } })),
            _ => Reply::Result(json!({})),
        }));
        let host = host_with(&fake);
        let error = host
            .send(&pane(), "touch PWNED\nwhoami\nls", &[], &[])
            .await
            .expect_err("a chat message must not become shell input");
        assert!(format!("{error}").contains("is a shell"), "{error}");
        assert!(fake.typed().is_empty(), "nothing may reach the pane: {:?}", fake.typed());
    }

    #[tokio::test]
    async fn a_message_is_never_typed_onto_an_open_question() {
        let fake = FakeHerdr::start(Arc::new(|method, _| match method {
            "agent.get" => Reply::Result(json!({ "agent": hermes_agent("blocked", 9) })),
            _ => Reply::Result(json!({})),
        }));
        let host = host_with(&fake);
        let error = host
            .send(&pane(), "yes", &[], &[])
            .await
            .expect_err("Enter on an ask's cursor answers it");
        assert!(format!("{error}").contains("waiting on a question"), "{error}");
        assert!(fake.typed().is_empty(), "nothing may reach the pane: {:?}", fake.typed());
    }

    #[tokio::test]
    async fn a_message_is_refused_when_herdr_no_longer_has_the_agent_the_fleet_shows() {
        let fake = FakeHerdr::start(Arc::new(|method, _| match method {
            "session.snapshot" => Reply::Result(snapshot_with(Some(hermes_agent("idle", 4)))),
            "agent.get" => Reply::Refused { code: "agent_not_found", message: "agent target w1:p1 not found" },
            "pane.get" => Reply::Refused { code: "pane_not_found", message: "pane w1:p1 not found" },
            _ => Reply::Result(json!({})),
        }));
        let host = host_with(&fake);
        host.refresh().await.expect("the fleet shows the agent");
        let error = host.send(&pane(), "hi", &[], &[]).await.expect_err("the live herdr has no agent there");
        assert!(format!("{error}").contains("is not in this session"), "{error}");
        assert!(fake.typed().is_empty(), "nothing may reach the pane: {:?}", fake.typed());
    }

    #[tokio::test]
    async fn a_message_to_a_live_agent_is_typed_and_entered() {
        let fake = FakeHerdr::start(Arc::new(|method, _| match method {
            "agent.get" => Reply::Result(json!({ "agent": hermes_agent("idle", 4) })),
            _ => Reply::Result(json!({})),
        }));
        let host = host_with(&fake);
        host.send(&pane(), "explain the diff", &[], &[]).await.expect("a live agent takes the prompt");
        let typed = fake.typed();
        assert!(
            typed.iter().any(|(method, params)| method == "pane.send_text" && params["text"] == json!("explain the diff")),
            "{typed:?}"
        );
        assert!(
            typed.iter().any(|(method, params)| method == "pane.send_keys" && params["keys"] == json!(["enter"])),
            "{typed:?}"
        );
    }

    /// A Hermes TUI screen whose composer holds `draft`.
    /// A Hermes TUI clarify batch as it moves from one question to the next.
    fn clarify_screen(question: &str) -> Value {
        json!({ "read": { "text": format!(
            " ask 1 question\n ▸ {question}\n   ▸ 1. small (Recommended)\n     2. large\n     3. Other (type your answer)\n 0/1 answered · ↑/↓ select · Enter confirm and continue · Esc/Ctrl+C cancel\n"
        ) } })
    }

    fn batch_herdr(next: Arc<AtomicBool>) -> FakeHerdr {
        FakeHerdr::start(Arc::new(move |method, _| match method {
            "session.snapshot" => Reply::Result(snapshot_with(Some(hermes_agent("blocked", 3)))),
            "agent.get" => Reply::Result(json!({ "agent": hermes_agent("blocked", 3) })),
            "pane.get" => Reply::Result(json!({ "pane": { "pane_id": "w1:p1" } })),
            "pane.read" if next.load(Ordering::SeqCst) => Reply::Result(clarify_screen("Which size?")),
            "pane.read" => Reply::Result(clarify_screen("Which colour?")),
            _ => Reply::Result(json!({})),
        }))
    }

    fn published(events: &mut broadcast::Receiver<ServerMsg>) -> Vec<String> {
        let mut seen = Vec::new();
        while let Ok(message) = events.try_recv() {
            match message {
                ServerMsg::Asked(question) => seen.push(format!("asked {} {}", question.episode, question.text)),
                ServerMsg::Resolved { episode, .. } => seen.push(format!("resolved {episode}")),
                _ => {}
            }
        }
        seen
    }

    #[tokio::test]
    async fn the_next_question_of_a_batch_is_published_in_the_same_episode() {
        let next = Arc::new(AtomicBool::new(false));
        let fake = batch_herdr(Arc::clone(&next));
        let host = host_with(&fake);
        let mut events = host.events.subscribe();
        host.refresh().await.expect("refresh");
        host.refresh().await.expect("refresh");
        assert_eq!(published(&mut events), vec!["asked 3 Which colour?"], "once, not per refresh");
        next.store(true, Ordering::SeqCst);
        host.refresh().await.expect("refresh");
        assert_eq!(published(&mut events), vec!["asked 3 Which size?"]);
    }

    #[tokio::test]
    async fn an_answered_question_still_on_screen_is_not_asked_again_at_once() {
        let next = Arc::new(AtomicBool::new(false));
        let fake = batch_herdr(Arc::clone(&next));
        let host = host_with(&fake);
        let mut events = host.events.subscribe();
        host.refresh().await.expect("refresh");
        host.answer(&pane(), 3, &Answer::Pick(1)).await.expect("answered");
        assert_eq!(published(&mut events), vec!["asked 3 Which colour?", "resolved 3"]);
        next.store(true, Ordering::SeqCst);
        host.refresh().await.expect("refresh");
        assert_eq!(published(&mut events), vec!["asked 3 Which size?"]);
    }

    #[tokio::test]
    async fn an_answer_to_a_question_the_pane_moved_past_is_refused() {
        let next = Arc::new(AtomicBool::new(false));
        let fake = batch_herdr(Arc::clone(&next));
        let host = host_with(&fake);
        let mut events = host.events.subscribe();
        host.refresh().await.expect("refresh");
        next.store(true, Ordering::SeqCst);
        let error = host.answer(&pane(), 3, &Answer::Pick(1)).await.expect_err("the phone showed Which colour?");
        assert!(error.contains("changed before the answer arrived"), "{error}");
        assert!(fake.typed().is_empty(), "no key may reach the next question: {:?}", fake.typed());
        assert_eq!(published(&mut events), vec!["asked 3 Which colour?", "asked 3 Which size?"]);
    }

    fn composer_screen(draft: &str) -> Value {
        json!({ "read": { "text": format!(" ─ ready │ opus 5.5 │ 4% │ 9m 59s      ─  Title\n atmedia ❯ {draft}\n") } })
    }

    fn enters(fake: &FakeHerdr) -> usize {
        fake.typed().iter().filter(|(method, params)| method == "pane.send_keys" && params["keys"] == json!(["enter"])).count()
    }

    #[tokio::test]
    async fn an_enter_the_composer_kept_is_pressed_once_more() {
        let seen = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let fake = FakeHerdr::start(Arc::new(move |method, _| match method {
            "agent.get" => Reply::Result(json!({ "agent": hermes_agent("idle", 4) })),
            "pane.get" => Reply::Result(json!({ "pane": { "pane_id": "w1:p1" } })),
            "pane.send_keys" => {
                seen.fetch_add(1, Ordering::SeqCst);
                Reply::Result(json!({}))
            }
            "pane.read" if seen.load(Ordering::SeqCst) < 2 => Reply::Result(composer_screen("explain the diff")),
            "pane.read" => Reply::Result(composer_screen("")),
            _ => Reply::Result(json!({})),
        }));
        let host = host_with(&fake);
        host.send(&pane(), "explain the diff", &[], &[]).await.expect("the second Enter submitted it");
        assert_eq!(enters(&fake), 2, "{:?}", fake.typed());
    }

    #[tokio::test]
    async fn a_message_the_composer_keeps_is_a_failed_send() {
        let fake = FakeHerdr::start(Arc::new(|method, _| match method {
            "agent.get" => Reply::Result(json!({ "agent": hermes_agent("idle", 4) })),
            "pane.get" => Reply::Result(json!({ "pane": { "pane_id": "w1:p1" } })),
            "pane.read" => Reply::Result(composer_screen("explain the diff")),
            _ => Reply::Result(json!({})),
        }));
        let host = host_with(&fake);
        let error = host.send(&pane(), "explain the diff", &[], &[]).await.expect_err("Enter never took");
        assert!(format!("{error}").contains("still in w1:p1's composer"), "{error}");
        assert_eq!(enters(&fake), 2, "one Enter more, never a stream of them: {:?}", fake.typed());
    }

    #[tokio::test]
    async fn an_answer_is_refused_once_herdr_left_that_episode() {
        let fake = FakeHerdr::start(Arc::new(|method, _| match method {
            "agent.get" => Reply::Result(json!({ "agent": hermes_agent("blocked", 8) })),
            _ => Reply::Result(json!({})),
        }));
        let host = host_with(&fake);
        let error = host
            .answer(&pane(), 5, &Answer::Pick(0))
            .await
            .expect_err("the pane is blocked in another episode now");
        assert!(error.contains("not blocked in episode 5"), "{error}");
        assert!(fake.typed().is_empty(), "no key may reach the pane: {:?}", fake.typed());
    }

    #[tokio::test]
    async fn a_start_takes_the_next_name_when_herdr_says_the_first_is_taken() {
        let started = Arc::new(AtomicBool::new(false));
        let names: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
        let fake = FakeHerdr::start({
            let started = Arc::clone(&started);
            let names = Arc::clone(&names);
            Arc::new(move |method, params| match method {
                "session.snapshot" => {
                    let agent = started.load(Ordering::SeqCst).then(|| json!({
                        "pane_id": "w1:p2",
                        "agent": "hermes",
                        "agent_status": "idle",
                        "name": "hermes-2",
                        "interactive_ready": true,
                        "completion_seq": 1,
                        "state_change_seq": 1,
                    }));
                    Reply::Result(snapshot_with(agent))
                }
                "tab.create" => Reply::Result(json!({
                    "tab": { "tab_id": "w1:t2" },
                    "root_pane": { "pane_id": "w1:p2" },
                })),
                "agent.start" => {
                    let name = params["name"].as_str().unwrap_or_default().to_owned();
                    if let Ok(mut names) = names.lock() {
                        names.push(name.clone());
                    }
                    if name == "hermes" {
                        Reply::Refused { code: "agent_name_taken", message: "agent name hermes is taken" }
                    } else {
                        started.store(true, Ordering::SeqCst);
                        Reply::Result(json!({ "type": "agent_started" }))
                    }
                }
                _ => Reply::Result(json!({})),
            })
        });
        let host = host_with(&fake);
        host.refresh().await.expect("the workspace is in the fleet");
        let pane = host.start(&WorkspaceId("w1".into()), "hermes").await.expect("the second name starts");
        assert_eq!(pane, PaneId("w1:p2".into()));
        let names = names.lock().map(|names| names.clone()).unwrap_or_default();
        assert_eq!(names, vec!["hermes".to_owned(), "hermes-2".to_owned()], "a taken name is retried, not returned");
    }

    /// w1 is nails' main checkout, w2 its linked worktree `app`, w3 a folder outside git;
    /// w4 is the worktree herdr makes, listed once `made` is set.
    fn project_snapshot(made: bool, agent: Option<Value>) -> Value {
        let tree = |path: &str, linked: bool| json!({
            "repo_key": "/home/u/nails/.git", "repo_name": "nails", "repo_root": "/home/u/nails",
            "checkout_path": path, "is_linked_worktree": linked,
        });
        let mut workspaces = vec![
            json!({ "workspace_id": "w1", "label": "nails", "number": 1, "worktree": tree("/home/u/nails", false) }),
            json!({ "workspace_id": "w2", "label": "app", "number": 2, "worktree": tree("/home/u/nails/.worktrees/app", true) }),
            json!({ "workspace_id": "w3", "label": "notes", "number": 3 }),
        ];
        let mut tabs = vec![json!({ "tab_id": "w1:t1", "workspace_id": "w1", "number": 1 })];
        let mut panes = vec![json!({ "pane_id": "w1:p1", "workspace_id": "w1", "tab_id": "w1:t1" })];
        if made {
            workspaces.push(json!({ "workspace_id": "w4", "label": "feat-sms", "number": 4, "worktree": tree("/home/u/.herdr/worktrees/nails/feat-sms", true) }));
            tabs.push(json!({ "tab_id": "w4:t1", "workspace_id": "w4", "number": 1 }));
            panes.push(json!({ "pane_id": "w4:p1", "workspace_id": "w4", "tab_id": "w4:t1" }));
        }
        json!({ "snapshot": {
            "protocol": 22, "workspaces": workspaces, "tabs": tabs, "panes": panes,
            "agents": agent.into_iter().collect::<Vec<Value>>(),
        }})
    }

    fn worktree_made() -> Reply {
        Reply::Result(json!({
            "type": "worktree_created",
            "workspace": { "workspace_id": "w4", "label": "feat-sms" },
            "root_pane": { "pane_id": "w4:p1" },
        }))
    }

    #[tokio::test]
    async fn a_worktree_with_an_agent_starts_it_in_the_worktrees_own_pane() {
        let made = Arc::new(AtomicBool::new(false));
        let started = Arc::new(AtomicBool::new(false));
        let fake = FakeHerdr::start({
            let made = Arc::clone(&made);
            let started = Arc::clone(&started);
            Arc::new(move |method, _| match method {
                "session.snapshot" => Reply::Result(project_snapshot(
                    made.load(Ordering::SeqCst),
                    started.load(Ordering::SeqCst).then(|| json!({
                        "pane_id": "w4:p1", "agent": "hermes", "agent_status": "idle", "name": "hermes",
                        "interactive_ready": true, "completion_seq": 1, "state_change_seq": 1,
                    })),
                )),
                "worktree.create" => {
                    made.store(true, Ordering::SeqCst);
                    worktree_made()
                }
                "agent.start" => {
                    started.store(true, Ordering::SeqCst);
                    Reply::Result(json!({ "type": "agent_started" }))
                }
                _ => Reply::Result(json!({})),
            })
        });
        let host = host_with(&fake);
        host.refresh().await.expect("the project is in the fleet");
        let result = host
            .create_worktree(&WorkspaceId("w1".into()), " feat/sms ", Some("  "), Some("hermes"))
            .await
            .expect("the worktree is made and hermes runs in it");
        assert_eq!(result, WorktreeMade { workspace: WorkspaceId("w4".into()), pane: Some(PaneId("w4:p1".into())), start_failed: None });
        let requests = fake.requests();
        let create = requests.iter().find(|(method, _)| method == "worktree.create").map(|(_, params)| params.clone());
        assert_eq!(
            create,
            Some(json!({ "workspace_id": "w1", "branch": "feat/sms", "focus": false })),
            "trimmed branch, no empty base, nobody's focus moves"
        );
        let start = requests.iter().find(|(method, _)| method == "agent.start").map(|(_, params)| params.clone());
        assert_eq!(start.as_ref().map(|params| params["pane_id"].clone()), Some(json!("w4:p1")), "{start:?}");
        assert_eq!(start.as_ref().map(|params| params["args"].clone()), Some(json!(["--tui"])), "New agent's own launch options");
        assert!(requests.iter().all(|(method, _)| method != "tab.create"), "no second tab: {requests:?}");
    }

    #[tokio::test]
    async fn a_worktree_whose_agent_does_not_start_keeps_its_shell() {
        let fleet = fleet_with(
            vec![fake_workspace("w1", "nails", Some(("/home/u/nails", false)))],
            vec![fake_pane("w1:p1", "w1", Some("/home/u/nails"))],
            Vec::new(),
        );
        let runtime = Arc::new(FakeRuntime::new(fleet).with_worktree("w4", "w4:p1").refusing_start("hermes is not installed"));
        let host = host_with_runtime(runtime.clone());
        host.refresh().await.expect("the project is in the fleet");
        let result = host
            .create_worktree(&WorkspaceId("w1".into()), "feat/sms", Some("main"), Some("hermes"))
            .await
            .expect("the worktree itself was made");
        assert_eq!(result.workspace, WorkspaceId("w4".into()));
        assert_eq!(result.pane, None);
        assert!(result.start_failed.as_deref().is_some_and(|reason| reason.contains("hermes did not start")), "{result:?}");
        let calls = runtime.calls();
        assert!(
            calls.iter().any(|call| matches!(call, Call::CreateWorktree { base, .. } if base.as_deref() == Some("main"))),
            "{calls:?}"
        );
        assert!(
            calls.iter().all(|call| !matches!(call, Call::CloseTab(_) | Call::ClosePane(_) | Call::CloseWorkspace(_))),
            "nothing of the worktree is taken down: {calls:?}"
        );
        assert!(host.fleet().await.workspaces.iter().any(|w| w.id == WorkspaceId("w4".into())), "the new row is in the fleet");
    }

    #[tokio::test]
    async fn only_a_main_git_checkout_is_branched() {
        let fleet = fleet_with(
            vec![
                fake_workspace("w1", "nails", Some(("/home/u/nails", false))),
                fake_workspace("w2", "app", Some(("/home/u/nails/.worktrees/app", true))),
                fake_workspace("w3", "notes", None),
            ],
            vec![fake_pane("w1:p1", "w1", Some("/home/u/nails"))],
            Vec::new(),
        );
        let runtime = Arc::new(FakeRuntime::new(fleet));
        let host = host_with_runtime(runtime.clone());
        host.refresh().await.expect("the project is in the fleet");
        for (workspace, branch, start, expected) in [
            ("w2", "x", None, "app is not a project's main git checkout"),
            ("w3", "x", None, "notes is not a project's main git checkout"),
            ("w9", "x", None, "workspace w9 is not in this session"),
            ("w1", "  ", None, "no branch given"),
            ("w1", "x", Some("bash"), "bash is not an agent this host starts"),
        ] {
            let error = host
                .create_worktree(&WorkspaceId(workspace.into()), branch, None, start)
                .await
                .expect_err("refused before the runtime is asked");
            assert_eq!(error, expected);
        }
        assert!(
            !runtime.calls().iter().any(|call| matches!(call, Call::CreateWorktree { .. })),
            "{:?}",
            runtime.calls()
        );
    }

    #[tokio::test]
    async fn herdrs_refusal_of_a_worktree_comes_back_in_its_own_words() {
        let fake = FakeHerdr::start(Arc::new(|method, _| match method {
            "session.snapshot" => Reply::Result(project_snapshot(false, None)),
            "worktree.create" => Reply::Refused { code: "worktree_create_failed", message: "fatal: invalid reference: nope" },
            _ => Reply::Result(json!({})),
        }));
        let host = host_with(&fake);
        host.refresh().await.expect("the project is in the fleet");
        let error = host
            .create_worktree(&WorkspaceId("w1".into()), "feat/sms", Some("nope"), Some("hermes"))
            .await
            .expect_err("git refused the base");
        assert!(error.contains("fatal: invalid reference: nope"), "{error}");
        assert!(fake.requests().iter().all(|(method, _)| method != "agent.start"), "{:?}", fake.requests());
    }

    #[tokio::test]
    async fn a_refused_subscribe_reads_the_pane_set_again_before_retrying() {
        let fake = FakeHerdr::start(Arc::new(|method, _| match method {
            "events.subscribe" => Reply::Refused { code: "pane_not_found", message: "pane w1:pA not found" },
            "session.snapshot" => Reply::Result(snapshot_with(None)),
            _ => Reply::Result(json!({})),
        }));
        let host = Arc::new(host_with(&fake));
        let pump = tokio::spawn(pump_events(Arc::clone(&host)));
        assert!(
            fake.await_method("session.snapshot", Duration::from_secs(2)).await,
            "the stale pane set must be rebuilt from live herdr: {:?}",
            fake.requests()
        );
        pump.abort();
    }

    #[test]
    fn a_herdr_that_stays_down_is_retried_less_often_and_logged_at_most_every_half_minute() {
        let start = Instant::now();
        let mut reconnect = Reconnect::new();
        assert_eq!(reconnect.failed(start), (Duration::from_millis(500), Some(1)));
        assert_eq!(reconnect.failed(start), (Duration::from_secs(1), None), "the same failure is not logged twice");
        assert_eq!(reconnect.failed(start), (Duration::from_secs(2), None));
        assert_eq!(reconnect.failed(start), (Duration::from_secs(4), None), "the wait is capped");
        assert_eq!(reconnect.failed(start + Reconnect::LOG_EVERY), (Duration::from_secs(4), Some(5)));
        assert_eq!(reconnect.recovered(), Some(5));
        assert_eq!(reconnect.recovered(), None, "a healthy stream says nothing");
        assert_eq!(reconnect.failed(start), (Duration::from_millis(500), Some(1)), "a new streak starts over");
    }

    use base64::Engine as _;

    fn too_long<T>(result: Result<T>) -> bool {
        match result {
            Ok(_) => false,
            Err(error) => error.downcast_ref::<LineTooLong>().is_some(),
        }
    }

    #[tokio::test]
    async fn a_capped_flood_never_waits_for_the_newline() {
        // A flood that a bounded reader can still serve: the read returns as
        // soon as the cap is passed, not when the client finally ends a line.
        let mut flood = vec![b'x'; 64 * 1024];
        flood.push(b'\n');
        let mut lines = Lines::new(&flood[..]);
        let started = Instant::now();
        assert!(too_long(lines.next(1024).await), "the whole line is over the cap");
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    #[tokio::test]
    async fn lines_at_or_below_the_cap_read_one_at_a_time() {
        let input = b"first\nsecond\n";
        let mut lines = Lines::new(&input[..]);
        assert_eq!(lines.next(1024).await.expect("read"), Some("first".to_string()));
        assert_eq!(lines.next(1024).await.expect("read"), Some("second".to_string()));
        assert_eq!(lines.next(1024).await.expect("eof"), None);

        let exact = [vec![b'y'; 64], vec![b'\n']].concat();
        let mut lines = Lines::new(&exact[..]);
        assert_eq!(lines.next(64).await.expect("read"), Some("y".repeat(64)));

        // a client that dies mid-line still had its last message
        let mut lines = Lines::new(&b"last"[..]);
        assert_eq!(lines.next(64).await.expect("read"), Some("last".to_string()));
        assert_eq!(lines.next(64).await.expect("eof"), None);
    }

    #[tokio::test]
    async fn a_line_read_interrupted_midway_keeps_what_it_already_read() {
        // the gateway loop reads inside `select!`, so a broadcast or the turns
        // ticker can drop `next` while an upload chunk has only half arrived
        let (mut client, server) = tokio::io::duplex(64);
        let mut lines = Lines::new(server);
        client.write_all(b"first half ").await.expect("write");
        let interrupted = tokio::time::timeout(Duration::from_millis(50), lines.next(1024)).await;
        assert!(interrupted.is_err(), "no newline yet, so the read is still waiting");
        client.write_all(b"second half\n").await.expect("write");
        assert_eq!(lines.next(1024).await.expect("read"), Some("first half second half".to_string()));
    }

    #[test]
    fn a_full_upload_chunk_still_fits_one_line() {
        let data = base64::engine::general_purpose::STANDARD.encode(vec![7_u8; at_proto::UPLOAD_CHUNK]);
        let upload = ClientMsg::Upload { name: format!("{}.jpg", "a".repeat(64)), offset: 0, data, last: false };
        let line = encode_line(&upload).expect("encode");
        assert!(line.len() <= MAX_LINE, "a full chunk is {} bytes, the cap is {MAX_LINE}", line.len());
        assert!(line.len() < 1024 * 1024, "a full chunk line stays under a megabyte: {}", line.len());
    }

    #[test]
    fn a_connection_watches_sixty_four_panes_and_a_repeat_keeps_its_place() {
        let mut watched = Vec::new();
        for index in 0..MAX_WATCHED {
            watch_pane(&mut watched, &PaneId(format!("w1:p{index}"))).expect("under the cap");
        }
        watch_pane(&mut watched, &PaneId("w1:p0".into())).expect("a repeat is a resync, not a new entry");
        assert_eq!(watched.len(), MAX_WATCHED);
        assert_eq!(watched[0], PaneId("w1:p0".into()), "a repeat does not reorder the set");
        let refused = watch_pane(&mut watched, &PaneId("w1:p999".into())).expect_err("over the cap");
        assert!(refused.contains("64"), "{refused}");

        watched.retain(|pane| pane != &PaneId("w1:p0".into()));
        watch_pane(&mut watched, &PaneId("w1:p999".into())).expect("a freed slot takes a new pane");
    }

    #[test]
    fn the_client_cap_logs_one_line_per_window() {
        let mut dropped = DroppedClients::new();
        let start = Instant::now();
        let first = dropped.note(start).expect("the first drop is logged");
        assert!(first.contains("dropped 1 connections"), "{first}");
        let mut logged = 0;
        for step in 1..=500_u64 {
            if dropped.note(start + Duration::from_millis(step)).is_some() {
                logged += 1;
            }
        }
        assert_eq!(logged, 0, "500 drops inside one window write no lines");
        let line = dropped.note(start + crate::accept::LOG_EVERY).expect("the next window is logged");
        assert!(line.contains("dropped 501 connections"), "{line}");
    }

    #[test]
    fn a_start_is_done_once_the_agent_takes_input_or_asks_first() {
        let agent = |status: Status, ready: bool| -> RuntimeAgent {
            RuntimeAgent {
                pane_id: "w1:p4".into(),
                kind: Some("codex".into()),
                name: None,
                status,
                completion_seq: Some(0),
                episode: crate::runtime::Episode(0),
                interactive_ready: ready,
                session: None,
            }
        };
        assert!(launched(&agent(Status::Idle, true), "w1:p4", "codex"));
        assert!(launched(&agent(Status::Blocked, false), "w1:p4", "codex"), "a trust or update prompt");
        assert!(!launched(&agent(Status::Working, false), "w1:p4", "codex"), "still starting");
        assert!(!launched(&agent(Status::Idle, true), "w1:p5", "codex"));
        assert!(!launched(&agent(Status::Idle, true), "w1:p4", "claude"));
    }

    #[test]
    fn mirror_argv_is_absolute_and_names_the_pane_slot() {
        let argv = mirror_argv("at-test", &TuiRuntime::at("/nowhere".into()));
        assert!(argv[0].starts_with('/'), "{}", argv[0]);
        assert_eq!(argv[1], "mirror");
        assert_eq!(argv[2], "{pane}");
        assert_eq!(argv[3], "--session");
        assert_eq!(argv[4], "at-test");
        assert_eq!(argv.len(), 5, "a TUI host's mirror needs no runtime flag");
        let core = CoreRuntime::new(hc::Client::new("/run/user/1/herdr-core/s.sock".into()));
        let argv = mirror_argv("s", &core);
        assert_eq!(argv[5..], ["--runtime", "core", "--socket", "/run/user/1/herdr-core/s.sock"]);
    }

    #[test]
    fn a_core_host_lets_the_phone_size_itself() {
        let core = CoreRuntime::new(hc::Client::new("/run/user/1/herdr-core/s.sock".into()));
        assert!(core.phone_sizing("at-core"), "the mirror is the core terminal's only viewer");
        let tui = TuiRuntime::at("/run/user/1/herdr/pi.sock".into());
        assert!(!tui.phone_sizing("at-core"), "herdr owns the size of a session the host was not started for");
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
        let mut asked = Asked::default();
        asked.show(Question { pane: PaneId("w1:p1".into()), episode: 9, text: "Allow?".into(), kind: at_proto::QuestionKind::Text });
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
