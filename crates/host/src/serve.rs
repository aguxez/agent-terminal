//! `serve`: herdr client, gateway server and pairing server.

mod canvas;

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};
use at_harness::{with_hints, Adapter, AnswerError, Failure, KeyAction, PaneView};
use at_proto::{Canvas, 
    Author, TaskState, UPLOAD_CHUNK,
    encode_line, AgentStatus, Answer, Busy, ChannelEntry, ChannelId, ClientMsg, Fleet, GoalCloser, Harness, NotifyKind, Pane, PaneId,
    PaneKind, Processes, PushNote, Question, Revision, SentFile, ServerMsg, SlashCommand, Subagents, TaskId, Turn, WorkspaceId, PROTO_VERSION,
};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, RwLock, Semaphore};

use crate::state::lock;
use crate::adapters;
use crate::attachments;
use crate::asked::Asked;
use crate::board::took::{self, Took};
use crate::board::{channels, client, direct, goals, log, worktree};
pub use crate::board::drivers::DriverKinds;
use crate::checkout::Checkouts;
use crate::fleet::{self, Seen};
use crate::launch;
use crate::runtime::core::{hc, CoreRuntime};
use crate::runtime::tui::TuiRuntime;
use crate::runtime::{code_of, Refusal, Runtime, RuntimeAgent, RuntimeFleet, Status};
use crate::pairing::{HostIdentity, Pairing};
use crate::push::{self, Delivery, Event, Notifier, Outbox, Push, Settle};
use crate::media_store::{MediaStore, Preview};
use crate::sent_media::SentMedia;
use crate::failures::{self, Failures, Read};
use crate::follow::Follow;
use crate::stops::{self, Stops};
use crate::uploads::Uploads;
use canvas::NoteEdit;
use crate::runtime::tui::sessions::Sessions;
use crate::waiting::{self, Waiting};

/// how long a burst of herdr events is folded into one snapshot refresh
const REFRESH_DEBOUNCE: Duration = Duration::from_millis(80);
/// zen turns are re-read at most this often per client
const TURNS_INTERVAL: Duration = Duration::from_millis(300);
/// A channel's log is read a page of the board's messages at a time: 500 is its own
/// largest. A phone opening a channel gets the newest page, and an older one
/// each time it reads to the top (decision BN).
const CHANNEL_PAGE: u32 = 500;

/// What the board keeps as the reason a goal closed from the phone was
/// canceled, and each of its open tasks with it.
/// Notices of direct messages a connecting phone is sent, newest kept.
const NOTICES_ON_CONNECT: usize = 200;
const CLOSED_GOAL: &str = "closed from the phone";
const CLOSED_WITH_GOAL: &str = "its goal was closed from the phone";

/// A page of a channel's log, and whether it begins at the channel's first
/// message (decision BN).
#[derive(Debug)]
pub(crate) struct LogPage {
    pub entries: Vec<ChannelEntry>,
    pub start: bool,
}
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
/// How often a pane is read for a failed turn, and only while some phone asked
/// for them: a failure is a line on the screen, which no herdr event reports.
const PUSH_FAILURE_INTERVAL: Duration = Duration::from_secs(3);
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
pub(crate) const HERMES: &str = "hermes";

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
    /// The agents config file; without one, agents start as they always did.
    pub agents_config: Option<PathBuf>,
    /// The Hermes home and gateway lock directory core starts Hermes agents on.
    pub hermes_home: Option<hc::HermesHome>,
    /// Folder every sealed notification is written to, instead of a push
    /// service: what a dev host and the tests use, with no credentials.
    pub push_outbox: Option<PathBuf>,
    /// The Firebase service account file FCM notes are sent with. Only its
    /// path is configuration: the key inside is read at start and goes nowhere.
    pub fcm_service_account: Option<PathBuf>,
    /// Workers of the configured driver kinds run as headless drivers the host
    /// hands tasks to, instead of TUIs the doorbell rings.
    pub driver_workers: bool,
    /// Which worker harnesses run as headless drivers when `driver_workers` is on.
    pub driver_kinds: crate::board::drivers::DriverKinds,
    /// Where leads reach the host with `redil a2a`, instead of
    /// `$XDG_RUNTIME_DIR/redil/a2a.sock`. Bound only with a board and driver
    /// workers on.
    pub a2a_socket: Option<PathBuf>,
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
    /// the photos and videos agents reply with, and their previews
    media: MediaStore,
    /// live subagents per agent pane, as last read; a pane with none is absent
    subagents: Mutex<HashMap<PaneId, u32>>,
    /// git's answer for the folders herdr names no checkout for
    checkouts: Checkouts,
    /// The board the agents this host starts are bound to, when one is set.
    board: Option<client::Client>,
    /// What the board says about each channel, shared with the glue and every
    /// sibling session: the fleet is built from this cache, never from a call.
    directory: channels::Shared,
    /// Every worker this run started, for the channel log's quiet lines.
    started: Mutex<Vec<channels::Start>>,
    /// Profiles a mention bound to the board, whose terminal never knew it:
    /// each is owed one introduction before its first ring.
    introductions: Mutex<BTreeSet<String>>,
    /// The agents config (`--agents-config`), when the host was given one.
    agents: Option<Arc<crate::agents::AgentsConfig>>,
    /// The workers the host ended, per channel, for the log's `ended` lines.
    ended: Arc<crate::board::ended::Ended>,
    notices: Arc<direct::Store>,
    /// The transcripts a test gives its panes, in place of the harness's own
    /// files.
    #[cfg(test)]
    transcripts: Mutex<std::collections::BTreeMap<String, Vec<Turn>>>,
    /// Each channel's own lead and workers harness and model (decision BO).
    channel_settings: Arc<crate::channel_settings::Store>,
    /// Each goal's grants the guard reads, which the host alone writes.
    grants: Arc<crate::board::hardline::Store>,
    /// The models each harness lists, one set for every session served.
    model_lists: Arc<crate::model_lists::ModelLists>,
    /// the phones this host notifies, and where a sealed note goes; one for
    /// every session a host serves
    push: Arc<Push>,
    /// gateway clients connected right now. The notifier keeps a receiver on
    /// `events` whether or not one is, so "a phone is connected" cannot be
    /// read from the channel's subscriber count any more.
    clients: AtomicU32,
    /// Where a goal's access preset keeps its files; a host without them
    /// starts no agent under terms rather than start one unguarded.
    launch_roots: Option<crate::launch::Roots>,
}

/// The goal a worker works for and the task it was started for, with the
/// goal's terms when it was sent with some: what its launch is held to.
#[derive(Clone, Copy)]
pub(crate) struct WorkerOf<'a> {
    pub goal: &'a str,
    pub task: &'a str,
    pub terms: Option<&'a at_proto::GoalTerms>,
}

/// Why [`Host::start_worker`] did not finish starting a TUI worker.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum StartWorkerError {
    /// No terminal pane was opened, so nothing will ever take the task.
    NotOpened(String),
    /// The pane opened, but `wait_ready` gave up: it may still finish booting.
    StillBooting(String),
}

impl std::fmt::Display for StartWorkerError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotOpened(reason) | Self::StillBooting(reason) => f.write_str(reason),
        }
    }
}

/// A goal's lead the host started: its terminal, the profile it writes as,
/// and the checkout it works in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct GoalLead {
    pub pane: String,
    pub profile: String,
    pub folder: String,
}


/// One post to a channel as the person, as `ClientMsg::Post` carries it.
pub(crate) struct Posting<'a> {
    pub channel: &'a ChannelId,
    pub text: &'a str,
    /// The root it replies in; with `resume`, the task on hold.
    pub thread: Option<&'a str>,
    pub mentions: &'a [PaneId],
    pub media: &'a [String],
    pub files: &'a [SentFile],
    pub resume: bool,
    /// At the top level: the goal's terms (decision BX).
    pub terms: Option<&'a at_proto::GoalTerms>,
    /// In a goal's thread: the read-back this reply says Looks right to.
    pub agrees: Option<&'a str>,
    /// With `thread` a task held on a hard line: the person's answer to it.
    pub hardline: Option<at_proto::HardLineAnswer>,
    /// At the top level: the notes this goal is gathered from.
    pub notes: &'a [String],
}

impl Host {
    pub(crate) fn new(
        runtime: Arc<dyn Runtime>,
        session: String,
        host_name: String,
        uploads: Uploads,
        commands: SlashLists,
        board: Option<client::Client>,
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
            media: MediaStore::new(uploads.clone()),
            uploads,
            subagents: Mutex::new(HashMap::new()),
            checkouts: Checkouts::default(),
            board,
            directory: channels::Shared::new(),
            started: Mutex::new(Vec::new()),
            introductions: Mutex::new(BTreeSet::new()),
            agents: None,
            ended: Arc::new(crate::board::ended::Ended::in_memory()),
            notices: Arc::new(direct::Store::in_memory()),
            #[cfg(test)]
            transcripts: Mutex::default(),
            channel_settings: Arc::new(crate::channel_settings::Store::in_memory()),
            grants: Arc::new(crate::board::hardline::Store::none()),
            model_lists: Arc::default(),
            push: Arc::new(Push::none()),
            clients: AtomicU32::new(0),
            launch_roots: None,
        }
    }

    /// Serve the model lists in `lists`, which outlive this session.
    pub(crate) fn with_model_lists(mut self, lists: Arc<crate::model_lists::ModelLists>) -> Self {
        self.model_lists = lists;
        self
    }

    pub(crate) fn model_lists(&self) -> &Arc<crate::model_lists::ModelLists> {
        &self.model_lists
    }

    /// Notify the phones `push` keeps, which outlives this run.
    pub(crate) fn with_push(mut self, push: Arc<Push>) -> Self {
        self.push = push;
        self
    }

    /// Count one gateway client for as long as the returned guard lives.
    fn serving(self: &Arc<Self>) -> Serving {
        self.clients.fetch_add(1, Ordering::Relaxed);
        Serving(self.clone())
    }

    fn clients_connected(&self) -> bool {
        self.clients.load(Ordering::Relaxed) > 0
    }

    /// Keep each channel's settings in `store`, which outlives this run.
    pub(crate) fn with_channel_settings(mut self, store: Arc<crate::channel_settings::Store>) -> Self {
        self.channel_settings = store;
        self
    }

    /// Keep each goal's grants in `store`, which outlives this run.
    pub(crate) fn with_grants(mut self, store: Arc<crate::board::hardline::Store>) -> Self {
        self.grants = store;
        self
    }

    pub(crate) fn grants(&self) -> &crate::board::hardline::Store {
        &self.grants
    }

    pub(crate) fn channel_settings(&self) -> &crate::channel_settings::Store {
        &self.channel_settings
    }

    pub(crate) fn agents_config(&self) -> Option<&crate::agents::AgentsConfig> {
        self.agents.as_deref()
    }

    /// The harness of `channel`'s own lead, the default a goal's lead falls
    /// back to; None without a board or a lead, or when the fleet won't read.
    pub(crate) async fn channel_lead_kind(&self, channel: &str) -> Option<String> {
        let board = self.board.as_ref()?;
        let fleet = match self.runtime_fleet().await {
            Ok(fleet) => fleet,
            Err(error) => {
                eprintln!("reading the fleet for {channel}'s lead failed: {error:#}");
                return None;
            }
        };
        let terminals = crate::board::glue::bound(&fleet, board.url(), board.principal());
        crate::board::workers::lead_of(channel, &terminals).and_then(|lead| lead.kind.clone())
    }

    #[cfg(test)]
    pub(crate) fn ended(&self) -> &crate::board::ended::Ended {
        &self.ended
    }

    /// Keep the notices of direct messages in `notices`, which outlives this run.
    pub(crate) fn with_notices(mut self, notices: Arc<direct::Store>) -> Self {
        self.notices = notices;
        self
    }

    /// What every connected phone is told from now on.
    #[cfg(test)]
    pub(crate) fn subscribe(&self) -> broadcast::Receiver<ServerMsg> {
        self.events.subscribe()
    }

    /// The notices of direct messages, for the glue to deliver.
    pub(crate) fn notices(&self) -> Arc<direct::Store> {
        self.notices.clone()
    }

    /// Keep the ended workers in `ended`, which outlives this run.
    pub(crate) fn with_ended(mut self, ended: Arc<crate::board::ended::Ended>) -> Self {
        self.ended = ended;
        self
    }

    /// Start agents on the agents config's roles and offer its model lists.
    /// Where every governed agent's guard logs its calls.
    pub(crate) fn guard_log(&self) -> Option<std::path::PathBuf> {
        self.launch_roots.as_ref().map(|roots| roots.state.join("guard").join("calls.jsonl"))
    }

    pub(crate) fn with_launch_roots(mut self, roots: Option<crate::launch::Roots>) -> Self {
        self.launch_roots = roots;
        self
    }

    /// `kind` on `model` held to `held`'s access, with every file its line
    /// points at written. A preset that cannot be put in place is an error:
    /// the agent does not start unguarded.
    async fn govern(
        &self,
        kind: &str,
        model: Option<&at_harness::models::Model>,
        effort: Option<&str>,
        held: &launch::Held,
        tree: &str,
    ) -> Result<launch::Governed, String> {
        self.govern_as(kind, model, effort, held, tree, None).await
    }

    async fn govern_as(
        &self,
        kind: &str,
        model: Option<&at_harness::models::Model>,
        effort: Option<&str>,
        held: &launch::Held,
        tree: &str,
        own: Option<&str>,
    ) -> Result<launch::Governed, String> {
        let roots = self
            .launch_roots
            .as_ref()
            .ok_or_else(|| "this host has no folder to keep an access preset's files in".to_owned())?;
        let governed = launch::governed_as(kind, model, effort, held, roots, std::path::Path::new(tree), own)
            .ok_or_else(|| format!("{kind} is not an agent this host starts"))?;
        let written = governed.clone();
        tokio::task::spawn_blocking(move || written.write())
            .await
            .map_err(|error| format!("writing the access preset's files failed: {error}"))?
            .map_err(|error| format!("the access preset's files for {kind} were not written: {error}"))?;
        Ok(governed)
    }

    /// A launch under no terms: the launcher on `model` and `effort`, and for
    /// Hermes at an effort a home of its own whose `config.yaml` carries it,
    /// since `hermes --tui` refuses `--reasoning`.
    async fn ungoverned(
        &self,
        kind: &str,
        model: Option<&at_harness::models::Model>,
        effort: Option<&str>,
        tree: &str,
    ) -> Result<(at_proto::Launcher, Vec<(String, String)>), String> {
        let launcher = launch::on_model(kind, model, effort).ok_or_else(|| format!("{kind} is not an agent this host starts"))?;
        let (Some(effort), Some(roots), "hermes") = (effort, self.launch_roots.as_ref(), kind) else {
            return Ok((launcher, Vec::new()));
        };
        let home = launch::hermes_driver_effort(&format!("tui-{effort}"), effort, roots, std::path::Path::new(tree));
        let written = home.clone();
        tokio::task::spawn_blocking(move || written.write())
            .await
            .map_err(|error| format!("writing hermes's home failed: {error}"))?
            .map_err(|error| format!("hermes's home at {effort} was not written: {error}"))?;
        Ok((launcher, home.env))
    }

    /// A headless worker's launch under its goal's terms and effort: the
    /// preset's files written and its environment, as [`Host::start_worker`]
    /// gives a TUI. `hermes acp` drops `--reasoning`, so a Hermes driver gets
    /// its effort in its own `config.yaml`, with or without terms.
    pub(crate) async fn driver_launch(
        &self,
        kind: &str,
        goal: Option<&str>,
        task: &str,
        terms: Option<&at_proto::GoalTerms>,
        effort: Option<&str>,
        tree: &worktree::Made,
    ) -> Result<Option<crate::runtime::core::hc::DriverLaunch>, String> {
        let roots = self
            .launch_roots
            .as_ref()
            .ok_or_else(|| "this host has no folder to keep a driver's files in".to_owned())?;
        let path = std::path::Path::new(&tree.path);
        let (governed, access) = match (goal, terms) {
            (Some(goal), Some(terms)) => {
                let held = launch::Held {
                    goal: goal.to_owned(),
                    task: Some(task.to_owned()),
                    terms: *terms,
                    branch: tree.branch.clone(),
                    worktree: tree.path.clone().into(),
                };
                // The model goes to the driver by id, not as the TUI's arguments. A
                // Hermes driver has a home of its own, so its turns run with its own
                // guard context and effort rather than in the gateway its lead started.
                let own = (kind == "hermes").then_some(tree.profile.as_str());
                let governed = launch::governed_as(kind, None, effort, &held, roots, path, own)
                    .ok_or_else(|| format!("{kind} is not an agent this host starts"))?;
                (governed, Some(terms.access))
            }
            _ => match (kind, effort) {
                ("hermes", Some(effort)) => (launch::hermes_driver_effort(&tree.profile, effort, roots, path), None),
                _ => {
                    let harness_args = crate::board::drivers::driver_effort_args(kind, effort, false);
                    return Ok((!harness_args.is_empty())
                        .then_some(crate::runtime::core::hc::DriverLaunch { env: Vec::new(), harness_args, access: None }));
                }
            },
        };
        let written = governed.clone();
        tokio::task::spawn_blocking(move || written.write())
            .await
            .map_err(|error| format!("writing the driver's files failed: {error}"))?
            .map_err(|error| format!("the driver's files for {kind} were not written: {error}"))?;
        let mut harness_args = match access {
            Some(access) => crate::board::drivers::headless_args(kind, access, &governed.launcher.args),
            None => Vec::new(),
        };
        harness_args.extend(crate::board::drivers::driver_effort_args(kind, effort, access.is_some()));
        Ok(Some(crate::runtime::core::hc::DriverLaunch { env: governed.env, harness_args, access }))
    }

    pub(crate) fn with_agents(mut self, agents: Option<Arc<crate::agents::AgentsConfig>>) -> Self {
        self.agents = agents;
        self
    }

    /// Per harness, the models the host would offer: the harness's own list,
    /// else the agents config's, with why the harness gave none. Phase 4 of
    /// the goal-threads plan sends this to the phone.
    pub(crate) async fn model_offers(&self) -> Vec<(&'static str, crate::agents::Offer)> {
        let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
        crate::agents::offers(&self.model_lists, &home, self.agents.as_deref()).await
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
        .sharing(self.directory.clone())
        .with_agents(self.agents.clone())
        .with_ended(self.ended.clone())
        .with_notices(self.notices.clone())
        .with_channel_settings(self.channel_settings.clone())
        .with_grants(self.grants.clone())
        .with_model_lists(self.model_lists.clone())
        .with_push(self.push.clone())
        .with_launch_roots(self.launch_roots.clone())
    }

    /// A host that reads the same board cache as another: every session serves
    /// one board, so its channels' counts are one set.
    fn sharing(mut self, directory: channels::Shared) -> Self {
        self.directory = directory;
        self
    }

    /// The board's channel cache, for the glue to fill.
    pub(crate) fn directory(&self) -> channels::Shared {
        self.directory.clone()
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

    /// Whether the agent in `pane` took `line`, typed to it, as one look shows.
    pub(crate) async fn took(&self, pane: &str, line: &str) -> Took {
        let held = self.holds(pane, line).await;
        took::judge(held, self.busy(pane).await)
    }

    /// Whether the transcript of the agent in `pane` holds `line`; None when
    /// it cannot be read, or the harness names no conversation to read.
    pub(crate) async fn holds(&self, pane: &str, line: &str) -> Option<bool> {
        self.transcript(pane).await.map(|turns| took::holds(&turns, line))
    }

    #[cfg(not(test))]
    async fn transcript(&self, pane: &str) -> Option<Vec<Turn>> {
        let kind = self.live_kind(&PaneId(pane.to_owned())).await.ok()?;
        let adapter = adapters::for_pane(&kind)?;
        let screen = self.screen(pane).await.ok()?;
        tokio::task::spawn_blocking(move || {
            let view = screen.view();
            let (turns, _) = adapter.turns_with_media(&view)?;
            (!turns.is_empty() || adapter.session_id(&view).is_some()).then_some(turns)
        })
        .await
        .ok()?
    }

    #[cfg(test)]
    async fn transcript(&self, pane: &str) -> Option<Vec<Turn>> {
        lock(&self.transcripts).get(pane).cloned()
    }

    #[cfg(test)]
    pub(crate) fn give_transcript(&self, pane: &str, turns: Vec<Turn>) {
        lock(&self.transcripts).insert(pane.to_owned(), turns);
    }

    /// A message the person typed in the app. It goes to the agent as any
    /// other line does, and when the agent holds a task of a goal it does not
    /// lead, that goal's lead is told of it and the goal records it
    /// (decision CN). Who hears is read before the send, which is what the
    /// phone said as the message was typed.
    async fn send_from_app(&self, pane: &PaneId, text: &str, media: &[String], files: &[SentFile]) -> Result<()> {
        let heard = self.heard(pane).await;
        // Before the send, so the harness stores the message no earlier.
        let at = crate::board::glue::unix_now();
        self.send(pane, text, media, files).await?;
        if let Some((heard, profile)) = heard {
            let with_files = match attachments::attached(&self.uploads, media, files) {
                Ok(attached) => (!attached.is_empty()).then(|| with_hints(text, &attached)),
                Err(reason) => {
                    eprintln!("a direct message's attachments are not named to its goal's lead: {reason}");
                    None
                }
            };
            let (name, lead_name) = {
                let state = self.state.read().await;
                let name = |pane: &PaneId| fleet::agent_name(&state.fleet, pane);
                (name(pane).unwrap_or_else(|| profile.clone()), heard.lead.as_ref().and_then(name))
            };
            let notice = self.notices.add(direct::Draft {
                at,
                heard,
                worker: pane.clone(),
                profile,
                name,
                text: text.to_owned(),
                with_files,
                lead_name,
            });
            self.publish(ServerMsg::LeadNotice(notice.wire()));
            self.directory.bump();
        }
        Ok(())
    }

    /// Who is told of a message to `pane`, and the board profile it writes as.
    async fn heard(&self, pane: &PaneId) -> Option<(direct::Heard, String)> {
        let board = self.board.as_ref()?;
        let bound = channels::bound(&self.state.read().await.snapshot, board.url());
        let terminal = bound.iter().find(|terminal| &terminal.pane == pane)?;
        let tasks = self.directory.tasks(&terminal.channel);
        let heard = direct::heard(pane, &bound, &tasks, board.principal(), |id| self.directory.blocked_by(id))?;
        Some((heard, terminal.profile.clone()))
    }

    /// The goal's lead in `pane` has the notice `id`.
    pub(crate) async fn notice_told(&self, id: &str, pane: &str) {
        let pane = PaneId(pane.to_owned());
        let name = fleet::agent_name(&self.state.read().await.fleet, &pane);
        if let Some(notice) = self.notices.told(id, pane, name) {
            self.publish(ServerMsg::LeadNotice(notice.wire()));
        }
    }

    /// The notice `id` will not reach a lead.
    pub(crate) fn notice_failed(&self, id: &str, reason: &str) {
        if let Some(notice) = self.notices.failed(id, reason) {
            eprintln!("board: a direct message to {} was not told to its lead: {reason}", notice.profile);
            self.publish(ServerMsg::LeadNotice(notice.wire()));
        }
    }

    /// Try a failed notice again. The worker is sent nothing.
    fn tell_again(&self, id: &str) -> Result<(), String> {
        let notice = self.notices.again(id).ok_or_else(|| "that notice did not fail, or this host no longer holds it".to_owned())?;
        self.publish(ServerMsg::LeadNotice(notice.wire()));
        Ok(())
    }

    /// Whether `pane`'s agent is mid-turn or on a question as the runtime has
    /// it now.
    pub(crate) async fn busy(&self, pane: &str) -> bool {
        matches!(
            self.live_kind(&PaneId(pane.to_owned())).await,
            Ok(PaneKind::Agent { status: AgentStatus::Working | AgentStatus::Blocked, .. })
        )
    }

    /// Keep a board mark on a terminal as a label, so it outlives the host.
    pub(crate) async fn mark(&self, pane: &str, key: &str, value: &str) -> Result<()> {
        self.runtime.label(pane, &[(key, value)]).await
    }

    /// The end of a pane's screen above its composer, as a stuck worker's lead
    /// is shown it (`board::stuck::tail`).
    pub(crate) async fn screen_tail(&self, pane: &str, lines: usize) -> Result<Vec<String>> {
        let screen = self.screen(pane).await?;
        let kind = self.live_kind(&PaneId(pane.to_owned())).await.map_err(|reason| anyhow!(reason))?;
        let top = adapters::for_pane(&kind).and_then(|adapter| adapter.composer_top(&screen.view()));
        Ok(crate::board::stuck::tail(&screen.text, top, lines))
    }

    /// Why a line the host types on its own must not go into `pane` now, read
    /// fresh rather than from the pass that decided to type it: the agent is
    /// not idle or done, it runs no harness the host has an adapter for, its
    /// screen cannot be read, the screen shows a question or a running turn,
    /// or its composer holds something the person typed. `Ok` when it may.
    pub(crate) async fn quiet(&self, pane: &str) -> Result<(), String> {
        let id = PaneId(pane.to_owned());
        let kind = self.live_kind(&id).await?;
        let PaneKind::Agent { status: AgentStatus::Idle | AgentStatus::Done, .. } = kind else {
            return Err(format!("{pane} is not idle"));
        };
        let adapter = adapters::for_pane(&kind).ok_or_else(|| format!("{pane} runs no harness the host can read"))?;
        let screen = self.screen(pane).await.map_err(|error| format!("could not read {pane}: {error:#}"))?;
        let view = screen.view();
        if adapter.question(&view, 0).is_some() {
            return Err(format!("{pane} shows a question"));
        }
        if adapter.working(&view).is_some() {
            return Err(format!("{pane} shows a running turn"));
        }
        if adapter.composer_empty(&view) == Some(false) {
            return Err(format!("{pane}'s composer holds a draft"));
        }
        Ok(())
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

    /// The fleet's names as the notifier writes them: a board agent by its
    /// profile, the rest numbered.
    pub(crate) async fn push_names(&self) -> push::Names {
        let fleet = self.fleet().await;
        let profiles: Vec<(PaneId, String)> = match self.board.as_ref() {
            Some(board) => {
                let state = self.state.read().await;
                channels::bound(&state.snapshot, board.url()).into_iter().map(|bound| (bound.pane, bound.profile)).collect()
            }
            None => Vec::new(),
        };
        push::Names::of(&fleet).with_profiles(profiles)
    }

    pub(crate) async fn fleet(&self) -> Fleet {
        self.state.read().await.fleet.clone()
    }

    /// Send what a fleet changed to every client: one `Changed` per pane that
    /// moved, and every pane of a workspace whose own row changed, since the
    /// app repaints that row from the panes it holds.
    fn publish_fleet(&self, deltas: &[fleet::Delta], renamed: &[WorkspaceId], rechanneled: bool, built: &Fleet) {
        if rechanneled {
            // A whole fleet carries everything the deltas would, and the
            // workspace fields a delta cannot.
            self.publish(ServerMsg::Fleet(built.clone()));
            return;
        }
        let revision = built.revision;
        for delta in deltas {
            match delta {
                fleet::Delta::Changed { workspace, pane } => {
                    self.publish(ServerMsg::Changed { revision, workspace: workspace.clone(), pane: (**pane).clone() });
                }
                fleet::Delta::Gone { pane } => self.publish(ServerMsg::Gone { revision, pane: pane.clone() }),
            }
        }
        for workspace_id in renamed {
            let panes = built
                .workspaces
                .iter()
                .find(|workspace| workspace.id == *workspace_id)
                .map(|workspace| workspace.panes.clone())
                .unwrap_or_default();
            if panes.is_empty() {
                self.publish(ServerMsg::Fleet(built.clone()));
                continue;
            }
            for pane in panes {
                self.publish(ServerMsg::Changed { revision, workspace: workspace_id.clone(), pane });
            }
        }
    }

    /// What the board's cache says now, applied to the fleet already sent: a
    /// count or a hold moved, and the gateway says so the way it says any other
    /// fleet change. No runtime read: the terminals did not move.
    pub(crate) async fn publish_board(&self) {
        let Some(board) = self.board.as_ref() else { return };
        let view = {
            let state = self.state.read().await;
            let bound = channels::bound(&state.snapshot, board.url());
            self.directory.view(board.principal(), board.handle(), &bound)
        };
        let revision = self.next_revision();
        let (deltas, renamed, rechanneled, built) = {
            let mut state = self.state.write().await;
            if state.fleet.workspaces.is_empty() {
                return;
            }
            let previous = state.fleet.clone();
            let mut built = previous.clone();
            fleet::apply_board(&mut built, &view);
            built.revision = revision;
            let deltas = fleet::diff(&previous, &built, revision);
            let renamed = fleet::changed_workspaces(&previous, &built);
            let rechanneled = fleet::channels_changed(&previous, &built);
            state.fleet = built.clone();
            (deltas, renamed, rechanneled, built)
        };
        self.publish_fleet(&deltas, &renamed, rechanneled, &built);
    }

    /// The board's event feed's generation, for a connection watching a
    /// channel: every change to the board bumps it.
    pub(crate) fn board_feed(&self) -> Option<tokio::sync::watch::Receiver<u64>> {
        self.board.as_ref().map(|_| self.directory.subscribe())
    }

    /// A channel's log as the phone reads it, read from the board now.
    ///
    /// The task list comes from the glue's cache when it is fresh; who put a
    /// task on hold and when it finished are read from its thread's events the
    /// first time, since no view of a task says either.
    pub(crate) async fn channel_log(&self, channel: &str) -> Result<LogPage, String> {
        let board = self.board.as_ref().ok_or_else(|| "this host serves no board, so it has no channels".to_owned())?;
        let messages = board
            .messages(channel, CHANNEL_PAGE)
            .await
            .map_err(|error| format!("the board did not answer: {error}"))?;
        let start = messages.len() < CHANNEL_PAGE as usize;
        let (carried, ends) = match self.runtime_fleet().await {
            Ok(fleet) => {
                let ends = crate::board::ended::merged(self.ended.of(channel), channels::ends_of(&fleet));
                let mut carried = channels::starts_of(&fleet);
                carried.extend(channels::starts_of_ends(&ends));
                (carried, ends)
            }
            Err(error) => {
                eprintln!("board: reading the fleet for {channel}'s started and ended lines failed: {error:#}");
                let ends = self.ended.of(channel);
                (channels::starts_of_ends(&ends), ends)
            }
        };
        let starts = channels::all_starts(self.lock_started(), carried);
        let mut host = channels::host_entries(&starts, &ends, channel);
        host.extend(self.notices.of(channel).iter().map(direct::Notice::entry));
        let entries = self.log_entries(board, channel, &messages, &host).await?;
        Ok(LogPage { entries, start })
    }

    /// The page of a channel's log before message `before` (decision BN): up
    /// to [`CHANNEL_PAGE`] board messages, by the same rules as the newest
    /// page. The host's own lines ride on the newest page only. A page of
    /// nothing but notes and thoughts is read past, since the phone asks from
    /// the oldest entry it holds.
    pub(crate) async fn channel_older(&self, channel: &str, before: &str) -> Result<LogPage, String> {
        let board = self.board.as_ref().ok_or_else(|| "this host serves no board, so it has no channels".to_owned())?;
        let mut before = before.to_owned();
        loop {
            let older = board
                .messages_before(channel, &before, CHANNEL_PAGE as usize)
                .await
                .map_err(|error| format!("the board did not answer: {error}"))?
                .ok_or_else(|| format!("message {before} is not in {channel}"))?;
            let entries = self.log_entries(board, channel, &older.messages, &[]).await?;
            match older.messages.first() {
                Some(first) if entries.is_empty() && !older.start => before.clone_from(&first.id),
                _ => return Ok(LogPage { entries, start: older.start }),
            }
        }
    }

    /// `messages` as log entries: the channel's tasks with what their
    /// histories say, and the media the messages carry.
    async fn log_entries(
        &self,
        board: &client::Client,
        channel: &str,
        messages: &[client::Message],
        host: &[ChannelEntry],
    ) -> Result<Vec<ChannelEntry>, String> {
        let messages: Vec<client::Message> = self.talk(board, channel, messages).await.into_iter().cloned().collect();
        let tasks = self.channel_tasks(board, channel).await?;
        let faces = self.faces(board);
        let mut goals = self.goal_facts(board, channel).await;
        let mut asked = BTreeMap::new();
        let mut finished = BTreeMap::new();
        for thread in &tasks {
            let history = self.history(board, thread).await;
            if let Some(ask) = history.ask {
                asked.insert(thread.message.id.clone(), log::Held { by: faces.author(&ask.actor), text: ask.text, at: ask.at });
            }
            if let Some(at) = history.finished {
                finished.insert(thread.message.id.clone(), at);
            }
            if let Some(actor) = history.closer {
                goals.closers.insert(thread.message.id.clone(), actor);
            }
        }
        let mut files = BTreeMap::new();
        for file in messages.iter().flat_map(|message| &message.attachments) {
            if let Some(media) = self.file_media(board, file).await {
                files.insert(file.id.clone(), media);
            }
        }
        let entries = log::entries(&messages, &tasks, &asked, &finished, &files, &faces, &goals, host);
        Ok(self.with_agent_media_in(channel, entries).await)
    }

    /// What an agent's message or goal names (`at_harness::reply_media`),
    /// read as an agent's turn is.
    #[cfg(test)]
    async fn with_agent_media(&self, entries: Vec<ChannelEntry>) -> Vec<ChannelEntry> {
        self.with_agent_media_in("", entries).await
    }

    async fn with_agent_media_in(&self, channel: &str, mut entries: Vec<ChannelEntry>) -> Vec<ChannelEntry> {
        let (workspace_cwds, pane_cwds, bound_panes) = {
            let state = self.state.read().await;
            let workspace_cwds: Vec<std::path::PathBuf> = state
                .fleet
                .workspaces
                .iter()
                .filter(|ws| ws.channel.as_ref().is_some_and(|ch| ch.id.0 == channel))
                .filter_map(|ws| ws.path.as_deref())
                .filter(|path| !path.is_empty())
                .map(std::path::PathBuf::from)
                .collect();
            let pane_cwds: HashMap<String, std::path::PathBuf> = state
                .snapshot
                .panes
                .iter()
                .filter_map(|pane| pane.cwd.as_deref().filter(|cwd| !cwd.is_empty()).map(|cwd| (pane.id.clone(), std::path::PathBuf::from(cwd))))
                .collect();
            let bound_panes: Vec<(Option<String>, std::path::PathBuf)> = self
                .board
                .as_ref()
                .map(|board| {
                    channels::bound(&state.snapshot, board.url())
                        .into_iter()
                        .filter(|bound| bound.channel == channel)
                        .filter_map(|bound| pane_cwds.get(&bound.pane.0).cloned().map(|cwd| (bound.goal, cwd)))
                        .collect()
                })
                .unwrap_or_default();
            (workspace_cwds, pane_cwds, bound_panes)
        };
        for entry in &mut entries {
            let (by, text, media, goal_id) = match entry {
                ChannelEntry::Message { by, text, thread, media, .. } => (&*by, text, media, thread.as_deref()),
                ChannelEntry::Goal(goal) => (&goal.by, &mut goal.text, &mut goal.media, Some(goal.id.0.as_str())),
                _ => continue,
            };
            let Author::Agent { pane, .. } = by else {
                continue;
            };
            let mut base_dirs: Vec<std::path::PathBuf> = Vec::new();
            let push_unique = |dirs: &mut Vec<std::path::PathBuf>, dir: &std::path::PathBuf| {
                if !dirs.contains(dir) {
                    dirs.push(dir.clone());
                }
            };
            if let Some(goal_id) = goal_id {
                for (bound_goal, cwd) in &bound_panes {
                    if bound_goal.as_deref() == Some(goal_id) {
                        push_unique(&mut base_dirs, cwd);
                    }
                }
            }
            if let Some(pane_id) = pane {
                if let Some(cwd) = pane_cwds.get(&pane_id.0) {
                    push_unique(&mut base_dirs, cwd);
                }
            }
            for cwd in &workspace_cwds {
                push_unique(&mut base_dirs, cwd);
            }
            for (_, cwd) in &bound_panes {
                push_unique(&mut base_dirs, cwd);
            }
            let (shown, found) = self.media.read_text_in(text, &base_dirs).await;
            *text = shown;
            for item in found {
                if !media.iter().any(|kept| kept.id == item.id) {
                    media.push(item);
                }
            }
        }
        entries
    }

    /// What `channel`'s goals need besides its tasks (decision BO): which wait
    /// for a lead, what the app calls each goal's lead (a running one from the
    /// fleet, an ended one from the host's record), and the goal of each bound
    /// terminal, for a task its maker did not label.
    async fn goal_facts(&self, board: &client::Client, channel: &str) -> log::GoalFacts {
        let bound = {
            let state = self.state.read().await;
            channels::bound(&state.snapshot, board.url())
        };
        let fleet = self.fleet().await;
        let mut leads = self.ended.leads_of(channel);
        let mut makers = BTreeMap::new();
        for terminal in bound {
            let Some(goal) = terminal.goal else { continue };
            if terminal.parent.is_none() && terminal.channel == channel {
                if let Some(name) = crate::fleet::agent_name(&fleet, &terminal.pane) {
                    leads.insert(goal.clone(), name);
                }
            }
            makers.insert(format!("{}+{}", board.principal(), terminal.profile), goal);
        }
        log::GoalFacts { unstarted: self.directory.unstarted(), closers: BTreeMap::new(), leads, makers, stalled: self.directory.stalled(channel) }
    }

    /// An attachment as the phone draws it, keyed by the SHA-256 of its bytes:
    /// from its name when the host uploaded it under its upload name, else read
    /// back from the board once.
    async fn file_media(
        &self,
        board: &client::Client,
        file: &client::Attachment,
    ) -> Option<at_proto::Media> {
        if let Some(media) = self.directory.file(&file.id) {
            self.media.attachment(&media, &file.id, &file.name);
            return Some(media);
        }
        let sha = match log::named_sha(file) {
            Some(sha) => sha,
            None => match board.download(&file.id).await {
                Ok(bytes) => {
                    use sha2::Digest as _;
                    sha2::Sha256::digest(&bytes).iter().map(|byte| format!("{byte:02x}")).collect()
                }
                Err(error) => {
                    eprintln!("board: reading attachment {} failed: {error:#}", file.id);
                    return None;
                }
            },
        };
        let media = log::media_of(file, sha);
        self.media.attachment(&media, &file.id, &file.name);
        self.directory.remember_file(&file.id, media.clone());
        Some(media)
    }

    /// What no view of a task says, read from its thread's events once per
    /// change to the task: who put it on hold and what they asked, and when it
    /// finished. Never read for a task never claimed that has not finished,
    /// since only a claim's holder can ask.
    async fn history(
        &self,
        board: &client::Client,
        thread: &client::TaskThread,
    ) -> channels::History {
        use channels::History;
        let id = &thread.message.id;
        let Some(task) = thread.message.task.as_ref() else { return History::default() };
        let held = task.blocked.as_ref().map(|note| note.reason.clone());
        // The glue sees the hold's own event first; the history can lag it.
        if let (Some(text), Some(hold)) = (&held, self.directory.hold_of(id)) {
            return History { ask: Some(log::Ask { actor: hold.actor, text: text.clone(), at: hold.at }), ..History::default() };
        }
        if task.epoch == 0 && held.is_none() && !channels::finished(&task.state) {
            return History::default();
        }
        let Some(seen) = channels::Seen::of(thread) else { return History::default() };
        let read = match self.directory.history(id, &seen) {
            Some(read) => read,
            None => match board.thread_events(id).await {
                Ok(events) => {
                    let read = History::of(&events, id);
                    self.directory.remember_history(id, seen, read.clone());
                    read
                }
                Err(error) => {
                    eprintln!("board: reading task #{id}'s history failed: {error:#}");
                    History::default()
                }
            },
        };
        let ask = match (read.ask, held) {
            // What the board says is asked now wins over an older history read.
            (Some(read), Some(text)) => Some(log::Ask { text, ..read }),
            (ask, _) => ask,
        };
        History { ask, ..read }
    }

    /// The tasks of one channel: the glue's read when it is fresh, else one
    /// read of the board now (and the cache keeps it).
    async fn channel_tasks(
        &self,
        board: &client::Client,
        channel: &str,
    ) -> Result<Vec<client::TaskThread>, String> {
        if !self.directory.stale(channel) {
            return Ok(self.directory.tasks(channel));
        }
        let tasks = board
            .task_threads("all", Some(channel))
            .await
            .map_err(|error| format!("the board did not answer: {error}"))?;
        self.directory.put(channel, tasks.clone());
        Ok(tasks)
    }

    /// The names the phone draws the board's actors with: the person's handle,
    /// and each bound profile's pane.
    pub(crate) fn faces(&self, board: &client::Client) -> log::Faces {
        let state = self.state.try_read();
        let panes = match state {
            Ok(state) => channels::bound(&state.snapshot, board.url())
                .into_iter()
                .map(|term| (term.profile, term.pane))
                .collect(),
            Err(_) => BTreeMap::new(),
        };
        log::Faces { principal: board.principal().to_owned(), handle: board.handle().to_owned(), panes }
    }

    /// Post to a channel as the person, or answer a hold and resume it.
    pub(crate) async fn post(&self, posting: Posting<'_>) -> Result<String, String> {
        let Posting { channel, text, thread, mentions, media, files, resume, terms, agrees, hardline, notes } = posting;
        let board = self.board.as_ref().ok_or_else(|| "this host serves no board, so it has no channels".to_owned())?;
        if let Some(answer) = hardline {
            return self.answer_hardline(board, channel, thread, text, answer).await;
        }
        if thread.is_some() && !notes.is_empty() {
            return Err("notes are gathered into a new goal, not a reply".to_owned());
        }
        let gathered = self.gatherable(channel, notes).await?;
        let mut actors = BTreeMap::new();
        for pane in mentions {
            let profile = self.mention_profile(pane, channel).await?;
            actors.insert(pane.0.clone(), format!("{}+{}", board.principal(), profile));
        }
        let attached = attachments::attached(&self.uploads, media, files)?;
        let mut text = log::mentions_to_board(text, &actors);
        let mut attachments = if attached.is_empty() {
            Vec::new()
        } else {
            match self.upload_attachments(board, &attached).await {
                Ok(ids) => ids,
                Err(error) if client::refused(&error, "no_files") || client::refused(&error, "too_large") => {
                    eprintln!("board: it keeps no file this big, so each upload rides in the text as its path");
                    text = with_hints(&text, &attached);
                    Vec::new()
                }
                Err(error) => return Err(format!("uploading to the board failed: {error}")),
            }
        };
        let carrying: Vec<_> = gathered.iter().filter(|root| crate::board::notes::is_note(root)).cloned().collect();
        let covered = crate::board::notes::carry(&carrying, &mut attachments);
        let id = board
            .post_message(&channel.0, &text, thread, &attachments)
            .await
            .map_err(|error| format!("posting to {} failed: {error}", channel.0))?;
        self.warm_media(&attachments::sent(media, &attached));
        if resume {
            let task = thread.ok_or_else(|| format!("{id} is posted, but a resume needs the task's thread"))?;
            // A reply to a read-back the phone was told of as a hold asks for a
            // change: there is no hold to lift.
            if self.waiting_readback(board, task).await.is_none() {
                if let Err(error) = board.unblock(task).await {
                    return Err(format!("{id} is posted, but lifting the hold on #{task} failed: {error}"));
                }
            }
        }
        match (thread, terms, agrees) {
            (None, Some(terms), _) => {
                if let Err(error) = board.label(&id, &crate::board::terms::labels(terms)).await {
                    return Err(format!("{id} is posted, but keeping its terms failed: {error}"));
                }
            }
            (Some(goal), _, Some(readback)) => agree(board, &id, goal, readback).await?,
            _ => {}
        }
        if !notes.is_empty() {
            self.gather(board, &id, &gathered, &covered).await?;
            self.directory.bump();
        }
        // A word in a thought's thread asks its agent again.
        if thread.is_some_and(|thread| self.directory.asides(&channel.0).is_some_and(|roots| roots.contains(thread))) {
            self.directory.wake();
        }
        Ok(id)
    }

    /// The read-back `task`'s thread waits on, with the goal's channel; None
    /// when it is no goal, waits on none, or its thread could not be read.
    async fn waiting_readback(&self, board: &client::Client, task: &str) -> Option<(String, String)> {
        let detail = match board.thread(task).await {
            Ok(detail) => detail,
            Err(error) => {
                eprintln!("board: #{task}'s thread could not be read for its read-back: {error}");
                return None;
            }
        };
        let readback = log::waiting_readback(&detail.message, &detail.replies, &self.faces(board))?;
        Some((detail.message.channel, readback))
    }

    /// The person's answer to a task held on a hard line: the grant first, so
    /// a grant the host could not keep leaves the task held; then the words in
    /// its thread, then the hold lifted.
    async fn answer_hardline(
        &self,
        board: &client::Client,
        channel: &ChannelId,
        thread: Option<&str>,
        text: &str,
        answer: at_proto::HardLineAnswer,
    ) -> Result<String, String> {
        use at_proto::HardLineAnswer;
        let task = thread.ok_or_else(|| "a hard-line answer needs the task's thread".to_owned())?;
        let message = board.thread(task).await.map_err(|error| format!("reading #{task} failed: {error}"))?.message;
        if message.channel != channel.0 {
            return Err(format!("#{task} is not a task of {}", channel.0));
        }
        let line = crate::board::hardline::line_of(&message).ok_or_else(|| format!("#{task} is held on no hard line"))?;
        let goal = match goals::goal_label(&message.labels) {
            Some(goal) => goal,
            None => self
                .goal_facts(board, &channel.0)
                .await
                .goal_of(&message)
                .ok_or_else(|| format!("#{task} belongs to no goal, so there is nothing to grant"))?,
        };
        let granted = match answer {
            HardLineAnswer::Deny => Ok(()),
            HardLineAnswer::AllowOnce => self.grants.allow_once(&goal, line, task),
            HardLineAnswer::Widen => self.grants.widen(&goal, line),
        };
        granted.map_err(|error| format!("keeping the grant for #{task} failed: {error:#}"))?;
        let words = crate::board::hardline::reply(answer, line, text);
        let words = match answer {
            HardLineAnswer::Deny => words,
            _ if text.trim().is_empty() => words,
            _ => format!("{words}\n{}", text.trim()),
        };
        let id = board.post_message(&channel.0, &words, Some(task), &[]).await.map_err(|error| format!("posting to {} failed: {error}", channel.0))?;
        board.unblock(task).await.map_err(|error| format!("{id} is posted, but lifting the hold on #{task} failed: {error}"))?;
        Ok(id)
    }

    /// Close a goal as the person (decision BO): cancel it, then every task of
    /// it that has not finished. Its lead ends the way any canceled goal's
    /// does. Once the goal's own cancel went through it is closed: a task that
    /// will not cancel goes to the log, and the glue starts no worker on a
    /// task of a finished goal anyway.
    pub(crate) async fn close_goal(&self, channel: &ChannelId, goal: &TaskId) -> Result<(), String> {
        let board = self.board.as_ref().ok_or_else(|| "this host serves no board, so it has no channels".to_owned())?;
        let root = board
            .thread(&goal.0)
            .await
            .map_err(|error| format!("reading #{} failed: {error}", goal.0))?
            .message;
        if root.channel != channel.0 || !goals::is_goal(&root) {
            return Err(format!("#{} is not a goal of {}", goal.0, channel.0));
        }
        if let Some(task) = root.task.as_ref().filter(|task| channels::finished(&task.state)) {
            return Err(format!("goal #{} is already {}", goal.0, task.state));
        }
        match board.cancel(&goal.0, CLOSED_GOAL).await {
            Ok(()) => {}
            Err(error) if client::refused(&error, "task_finished") => {
                return Err(format!("goal #{} is already finished", goal.0));
            }
            Err(error) => return Err(format!("closing goal #{} failed: {error}", goal.0)),
        }
        self.grants.forget(&goal.0);
        let tasks = match board.task_threads("all", Some(&channel.0)).await {
            Ok(tasks) => tasks,
            Err(error) => {
                eprintln!("goal #{} is closed, but reading its tasks failed: {error:#}", goal.0);
                return Ok(());
            }
        };
        let facts = self.goal_facts(board, &channel.0).await;
        let open = tasks.iter().map(|thread| &thread.message).filter(|message| {
            message.task.as_ref().is_some_and(|task| !channels::finished(&task.state))
                && goals::goal_by_maker(message, |actor| facts.makers.get(actor).cloned()).as_deref() == Some(goal.0.as_str())
        });
        let mut failed = Vec::new();
        for message in open {
            match board.cancel(&message.id, CLOSED_WITH_GOAL).await {
                Ok(()) => {}
                Err(error) if client::refused(&error, "task_finished") => {}
                Err(error) => failed.push(format!("#{}: {error}", message.id)),
            }
        }
        if !failed.is_empty() {
            eprintln!("goal #{} is closed, but canceling its tasks failed: {}", goal.0, failed.join("; "));
        }
        Ok(())
    }

    /// Lift a task's hold with no words. On a goal whose read-back waits, which
    /// the phone was told of as a hold, Resume is the person's Looks right.
    pub(crate) async fn resume(&self, task: &TaskId) -> Result<(), String> {
        let board = self.board.as_ref().ok_or_else(|| "this host serves no board, so it has no channels".to_owned())?;
        if let Some((channel, readback)) = self.waiting_readback(board, &task.0).await {
            let id = board
                .post_message(&channel, "Looks right", Some(&task.0), &[])
                .await
                .map_err(|error| format!("saying Looks right on #{} failed: {error}", task.0))?;
            return agree(board, &id, &task.0, &readback).await;
        }
        board.unblock(&task.0).await.map_err(|error| format!("lifting the hold on #{} failed: {error}", task.0))
    }

    async fn upload_attachments(
        &self,
        board: &client::Client,
        attached: &[at_harness::Attached],
    ) -> Result<Vec<String>, anyhow::Error> {
        let mut ids = Vec::with_capacity(attached.len());
        for item in attached {
            let path = PathBuf::from(&item.path);
            let bytes = tokio::fs::read(&path)
                .await
                .with_context(|| format!("reading {} for the board", path.display()))?;
            let name = item
                .file
                .as_ref()
                .map(|file| file.name.clone())
                .or_else(|| path.file_name().map(|name| name.to_string_lossy().into_owned()))
                .unwrap_or_else(|| "attachment".to_owned());
            let attachment = board.upload(&name, content_type_of(&name), bytes).await?;
            ids.push(attachment.id);
        }
        Ok(ids)
    }

    /// The profile a pane writes as, when it is bound to this board.
    async fn member_profile(&self, pane: &PaneId) -> Option<String> {
        let board = self.board.as_ref()?;
        let state = self.state.read().await;
        let found = state.snapshot.panes.iter().find(|candidate| candidate.id == pane.0)?;
        crate::board::binding_of(&found.labels, board.url()).map(|binding| binding.profile)
    }

    /// The profile a mention is written as: a member's, or one a pane that is
    /// an agent in this channel's workspace takes on by being mentioned.
    async fn mention_profile(&self, pane: &PaneId, channel: &ChannelId) -> Result<String, String> {
        match self.member_profile(pane).await {
            Some(profile) => Ok(profile),
            None => self.join(pane, channel).await,
        }
    }

    /// An agent joins a channel the first time the person mentions it there:
    /// its terminal was started before the board was attached, or outside this
    /// host, so it carries no binding. It takes a profile no other terminal on
    /// this host writes as, keeps the channel's lead as its lead, and is owed
    /// an introduction the doorbell types before its first ring.
    async fn join(&self, pane: &PaneId, channel: &ChannelId) -> Result<String, String> {
        let board = self.board.as_ref().ok_or_else(|| "this host serves no board, so it has no channels".to_owned())?;
        let snapshot = self
            .runtime
            .snapshot()
            .await
            .map_err(|error| format!("could not read {}: {error:#}", pane.0))?;
        let found = snapshot
            .panes
            .iter()
            .find(|candidate| candidate.id == pane.0)
            .ok_or_else(|| format!("{} is not an agent bound to this board", pane.0))?;
        let agent = snapshot
            .agents
            .iter()
            .find(|agent| agent.pane_id == pane.0)
            .ok_or_else(|| format!("{} is a shell, not an agent; shells open raw", pane.0))?;
        let here = self.channel_of(&WorkspaceId(found.workspace_id.clone())).await;
        if here.as_deref() != Some(channel.0.as_str()) {
            return Err(format!("{} is not an agent bound to this board", pane.0));
        }
        // The name a started agent gets: the harness, then the lowest free
        // number, so two terminals never write as one profile (`only` refuses
        // to ring either of two that share one).
        let kind = agent.kind.clone().unwrap_or_else(|| "agent".to_owned());
        let profile = launch::free_name(&kind, taken_in(&snapshot).iter().map(String::as_str));
        let existing_lead = channels::lead_of(&channel.0, &channels::bound(&snapshot, board.url()))
            .map(|lead| lead.pane.0.clone());
        let lead = if existing_lead.is_none_or(|lead| lead == pane.0) { "1" } else { "0" };
        let labels = [
            (crate::board::PROFILE_LABEL, profile.as_str()),
            (crate::board::CHANNEL_LABEL, channel.0.as_str()),
            (crate::board::LEAD_LABEL, lead),
            (hc::NAME_LABEL, profile.as_str()),
        ];
        self.runtime
            .label(&pane.0, &labels)
            .await
            .map_err(|error| format!("binding {} to the board failed: {error:#}", pane.0))?;
        if let Ok(mut owed) = self.introductions.lock() {
            owed.insert(profile.clone());
        }
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after {} joined failed: {error:#}", pane.0);
        }
        Ok(profile)
    }

    /// The profiles a join owes an introduction: taken once, so the doorbell
    /// says it with the profile's first ring.
    pub(crate) fn take_introductions(&self) -> Vec<String> {
        match self.introductions.lock() {
            Ok(mut owed) => std::mem::take(&mut *owed).into_iter().collect(),
            Err(_) => Vec::new(),
        }
    }

    /// The workspace a pane is in, for a worker that joins its lead's.
    async fn workspace_of(&self, pane: &str) -> Option<String> {
        self.state.read().await.snapshot.panes.iter().find(|candidate| candidate.id == pane).map(|found| found.workspace_id.clone())
    }

    fn lock_started(&self) -> Vec<channels::Start> {
        self.started.lock().map(|started| started.clone()).unwrap_or_default()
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
        let fallback = self.probe_waiting(&built, &snapshot).await;
        {
            let waiting = lock(&self.waiting);
            waiting::apply(&mut built, waiting.overrides());
        }
        apply_subagents(&mut built, &lock(&self.subagents));
        if let Some(board) = self.board.as_ref() {
            let bound = channels::bound(&snapshot, board.url());
            fleet::apply_board(&mut built, &self.directory.view(board.principal(), board.handle(), &bound));
        }

        let (deltas, renamed, rechanneled, resolved, blocked, asked_by_fallback) = {
            let mut state = self.state.write().await;
            let previous = state.fleet.clone();
            let deltas = fleet::diff(&previous, &built, revision);
            let renamed = fleet::changed_workspaces(&previous, &built);
            let rechanneled = fleet::channels_changed(&previous, &built);
            let resolved = resolved_questions(&state.asked, &built);
            let blocked = blocked_panes(&built, &snapshot);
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
            (deltas, renamed, rechanneled, resolved, blocked, asked_by_fallback)
        };

        self.publish_fleet(&deltas, &renamed, rechanneled, &built);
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

    /// Read every working Hermes pane the fallback is due to look at, so a pane
    /// hidden behind a panel shows as blocked. Returns the questions it found.
    async fn probe_waiting(&self, fleet: &Fleet, snapshot: &RuntimeFleet) -> Vec<(PaneId, u64, Question)> {
        let screened = without_drivers(fleet, snapshot);
        let due = {
            let mut waiting = lock(&self.waiting);
            waiting.retain(&screened);
            waiting.due(&screened, Instant::now())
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
            match lock(&self.waiting).record(&pane, episode, question) {
                waiting::Decision::Asked { pane, episode, question } => {
                    eprintln!(
                        "waiting fallback: {} is waiting on a panel but herdr says working; showing it blocked in episode {episode}",
                        pane.0
                    );
                    asked.push((pane, episode, question));
                }
                waiting::Decision::Silent => {}
            }
        }
        asked
    }

    /// Whether a working Hermes pane still needs the fallback's periodic read,
    /// or a blocked pane may move on to its next question.
    async fn waiting_in_use(&self) -> bool {
        let (fleet, blocked) = {
            let state = self.state.read().await;
            (without_drivers(&state.fleet, &state.snapshot), blocked_panes(&state.fleet, &state.snapshot))
        };
        if !blocked.is_empty() {
            return true;
        }
        let waiting = lock(&self.waiting);
        !waiting.overrides().is_empty() || waiting.any_due(&fleet, Instant::now())
    }

    /// Questions a freshly connected client should see straight away.
    async fn current_questions(&self) -> Vec<Question> {
        let blocked = {
            let state = self.state.read().await;
            blocked_panes(&state.fleet, &state.snapshot)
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
                let sent = attachments::sent(media, &attached);
                self.warm_media(&sent);
                self.confirm_sent(pane, adapter, &attachments::unsent_text(text, &attached)).await?;
                lock(&self.sent_media).sent(pane, text, &sent);
                Ok(())
            }
            None => {
                self.runtime.prompt(&pane.0, &with_hints(text, &attached)).await?;
                self.warm_media(&attachments::sent(media, &attached));
                Ok(())
            }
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
    /// A driver is refused too: it takes its tasks and answers over its socket.
    async fn live_kind(&self, pane: &PaneId) -> Result<PaneKind, String> {
        if is_driver_pane(&self.state.read().await.snapshot, pane) {
            return Err(format!("{} is a headless worker; it takes no typed input", pane.0));
        }
        match self.runtime.agent(&pane.0).await {
            Ok(Some(agent)) => Ok(fleet::kind_of(&agent)),
            Ok(None) => Err(match self.runtime.pane(&pane.0).await {
                Ok(_) => format!("{} is a shell, not an agent; shells open raw", pane.0),
                Err(_) => format!("{} is not in this session", pane.0),
            }),
            Err(error) => Err(format!("could not read {}: {error:#}", pane.0)),
        }
    }

    /// Every agent pane's failure as its screen shows it. The zen view makes
    /// this read while a client watches the pane; the notifier needs it with
    /// no client at all, because a failed turn must reach the phone too.
    async fn scan_failures(&self) -> Vec<(PaneId, Option<Failure>)> {
        let panes = {
            let state = self.state.read().await;
            agent_panes(&state.fleet, &state.snapshot)
        };
        let mut failures = Vec::with_capacity(panes.len());
        for (pane, adapter) in panes {
            let Ok(screen) = self.screen(&pane.0).await else { continue };
            failures.push((pane, adapter.failure(&screen.view())));
        }
        failures
    }

    /// Read every agent pane's subagents; refresh the fleet when a count moved.
    async fn read_subagents(&self) -> Result<()> {
        let panes = {
            let state = self.state.read().await;
            agent_panes(&state.fleet, &state.snapshot)
        };
        let mut counts = HashMap::new();
        for (pane, adapter) in panes {
            let Ok(screen) = self.screen(&pane.0).await else { continue };
            let live = adapter.subagents(&screen.view()).live;
            if live > 0 {
                counts.insert(pane, live);
            }
        }
        if *lock(&self.subagents) == counts {
            return Ok(());
        }
        *lock(&self.subagents) = counts;
        self.refresh().await
    }

    /// The zen turns, the status rule, the subagents and the background
    /// processes, from one read of the pane.
    async fn read_zen(&self, pane: &PaneId) -> Option<(Vec<Turn>, Option<Busy>, Background)> {
        if is_driver_pane(&self.state.read().await.snapshot, pane) {
            return None;
        }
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
        let base_dirs: Vec<std::path::PathBuf> = (!cwd.is_empty()).then(|| std::path::PathBuf::from(&cwd)).into_iter().collect();
        let (agent_name, session) = (view.agent_name.map(str::to_owned), view.session.map(str::to_owned));
        let (session, turns_and_sources, processes) = tokio::task::spawn_blocking(move || {
            let view = PaneView {
                herdr_session: &herdr_session,
                pane_id: &pane_id,
                cwd: &cwd,
                agent_name: agent_name.as_deref(),
                session: session.as_deref(),
                title: &title,
                screen: &screen_text,
            };
            (adapter.session_id(&view), adapter.turns_with_media(&view), adapter.processes(&view))
        })
        .await
        .ok()?;
        let (turns, sources) = turns_and_sources?;
        self.media.register_sources(sources).await;
        let read_session = session.clone();
        let read = Read { session, failure: adapter.failure(&view), at: crate::pairing::now_secs() };
        let turns = lock(&self.failures).apply(pane, turns, queued, read);
        let turns = lock(&self.sent_media).apply(pane, turns);
        let busy = adapter.working(&view);
        let turns = lock(&self.stops).apply(pane, turns, queued, busy.as_ref());
        let (turns, behind) = lock(&self.follow).apply(pane, turns, queued, working, Instant::now());
        let turns = self.media.apply_in(turns, &base_dirs).await;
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

    /// Pre-generates previews for visual media the phone just uploaded so they
    /// survive the 7-day `uploads/` sweep even if never fetched back in time.
    fn warm_media(&self, media: &[at_proto::Media]) {
        for item in media {
            if item.kind != at_proto::MediaKind::File {
                self.media.warm(item.id.clone());
            }
        }
    }

    /// The preview of media `id`, when the host holds it (a file an agent
    /// named, an upload, a board attachment).
    async fn preview(&self, id: &str) -> Result<Preview, String> {
        let board = self.board.clone();
        self.media
            .preview(id, |attachment| async move {
                let board = board.ok_or_else(|| "this host serves no board".to_owned())?;
                board.download(&attachment).await.map_err(|error| format!("the board did not give the file: {error}"))
            })
            .await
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
        lock(&self.stops).sent(pane, interrupt.label, elapsed);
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

    /// Close a worker the board glue ended: its work is in its lead's
    /// checkout, so its tree and branch go next. The host's ended record
    /// keeps what the channel's `ended` line is drawn from (decision BM), with
    /// the worker's name, channel and start read before its pane leaves the
    /// fleet.
    pub(crate) async fn retire_worker(&self, pane: &str, lead: &str, since: u64) -> Result<bool, String> {
        let name = crate::fleet::agent_name(&self.fleet().await, &PaneId(pane.to_owned()));
        let (started, channel) = match self.runtime_fleet().await {
            Ok(fleet) => {
                let found = fleet.panes.iter().find(|candidate| candidate.id == pane);
                (
                    found.and_then(|found| found.labels.get(crate::board::STARTED_LABEL)?.parse().ok()),
                    found.and_then(|found| found.labels.get(crate::board::CHANNEL_LABEL).cloned()),
                )
            }
            Err(error) => {
                eprintln!("board: reading when {pane} started failed: {error:#}");
                (None, None)
            }
        };
        if !self.still_idle(pane, since).await {
            return Ok(false);
        }
        self.runtime.close_pane(pane).await.map_err(|error| format!("closing {pane} failed: {error:#}"))?;
        match (name, channel) {
            (Some(name), Some(channel)) => {
                let end = channels::End {
                    at: crate::board::glue::unix_now(),
                    channel,
                    lead: PaneId(lead.to_owned()),
                    worker: PaneId(pane.to_owned()),
                    name,
                    started,
                };
                if let Err(error) = self.ended.record(end) {
                    eprintln!("board: keeping that {pane} ended failed: {error:#}");
                }
            }
            _ => eprintln!("board: {pane} had no agent name or channel in the fleet, so its channel gets no ended line"),
        }
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a worker ended failed: {error:#}");
        }
        self.directory.bump();
        Ok(true)
    }

    /// Close a goal's lead the glue ended: its goal is over and its checkout
    /// clean. Its workers ended before it. `Ok(false)` when it took a turn
    /// since the glue read it idle in episode `since`. The name the app gave
    /// it is kept, so the goal it closed still says who did.
    pub(crate) async fn end_goal_lead(&self, pane: &str, since: u64, channel: &str, goal: &str) -> Result<bool, String> {
        let name = crate::fleet::agent_name(&self.fleet().await, &PaneId(pane.to_owned()));
        if !self.still_idle(pane, since).await {
            return Ok(false);
        }
        self.runtime.close_pane(pane).await.map_err(|error| format!("closing {pane} failed: {error:#}"))?;
        match name {
            Some(name) => {
                let end = crate::board::ended::LeadEnd {
                    at: crate::board::glue::unix_now(),
                    channel: channel.to_owned(),
                    goal: goal.to_owned(),
                    lead: PaneId(pane.to_owned()),
                    name,
                };
                if let Err(error) = self.ended.record_lead(end) {
                    eprintln!("board: keeping that {pane}, lead of goal #{goal}, ended failed: {error:#}");
                }
            }
            None => eprintln!("board: {pane} had no agent name in the fleet, so goal #{goal} is drawn with its profile"),
        }
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a goal's lead ended failed: {error:#}");
        }
        self.directory.bump();
        Ok(true)
    }

    /// Whether `pane`'s agent is still idle or done in the episode it was read
    /// in: the glue decides to close an agent at the top of a pass, and a turn
    /// the person or a ring starts before the close must not be closed under
    /// it. An agent the runtime cannot read is not closed.
    async fn still_idle(&self, pane: &str, since: u64) -> bool {
        match self.runtime.agent(pane).await {
            Ok(Some(agent)) => matches!(agent.status, Status::Idle | Status::Done) && agent.episode.0 == since,
            Ok(None) => false,
            Err(error) => {
                eprintln!("board: reading {pane} before closing it failed: {error:#}");
                false
            }
        }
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
            self.start_when_shell_ready(&launcher, &pane, taken, channel.as_deref(), None, &[])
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
            goal_done_notes: true,
            launchers: adapters::launchers(),
        }
    }

    /// Start a launcher's agent in a new tab at the workspace's folder; returns its pane.
    async fn start(&self, workspace: &WorkspaceId, kind: &str) -> Result<PaneId, String> {
        let channel = self.channel_of(workspace).await;
        let path = self.workspace_path(workspace).await?;
        let launcher = launch::find(kind).ok_or_else(|| format!("{kind} is not an agent this host starts"))?;
        self.start_launched(workspace, path.as_deref(), channel.as_deref(), &launcher, &[]).await
    }

    /// Start a 1-on-1 session in a new tab at the workspace's folder using the
    /// lead configured for that workspace's channel (its harness, model and
    /// effort).
    async fn start_lead(&self, workspace: &WorkspaceId) -> Result<PaneId, String> {
        let channel = self.channel_of(workspace).await;
        let path = self.workspace_path(workspace).await?;
        let own = match channel.as_deref() {
            Some(ch) => self.channel_settings().own(ch).map_err(|error| format!("{error:#}"))?,
            None => crate::channel_settings::Own::default(),
        };
        let channel_lead = match channel.as_deref() {
            Some(ch) => self.channel_lead_kind(ch).await,
            None => None,
        };
        let (role, _) = crate::channel_settings::lead(&own, self.agents_config(), channel_lead.as_deref());
        let (launcher, env) = match path.as_deref() {
            Some(tree) => self.ungoverned(&role.harness, role.model.as_ref(), role.effort.as_deref(), tree).await?,
            None => {
                let launcher = launch::on_model(&role.harness, role.model.as_ref(), role.effort.as_deref())
                    .ok_or_else(|| format!("{} is not an agent this host starts", role.harness))?;
                (launcher, Vec::new())
            }
        };
        self.start_launched(workspace, path.as_deref(), channel.as_deref(), &launcher, &env).await
    }

    async fn workspace_path(&self, workspace: &WorkspaceId) -> Result<Option<String>, String> {
        let state = self.state.read().await;
        state
            .fleet
            .workspaces
            .iter()
            .find(|candidate| &candidate.id == workspace)
            .map(|found| found.path.clone())
            .ok_or_else(|| format!("workspace {} is not in this session", workspace.0))
    }

    async fn start_launched(
        &self,
        workspace: &WorkspaceId,
        path: Option<&str>,
        channel: Option<&str>,
        launcher: &at_proto::Launcher,
        env: &[(String, String)],
    ) -> Result<PaneId, String> {
        let kind = launcher.kind.as_str();
        let launched = self
            .open_agent(launcher, &workspace.0, path, channel, None, None, &[], env)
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
        self.greet(&launched.pane, kind, self.binding_for(&launched.name, channel)).await;
        Ok(PaneId(launched.pane))
    }

    /// Start a board worker under its lead, in the tree the host made for it.
    ///
    /// It joins the lead's workspace — the design draws a lead's workers in its
    /// own row and drawer — while its tab starts in its own tree, and its
    /// labels carry that tree as its folder and the lead's channel. Its profile
    /// is fixed by its branch. Once it is idle the doorbell rings it for the
    /// task like any other terminal.
    pub(crate) async fn start_worker(
        &self,
        lead: &str,
        role: &crate::agents::Role,
        channel: &str,
        tree: &worktree::Made,
        of: Option<WorkerOf<'_>>,
    ) -> Result<PaneId, StartWorkerError> {
        let kind = role.harness.as_str();
        let model = role.model.as_ref();
        let effort = role.effort.as_deref();
        let workspace = self
            .workspace_of(lead)
            .await
            .ok_or_else(|| StartWorkerError::NotOpened(format!("{lead} is not in this session")))?;
        let goal = of.map(|of| of.goal);
        let (launcher, env) = match of.and_then(|of| of.terms.map(|terms| (of, terms))) {
            Some((of, terms)) => {
                let held = launch::Held {
                    goal: of.goal.to_owned(),
                    task: Some(of.task.to_owned()),
                    terms: *terms,
                    branch: tree.branch.clone(),
                    worktree: tree.path.clone().into(),
                };
                let governed = self.govern(kind, model, effort, &held, &tree.path).await.map_err(StartWorkerError::NotOpened)?;
                (governed.launcher, governed.env)
            }
            None => self.ungoverned(kind, model, effort, &tree.path).await.map_err(StartWorkerError::NotOpened)?,
        };
        let labels: Vec<(&str, &str)> = goal.map(|goal| (goals::GOAL_LABEL, goal)).into_iter().collect();
        let launched = self
            .open_agent(&launcher, &workspace, Some(&tree.path), Some(channel), Some(lead), Some(&tree.profile), &labels, &env)
            .await
            .map_err(StartWorkerError::NotOpened)?;
        if let Err(error) = self.wait_ready(&launched.pane, kind).await {
            // A boot the host stopped watching is not a boot that failed: the
            // pane and its tree stay, and the next refresh shows it if it comes.
            if let Err(refresh) = self.refresh().await {
                eprintln!("refresh after a slow worker start failed: {refresh:#}");
            }
            return Err(StartWorkerError::StillBooting(error));
        }
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a worker start failed: {error:#}");
        }
        self.greet(&launched.pane, kind, self.binding_for(&launched.name, Some(channel))).await;
        let at = crate::board::glue::unix_now();
        let started_at = at.to_string();
        let mut marks: Vec<(&str, &str)> = vec![(crate::board::STARTED_LABEL, &started_at)];
        marks.extend(of.map(|of| (crate::board::TASK_LABEL, of.task)));
        if let Err(error) = self.runtime.label(&launched.pane, &marks).await {
            eprintln!("board: marking when {} started failed: {error:#}", launched.pane);
        }
        if let Ok(mut started) = self.started.lock() {
            started.push(channels::Start {
                at,
                channel: channel.to_owned(),
                lead: PaneId(lead.to_owned()),
                worker: PaneId(launched.pane.clone()),
            });
        }
        self.directory.bump();
        Ok(PaneId(launched.pane))
    }

    /// Open a `redil agent` driver worker under its lead, in the lead's
    /// workspace, as `start_worker` opens a TUI one: under the `starting`
    /// serial, marked with when it started, and in the channel log's starts.
    /// Returns its tab and pane.
    pub(crate) async fn open_driver_worker(
        &self,
        lead: &str,
        channel: &str,
        cwd: &str,
        argv: &[String],
        labels: &[(&str, &str)],
    ) -> Result<(String, String), String> {
        let workspace = self.workspace_of(lead).await.ok_or_else(|| format!("{lead} is not in this session"))?;
        let at = crate::board::glue::unix_now();
        let started = at.to_string();
        let mut labels = labels.to_vec();
        labels.push((crate::board::STARTED_LABEL, &started));
        let opened = {
            let _serial = self.starting.lock().await;
            self.runtime.open_driver(&workspace, cwd, argv, Some(lead), &labels).await
        };
        let (tab, pane) = opened.map_err(|error| format!("could not open a driver: {error:#}"))?;
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a driver start failed: {error:#}");
        }
        if let Ok(mut starts) = self.started.lock() {
            starts.push(channels::Start { at, channel: channel.to_owned(), lead: PaneId(lead.to_owned()), worker: PaneId(pane.clone()) });
        }
        self.directory.bump();
        Ok((tab, pane))
    }

    /// Close a driver worker's pane.
    pub(crate) async fn close_driver(&self, pane: &str) -> Result<(), String> {
        self.runtime.close_pane(pane).await.map_err(|error| format!("closing {pane} failed: {error:#}"))?;
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a driver ended failed: {error:#}");
        }
        self.directory.bump();
        Ok(())
    }

    /// Start a goal's lead (decision 61): no parent, in the channel's own
    /// workspace and repo checkout, labelled `goal=<root id>` before its agent
    /// starts, so it is never once read as the channel's lead. It is not
    /// greeted: the glue's first ring tells it who it is and which goal it
    /// leads, in one prompt.
    pub(crate) async fn start_goal_lead(
        &self,
        channel: &str,
        goal: &str,
        role: &crate::agents::Role,
        workers: Option<&crate::agents::Role>,
        terms: Option<&at_proto::GoalTerms>,
    ) -> Result<GoalLead, String> {
        let kind = role.harness.as_str();
        let model = role.model.as_ref();
        let effort = role.effort.as_deref();
        let (workspace, folder) = self
            .checkout_of(channel)
            .await
            .ok_or_else(|| format!("no workspace in this session serves {channel}"))?;
        let (launcher, env, cwd) = match terms {
            Some(terms) => {
                let (branch, worktree) = worktree::goal_tree(&folder, goal)
                    .await
                    .map_err(|error| format!("goal #{goal}'s tree beside {folder}: {error:#}"))?;
                let cwd = worktree.to_string_lossy().into_owned();
                // A lead's task is the goal: its question blocks the goal, and an
                // Allow once for it is granted on the goal's id.
                let held = launch::Held { goal: goal.to_owned(), task: Some(goal.to_owned()), terms: *terms, branch, worktree };
                let governed = self.govern(kind, model, effort, &held, &cwd).await?;
                (governed.launcher, governed.env, cwd)
            }
            None => {
                let (launcher, env) = self.ungoverned(kind, model, effort, &folder).await?;
                (launcher, env, folder.clone())
            }
        };
        let recorded = workers.map(crate::channel_settings::labels).unwrap_or_default();
        let mut labels = vec![(goals::GOAL_LABEL, goal)];
        labels.extend(recorded.iter().map(|(key, value)| (*key, value.as_str())));
        let launched = self
            .open_agent(&launcher, &workspace, Some(&cwd), Some(channel), None, None, &labels, &env)
            .await?;
        let ready = self.wait_ready(&launched.pane, kind).await;
        if let Err(error) = self.refresh().await {
            eprintln!("refresh after a goal's lead started failed: {error:#}");
        }
        ready?;
        self.directory.bump();
        Ok(GoalLead { pane: launched.pane, profile: launched.name, folder: cwd })
    }

    /// Every channel the workspaces of the fleet as last read serve.
    pub(crate) async fn served_channels(&self) -> BTreeSet<String> {
        crate::board::channel::served(&self.state.read().await.fleet.workspaces)
    }

    /// The workspace that serves `channel` and its folder: the project's main
    /// checkout over a linked worktree of it.
    pub(crate) async fn checkout_of(&self, channel: &str) -> Option<(String, String)> {
        let state = self.state.read().await;
        state
            .fleet
            .workspaces
            .iter()
            .filter(|workspace| crate::board::channel::of_workspace(workspace) == channel)
            .filter_map(|workspace| Some((workspace.linked_worktree, workspace.id.0.clone(), workspace.path.clone()?)))
            .min_by_key(|(linked, _, _)| *linked)
            .map(|(_, workspace, folder)| (workspace, folder))
    }

    /// Open a tab at `cwd` in `workspace` and start `kind` in it, under the
    /// `starting` serial. `profile` fixes the agent's name: a worker's branch
    /// already carries it, so a name the runtime has taken is an error there
    /// rather than a rename. `labels` land on the tab's pane before the agent
    /// starts, so the binding the start adds never shows without them.
    #[allow(clippy::too_many_arguments)]
    async fn open_agent(
        &self,
        launcher: &at_proto::Launcher,
        workspace: &str,
        cwd: Option<&str>,
        channel: Option<&str>,
        parent: Option<&str>,
        profile: Option<&str>,
        labels: &[(&str, &str)],
        env: &[(String, String)],
    ) -> Result<Launched, String> {
        let kind = launcher.kind.as_str();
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
        if !labels.is_empty() {
            if let Err(error) = self.runtime.label(&pane, labels).await {
                if let Err(close) = self.runtime.close_tab(&tab).await {
                    eprintln!("closing tab {tab} after a failed label failed: {close:#}");
                }
                return Err(format!("could not label {pane}: {error:#}"));
            }
        }
        match self.start_when_shell_ready(launcher, &pane, taken, channel, profile, env).await {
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
    /// board binding and the folder to work in. One prompt, once the agent is
    /// ready to take it.
    async fn greet(&self, pane: &str, kind: &str, binding: Option<crate::board::Binding>) {
        if kind != HERMES || is_driver_pane(&self.state.read().await.snapshot, &PaneId(pane.to_owned())) {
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
        let skill = self.launch_roots.as_ref().and_then(|roots| {
            let skills = crate::skills::SkillRoots {
                user_home: roots.user_home.clone(),
                hermes_home: Some(roots.hermes_base.clone()),
            };
            skills.skill_ref(kind, crate::skills::WORKER)
        });
        let prompt = crate::board::introduction_with_skill(&binding.profile, &binding.url, Some(&folder), skill.as_deref());
        if let Err(error) = self.ring(pane, &prompt).await {
            eprintln!("telling {kind} in {pane} its board profile failed: {error:#}");
        }
    }

    /// Every agent name in the session, as herdr has them now, and every board
    /// profile a terminal already writes as: a join is labelled rather than
    /// started, so the runtime cannot refuse a profile it already carries.
    pub(crate) async fn taken_names(&self) -> Vec<String> {
        self.runtime.snapshot().await.map(|snapshot| taken_in(&snapshot)).unwrap_or_default()
    }

    /// The channel the agents in `workspace` serve, when a board is set.
    async fn channel_of(&self, workspace: &WorkspaceId) -> Option<String> {
        self.board.as_ref()?;
        let state = self.state.read().await;
        let found = state.fleet.workspaces.iter().find(|candidate| &candidate.id == workspace)?;
        Some(crate::board::channel::of_workspace(found))
    }

    /// A new tab's shell needs a moment to reach its prompt, so herdr answers
    /// `agent_pane_busy` for a while, and a name another start took meanwhile
    /// comes back as `agent_name_taken`: only those two are retried, the second
    /// with the next free name unless `profile` fixed one.
    async fn start_when_shell_ready(
        &self,
        launcher: &at_proto::Launcher,
        pane: &str,
        mut taken: Vec<String>,
        channel: Option<&str>,
        profile: Option<&str>,
        env: &[(String, String)],
    ) -> Result<String> {
        let (kind, args) = (launcher.kind.as_str(), launcher.args.as_slice());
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
            match self.runtime.start_agent(&name, kind, pane, args, binding.as_ref(), env).await {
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

/// The names and board profiles one snapshot shows a terminal already carries.
fn taken_in(snapshot: &RuntimeFleet) -> Vec<String> {
    let names = snapshot.agents.iter().filter_map(|agent| agent.name.clone());
    let profiles = snapshot.panes.iter().filter_map(|pane| pane.labels.get(crate::board::PROFILE_LABEL).cloned());
    names.chain(profiles).collect()
}

/// The type a file goes to the board as, from its name. Anything the board
/// would not show inline is the board's own octet-stream.
fn content_type_of(name: &str) -> &'static str {
    match name.rsplit('.').next().unwrap_or_default().to_ascii_lowercase().as_str() {
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "avif" => "image/avif",
        "heic" => "image/heic",
        "mp4" => "video/mp4",
        "mov" => "video/quicktime",
        "webm" => "video/webm",
        "3gp" => "video/3gpp",
        "mkv" => "video/x-matroska",
        "txt" | "log" => "text/plain",
        _ => "application/octet-stream",
    }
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

/// Every agent pane the fleet holds, with the adapter that reads it. A driver
/// is left out: its screen is a transcript no adapter reads.
fn agent_panes(fleet: &Fleet, snapshot: &RuntimeFleet) -> Vec<(PaneId, &'static dyn Adapter)> {
    fleet
        .workspaces
        .iter()
        .flat_map(|workspace| &workspace.panes)
        .filter(|pane| !is_driver_pane(snapshot, &pane.id))
        .filter_map(|pane| Some((pane.id.clone(), adapters::for_pane(&pane.kind)?)))
        .collect()
}

/// The fleet with its driver panes left out, for what reads screens.
fn without_drivers(fleet: &Fleet, snapshot: &RuntimeFleet) -> Fleet {
    let mut screened = fleet.clone();
    for workspace in &mut screened.workspaces {
        workspace.panes.retain(|pane| !is_driver_pane(snapshot, &pane.id));
    }
    screened
}

/// Whether the runtime labels `pane` as a `redil agent` driver.
fn is_driver_pane(snapshot: &RuntimeFleet, pane: &PaneId) -> bool {
    snapshot.panes.iter().any(|candidate| candidate.id == pane.0 && crate::board::is_driver(&candidate.labels))
}

fn is_blocked_episode(kind: &PaneKind, episode: u64) -> bool {
    matches!(
        kind,
        PaneKind::Agent { status: AgentStatus::Blocked, state_change_seq, .. } if *state_change_seq == episode
    )
}

/// Blocked agents whose adapter can read their question, with the episode. A
/// driver is left out: its questions come over its socket, not its screen.
fn blocked_panes(state: &Fleet, snapshot: &RuntimeFleet) -> Vec<(PaneId, u64, &'static dyn Adapter)> {
    state
        .workspaces
        .iter()
        .flat_map(|workspace| workspace.panes.iter())
        .filter(|pane| !is_driver_pane(snapshot, &pane.id))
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
        .unwrap_or_else(|_| "redil".to_owned());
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

/// Holds one gateway client's place in [`Host::clients`] until it is dropped,
/// however its handler ends.
struct Serving(Arc<Host>);

impl Drop for Serving {
    fn drop(&mut self) {
        self.0.clients.fetch_sub(1, Ordering::Relaxed);
    }
}

/// One failure as the notifier tells two of them apart: the same prompt failing
/// the same way. The screen wraps both where the pane is narrow, and the notice
/// is the tail of `text`, so the key is compared with no whitespace in it.
fn failure_key(failure: &Failure) -> String {
    format!("{}|{}", failures::compact(&failure.prompt), failures::compact(&failure.text))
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

/// The needs-you notifier (decision AL). It reads the host's own `Asked` and
/// `Resolved` — the same messages a gateway client gets — and the failures its
/// adapters read off a pane, so a phone hears about an agent waiting on you
/// while the app is closed and no client is attached.
async fn pump_push(host: Arc<Host>) {
    let mut notifier = Notifier::default();
    let mut settle = Settle::default();
    let mut events = host.events.subscribe();
    // A pane already blocked when the host starts was published before this pump
    // subscribed, and the host publishes an episode only once: the questions the
    // fleet shows now are seeded, so a host that starts mid-question still tells
    // a phone. They settle like any other read.
    for note in current_asks(&host).await {
        for event in settle.push(Event::Asked(note), Instant::now()) {
            deliver(&host, &mut notifier, event).await;
        }
    }
    let mut failures = tokio::time::interval(PUSH_FAILURE_INTERVAL);
    failures.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    // The first scan is what the host can see, not what it watched happen.
    let mut primed = false;
    let mut marks = BoardMarks::default();
    let mut board = host.board_feed();
    loop {
        tokio::select! {
            changed = async {
                match board.as_mut() {
                    Some(feed) => feed.changed().await.is_ok(),
                    None => std::future::pending().await,
                }
            } => {
                if !changed {
                    board = None;
                    continue;
                }
                tell_board(&host, &mut notifier, &mut marks).await;
            }
            event = events.recv() => match event {
                Ok(ServerMsg::Asked(question)) => {
                    let names = host.push_names().await;
                    let Some(note) = asked_note(&host, &names, question) else { continue };
                    for event in settle.push(Event::Asked(note), Instant::now()) {
                        deliver(&host, &mut notifier, event).await;
                    }
                }
                Ok(ServerMsg::Resolved { pane, episode }) => {
                    let resolved = Event::Resolved(resolved_note(&host, pane, episode));
                    for event in settle.push(resolved, Instant::now()) {
                        deliver(&host, &mut notifier, event).await;
                    }
                }
                Ok(_) => {}
                // A lagged receiver lost messages, not the fleet, and a lost
                // Resolved would leave a phone's notification up for good: the
                // fleet is the difference between what was told and what is.
                Err(broadcast::error::RecvError::Lagged(skipped)) => {
                    eprintln!("push: {skipped} events were lost; resyncing from the fleet");
                    for event in lost_events(&host, &notifier).await {
                        for event in settle.push(event, Instant::now()) {
                            deliver(&host, &mut notifier, event).await;
                        }
                    }
                }
                Err(broadcast::error::RecvError::Closed) => return,
            },
            () = settled(settle.next()) => {
                for event in settle.due(Instant::now()) {
                    deliver(&host, &mut notifier, event).await;
                }
            }
            _ = failures.tick() => {
                // No phone, no reads: the first scan after one registers primes.
                if host.push.with_phones(|phones| phones.is_empty()) {
                    continue;
                }
                let tell_phones = primed && host.push.wants(NotifyKind::Failed);
                tell_failures(&host, &mut notifier, tell_phones).await;
                primed = true;
                // A phone that registered since the board last moved hears of
                // the holds already open.
                tell_board(&host, &mut notifier, &mut marks).await;
            }
        }
    }
}

/// What the notifier last saw of the board: per channel, the tasks on hold,
/// failed or unstarted, the goals done, with their state and claim count, and which of the
/// phones' switches it saw them for. Only a channel whose marks moved is read
/// in full, since that read goes to the board.
#[derive(Debug, Default)]
struct BoardMarks {
    channels: BTreeMap<String, BTreeSet<(String, String, u64)>>,
    audience: BTreeSet<(String, bool, bool, bool)>,
}

impl BoardMarks {
    /// Take the phones as they are now. When one registered, or switched Holds,
    /// Failed or Finished goals on, since the last look, everything is read
    /// again as if for the first time: it hears of the holds still open, and
    /// the failed and done goals it finds are old news, never announced. Nobody
    /// to tell (no phone, or none wanting any of them) forgets what was seen
    /// for the same reason.
    fn audience(&mut self, phones: &[at_proto::PushRegistration]) -> bool {
        let now: BTreeSet<_> = phones
            .iter()
            .map(|phone| {
                let wants = |kind| phone.kinds.contains(&kind);
                (phone.key.clone(), wants(NotifyKind::Holds), wants(NotifyKind::Failed), wants(NotifyKind::Done))
            })
            .filter(|(_, holds, failed, done)| *holds || *failed || *done)
            .collect();
        let gained = now.iter().any(|(key, holds, failed, done)| {
            !self.audience.iter().any(|(had, had_holds, had_failed, had_done)| {
                had == key && (*had_holds || !holds) && (*had_failed || !failed) && (*had_done || !done)
            })
        });
        if now.is_empty() || gained {
            self.channels.clear();
        }
        self.audience = now;
        !self.audience.is_empty()
    }
}

/// A parked hard-line question marks as `parked`, so the check-back time that
/// unparks it moves the marks with nothing new on the board. A goal whose lead
/// did not start is a fact only this host holds (the board still has it
/// ready), so it marks too. An open goal marks with its newest reply, whether
/// that reply is labelled a read-back, and the root's agreement: a read-back
/// and its Looks right are replies that change no task state, and the labels
/// that make them so are put on after the post the board announces. A done
/// goal stays marked, so one created and finished between two looks is seen.
fn board_marks(
    tasks: &[crate::board::client::TaskThread],
    parked: &BTreeSet<String>,
    unstarted: &BTreeMap<String, String>,
) -> BTreeSet<(String, String, u64)> {
    tasks
        .iter()
        .filter_map(|thread| {
            let task = thread.message.task.as_ref()?;
            let id = &thread.message.id;
            if unstarted.contains_key(id) {
                return Some((id.clone(), "unstarted".to_owned(), task.epoch));
            }
            let state = if parked.contains(id) { "parked" } else { task.state.as_str() };
            let held = matches!(task.state.as_str(), "blocked" | "failed");
            let goal = crate::board::goals::is_goal(&thread.message);
            let open_goal = goal && !crate::board::channels::finished(&task.state);
            let done_goal = goal && task.state == "completed";
            match (held || done_goal, open_goal) {
                (_, true) => {
                    let last = thread.last.as_ref();
                    let word = |labels: Option<&BTreeMap<String, String>>, key: &str| labels.and_then(|labels| labels.get(key)).cloned().unwrap_or_default();
                    let (id_of_last, readback) = (last.map_or("", |last| last.id.as_str()), word(last.map(|last| &last.labels), crate::board::terms::READBACK_LABEL));
                    let agreed = word(Some(&thread.message.labels), crate::board::terms::AGREED_LABEL);
                    Some((id.clone(), format!("{state} {id_of_last} {readback} {agreed}"), task.epoch))
                }
                (true, false) => Some((id.clone(), state.to_owned(), task.epoch)),
                (false, false) => None,
            }
        })
        .collect()
}

/// A channel's holds and failed and done goals, as its log says them.
#[derive(Debug, Default, PartialEq, Eq)]
struct BoardNeeds {
    /// (task, goal, who holds it, the question)
    holds: Vec<(TaskId, bool, Author, String)>,
    /// (goal, its lead, the board's reason)
    failed_goals: Vec<(TaskId, Option<Author>, Option<String>)>,
    done_goals: Vec<DoneGoal>,
}

/// A goal its lead, or itself, completed.
#[derive(Debug, PartialEq, Eq)]
struct DoneGoal {
    goal: TaskId,
    lead: Option<Author>,
    result: Option<String>,
    finished: Option<i64>,
}

fn board_needs(entries: &[ChannelEntry]) -> BoardNeeds {
    let mut needs = BoardNeeds::default();
    // A parked hard-line question waits for the check-back: nothing asks yet.
    let parked: Vec<&TaskId> = entries
        .iter()
        .filter_map(|entry| match entry {
            ChannelEntry::Goal(goal) => goal.hardline.as_ref().filter(|ask| ask.parked).map(|ask| &ask.task),
            _ => None,
        })
        .collect();
    for entry in entries {
        match entry {
            ChannelEntry::Task { id, state: TaskState::Blocked, hold: Some(hold), .. } if !hold.answered && !parked.contains(&id) => {
                needs.holds.push((id.clone(), false, hold.by.clone(), hold.text.clone()));
            }
            ChannelEntry::Goal(goal) => match (&goal.state, &goal.hold) {
                (TaskState::Blocked, Some(hold)) if !hold.answered => {
                    needs.holds.push((goal.id.clone(), true, hold.by.clone(), hold.text.clone()));
                }
                (TaskState::Failed, _) => needs.failed_goals.push((goal.id.clone(), goal.lead.clone(), goal.result.clone())),
                // The person's own close reads canceled, and their own complete
                // names no closer: neither is news to them.
                (TaskState::Done, _) if matches!(goal.closed, Some(GoalCloser::Lead { .. } | GoalCloser::Itself { .. })) => {
                    needs.done_goals.push(DoneGoal { goal: goal.id.clone(), lead: goal.lead.clone(), result: goal.result.clone(), finished: goal.finished_at });
                }
                _ => {
                    if let Some((by, text)) = readback_waiting(goal, entries) {
                        needs.holds.push((goal.id.clone(), true, by, text));
                    }
                }
            },
            _ => {}
        }
    }
    needs
}

/// A goal's read-back that waits for the person's Looks right, as who said it
/// and its words: the phone hears it like a hold on the goal (goal #5327), as
/// the channel draws its answers (`readBackWaits`).
fn readback_waiting(goal: &at_proto::ChannelGoal, entries: &[ChannelEntry]) -> Option<(Author, String)> {
    goal.terms.as_ref()?;
    let readback = goal.readback.as_ref().filter(|readback| readback.agreed.is_none())?;
    if matches!(goal.state, TaskState::Done | TaskState::Failed | TaskState::Canceled) {
        return None;
    }
    entries.iter().find_map(|entry| match entry {
        ChannelEntry::Message { id, by, text, .. } if *id == readback.id && !matches!(by, Author::You) => {
            Some((by.clone(), text.clone()))
        }
        _ => None,
    })
}

/// Mark the person's reply `reply` as Looks right to `readback`, and goal
/// `goal` agreed, so the lead reads it whichever page holds the reply.
async fn agree(board: &client::Client, reply: &str, goal: &str, readback: &str) -> Result<(), String> {
    let agrees = BTreeMap::from([(crate::board::terms::AGREES_LABEL.to_owned(), readback.to_owned())]);
    let agreed = crate::board::terms::agreed_label(readback, crate::board::glue::unix_now());
    board
        .label(reply, &agrees)
        .await
        .map_err(|error| format!("{reply} is posted, but marking it Looks right failed: {error}"))?;
    board
        .label(goal, &agreed)
        .await
        .map_err(|error| format!("{reply} is posted, but marking goal #{goal} agreed failed: {error}"))
}

/// What one channel's needs tell the notifier, in the order they are decided:
/// each hold, the lift of every hold told about that is gone, then each failed
/// and done goal not told before. `first` is a channel the notifier has not
/// looked at since a phone started to listen: those goals are old and only
/// primed.
fn board_events(place: (&str, &str), channel: &ChannelId, label: &str, first: bool, needs: BoardNeeds, names: &push::Names, notifier: &Notifier) -> Vec<Event> {
    let (host_name, session) = place;
    let mut events = Vec::new();
    let held: Vec<TaskId> = needs.holds.iter().map(|(task, ..)| task.clone()).collect();
    for (task, goal, by, text) in needs.holds {
        let (harness, agent) = match &by {
            Author::Agent { pane: Some(pane), profile } => {
                (names.get(pane).map_or_else(|| push::harness_of_profile(profile), |named| named.harness.clone()), profile.clone())
            }
            Author::Agent { pane: None, profile } => (push::harness_of_profile(profile), profile.clone()),
            Author::Someone { handle } => (push::harness_of_profile(handle), handle.clone()),
            Author::You => continue,
        };
        events.push(Event::Held(PushNote::Held {
            host: host_name.to_owned(),
            session: session.to_owned(),
            at: push::now(),
            channel: channel.clone(),
            place: format!("{label} › #{}", task.0),
            task,
            goal,
            harness,
            agent,
            text,
        }));
    }
    for (told_channel, task) in notifier.holds() {
        if &told_channel != channel || held.contains(&task) {
            continue;
        }
        events.push(Event::HoldLifted(PushNote::HoldLifted {
            host: host_name.to_owned(),
            session: session.to_owned(),
            at: push::now(),
            channel: channel.clone(),
            task,
        }));
    }
    for (goal, lead, reason) in needs.failed_goals {
        if notifier.knows_goal_failed(channel, &goal) {
            continue;
        }
        if first {
            events.push(Event::GoalFailedBefore { channel: channel.clone(), goal });
            continue;
        }
        let agent = lead_name(lead);
        events.push(Event::GoalFailed(PushNote::GoalFailed {
            host: host_name.to_owned(),
            session: session.to_owned(),
            at: push::now(),
            channel: channel.clone(),
            place: format!("{label} › #{}", goal.0),
            goal,
            agent,
            reason,
        }));
    }
    for DoneGoal { goal, lead, result, finished } in needs.done_goals {
        if notifier.knows_goal_done(channel, &goal, finished) {
            continue;
        }
        if first {
            events.push(Event::GoalDoneBefore { channel: channel.clone(), goal, finished });
            continue;
        }
        events.push(Event::GoalDone {
            note: PushNote::GoalDone {
                host: host_name.to_owned(),
                session: session.to_owned(),
                at: push::now(),
                channel: channel.clone(),
                place: format!("{label} › #{}", goal.0),
                goal,
                agent: lead_name(lead),
                result,
            },
            finished,
        });
    }
    events
}

fn lead_name(lead: Option<Author>) -> Option<String> {
    match lead {
        Some(Author::Agent { profile, .. }) => Some(profile),
        Some(Author::Someone { handle }) => Some(handle),
        Some(Author::You) | None => None,
    }
}

/// Tell the phones about channel holds and failed goals (goal #1488's
/// redraw): every hold notifies until it is lifted, a lifted one clears, and
/// a goal that fails or is done notifies once. A channel seen for the first
/// time primes those goals, so an old one is never announced.
async fn tell_board(host: &Host, notifier: &mut Notifier, marks: &mut BoardMarks) {
    if host.board.is_none() {
        return;
    }
    let phones = host.push.with_phones(<[at_proto::PushRegistration]>::to_vec);
    if !marks.audience(&phones) {
        return;
    }
    let directory = host.directory();
    let unstarted = directory.unstarted();
    for channel in directory.channel_names() {
        let now = board_marks(&directory.tasks(&channel), &directory.parked(&channel), &unstarted);
        let first = !marks.channels.contains_key(&channel);
        if marks.channels.get(&channel) == Some(&now) {
            continue;
        }
        let entries = match host.channel_log(&channel).await {
            Ok(page) => page.entries,
            Err(error) => {
                eprintln!("push: {channel}'s holds could not be read: {error}");
                continue;
            }
        };
        marks.channels.insert(channel.clone(), now);
        let id = ChannelId(channel.clone());
        let (fleet, names) = (host.fleet().await, host.push_names().await);
        let label = fleet
            .workspaces
            .iter()
            .find(|workspace| workspace.channel.as_ref().is_some_and(|summary| summary.id == id))
            .map_or(channel.clone(), |workspace| workspace.label.clone());
        for event in board_events((&host.host_name, &host.session), &id, &label, first, board_needs(&entries), &names, notifier) {
            deliver(host, notifier, event).await;
        }
    }
}

/// Read every agent pane's failure once, and either tell the phones or prime
/// the notifier so an old failure is not announced when they start wanting them.
async fn tell_failures(host: &Host, notifier: &mut Notifier, tell_phones: bool) {
    let names = host.push_names().await;
    for (pane, failure) in host.scan_failures().await {
        let event = match failure {
            Some(failure) => {
                let Some(named) = names.get(&pane) else { continue };
                Event::Failed {
                    note: PushNote::Failed {
                        host: host.host_name.clone(),
                        session: host.session.clone(),
                        at: push::now(),
                        harness: named.harness.clone(),
                        agent: named.agent.clone(),
                        place: named.place.clone(),
                        pane: pane.clone(),
                        text: (!failure.text.is_empty()).then(|| failure.text.clone()),
                    },
                    key: failure_key(&failure),
                }
            }
            // Nothing is held for this pane, so there is nothing to forget.
            None if notifier.knows_failure(&pane) => Event::FailureGone(pane),
            None => continue,
        };
        tell(host, notifier, event, tell_phones).await;
    }
}

/// What a lagged receiver lost, read from the fleet instead of the channel: the
/// episodes it had told the phones about that are over, and the questions the
/// fleet shows that nobody was told.
async fn lost_events(host: &Host, notifier: &Notifier) -> Vec<Event> {
    let mut lost = Vec::new();
    for (pane, episode) in notifier.asked_episodes() {
        let still_blocked = host
            .pane(&pane)
            .await
            .is_some_and(|(pane, _)| is_blocked_episode(&pane.kind, episode));
        if !still_blocked {
            lost.push(Event::Resolved(resolved_note(host, pane, episode)));
        }
    }
    for note in current_asks(host).await {
        if let PushNote::Asked { question, .. } = &note {
            if !notifier.told_about(&question.pane, question.episode) {
                lost.push(Event::Asked(note));
            }
        }
    }
    lost
}

/// The questions the fleet shows right now, as the notes a phone is told.
async fn current_asks(host: &Host) -> Vec<PushNote> {
    let names = host.push_names().await;
    host.current_questions().await.into_iter().filter_map(|question| asked_note(host, &names, question)).collect()
}

/// The end of one episode, as the note that clears its notification.
fn resolved_note(host: &Host, pane: PaneId, episode: u64) -> PushNote {
    PushNote::Resolved { host: host.host_name.clone(), session: host.session.clone(), at: push::now(), pane, episode }
}

/// One question as its note, or None when the fleet no longer names its pane.
fn asked_note(host: &Host, names: &push::Names, question: Question) -> Option<PushNote> {
    let named = names.get(&question.pane)?;
    Some(PushNote::Asked {
        host: host.host_name.clone(),
        session: host.session.clone(),
        at: push::now(),
        harness: named.harness.clone(),
        agent: named.agent.clone(),
        place: named.place.clone(),
        question,
    })
}

/// Decide this event, but hand it to a phone only when `tell_phones`: otherwise
/// it is primed, so a failure the host read before anyone wanted it (a restart,
/// a kind switched on) is never announced as if it just happened.
async fn tell(host: &Host, notifier: &mut Notifier, event: Event, tell_phones: bool) {
    if tell_phones {
        deliver(host, notifier, event).await;
    } else {
        let _ = notifier.decide(event, &[]);
    }
}

/// Waits until `at`, or forever when nothing is held.
async fn settled(at: Option<Instant>) {
    match at {
        Some(at) => tokio::time::sleep_until(at.into()).await,
        None => std::future::pending().await,
    }
}

/// Decide who hears this, then seal and hand each copy over. A line names the
/// kind and the pane; the note's own text never reaches the log.
async fn deliver(host: &Host, notifier: &mut Notifier, event: Event) {
    match host.push.drop_unenrolled().await {
        Ok(0) => {}
        Ok(gone) => eprintln!("push: {gone} phone(s) no longer enrolled with this host were forgotten"),
        Err(error) => eprintln!("push: phones no longer enrolled could not be forgotten: {error}"),
    }
    let outgoing = host.push.with_phones(|phones| notifier.decide(event, phones));
    for outgoing in outgoing {
        let crate::push::Outgoing { registration, note, kind } = outgoing;
        let pane = push::note_pane(&note);
        let envelope = match push::seal(&note, &registration.key) {
            Ok(envelope) => envelope,
            Err(error) => {
                eprintln!("push: {} for {} was not sealed: {error}", kind.as_str(), pane.0);
                continue;
            }
        };
        let delivery = Delivery {
            kind,
            pane: pane.clone(),
            registration,
            envelope,
            collapse: push::collapse(&note),
            // One group (Android) / thread (iOS) per host and session, named
            // as the rail names them.
            thread: format!("{} [ {} ]", host.host_name, host.session),
        };
        if !host.push.enqueue(delivery) {
            let why = if host.push.sends() { "the queue is full" } else { "no sender configured" };
            eprintln!("push: {} for {}: {why}, nothing sent", kind.as_str(), pane.0);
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
        let connected = sessions.served().iter().any(|host| host.clients_connected());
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
        (Some(socket), true) => Arc::new(CoreRuntime::new(hc::Client::new(socket.clone())).with_hermes_home(options.hermes_home.clone())),
        (None, true) => {
            Arc::new(CoreRuntime::new(hc::Client::new(hc::socket_path(&options.session)?)).with_hermes_home(options.hermes_home.clone()))
        }
    };
    // Channels are terminals the host starts and rings on core; the TUI has
    // neither the labels nor the guarded send they need. A board whose URL is
    // wrong, down or tokenless is a startup error at `Client::open`, not a host
    // that looks healthy and never rings.
    // A config that does not parse stops the host here, before anything binds.
    let agents = match options.agents_config.as_deref() {
        Some(path) => {
            let config = crate::agents::load(path)?;
            eprintln!("redil: agents config {}", path.display());
            Some(Arc::new(config))
        }
        None => None,
    };
    let board = match options.board_url.as_deref() {
        None => None,
        Some(url) => {
            if !options.core {
                bail!("--board-url needs --runtime core: board channels run on herdr-core");
            }
            let opened = client::Client::open(url, None).await?;
            if let Some(note) = opened.note {
                eprintln!("redil: {note}");
            }
            eprintln!("redil: board {} as {}", opened.client.url(), opened.client.principal());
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
    let osewa_bin = resolve_osewa_bin(
        options.osewa_bin.as_deref(),
        std::env::var_os("HOME").map(PathBuf::from).as_deref(),
    );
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
        pair_port: options.pair_port,
        server_key,
        key_path,
        osewa_bin,
        device_prefix: options.device_prefix.clone(),
    };
    let pairing = Arc::new(Pairing::new(identity));

    let uploads = Uploads::new(Uploads::default_dir()?);
    tokio::spawn(uploads.clone().prune_forever());
    let channel_settings = Arc::new(crate::channel_settings::Store::at(crate::channel_settings::Store::default_path()?));
    let mut senders: Vec<Box<dyn crate::push::PushSender>> = Vec::new();
    if let Some(folder) = &options.push_outbox {
        senders.push(Box::new(
            Outbox::new(folder.clone()).with_context(|| format!("making the push outbox {}", folder.display()))?,
        ));
    }
    if let Some(path) = &options.fcm_service_account {
        senders.push(Box::new(crate::push::fcm::FcmSender::open(path)?));
    }
    let sender: Option<Box<dyn crate::push::PushSender>> = match senders.len() {
        0 => {
            eprintln!("push: no outbox or FCM account configured; notifications are decided and logged, never sent");
            None
        }
        1 => senders.pop(),
        _ => Some(Box::new(crate::push::sender::Fanout(senders))),
    };
    if let Some(sender) = &sender {
        eprintln!("push: notes go to {}", sender.describe());
    }
    let store = match crate::push::Store::default_path() {
        Some(path) => crate::push::Store::open_or_set_aside(path),
        None => crate::push::Store::in_memory(),
    };
    let mut push = Push::new(store, sender);
    match crate::enroll_name::devices_path() {
        Ok(devices) => push = push.with_devices(devices),
        Err(error) => eprintln!("push: registrations are not bound to osewa's devices: {error:#}"),
    }
    let push = Arc::new(push);
    let named = runtime.named_sessions();
    let host = Arc::new(Host::new(
        runtime,
        options.session.clone(),
        options.host_name.clone(),
        uploads,
        Arc::default(),
        board.clone(),
    )
    .with_agents(agents.clone())
    .with_ended(Arc::new(crate::board::ended::Ended::open(crate::board::ended::Ended::default_path()?)))
    .with_notices(Arc::new(direct::Store::open(direct::Store::default_path()?)))
    .with_channel_settings(channel_settings.clone())
    .with_grants(Arc::new(crate::board::hardline::Store::at(crate::board::hardline::Store::default_path()?)))
    .with_launch_roots(match crate::launch::Roots::discover(options.hermes_home.as_ref().map(|own| own.home.as_path())) {
        Ok(roots) => Some(roots),
        Err(error) => {
            eprintln!("redil: no access presets for goals: {error}");
            None
        }
    })
    .with_push(push));
    let warmed = host.clone();
    tokio::spawn(async move {
        for (kind, offer) in warmed.model_offers().await {
            eprintln!("redil: {kind} models: {}", crate::agents::summary(&offer));
        }
    });
    let board_cli = options.board_cli.clone().unwrap_or_else(|| PathBuf::from("vb"));
    let drivers = match &board {
        Some(client) if serves_leads(true, options.driver_workers) => {
            let dir = crate::board::drivers::conn::socket_dir().context("a folder for driver sockets (--driver-workers=false runs without)")?;
            let exe = std::env::current_exe().context("the redil a driver worker runs as")?;
            let lead_socket = match options.a2a_socket.clone() {
                Some(path) => path,
                None => crate::a2a::socket_path().map_err(|_| anyhow!("XDG_RUNTIME_DIR is not set; pass --a2a-socket"))?,
            };
            let vb = crate::board::as_profile::Vb::new(board_cli.display().to_string(), client.url());
            eprintln!("redil: {} workers run as drivers, sockets in {}", options.driver_kinds, dir.display());
            Some(Arc::new(
                crate::board::drivers::Drivers::new(vb, client.clone(), dir, exe, options.hermes_home.clone())
                    .with_guard_log(host.guard_log())
                    .with_events(crate::a2a_events::Sink::at_default())
                    .with_lead_socket(lead_socket),
            ))
        }
        _ => None,
    };
    let glue = board.map(|client| {
        Arc::new(
            crate::board::glue::Glue::new(client, board_cli.clone(), host.directory())
            .with_drivers(drivers.clone())
            .with_driver_kinds(options.driver_kinds.clone())
            .with_agents(agents.clone())
            .with_channel_settings(channel_settings.clone())
            .with_skills(crate::skills::SkillRoots::discover(options.hermes_home.as_ref().map(|own| own.home.as_path())))
            .with_cursor(crate::board::cursor::Cursor::default_path().ok().map(crate::board::cursor::Cursor::at)),
        )
    });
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
    // Only a host with drivers has leads to answer: a host without a board
    // never touches the socket, so two hosts sharing XDG_RUNTIME_DIR do not
    // fight over it.
    let a2a_server = match drivers.as_ref().and_then(|drivers| drivers.lead_socket().map(|path| (drivers.clone(), path.to_owned()))) {
        None => None,
        Some((drivers, path)) => match crate::a2a::bind(&path).await {
            Ok(listener) => {
                let events = drivers.events().clone();
                let server = crate::a2a::spawn(listener, Some(drivers), host.clone(), events);
                eprintln!("redil: leads reach this host at {}", path.display());
                Some((path, server))
            }
            Err(error) => {
                // The mint socket is already bound: a start that fails here leaves nothing behind.
                if let Err(release) = crate::pairing::release_mint_socket(&mint_socket) {
                    eprintln!("redil: could not remove {}: {release}", mint_socket.display());
                }
                return Err(error);
            }
        },
    };

    eprintln!(
        "redil: session {} | gateway 127.0.0.1:{} | pair 127.0.0.1:{} | mint {}",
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
        return stop_serving(&mint_socket, a2a_server).await;
    }

    // the host's own session is read for as long as it runs
    drop(spawn_pumps(&host));
    // Only the session the host was started for notifies: any other is read
    // only while a phone has it open, which is when it needs no push.
    tokio::spawn(pump_push(host.clone()));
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
    stop_serving(&mint_socket, a2a_server).await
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
            Err(error) => eprintln!("redil: cannot listen for SIGTERM: {error}"),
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
                        "redil: herdr session {session} answered after {}s",
                        started.elapsed().as_secs()
                    );
                }
                return Ok(true);
            }
            Err(error) => {
                let now = Instant::now();
                if reported.is_none_or(|last| now.duration_since(last) >= HERDR_REPORT) {
                    eprintln!(
                        "redil: herdr session {session} is not answering yet, serving and \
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

/// Removes the sockets this host bound. A file left behind is worse than no
/// file: `pair` would connect to nothing, and the next start would have to guess
/// whether the path is live.
async fn stop_serving(mint_socket: &std::path::Path, a2a: Option<(PathBuf, crate::a2a::Server)>) -> Result<()> {
    if let Some((path, server)) = a2a {
        server.stop().await;
        if let Err(error) = crate::a2a::release(&path) {
            eprintln!("redil: stopped; could not remove {}: {error}", path.display());
        }
    }
    match tokio::fs::remove_file(mint_socket).await {
        Ok(()) => eprintln!("redil: stopped; removed {}", mint_socket.display()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            eprintln!("redil: stopped; {} was already gone", mint_socket.display())
        }
        Err(error) => {
            eprintln!("redil: stopped; could not remove {}: {error}", mint_socket.display())
        }
    }
    Ok(())
}

/// Whether a host answers leads on `a2a.sock`: only with a board to hand
/// their work through and driver workers on.
fn serves_leads(board: bool, driver_workers: bool) -> bool {
    board && driver_workers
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

/// Channels one connection watches. Every change on the board rereads each of
/// them, so the set stops at `MAX_WATCHED` like the panes' does.
fn watch_channel(watched: &mut Vec<ChannelId>, channel: &ChannelId) -> std::result::Result<(), String> {
    if watched.contains(channel) {
        return Ok(());
    }
    if watched.len() >= MAX_WATCHED {
        return Err(format!("this connection already watches {MAX_WATCHED} channels"));
    }
    watched.push(channel.clone());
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

pub(crate) async fn handle_client(stream: TcpStream, sessions: Arc<Sessions>) -> Result<()> {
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
    let _served = host.serving();

    write_message(&mut write, &host.welcome()).await?;
    write_message(&mut write, &ServerMsg::Fleet(host.fleet().await)).await?;
    for question in host.current_questions().await {
        write_message(&mut write, &ServerMsg::Asked(question)).await?;
    }
    for commands in host.commands().await {
        write_message(&mut write, &commands).await?;
    }

    let mut events = host.events.subscribe();
    // dropped with the connection, which is what stops a desktop's notes
    let (link, mut pushed) = host.push.links().open();
    // after the subscribe, so a change between the two is not lost
    for notice in host.notices.recent(NOTICES_ON_CONNECT) {
        write_message(&mut write, &ServerMsg::LeadNotice(notice.wire())).await?;
    }
    // starts run off this loop: an agent takes seconds to come up, and turns must keep flowing meanwhile
    let (started_tx, mut started_rx) = tokio::sync::mpsc::unbounded_channel::<(u32, Result<PaneId, String>)>();
    let (worktree_tx, mut worktree_rx) = tokio::sync::mpsc::unbounded_channel::<(u32, Result<WorktreeMade, String>)>();
    let (preview_tx, mut preview_rx) = tokio::sync::mpsc::unbounded_channel::<(String, Result<Preview, String>)>();
    let mut watched: Vec<PaneId> = Vec::new();
    let mut last_turns: HashMap<PaneId, Vec<at_proto::Turn>> = HashMap::new();
    let mut last_working: HashMap<PaneId, (Option<Busy>, Instant)> = HashMap::new();
    let mut last_background: HashMap<PaneId, Background> = HashMap::new();
    let mut watched_channels: Vec<ChannelId> = Vec::new();
    let mut last_channels: HashMap<ChannelId, Vec<ChannelEntry>> = HashMap::new();
    let mut last_canvases: HashMap<ChannelId, Canvas> = HashMap::new();
    // A host with no board still needs a receiver for the select; keeping its
    // sender alive here makes `changed` wait forever instead of returning.
    let (_feed_keep, mut board_feed) = match host.board_feed() {
        Some(feed) => (None, feed),
        None => {
            let (sender, receiver) = tokio::sync::watch::channel(0_u64);
            (Some(sender), receiver)
        }
    };
    let mut media_updates = host.media.updates();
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
                    ClientMsg::WatchChannel { channel } => {
                        if let Err(reason) = watch_channel(&mut watched_channels, &channel) {
                            write_message(&mut write, &ServerMsg::Refused { reason }).await?;
                            continue;
                        }
                        // The canvas first: reading it names the notes the log leaves out.
                        let canvas = read_canvas(&host, &channel).await;
                        let result = host.channel_log(&channel.0).await;
                        match result {
                            Ok(LogPage { entries, start }) => {
                                last_channels.insert(channel.clone(), entries.clone());
                                write_message(&mut write, &ServerMsg::Channel {
                                    channel: channel.clone(),
                                    from: 0,
                                    entries,
                                    start,
                                })
                                .await?;
                                if let Some(canvas) = canvas {
                                    last_canvases.insert(channel.clone(), canvas.clone());
                                    write_message(&mut write, &ServerMsg::Canvas { channel, canvas }).await?;
                                }
                            }
                            Err(reason) => {
                                write_message(&mut write, &ServerMsg::ChannelFailed { channel, reason }).await?;
                            }
                        }
                    }
                    ClientMsg::UnwatchChannel { channel } => {
                        watched_channels.retain(|watched| watched != &channel);
                        last_channels.remove(&channel);
                        last_canvases.remove(&channel);
                    }
                    ClientMsg::ReadOlder { channel, before } => {
                        let message = match host.channel_older(&channel.0, &before).await {
                            Ok(LogPage { entries, start }) => ServerMsg::ChannelOlder { channel, before, entries, start },
                            Err(reason) => ServerMsg::ChannelOlderFailed { channel, before, reason },
                        };
                        write_message(&mut write, &message).await?;
                    }
                    ClientMsg::Post { request, channel, text, thread, mentions, media, files, resume, terms, agrees, hardline, notes } => {
                        let posting = Posting {
                            channel: &channel,
                            text: &text,
                            thread: thread.as_deref(),
                            mentions: &mentions,
                            media: &media,
                            files: &files,
                            resume,
                            terms: terms.as_ref(),
                            agrees: agrees.as_deref(),
                            hardline,
                            notes: &notes,
                        };
                        match host.post(posting).await {
                            Ok(id) => write_message(&mut write, &ServerMsg::Posted { request, id }).await?,
                            Err(reason) => write_message(&mut write, &ServerMsg::PostFailed { request, reason }).await?,
                        }
                    }
                    ClientMsg::GoalAct { request, channel, goal, act } => {
                        let done = host.goal_act(&channel, &goal, act).await.map(|()| None);
                        write_message(&mut write, &canvas_answer(request, done)).await?;
                    }
                    ClientMsg::LinkGoals { request, channel, a, b, unlink } => {
                        let done = host.link_goals(&channel, &a, &b, unlink, None).await.map(|_| None);
                        write_message(&mut write, &canvas_answer(request, done)).await?;
                    }
                    ClientMsg::AddNote { request, channel, text, media, files, brought } => {
                        let done = host.add_note(&channel, &text, &media, &files, brought.as_ref()).await.map(Some);
                        write_message(&mut write, &canvas_answer(request, done)).await?;
                    }
                    ClientMsg::EditNote { request, channel, note, text, keep, media, files } => {
                        let edit = NoteEdit { note: &note, text: &text, keep: &keep, media: &media, files: &files };
                        let done = host.edit_note(&channel, edit).await.map(Some);
                        write_message(&mut write, &canvas_answer(request, done)).await?;
                    }
                    ClientMsg::NoteAct { request, channel, notes, act } => {
                        let done = host.note_act(&channel, &notes, &act).await.map(|()| None);
                        write_message(&mut write, &canvas_answer(request, done)).await?;
                    }
                    ClientMsg::Think { request, channel, kind, notes } => {
                        let done = host.think(&channel, kind, &notes).await.map(Some);
                        write_message(&mut write, &canvas_answer(request, done)).await?;
                    }
                    ClientMsg::TellLead { notice } => {
                        if let Err(reason) = host.tell_again(&notice) {
                            write_message(&mut write, &ServerMsg::Refused { reason }).await?;
                        }
                    }
                    ClientMsg::Resume { request, channel: _, task } => match host.resume(&task).await {
                        Ok(()) => write_message(&mut write, &ServerMsg::Resumed { request }).await?,
                        Err(reason) => write_message(&mut write, &ServerMsg::ResumeFailed { request, reason }).await?,
                    },
                    ClientMsg::CloseGoal { request, channel, goal } => match host.close_goal(&channel, &goal).await {
                        Ok(()) => write_message(&mut write, &ServerMsg::GoalClosed { request }).await?,
                        Err(reason) => write_message(&mut write, &ServerMsg::CloseGoalFailed { request, reason }).await?,
                    },
                    ClientMsg::SetChannelSettings { request, channel, role, choice } => {
                        for answer in crate::channel_settings::set(&host, request, channel, role, choice).await {
                            write_message(&mut write, &answer).await?;
                        }
                    }
                    ClientMsg::ReadChannelSettings { channel } => {
                        write_message(&mut write, &crate::channel_settings::read(&host, channel).await).await?;
                    }
                    ClientMsg::ReadModels { harness } => {
                        write_message(&mut write, &crate::channel_settings::read_models(&host, harness).await).await?;
                    }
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
                    ClientMsg::FetchPreview { id } => {
                        let host = Arc::clone(&host);
                        let preview_tx = preview_tx.clone();
                        tokio::spawn(async move {
                            let _ = preview_tx.send((id.clone(), host.preview(&id).await));
                        });
                    }
                    ClientMsg::Send { pane, text, media, files, request } => {
                        if let Err(error) = host.send_from_app(&pane, &text, &media, &files).await {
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
                    ClientMsg::StartLead { request, workspace } => {
                        let host = Arc::clone(&host);
                        let started_tx = started_tx.clone();
                        tokio::spawn(async move {
                            let result = host.start_lead(&workspace).await;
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
                    ClientMsg::RegisterPush { request, push: phone } => {
                        let desktop = (phone.platform == at_proto::PushPlatform::Desktop).then(|| phone.device.clone());
                        let answered = match host.push.register(phone).await {
                            Ok(()) => {
                                if let Some(device) = desktop {
                                    link.bind(&device);
                                }
                                ServerMsg::PushRegistered { request }
                            }
                            Err(reason) => ServerMsg::PushFailed { request, reason },
                        };
                        write_message(&mut write, &answered).await?;
                    }
                    ClientMsg::UnregisterPush { request, key } => {
                        let answered = match host.push.unregister(&key).await {
                            Ok(()) => ServerMsg::PushRegistered { request },
                            Err(reason) => ServerMsg::PushFailed { request, reason },
                        };
                        write_message(&mut write, &answered).await?;
                    }
                }
            }
            Some(envelope) = pushed.recv() => write_message(&mut write, &ServerMsg::Push { envelope }).await?,
            Some((id, result)) = preview_rx.recv() => {
                match result {
                    Ok(preview) => {
                        for message in preview_messages(&id, &preview) {
                            write_message(&mut write, &message).await?;
                        }
                    }
                    Err(reason) => {
                        eprintln!("preview {id} failed: {reason}");
                        write_message(&mut write, &ServerMsg::PreviewFailed { id, reason }).await?;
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
            _ = async {
                tokio::select! {
                    _ = board_feed.changed() => {}
                    _ = media_updates.changed() => {}
                }
            }, if !watched_channels.is_empty() => {
                for channel in watched_channels.clone() {
                    let canvas = read_canvas(&host, &channel).await;
                    let result = host.channel_log(&channel.0).await;
                    match result {
                        Ok(LogPage { entries, start }) => {
                            let from = last_channels.get(&channel)
                                .map_or(Some(0), |previous| channel_update_from(previous, &entries));
                            if let Some(from) = from {
                                write_message(&mut write, &ServerMsg::Channel {
                                    channel: channel.clone(),
                                    from: from as u32,
                                    entries: entries[from..].to_vec(),
                                    start: start && from == 0,
                                })
                                .await?;
                                last_channels.insert(channel.clone(), entries);
                            }
                        }
                        Err(reason) => {
                            write_message(&mut write, &ServerMsg::ChannelFailed { channel, reason }).await?;
                            continue;
                        }
                    }
                    if let Some(canvas) = canvas.filter(|canvas| last_canvases.get(&channel) != Some(canvas)) {
                        last_canvases.insert(channel.clone(), canvas.clone());
                        write_message(&mut write, &ServerMsg::Canvas { channel, canvas }).await?;
                    }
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

/// A watched channel's canvas; one the board did not give leaves the phone
/// with the last it holds.
async fn read_canvas(host: &Host, channel: &ChannelId) -> Option<Canvas> {
    match host.canvas(&channel.0).await {
        Ok(canvas) => Some(canvas),
        Err(reason) => {
            eprintln!("board: reading {}'s canvas failed: {reason}", channel.0);
            None
        }
    }
}

fn canvas_answer(request: u32, done: Result<Option<String>, String>) -> ServerMsg {
    match done {
        Ok(id) => ServerMsg::CanvasActed { request, id },
        Err(reason) => ServerMsg::CanvasActFailed { request, reason },
    }
}

/// A preview as the chunks the phone reads in order.
fn preview_messages(id: &str, preview: &Preview) -> Vec<ServerMsg> {
    use base64::Engine as _;
    let mut chunks: Vec<&[u8]> = preview.jpeg.chunks(UPLOAD_CHUNK).collect();
    if chunks.is_empty() {
        chunks.push(&[]);
    }
    let count = chunks.len();
    let mut offset = 0_u64;
    chunks
        .into_iter()
        .enumerate()
        .map(|(index, chunk)| {
            let message = ServerMsg::Preview {
                id: id.to_owned(),
                width: preview.width,
                height: preview.height,
                seconds: preview.seconds,
                offset,
                data: base64::engine::general_purpose::STANDARD.encode(chunk),
                last: index + 1 == count,
            };
            offset += chunk.len() as u64;
            message
        })
        .collect()
}

fn channel_update_from(previous: &[ChannelEntry], current: &[ChannelEntry]) -> Option<usize> {
    if current.len() < previous.len() {
        return Some(0);
    }
    let shared = previous.iter().zip(current).take_while(|(old, new)| old == new).count();
    (shared < current.len()).then_some(shared)
}

async fn write_message(write: &mut tokio::net::tcp::OwnedWriteHalf, message: &ServerMsg) -> Result<()> {
    let line = encode_line(message)?;
    write.write_all(line.as_bytes()).await?;
    write.flush().await?;
    Ok(())
}

fn resolve_osewa_bin(explicit: Option<&std::path::Path>, home: Option<&std::path::Path>) -> PathBuf {
    if let Some(path) = explicit {
        return path.to_path_buf();
    }
    home.map(|h| h.join(".local/bin/osewa"))
        .filter(|path| path.is_file())
        .unwrap_or_else(|| PathBuf::from("osewa"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_host_with_a_board_and_drivers_serves_leads() {
        assert!(serves_leads(true, true));
        assert!(!serves_leads(false, true), "a host with no board never binds a2a.sock");
        assert!(!serves_leads(true, false));
        assert!(!serves_leads(false, false));
    }
    use at_proto::{HostDid, NoticeState};
    use crate::runtime::fake::{fleet_with, pane as fake_pane, workspace as fake_workspace, Call, FakeRuntime};
    use crate::runtime::tui::fake_herdr::{FakeHerdr, Reply};
    use crate::runtime::{Episode, RuntimeAgent, RuntimePane, RuntimeWorkspace, RuntimeWorktree};
    use std::sync::atomic::AtomicBool;
    use serde_json::{json, Value};
    use crate::push::sender::Recorder;
    use crate::push::Store;
    use at_proto::PushRegistration;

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

    fn recording(fake: &FakeHerdr, recorder: &Arc<Recorder>) -> Arc<Host> {
        let push = Arc::new(Push::new(Store::in_memory(), Some(Box::new(Arc::clone(recorder)))));
        Arc::new(host_with(fake).with_push(push))
    }

    fn registration(key: u8, kinds: &[NotifyKind]) -> PushRegistration {
        use base64::engine::general_purpose::STANDARD as BASE64;
        use base64::Engine;
        PushRegistration {
            platform: at_proto::PushPlatform::Android,
            token: format!("token-{key}"),
            key: BASE64.encode([key; 32]),
            device: "device-key".into(),
            kinds: kinds.to_vec(),
        }
    }

    fn ask(episode: u64) -> PushNote {
        PushNote::Asked {
            host: "devbox".into(),
            session: "pi".into(),
            at: 1,
            harness: Harness::Hermes,
            agent: "hermes 01".into(),
            place: "screens › tab 1".into(),
            question: Question {
                pane: pane(),
                episode,
                text: "Run it?".into(),
                kind: at_proto::QuestionKind::Approve { command: Some("make test".into()), more: Vec::new() },
            },
        }
    }

    #[tokio::test]
    async fn an_ask_is_sealed_once_for_each_phone_that_switched_its_kind_on() {
        let fake = FakeHerdr::start(Arc::new(|_, _| Reply::Result(json!({}))));
        let recorder = Arc::new(Recorder::default());
        let host = recording(&fake, &recorder);
        host.push.register(registration(1, &[NotifyKind::Approvals])).await.expect("kept");
        host.push.register(registration(2, &[NotifyKind::Questions])).await.expect("kept");
        let mut notifier = Notifier::default();
        deliver(&host, &mut notifier, Event::Asked(ask(7))).await;
        host.push.drain().await;
        let sent = recorder.sent();
        assert_eq!(sent.len(), 1, "only the phone with Approvals on hears an approval");
        assert_eq!(sent[0].registration.token, "token-1");
        assert_eq!(sent[0].kind, NotifyKind::Approvals);
        assert_eq!(sent[0].pane, pane());
        assert_eq!(sent[0].collapse, push::collapse(&ask(7)));
        assert_eq!(sent[0].thread, "devbox [ at-hh ]", "one thread per host and session, named as the rail names them");
        assert_eq!(sent[0].envelope.v, at_proto::PUSH_VERSION);
        assert!(!sent[0].envelope.ct.is_empty() && !sent[0].envelope.epk.is_empty() && !sent[0].envelope.nonce.is_empty());
        assert_ne!(sent[0].envelope.ct, sent[0].envelope.epk, "the note is not the key");
    }

    fn desktop(key: u8, device: &str) -> PushRegistration {
        PushRegistration {
            platform: at_proto::PushPlatform::Desktop,
            token: "link".into(),
            device: device.into(),
            ..registration(key, &[NotifyKind::Approvals])
        }
    }

    async fn connected_desktop(host: &Arc<Host>, registration: PushRegistration) -> Phone {
        let mut app = phone(host.clone()).await;
        app.say(&ClientMsg::RegisterPush { request: 1, push: registration }).await;
        app.until(|message| matches!(message, ServerMsg::PushRegistered { request: 1 })).await;
        app
    }

    #[tokio::test]
    async fn a_desktops_note_comes_down_its_own_connection_and_never_to_the_push_service() {
        let fake = FakeHerdr::start(Arc::new(|_, _| Reply::Result(json!({}))));
        let recorder = Arc::new(Recorder::default());
        let host = recording(&fake, &recorder);
        let mut mac = connected_desktop(&host, desktop(1, "mac")).await;
        let mut other = connected_desktop(&host, desktop(2, "other")).await;
        let mut notifier = Notifier::default();
        // only the first registration is told: the other has the kind off
        host.push.register(PushRegistration { kinds: Vec::new(), ..desktop(2, "other") }).await.expect("kept");
        deliver(&host, &mut notifier, Event::Asked(ask(7))).await;
        mac.until(|message| matches!(message, ServerMsg::Push { envelope } if envelope.v == at_proto::PUSH_VERSION)).await;
        other.say(&ClientMsg::ReadModels { harness: "none".into() }).await;
        let message = other.until(|message| matches!(message, ServerMsg::Push { .. } | ServerMsg::Models { .. })).await;
        assert!(matches!(message, ServerMsg::Models { .. }), "another device's connection hears nothing");
        host.push.drain().await;
        assert!(recorder.sent().is_empty());
    }

    #[tokio::test]
    async fn a_disconnected_desktop_is_dropped_silently_and_stays_registered() {
        let fake = FakeHerdr::start(Arc::new(|_, _| Reply::Result(json!({}))));
        let recorder = Arc::new(Recorder::default());
        let host = recording(&fake, &recorder);
        drop(connected_desktop(&host, desktop(1, "mac")).await);
        let mut notifier = Notifier::default();
        deliver(&host, &mut notifier, Event::Asked(ask(7))).await;
        host.push.drain().await;
        assert!(recorder.sent().is_empty());
        assert!(host.push.with_phones(|phones| phones.len() == 1), "still registered");
    }

    #[tokio::test]
    async fn a_resolution_reaches_the_phone_that_was_told_and_no_other() {
        let fake = FakeHerdr::start(Arc::new(|_, _| Reply::Result(json!({}))));
        let recorder = Arc::new(Recorder::default());
        let host = recording(&fake, &recorder);
        host.push.register(registration(1, &[NotifyKind::Approvals])).await.expect("kept");
        host.push.register(registration(9, &[NotifyKind::Questions])).await.expect("kept");
        let mut notifier = Notifier::default();
        deliver(&host, &mut notifier, Event::Asked(ask(7))).await;
        deliver(&host, &mut notifier, Event::Resolved(PushNote::Resolved { host: "devbox".into(), session: "pi".into(), at: 1, pane: pane(), episode: 7 })).await;
        host.push.drain().await;
        let sent = recorder.sent();
        assert_eq!(sent.len(), 2);
        assert_eq!(sent[1].registration.token, "token-1");
        assert!(matches!(sent[1].envelope.v, 1), "a resolution is sealed like any other note");
        assert_eq!(sent[1].collapse, push::collapse(&ask(7)), "the same id, so answering replaces the notification");
    }

    #[test]
    fn one_failure_twice_is_one_key_and_another_reason_is_another() {
        let failure = Failure { prompt: "go".into(), photos: 0, text: "⚠️ No key.".into(), notice: "Your request was not processed.".into() };
        assert_eq!(failure_key(&failure), failure_key(&failure.clone()));
        let mut other = failure.clone();
        other.text = "⚠️ Refused.".into();
        assert_ne!(failure_key(&failure), failure_key(&other));
    }

    #[test]
    fn a_channel_needs_its_open_holds_and_failed_goals_and_nothing_else() {
        use at_proto::{ChannelGoal, Hold};
        let agent = Author::Agent { pane: Some(PaneId("t4".into())), profile: "hermes-8".into() };
        let hold = |text: &str, answered| Hold { by: agent.clone(), text: text.into(), answered, at: None };
        let task = |id: &str, state, hold| ChannelEntry::Task {
            id: TaskId(id.into()),
            by: Author::You,
            at: 1,
            title: "t".into(),
            detail: String::new(),
            state,
            holder: None,
            needs: Vec::new(),
            hold,
            result: None,
            finished_at: None,
            goal: None,
        };
        let goal = |id: &str, state, hold, result: Option<&str>| {
            ChannelEntry::Goal(ChannelGoal {
                id: TaskId(id.into()),
                by: Author::You,
                at: 1,
                text: "g".into(),
                media: Vec::new(),
                state,
                lead: None,
                tasks: 0,
                waiting: None,
                hold,
                result: result.map(str::to_owned),
                closed: None,
                finished_at: None,
                terms: None,
                readback: None,
                stalled: false,
                hardline: None,
                receipt: None,
            })
        };
        let entries = [
            task("6", TaskState::Blocked, Some(hold("commit it?", false))),
            task("7", TaskState::Blocked, Some(hold("old", true))),
            task("8", TaskState::Working, None),
            task("9", TaskState::Failed, None),
            goal("23", TaskState::Blocked, Some(hold("ship it?", false)), None),
            // a goal blocked only because one of its tasks is on hold has no hold of its own
            goal("24", TaskState::Blocked, None, None),
            goal("30", TaskState::Failed, None, Some("tests failed")),
            goal("31", TaskState::Done, None, Some("shipped")),
        ];
        let needs = board_needs(&entries);
        assert_eq!(
            needs.holds,
            vec![
                (TaskId("6".into()), false, agent.clone(), "commit it?".into()),
                (TaskId("23".into()), true, agent.clone(), "ship it?".into()),
            ]
        );
        assert_eq!(needs.failed_goals, vec![(TaskId("30".into()), None, Some("tests failed".into()))], "a failed task is not a failed goal");
        assert!(needs.done_goals.is_empty(), "a done goal with no closer (the person's own complete) never notifies");

        let asking = |parked: bool| {
            let mut entries = entries.to_vec();
            if let Some(ChannelEntry::Goal(goal)) = entries.iter_mut().find(|entry| matches!(entry, ChannelEntry::Goal(goal) if goal.id.0 == "24")) {
                goal.hardline = Some(Box::new(at_proto::HardLineAsk { task: TaskId("6".into()), kind: "force-push".into(), words: "commit it?".into(), parked, until: parked.then_some(2_000), at: 0 }));
            }
            board_needs(&entries).holds.into_iter().map(|(task, ..)| task.0).collect::<Vec<_>>()
        };
        assert_eq!(asking(true), ["23"], "a parked hard-line question notifies nobody before the check-back");
        assert_eq!(asking(false), ["6", "23"], "once asked it is a hold like any other");
    }

    #[test]
    fn a_read_back_that_waits_for_looks_right_needs_the_person_like_a_hold() {
        use at_proto::{AskWhen, ChannelGoal, DoneMeans, GoalTerms, ReadBack};
        let lead = Author::Agent { pane: None, profile: "claude-9".into() };
        let goal = |id: &str, state, terms: bool, agreed: Option<i64>| {
            ChannelEntry::Goal(ChannelGoal {
                id: TaskId(id.into()),
                by: Author::You,
                at: 1,
                text: "g".into(),
                media: Vec::new(),
                state,
                lead: Some(lead.clone()),
                tasks: 0,
                waiting: None,
                hold: None,
                result: None,
                closed: None,
                finished_at: None,
                terms: terms.then_some(GoalTerms { done: DoneMeans::Merge, access: at_proto::Access::Full, back: None, ask: AskWhen::RightAway }),
                readback: Some(ReadBack { id: format!("{id}1"), agreed }),
                stalled: false,
                hardline: None,
                receipt: None,
            })
        };
        let said = |id: &str, by: Author| ChannelEntry::Message {
            id: format!("{id}1"),
            by,
            at: 2,
            text: format!("Readback of {id}"),
            thread: Some(id.into()),
            media: Vec::new(),
        };
        let entries = [
            goal("40", TaskState::Working, true, None),
            said("40", lead.clone()),
            goal("41", TaskState::Working, true, Some(3)),
            said("41", lead.clone()),
            goal("42", TaskState::Working, false, None),
            said("42", lead.clone()),
            goal("43", TaskState::Done, true, None),
            said("43", lead.clone()),
        ];
        assert_eq!(
            board_needs(&entries).holds,
            vec![(TaskId("40".into()), true, lead.clone(), "Readback of 40".into())],
            "an agreed read-back, a goal sent before terms and a finished goal ask nothing"
        );
        let blocked = [goal("40", TaskState::Blocked, true, None), said("40", lead.clone())];
        assert_eq!(board_needs(&blocked).holds.len(), 1, "a goal blocked only on a task still waits on its read-back");
    }

    #[test]
    fn an_open_goal_is_read_again_when_its_thread_gains_a_reply() {
        let goal = |state: &str, last: Option<&str>| -> crate::board::client::TaskThread {
            serde_json::from_value(serde_json::json!({
                "message": { "id": "40", "labels": { "goal": "40" }, "task": { "state": state, "epoch": 1 } },
                "last": last.map(|id| serde_json::json!({ "id": id })),
            }))
            .expect("a goal thread")
        };
        let none = BTreeSet::new();
        let before = board_marks(&[goal("claimed", None)], &none, &BTreeMap::new());
        assert_eq!(before.len(), 1);
        assert_ne!(before, board_marks(&[goal("claimed", Some("41"))], &none, &BTreeMap::new()), "a read-back is a reply");
        let done = board_marks(&[goal("completed", Some("41"))], &none, &BTreeMap::new());
        assert_eq!(done, board_marks(&[goal("completed", Some("42"))], &none, &BTreeMap::new()), "a finished goal's replies wait on nobody");
    }

    #[test]
    fn an_open_goal_is_read_again_when_its_read_back_is_labelled_or_agreed() {
        // The person's Looks right is a post followed by two labels, and the
        // board announces only the post: the labels move no reply, state or
        // claim, so they have to move the marks themselves.
        let goal = |root: serde_json::Value, last: serde_json::Value| -> crate::board::client::TaskThread {
            serde_json::from_value(serde_json::json!({
                "message": { "id": "40", "labels": root, "task": { "state": "claimed", "epoch": 1 } },
                "last": last,
            }))
            .expect("a goal thread")
        };
        let marks = |root: serde_json::Value, last: serde_json::Value| board_marks(&[goal(root, last)], &BTreeSet::new(), &BTreeMap::new());
        let root = serde_json::json!({ "goal": "40" });
        let said = serde_json::json!({ "id": "41" });
        let labelled = serde_json::json!({ "id": "41", "labels": { "goal.readback": "1" } });
        assert_ne!(marks(root.clone(), said.clone()), marks(root.clone(), labelled.clone()), "a reply that is labelled a read-back after it was posted");
        let agreed = serde_json::json!({ "goal": "40", "goal.agreed": "41@1795340080" });
        assert_ne!(marks(root.clone(), labelled.clone()), marks(agreed.clone(), labelled.clone()), "the root's Looks right, with the same last reply");
        assert_eq!(marks(agreed.clone(), labelled.clone()), marks(agreed, labelled), "nothing moved");
    }

    #[test]
    fn a_channel_is_read_again_only_when_a_hold_or_a_failure_moves() {
        let thread = |id: &str, state: &str, epoch: u64| -> crate::board::client::TaskThread {
            serde_json::from_value(serde_json::json!({ "message": { "id": id, "task": { "state": state, "epoch": epoch } } })).expect("a task thread")
        };
        let none = BTreeSet::new();
        let before = board_marks(&[thread("6", "blocked", 1), thread("8", "claimed", 1), thread("9", "failed", 2)], &none, &BTreeMap::new());
        assert_eq!(before.len(), 2);
        assert_eq!(before, board_marks(&[thread("6", "blocked", 1), thread("8", "completed", 1), thread("9", "failed", 2)], &none, &BTreeMap::new()), "work moving elsewhere reads nothing");
        assert_ne!(before, board_marks(&[thread("6", "blocked", 2), thread("9", "failed", 2)], &none, &BTreeMap::new()), "a lift and a new hold on the same task is a change");
        let parked = BTreeSet::from(["6".to_owned()]);
        assert_ne!(before, board_marks(&[thread("6", "blocked", 1), thread("8", "claimed", 1), thread("9", "failed", 2)], &parked, &BTreeMap::new()), "a question the check-back unparks is a change");
    }

    /// A board agent's hold or failure, built the way the log reads them.
    mod board_scenes {
        use super::*;
        use crate::push::notify::Outgoing;
        use at_proto::{ChannelGoal, HardLineAsk, Hold};

        pub fn agent() -> Author {
            Author::Agent { pane: None, profile: "hermes-8".into() }
        }

        pub fn task(id: &str, state: TaskState, text: Option<&str>) -> ChannelEntry {
            ChannelEntry::Task {
                id: TaskId(id.into()),
                by: Author::You,
                at: 1,
                title: "t".into(),
                detail: String::new(),
                state,
                holder: None,
                needs: Vec::new(),
                hold: text.map(|text| Hold { by: agent(), text: text.into(), answered: false, at: None }),
                result: None,
                finished_at: None,
                goal: None,
            }
        }

        pub fn goal(id: &str, state: TaskState, text: Option<&str>, result: Option<&str>) -> ChannelGoal {
            ChannelGoal {
                id: TaskId(id.into()),
                by: Author::You,
                at: 1,
                text: "g".into(),
                media: Vec::new(),
                state,
                lead: Some(agent()),
                tasks: 0,
                waiting: None,
                hold: text.map(|text| Hold { by: agent(), text: text.into(), answered: false, at: None }),
                result: result.map(str::to_owned),
                closed: None,
                finished_at: None,
                terms: None,
                readback: None,
                stalled: false,
                hardline: None,
                receipt: None,
            }
        }

        pub fn asking(task: &str, parked: bool) -> Option<Box<HardLineAsk>> {
            Some(Box::new(HardLineAsk { task: TaskId(task.into()), kind: "force-push".into(), words: "may I push?".into(), parked, until: parked.then_some(2_000), at: 0 }))
        }

        /// One look at a channel: what the notifier decides for these phones.
        pub fn look(notifier: &mut Notifier, phones: &[PushRegistration], first: bool, entries: &[ChannelEntry]) -> Vec<Outgoing> {
            let events = board_events(("devbox", "pi"), &ChannelId("nails".into()), "nails", first, board_needs(entries), &push::Names::default(), notifier);
            events.into_iter().flat_map(|event| notifier.decide(event, phones)).collect()
        }

        pub fn who(out: &[Outgoing]) -> Vec<(u8, NotifyKind)> {
            use base64::Engine as _;
            out.iter()
                .map(|outgoing| {
                    let key = base64::engine::general_purpose::STANDARD.decode(&outgoing.registration.key).expect("a key");
                    (key[0], outgoing.kind)
                })
                .collect()
        }
    }

    #[test]
    fn a_task_on_hold_notifies_as_held_and_answering_it_anywhere_clears_it() {
        use board_scenes::*;
        let phones = [registration(1, &[NotifyKind::Holds])];
        let mut notifier = Notifier::default();
        let held = [task("6", TaskState::Blocked, Some("commit it?"))];
        let out = look(&mut notifier, &phones, true, &held);
        assert_eq!(who(&out), [(1, NotifyKind::Holds)]);
        assert!(matches!(&out[0].note, PushNote::Held { task, goal: false, text, place, .. } if task.0 == "6" && text == "commit it?" && place == "nails › #6"));
        assert!(look(&mut notifier, &phones, false, &held).is_empty(), "the same hold read again is not a new alert");
        // answered from the phone, the Mac, or by the agent: the task is working again
        let lifted = look(&mut notifier, &phones, false, &[task("6", TaskState::Working, None)]);
        assert_eq!(who(&lifted), [(1, NotifyKind::Holds)], "the clear reaches the phone that was told");
        assert!(matches!(&lifted[0].note, PushNote::HoldLifted { task, .. } if task.0 == "6"));
        assert_eq!(push::collapse(&out[0].note), push::collapse(&lifted[0].note), "the clear replaces the hold's own notification");
        assert!(look(&mut notifier, &phones, false, &[task("6", TaskState::Working, None)]).is_empty(), "it clears once");
    }

    #[test]
    fn a_goal_on_hold_notifies_the_same_way_with_goal_set() {
        use board_scenes::*;
        let phones = [registration(1, &[NotifyKind::Holds])];
        let mut notifier = Notifier::default();
        let held = [ChannelEntry::Goal(goal("23", TaskState::Blocked, Some("ship it?"), None))];
        let out = look(&mut notifier, &phones, true, &held);
        assert!(matches!(&out[0].note, PushNote::Held { task, goal: true, text, .. } if task.0 == "23" && text == "ship it?"));
        let lifted = look(&mut notifier, &phones, false, &[ChannelEntry::Goal(goal("23", TaskState::Working, None, None))]);
        assert!(matches!(&lifted[0].note, PushNote::HoldLifted { task, .. } if task.0 == "23"));
    }

    #[test]
    fn a_hard_line_question_stays_silent_while_parked_and_notifies_once_the_check_back_unparks_it() {
        use crate::push::Outgoing;
        use at_proto::Hold;
        use board_scenes::*;
        let phones = [registration(1, &[NotifyKind::Holds])];
        let mut notifier = Notifier::default();
        // a worker's question: the goal carries on, the task is on hold and parked
        let mut parked_goal = goal("24", TaskState::Working, None, None);
        parked_goal.hardline = asking("6", true);
        let worker = |ask: bool| {
            let mut goal = parked_goal.clone();
            goal.hardline = asking("6", !ask);
            [ChannelEntry::Goal(goal), task("6", TaskState::Blocked, Some("may I push?"))]
        };
        assert!(look(&mut notifier, &phones, true, &worker(false)).is_empty(), "parked: nothing asks before the check-back");
        assert!(look(&mut notifier, &phones, false, &worker(false)).is_empty());
        let out = look(&mut notifier, &phones, false, &worker(true));
        assert!(matches!(&out[..], [Outgoing { note: PushNote::Held { task, .. }, kind: NotifyKind::Holds, .. }] if task.0 == "6"), "unparked, it is a hold like any other");
        // a lead's own question reads working while parked, and blocked once asked
        let mut notifier = Notifier::default();
        let mut lead = goal("25", TaskState::Working, None, None);
        lead.hardline = asking("25", true);
        assert!(look(&mut notifier, &phones, false, &[ChannelEntry::Goal(lead.clone())]).is_empty());
        lead.state = TaskState::Blocked;
        lead.hold = Some(Hold { by: agent(), text: "may I push?".into(), answered: false, at: None });
        lead.hardline = asking("25", false);
        let out = look(&mut notifier, &phones, false, &[ChannelEntry::Goal(lead)]);
        assert!(matches!(&out[..], [Outgoing { note: PushNote::Held { task, goal: true, .. }, .. }] if task.0 == "25"));
    }

    #[test]
    fn a_done_goal_notifies_once_under_finished_goals_unless_the_person_closed_it() {
        use board_scenes::*;
        let phones = [registration(1, &[NotifyKind::Done]), registration(2, &[NotifyKind::Failed])];
        let mut notifier = Notifier::default();
        let done = |id: &str, closed, finished| {
            let mut goal = goal(id, TaskState::Done, None, Some("shipped"));
            goal.closed = closed;
            goal.finished_at = Some(finished);
            ChannelEntry::Goal(goal)
        };
        let lead = || Some(GoalCloser::Lead { name: "hermes 03".into() });
        let old = [done("30", lead(), 1)];
        assert!(look(&mut notifier, &phones, true, &old).is_empty(), "done before the phones were told");
        assert!(look(&mut notifier, &phones, false, &old).is_empty());
        let fresh = [old[0].clone(), done("31", lead(), 2), done("32", Some(GoalCloser::Itself { commit: "0d41b2e".into() }), 3), done("33", Some(GoalCloser::You), 4), done("34", None, 5)];
        let out = look(&mut notifier, &phones, false, &fresh);
        assert_eq!(who(&out), [(1, NotifyKind::Done), (1, NotifyKind::Done)], "created and finished between two looks, and only the lead's or its own");
        assert!(matches!(&out[0].note, PushNote::GoalDone { goal, result: Some(result), .. } if goal.0 == "31" && result == "shipped"));
        assert!(look(&mut notifier, &phones, false, &fresh).is_empty(), "once");
        look(&mut notifier, &phones, false, &[ChannelEntry::Goal(goal("31", TaskState::Working, None, None))]);
        let out = look(&mut notifier, &phones, false, &[done("31", lead(), 9)]);
        assert_eq!(who(&out), [(1, NotifyKind::Done)], "reopened and done again");
    }

    #[test]
    fn a_failed_goal_or_one_whose_lead_did_not_start_notifies_once() {
        use board_scenes::*;
        let phones = [registration(1, &[NotifyKind::Failed])];
        let mut notifier = Notifier::default();
        let entries = [
            ChannelEntry::Goal(goal("30", TaskState::Failed, None, Some("tests failed"))),
            ChannelEntry::Goal(goal("31", TaskState::Failed, None, Some("its lead didn't start · no workspace serves nails"))),
            ChannelEntry::Goal(goal("32", TaskState::Done, None, Some("shipped"))),
            task("9", TaskState::Failed, None),
        ];
        // the first look after a phone starts to listen is old news
        assert!(look(&mut notifier, &phones, true, &entries).is_empty(), "failures from before are primed, not announced");
        assert!(look(&mut notifier, &phones, false, &entries).is_empty());
        let fresh = [entries[0].clone(), ChannelEntry::Goal(goal("33", TaskState::Failed, None, Some("its lead didn't start · no workspace serves nails"))), entries[2].clone()];
        let out = look(&mut notifier, &phones, false, &fresh);
        assert_eq!(who(&out), [(1, NotifyKind::Failed)]);
        assert!(matches!(&out[0].note, PushNote::GoalFailed { goal, reason: Some(reason), .. } if goal.0 == "33" && reason.contains("didn't start")));
        assert!(look(&mut notifier, &phones, false, &fresh).is_empty(), "once");
    }

    #[test]
    fn each_phone_hears_only_the_kinds_it_switched_on() {
        use board_scenes::*;
        let phones = [registration(1, &[NotifyKind::Holds]), registration(2, &[NotifyKind::Failed]), registration(3, &[NotifyKind::Approvals])];
        let mut notifier = Notifier::default();
        look(&mut notifier, &phones, true, &[]);
        let entries = [task("6", TaskState::Blocked, Some("commit it?")), ChannelEntry::Goal(goal("30", TaskState::Failed, None, Some("tests failed")))];
        let out = look(&mut notifier, &phones, false, &entries);
        assert_eq!(who(&out), [(1, NotifyKind::Holds), (2, NotifyKind::Failed)], "Holds off and Failed on gets only the failure, and the reverse");
        let cleared = look(&mut notifier, &phones, false, &[entries[1].clone()]);
        assert_eq!(who(&cleared), [(1, NotifyKind::Holds)], "a lift reaches only the phone the hold was told to");
    }

    #[test]
    fn a_phone_that_registers_or_switches_holds_on_later_still_hears_of_the_holds_open() {
        use board_scenes::*;
        let early = registration(1, &[NotifyKind::Holds]);
        let mut notifier = Notifier::default();
        let held = [task("6", TaskState::Blocked, Some("commit it?"))];
        assert_eq!(look(&mut notifier, std::slice::from_ref(&early), true, &held).len(), 1);
        let later = registration(2, &[NotifyKind::Failed]);
        assert!(look(&mut notifier, &[early.clone(), later], false, &held).is_empty(), "a phone with Holds off is not told");
        let switched = registration(2, &[NotifyKind::Failed, NotifyKind::Holds]);
        assert_eq!(who(&look(&mut notifier, &[early.clone(), switched.clone()], false, &held)), [(2, NotifyKind::Holds)], "only the phone that has not heard");
        assert!(look(&mut notifier, &[early, switched], false, &held).is_empty());
    }

    #[test]
    fn the_board_is_read_again_when_a_phone_gains_a_switch_and_forgotten_when_nobody_listens() {
        let on = |key: u8, kinds: &[NotifyKind]| registration(key, kinds);
        let mut marks = BoardMarks::default();
        assert!(!marks.audience(&[]), "no phone, nobody to tell");
        assert!(!marks.audience(&[on(1, &[NotifyKind::Approvals])]), "a phone that wants neither kind is nobody");
        assert!(marks.audience(&[on(1, &[NotifyKind::Holds])]));
        marks.channels.insert("nails".into(), BTreeSet::new());
        assert!(marks.audience(&[on(1, &[NotifyKind::Holds])]));
        assert!(marks.channels.contains_key("nails"), "nothing changed, nothing is read again");
        assert!(marks.audience(&[on(1, &[NotifyKind::Holds]), on(2, &[NotifyKind::Failed])]));
        assert!(marks.channels.is_empty(), "a phone that registered hears of what is open");
        marks.channels.insert("nails".into(), BTreeSet::new());
        assert!(marks.audience(&[on(2, &[NotifyKind::Failed])]));
        assert!(marks.channels.contains_key("nails"), "a phone that left gains nobody anything");
        assert!(marks.audience(&[on(2, &[NotifyKind::Failed, NotifyKind::Holds])]));
        assert!(marks.channels.is_empty(), "a switch turned on is a gain");
        marks.channels.insert("nails".into(), BTreeSet::new());
        assert!(marks.audience(&[on(2, &[NotifyKind::Failed, NotifyKind::Holds, NotifyKind::Done])]));
        assert!(marks.channels.is_empty(), "Finished goals switched on is a gain");
        assert!(marks.audience(&[on(3, &[NotifyKind::Done])]), "Finished goals alone is someone to tell");
        marks.channels.insert("nails".into(), BTreeSet::new());
        assert!(!marks.audience(&[]));
        assert!(marks.channels.is_empty(), "failures while nobody listened are old when someone does");
    }

    #[test]
    fn a_done_goal_stays_marked_and_a_done_task_does_not() {
        let thread = |id: &str, goal: bool| -> crate::board::client::TaskThread {
            let labels = if goal { serde_json::json!({ "goal": id }) } else { serde_json::json!({}) };
            serde_json::from_value(serde_json::json!({ "message": { "id": id, "labels": labels, "task": { "state": "completed", "epoch": 2 } } })).expect("a task thread")
        };
        let marks = board_marks(&[thread("40", true), thread("41", false)], &BTreeSet::new(), &BTreeMap::new());
        assert_eq!(marks, BTreeSet::from([("40".to_owned(), "completed".to_owned(), 2)]));
    }

    #[test]
    fn a_goal_whose_lead_did_not_start_moves_the_marks_though_the_board_still_has_it_ready() {
        let thread = |id: &str, state: &str| -> crate::board::client::TaskThread {
            serde_json::from_value(serde_json::json!({ "message": { "id": id, "task": { "state": state, "epoch": 1 } } })).expect("a task thread")
        };
        let tasks = [thread("40", "ready")];
        let none = BTreeSet::new();
        let before = board_marks(&tasks, &none, &BTreeMap::new());
        assert!(before.is_empty());
        let unstarted = BTreeMap::from([("40".to_owned(), "no workspace serves nails".to_owned())]);
        assert_ne!(before, board_marks(&tasks, &none, &unstarted), "the channel is read, so the phone is told");
    }

    #[test]
    fn notes_of_two_channels_or_two_hosts_never_share_a_collapse_id() {
        let held = |host: &str, session: &str, channel: &str, task: &str| PushNote::Held {
            host: host.into(),
            session: session.into(),
            at: 1,
            channel: ChannelId(channel.into()),
            task: TaskId(task.into()),
            goal: false,
            harness: Harness::Hermes,
            agent: "hermes-8".into(),
            place: "p".into(),
            text: "t".into(),
        };
        let failed = |host: &str, channel: &str, goal: &str| PushNote::GoalFailed {
            host: host.into(),
            session: "pi".into(),
            at: 1,
            channel: ChannelId(channel.into()),
            goal: TaskId(goal.into()),
            agent: None,
            place: "p".into(),
            reason: None,
        };
        let ids = [
            push::collapse(&held("devbox", "pi", "nails", "6")),
            push::collapse(&held("devbox", "pi", "screens", "6")),
            push::collapse(&held("laptop", "pi", "nails", "6")),
            push::collapse(&held("devbox", "other", "nails", "6")),
            push::collapse(&held("devbox", "pi", "nails", "7")),
            push::collapse(&failed("devbox", "nails", "6")),
            push::collapse(&failed("devbox", "screens", "6")),
            push::collapse(&failed("laptop", "nails", "6")),
        ];
        let distinct: HashSet<&String> = ids.iter().collect();
        assert_eq!(distinct.len(), ids.len(), "{ids:?}");
        let lift = PushNote::HoldLifted { host: "devbox".into(), session: "pi".into(), at: 2, channel: ChannelId("nails".into()), task: TaskId("6".into()) };
        assert_eq!(push::collapse(&lift), ids[0], "a lift replaces its hold");
        assert!(ids.iter().all(|id| id.len() <= 64), "APNs caps a collapse id at 64 bytes");
    }

    #[test]
    fn a_board_agent_is_named_by_its_profile_and_its_harness_read_from_it() {
        assert_eq!(push::harness_of_profile("hermes-8"), Harness::Hermes);
        assert_eq!(push::harness_of_profile("claude"), Harness::Claude);
        assert_eq!(push::harness_of_profile("agy-2"), Harness::Antigravity);
        assert_eq!(push::harness_of_profile("pi-mono"), Harness::Other("pi-mono".into()));
    }

    #[test]
    fn a_failure_key_ignores_where_the_screen_wrapped_it() {
        let failure = Failure {
            prompt: "change the role of the guard".into(),
            photos: 0,
            text: "⚠️ No key.\n\nYour request was not processed.".into(),
            notice: "Your request was not processed.".into(),
        };
        let mut wrapped = failure.clone();
        wrapped.prompt = "change the role of\nthe guard".into();
        wrapped.text = "⚠️ No\nkey.\n\nYour request was not\nprocessed.".into();
        assert_eq!(failure_key(&failure), failure_key(&wrapped), "a narrower pane moves the wraps, not the turn");
    }

    /// A classic-CLI approval panel, the shape `Hermes::question` reads.
    const APPROVAL: &str = "╭───────────────────────────────╮\n│ ⚠️  Dangerous Command         │\n│ git push origin main          │\n│ ❯ 1. Allow once               │\n│   2. Allow for this session   │\n│   3. Deny                     │\n╰───────────────────────────────╯\n\n  ↑/↓ to select, Enter to confirm  (117s)\n";

    /// A TUI turn the gateway gave up on, its notice included.
    const FAILED: &str = " ❯ say hi\n\n ┊  ⚠️ No usable credentials found for provider 'zai'.\n\n     Your request was not processed. Send it again if\n     you still want me to carry it out.\n\n ─ ready │ glm 4.6         ─ …/work\n attf ❯\n";

    /// The same pane after another failed turn, with another reason.
    const FAILED_AGAIN: &str = " ❯ say hi\n\n ┊  ⚠️ Something went wrong and I couldn't finish this reply.\n\n     Your request was not processed. Send it again if\n     you still want me to carry it out.\n\n ─ ready │ glm 4.6         ─ …/work\n attf ❯\n";

    /// A TUI pane sitting at its prompt.
    const IDLE: &str = " ❯ say hi\n\n ┊  Hi!\n\n ─ ready │ glm 4.6         ─ …/work\n attf ❯\n";

    /// A herdr with one pane, whose status and screen the test may change.
    fn herdr_showing(status: &'static str, screen: &'static str) -> (FakeHerdr, Arc<Mutex<(&'static str, &'static str)>>) {
        let changing = Arc::new(Mutex::new((status, screen)));
        let shown = Arc::clone(&changing);
        let fake = FakeHerdr::start(Arc::new(move |method, _| match method {
            "session.snapshot" => {
                let (status, _) = *shown.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                Reply::Result(snapshot_with(Some(hermes_agent(status, 5))))
            }
            "pane.get" => Reply::Result(json!({ "pane": { "pane_id": "w1:p1" } })),
            "pane.read" => {
                let (_, screen) = *shown.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                Reply::Result(json!({ "read": { "text": screen } }))
            }
            _ => Reply::Result(json!({})),
        }));
        (fake, changing)
    }

    /// What the recorder holds once it has `count` notes, or when time is up.
    async fn delivered(recorder: &Arc<Recorder>, count: usize) -> Vec<Delivery> {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let sent = recorder.sent();
            if sent.len() >= count || Instant::now() >= deadline {
                return sent;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    #[tokio::test]
    async fn a_question_already_open_when_the_host_starts_is_still_told() {
        let (fake, _) = herdr_showing("blocked", APPROVAL);
        let recorder = Arc::new(Recorder::default());
        let host = recording(&fake, &recorder);
        host.push.register(registration(1, &[NotifyKind::Approvals])).await.expect("kept");
        // what run() does before it spawns the notifier: the first fleet read
        // publishes the ask to a channel that has no receiver yet
        host.refresh().await.expect("the pane reads as blocked");
        let pump = tokio::spawn(pump_push(Arc::clone(&host)));
        let sent = delivered(&recorder, 1).await;
        pump.abort();
        assert_eq!(sent.len(), 1, "the question that was open at start never reached the phone");
        assert_eq!(sent[0].kind, NotifyKind::Approvals);
        assert_eq!(sent[0].pane, pane());
    }

    #[tokio::test]
    async fn a_failure_the_host_never_saw_happen_is_not_announced_later() {
        let (fake, showing) = herdr_showing("idle", IDLE);
        let recorder = Arc::new(Recorder::default());
        let host = recording(&fake, &recorder);
        host.refresh().await.expect("the pane is in the fleet");
        let mut notifier = Notifier::default();
        tell_failures(&host, &mut notifier, false).await;
        *showing.lock().expect("the screen") = ("idle", FAILED);
        // nobody has Failed switched on, so the scan primes and never tells
        tell_failures(&host, &mut notifier, false).await;
        host.push.register(registration(1, &[NotifyKind::Failed])).await.expect("kept");
        tell_failures(&host, &mut notifier, true).await;
        host.push.drain().await;
        assert!(recorder.sent().is_empty(), "a turn that failed before the host could tell anyone is not news");

        *showing.lock().expect("the screen") = ("idle", FAILED_AGAIN);
        tell_failures(&host, &mut notifier, true).await;
        host.push.drain().await;
        assert_eq!(recorder.sent().len(), 1, "the next failed turn is");
    }

    #[tokio::test]
    async fn a_lost_resolution_is_read_back_from_the_fleet() {
        let (fake, showing) = herdr_showing("blocked", APPROVAL);
        let recorder = Arc::new(Recorder::default());
        let host = recording(&fake, &recorder);
        host.push.register(registration(1, &[NotifyKind::Approvals])).await.expect("kept");
        host.refresh().await.expect("the pane is blocked");
        let mut notifier = Notifier::default();
        deliver(&host, &mut notifier, Event::Asked(ask(5))).await;
        host.push.drain().await;
        assert_eq!(recorder.sent().len(), 1, "the phone was told");

        // herdr moves on while the notifier lags, so its Resolved never arrives
        *showing.lock().expect("the screen") = ("idle", IDLE);
        host.refresh().await.expect("the pane moved on");
        let lost = lost_events(&host, &notifier).await;
        assert!(
            matches!(lost.as_slice(), [Event::Resolved(PushNote::Resolved { episode: 5, .. })]),
            "the fleet says the episode the phone was told about is over"
        );
    }

    #[tokio::test]
    async fn the_client_count_is_what_a_connected_phone_means_now_that_the_notifier_subscribes() {
        let fake = FakeHerdr::start(Arc::new(|_, _| Reply::Result(json!({}))));
        let host = Arc::new(host_with(&fake));
        assert!(!host.clients_connected(), "no phone yet");
        let served = host.serving();
        assert!(host.clients_connected());
        drop(served);
        assert!(!host.clients_connected(), "a handler that ends gives its place back");
    }

    /// One page a stub board answers: a method and path it serves, as itself.
    #[derive(Clone)]
    struct Page {
        method: &'static str,
        path: &'static str,
        status: u16,
        body: &'static str,
    }

    impl Page {
        fn ok(method: &'static str, path: &'static str, body: &'static str) -> Self {
            Self { method, path, status: 200, body }
        }
    }

    /// One request the stub board saw, with the body a post carried.
    #[derive(Debug, Clone)]
    struct Saw {
        method: String,
        path: String,
        body: String,
    }

    /// A board that answers `replies` by method and path, one request per
    /// connection, and records every request it saw.
    async fn board_pages(replies: Vec<Page>) -> (String, Arc<Mutex<Vec<Saw>>>) {
        use tokio::io::AsyncReadExt;

        let listener = TcpListener::bind("127.0.0.1:0").await.expect("a port");
        let port = listener.local_addr().expect("the port it took").port();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = seen.clone();
        tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else { return };
                let replies = replies.clone();
                let log = log.clone();
                tokio::spawn(async move {
                    let mut buffer = Vec::new();
                    let mut chunk = [0_u8; 4096];
                    let (head, body) = loop {
                        let read = match socket.read(&mut chunk).await {
                            Ok(0) | Err(_) => return,
                            Ok(read) => read,
                        };
                        buffer.extend_from_slice(&chunk[..read]);
                        let Some(head_end) = buffer.windows(4).position(|window| window == b"\r\n\r\n") else {
                            continue;
                        };
                        let head = String::from_utf8_lossy(&buffer[..head_end]).into_owned();
                        let length = head
                            .lines()
                            .find_map(|line| {
                                let (name, value) = line.split_once(':')?;
                                name.trim().eq_ignore_ascii_case("content-length").then(|| value.trim().parse().ok())?
                            })
                            .unwrap_or(0);
                        if buffer.len() >= head_end + 4 + length {
                            let body = String::from_utf8_lossy(&buffer[head_end + 4..head_end + 4 + length]).into_owned();
                            break (head, body);
                        }
                    };
                    if crate::testing::is_port_probe(&head) {
                        return;
                    }
                    let mut first = head.lines().next().unwrap_or_default().split_whitespace();
                    let method = first.next().unwrap_or_default().to_owned();
                    let path = first.next().unwrap_or_default().split('?').next().unwrap_or_default().to_owned();
                    if let Ok(mut seen) = log.lock() {
                        seen.push(Saw { method: method.clone(), path: path.clone(), body });
                    }
                    let found = replies.iter().find(|reply| reply.method == method && reply.path == path);
                    let (status, body) = match found {
                        Some(reply) => (reply.status, reply.body),
                        None => (404, r#"{"error":{"code":"not_found","message":"nope"}}"#),
                    };
                    let reason = match status {
                        200 => "200 OK",
                        404 => "404 Not Found",
                        _ => "500 Internal Server Error",
                    };
                    let answer = format!(
                        "HTTP/1.1 {reason}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = socket.write_all(answer.as_bytes()).await;
                });
            }
        });
        (format!("http://127.0.0.1:{port}/api/board"), seen)
    }

    /// A phone on the gateway's other end: it says client messages and reads
    /// server ones, skipping broadcasts it is not waiting for.
    struct Phone {
        write: tokio::net::tcp::OwnedWriteHalf,
        lines: Lines<tokio::net::tcp::OwnedReadHalf>,
    }

    impl Phone {
        async fn say(&mut self, message: &ClientMsg) {
            let line = encode_line(message).expect("encode");
            self.write.write_all(line.as_bytes()).await.expect("write");
            self.write.flush().await.expect("flush");
        }

        async fn next(&mut self) -> ServerMsg {
            let line = tokio::time::timeout(Duration::from_secs(10), self.lines.next(MAX_LINE))
                .await
                .expect("a server message")
                .expect("read")
                .expect("a line");
            at_proto::decode_line(&line).expect("decode")
        }

        async fn until(&mut self, wanted: impl Fn(&ServerMsg) -> bool) -> ServerMsg {
            for _ in 0..50 {
                let message = self.next().await;
                if wanted(&message) {
                    return message;
                }
            }
            panic!("the server never sent what the test waited for");
        }
    }

    /// A phone connected to a host, past Hello and the opening Fleet.
    async fn phone(host: Arc<Host>) -> Phone {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.expect("a gateway port");
        let address = listener.local_addr().expect("the gateway's port");
        let sessions = Arc::new(Sessions::new(host, false));
        tokio::spawn(async move {
            let (stream, _) = listener.accept().await.expect("a phone");
            let _ = handle_client(stream, sessions).await;
        });
        let stream = TcpStream::connect(address).await.expect("dial the gateway");
        let (read, write) = stream.into_split();
        let mut phone = Phone { write, lines: Lines::new(read) };
        phone
            .say(&ClientMsg::Hello { proto: PROTO_VERSION, client: "test".into(), session: None })
            .await;
        phone.until(|message| matches!(message, ServerMsg::Fleet(_))).await;
        phone
    }

    /// A host with the board at `url`, and a fleet with one bound codex when
    /// `bound`, so a mention has a pane to name.
    async fn host_on(url: &str, bound: bool) -> Arc<Host> {
        host_granting(url, bound, Arc::new(crate::board::hardline::Store::none())).await
    }

    async fn host_granting(url: &str, bound: bool, grants: Arc<crate::board::hardline::Store>) -> Arc<Host> {
        let mut pane = fake_pane("w1:p1", "w1", Some("/home/u/src/redil"));
        let mut fleet = fleet_with(
            vec![fake_workspace("w1", "redil", Some(("/home/u/src/redil", false)))],
            Vec::new(),
            Vec::new(),
        );
        if bound {
            pane.labels = channels::labels("codex-2", "redil");
            fleet.panes.push(pane);
            fleet.agents.push(RuntimeAgent {
                pane_id: "w1:p1".into(),
                kind: Some("codex".into()),
                name: Some("codex-2".into()),
                status: Status::Idle,
                completion_seq: None,
                episode: Episode(1),
                interactive_ready: true,
                session: None,
            });
        }
        let runtime = Arc::new(FakeRuntime::new(fleet));
        let host = Arc::new(Host::new(
            runtime,
            "at-hh".into(),
            "devbox".into(),
            Uploads::new(std::env::temp_dir().join("at-hh-test-uploads")),
            Arc::default(),
            Some(client::Client::for_test(url, "local:user:ada")),
        ).with_grants(grants));
        host.refresh().await.expect("the fleet");
        host.state.write().await.fleet.workspaces[0].channel = Some(at_proto::ChannelSummary {
            id: ChannelId("redil".into()),
            on_hold: 0,
            in_play: 0,
            goals: Vec::new(),
        });
        host
    }

    fn runtime_agent(pane: &str, kind: &str, name: Option<&str>) -> RuntimeAgent {
        RuntimeAgent {
            pane_id: pane.into(),
            kind: Some(kind.into()),
            name: name.map(str::to_owned),
            status: Status::Idle,
            completion_seq: None,
            episode: Episode(1),
            interactive_ready: true,
            session: None,
        }
    }

    /// A host serving the board at `url` over `fleet`, past its first read.
    async fn host_over(url: &str, fleet: RuntimeFleet) -> (Arc<Host>, Arc<FakeRuntime>) {
        let runtime = Arc::new(FakeRuntime::new(fleet));
        let host = Arc::new(Host::new(
            runtime.clone(),
            "at-hh".into(),
            "devbox".into(),
            Uploads::new(std::env::temp_dir().join("at-hh-test-uploads")),
            Arc::default(),
            Some(client::Client::for_test(url, "local:user:ada")),
        ));
        host.refresh().await.expect("the fleet");
        host.state.write().await.fleet.workspaces[0].channel = Some(at_proto::ChannelSummary {
            id: ChannelId("redil".into()),
            on_hold: 0,
            in_play: 0,
            goals: Vec::new(),
        });
        (host, runtime)
    }

    /// `w1`'s fleet, whose channel is `redil`.
    fn channel_fleet(panes: Vec<RuntimePane>, agents: Vec<RuntimeAgent>) -> RuntimeFleet {
        fleet_with(
            vec![RuntimeWorkspace {
                id: "w1".into(),
                label: "redil".into(),
                worktree: Some(RuntimeWorktree {
                    repo_key: "/home/u/src/redil/.git".into(),
                    checkout_path: "/home/u/src/redil".into(),
                    linked: false,
                }),
            }],
            panes,
            agents,
        )
    }

    async fn mention(host: &Host, channel: &str, pane: &str, text: &str) -> std::result::Result<String, String> {
        host.post(Posting {
            channel: &ChannelId(channel.into()),
            text,
            thread: None,
            mentions: &[PaneId(pane.into())],
            media: &[],
            files: &[],
            resume: false,
            terms: None,
            agrees: None,
            hardline: None,
            notes: &[],
        })
        .await
    }

    /// The labels the runtime was last given for `pane`.
    fn labels_of(runtime: &FakeRuntime, pane: &str) -> BTreeMap<String, String> {
        runtime
            .calls()
            .into_iter()
            .rev()
            .find_map(|call| match call {
                Call::Label { pane: to, labels } if to == pane => Some(labels),
                _ => None,
            })
            .unwrap_or_default()
    }

    fn posted_text(seen: &Mutex<Vec<Saw>>) -> String {
        let seen = seen.lock().expect("the request log");
        let body: Value = serde_json::from_str(&seen[0].body).expect("a JSON body");
        body["text"].as_str().unwrap_or_default().to_owned()
    }

    #[tokio::test]
    async fn a_task_still_on_hold_keeps_the_time_its_hold_was_recorded() {
        let host = host_on("http://127.0.0.1:1", false).await;
        let board = host.board.as_ref().expect("a board");
        host.directory.remember_blocked("6", "local:user:ada+codex-2", 1_700_000_000);
        let thread: client::TaskThread = serde_json::from_str(
            r#"{"message":{"id":"6","channel":"redil","text":"t","task":{"state":"blocked","epoch":1,"blocked":{"reason":"may I force-push?"}}}}"#,
        )
        .expect("a held task");

        let first = host.history(board, &thread).await;
        let second = host.history(board, &thread).await;

        let at = |history: &channels::History| history.ask.as_ref().and_then(|ask| ask.at);
        assert_eq!(at(&first), Some(1_700_000_000), "the question is dated by the hold's event");
        assert_eq!(at(&second), at(&first), "a later read does not move it to now");
    }

    #[tokio::test]
    async fn a_mention_of_an_agent_with_no_binding_joins_it_to_the_channel() {
        let (url, seen) = board_pages(vec![Page::ok("POST", "/api/board/messages", r#"{"message":{"id":"80"}}"#)]).await;
        let fleet = channel_fleet(
            vec![fake_pane("w1:p1", "w1", Some("/home/u/src/redil"))],
            vec![runtime_agent("w1:p1", "codex", None)],
        );
        let (host, runtime) = host_over(&url, fleet).await;

        let id = mention(&host, "redil", "w1:p1", "@[w1:p1] take a look").await.expect("the post");

        assert_eq!(id, "80");
        assert_eq!(posted_text(&seen), "@[local:user:ada+codex] take a look", "the mention is the board's own token");
        let labels = labels_of(&runtime, "w1:p1");
        assert_eq!(labels.get(crate::board::PROFILE_LABEL).map(String::as_str), Some("codex"));
        assert_eq!(labels.get(crate::board::CHANNEL_LABEL).map(String::as_str), Some("redil"));
        assert_eq!(labels.get(crate::board::LEAD_LABEL).map(String::as_str), Some("1"), "the channel had no lead, so it is one");
        assert_eq!(labels.get(hc::NAME_LABEL).map(String::as_str), Some("codex"), "the name the app draws does not change");
        assert_eq!(host.take_introductions(), vec!["codex".to_owned()], "its terminal never knew the board");
        let state = host.state.read().await;
        let pane = state.fleet.workspaces[0]
            .panes
            .iter()
            .find(|pane| pane.id == PaneId("w1:p1".into()))
            .expect("the pane");
        assert!(pane.member.as_ref().is_some_and(|member| member.lead), "{pane:?}");
    }

    #[tokio::test]
    async fn a_joiner_takes_a_profile_no_other_terminal_writes_as_and_does_not_take_the_lead() {
        let (url, seen) = board_pages(vec![Page::ok("POST", "/api/board/messages", r#"{"message":{"id":"81"}}"#)]).await;
        let mut lead = fake_pane("w1:p1", "w1", Some("/home/u/src/redil"));
        lead.labels = channels::labels("codex", "redil");
        let fleet = channel_fleet(
            vec![lead, fake_pane("w1:p5", "w1", Some("/home/u/src/redil"))],
            vec![runtime_agent("w1:p1", "codex", None), runtime_agent("w1:p5", "codex", None)],
        );
        let (host, runtime) = host_over(&url, fleet).await;

        mention(&host, "redil", "w1:p5", "@[w1:p5] take a look").await.expect("the post");

        assert_eq!(posted_text(&seen), "@[local:user:ada+codex-2] take a look", "the second codex is `codex-2`");
        let labels = labels_of(&runtime, "w1:p5");
        assert_eq!(labels.get(crate::board::PROFILE_LABEL).map(String::as_str), Some("codex-2"));
        assert_eq!(labels.get(crate::board::LEAD_LABEL).map(String::as_str), Some("0"), "the channel already had a lead");
        let state = host.state.read().await;
        let panes = &state.fleet.workspaces[0].panes;
        let member = |pane: &str| panes.iter().find(|found| found.id == PaneId(pane.into())).and_then(|found| found.member.clone());
        assert!(member("w1:p1").is_some_and(|member| member.lead), "the older agent keeps the lead");
        assert!(member("w1:p5").is_some_and(|member| !member.lead), "the joiner does not displace it");
    }

    #[tokio::test]
    async fn a_joiner_leads_a_channel_that_had_no_lead() {
        let (url, _) = board_pages(vec![Page::ok("POST", "/api/board/messages", r#"{"message":{"id":"82"}}"#)]).await;
        let mut worker = fake_pane("w1:p1", "w1", Some("/home/u/src/redil"));
        worker.labels = channels::labels("codex", "redil");
        worker.parent = Some("w1:p0".into());
        let fleet = channel_fleet(
            vec![worker, fake_pane("w1:p5", "w1", Some("/home/u/src/redil"))],
            vec![runtime_agent("w1:p1", "codex", None), runtime_agent("w1:p5", "claude", None)],
        );
        let (host, runtime) = host_over(&url, fleet).await;

        mention(&host, "redil", "w1:p5", "@[w1:p5] take a look").await.expect("the post");

        assert_eq!(labels_of(&runtime, "w1:p5").get(crate::board::LEAD_LABEL).map(String::as_str), Some("1"));
        let state = host.state.read().await;
        let joiner = state.fleet.workspaces[0]
            .panes
            .iter()
            .find(|pane| pane.id == PaneId("w1:p5".into()))
            .expect("the pane");
        assert!(joiner.member.as_ref().is_some_and(|member| member.lead), "{joiner:?}");
    }

    #[tokio::test]
    async fn a_mention_of_a_shell_is_refused_and_binds_nothing() {
        let (url, seen) = board_pages(Vec::new()).await;
        let fleet = channel_fleet(vec![fake_pane("w1:p1", "w1", Some("/home/u/src/redil"))], Vec::new());
        let (host, runtime) = host_over(&url, fleet).await;

        let error = mention(&host, "redil", "w1:p1", "@[w1:p1] hello").await.expect_err("a shell cannot join");

        assert!(error.contains("shell, not an agent"), "{error}");
        assert!(labels_of(&runtime, "w1:p1").is_empty(), "nothing was labelled");
        assert!(seen.lock().expect("the request log").is_empty(), "nothing reached the board");
    }

    #[tokio::test]
    async fn a_mention_of_an_agent_in_another_workspace_is_refused() {
        let (url, seen) = board_pages(Vec::new()).await;
        let fleet = fleet_with(
            vec![
                RuntimeWorkspace {
                    id: "w1".into(),
                    label: "redil".into(),
                    worktree: Some(RuntimeWorktree {
                        repo_key: "/home/u/src/redil/.git".into(),
                        checkout_path: "/home/u/src/redil".into(),
                        linked: false,
                    }),
                },
                RuntimeWorkspace {
                    id: "w2".into(),
                    label: "other".into(),
                    worktree: Some(RuntimeWorktree {
                        repo_key: "/home/u/src/other/.git".into(),
                        checkout_path: "/home/u/src/other".into(),
                        linked: false,
                    }),
                },
            ],
            vec![fake_pane("w2:p1", "w2", Some("/home/u/src/other"))],
            vec![runtime_agent("w2:p1", "codex", None)],
        );
        let (host, _) = host_over(&url, fleet).await;

        let error = mention(&host, "redil", "w2:p1", "@[w2:p1] hello").await.expect_err("another workspace is not this channel");

        assert!(error.contains("w2:p1") && error.contains("not an agent bound"), "{error}");
        assert!(seen.lock().expect("the request log").is_empty(), "nothing reached the board");
    }

    #[tokio::test]
    async fn a_channel_lead_left_alone_after_a_join_still_has_it() {
        use crate::board::doorbell::Terminal;
        let workers = vec![
            Terminal {
                pane: "t9".into(),
                profile: "hermes".into(),
                actor: "local:user:ada+hermes".into(),
                channel: "redil".into(),
                kind: Some("hermes".into()),
                parent: None,
                lead: None,
                cwd: None,
                status: Status::Idle,
                ready: true,
                exited: false,
                since: 1,
                goal: None,
                driver: false,
            },
            Terminal {
                pane: "t5".into(),
                profile: "codex".into(),
                actor: "local:user:ada+codex".into(),
                channel: "redil".into(),
                kind: Some("codex".into()),
                parent: None,
                lead: Some(false),
                cwd: None,
                status: Status::Idle,
                ready: true,
                exited: false,
                since: 2,
                goal: None,
                driver: false,
            },
        ];
        let lead = crate::board::workers::lead_of("redil", &workers).expect("a lead");
        assert_eq!(lead.pane, "t9", "the joined t5 does not displace the older lead");
    }

    fn channel_message(id: &str) -> ChannelEntry {
        ChannelEntry::Message {
            id: id.into(),
            by: at_proto::Author::You,
            at: 0,
            text: id.into(),
            thread: None,
            media: Vec::new(),
        }
    }

    #[test]
    fn a_channel_append_starts_after_the_previous_log() {
        let first = channel_message("1");
        let current = [first.clone(), channel_message("2")];
        assert_eq!(channel_update_from(&[first], &current), Some(1));
    }

    #[test]
    fn a_channel_task_change_starts_at_the_task() {
        let task = |state| ChannelEntry::Task {
            id: TaskId("2".into()),
            by: at_proto::Author::You,
            at: 0,
            title: "Fix the reminder".into(),
            detail: String::new(),
            state,
            holder: None,
            needs: Vec::new(),
            hold: None,
            result: None,
            finished_at: None,
            goal: None,
        };
        let previous = [channel_message("1"), task(at_proto::TaskState::Waiting), channel_message("3")];
        let current = [channel_message("1"), task(at_proto::TaskState::Ready), channel_message("3")];
        assert_eq!(channel_update_from(&previous, &current), Some(1));
    }

    #[test]
    fn an_unchanged_channel_has_no_update() {
        let entries = [channel_message("1")];
        assert_eq!(channel_update_from(&entries, &entries), None);
        assert_eq!(channel_update_from(&[], &[]), None);
    }

    #[test]
    fn a_shorter_or_shifted_channel_replaces_the_log() {
        let previous = [channel_message("1"), channel_message("2")];
        let shifted = [channel_message("2"), channel_message("3")];
        assert_eq!(channel_update_from(&previous, &previous[..1]), Some(0));
        assert_eq!(channel_update_from(&previous, &[]), Some(0));
        assert_eq!(channel_update_from(&previous, &shifted), Some(0));
    }

    #[tokio::test]
    async fn watching_a_channel_sends_the_whole_log_then_updates_from_the_first_change() {
        let (url, _) = board_pages(vec![
            Page::ok("GET", "/api/board/messages", include_str!("../tests/fixtures/board/messages.json")),
            Page::ok("GET", "/api/board/tasks", include_str!("../tests/fixtures/board/tasks.json")),
        ])
        .await;
        let host = host_on(&url, false).await;
        let mut phone = phone(host.clone()).await;
        let nails = ChannelId("nails".into());
        phone.say(&ClientMsg::WatchChannel { channel: nails.clone() }).await;
        let first = phone.until(|message| matches!(message, ServerMsg::Channel { .. })).await;
        let ServerMsg::Channel { channel, from, mut entries, start } = first else {
            panic!("expected a channel, got {first:?}");
        };
        assert_eq!(channel, nails);
        assert_eq!(from, 0, "the first batch replaces everything");
        assert!(start, "fewer than a page of messages: the channel's first is in it");
        assert_eq!(entries.len(), 9, "every message, task roots included: {entries:?}");
        assert!(matches!(&entries[0], ChannelEntry::Message { id, .. } if id == "2"));
        assert!(entries.iter().any(|entry| matches!(entry, ChannelEntry::Task { id, state, .. } if id.0 == "9" && *state == at_proto::TaskState::Done)));

        let mut tasks = host.directory.tasks(&nails.0);
        let task = tasks.iter_mut().find(|task| task.message.id == "7").expect("the reminder task");
        task.message.task.as_mut().expect("the task state").state = "ready".into();
        host.directory.put(&nails.0, tasks);

        let update = phone.until(|message| matches!(message, ServerMsg::Channel { .. })).await;
        let ServerMsg::Channel { channel, from, entries: suffix, start } = update else {
            panic!("expected a channel update, got {update:?}");
        };
        assert_eq!(channel, nails);
        assert_eq!(from, 3, "the second batch starts at the changed task");
        assert!(!start, "only a batch from 0 says where the channel starts");
        let ChannelEntry::Task { state, .. } = &mut entries[3] else {
            panic!("expected the reminder task at index 3");
        };
        assert_eq!(*state, at_proto::TaskState::Waiting);
        *state = at_proto::TaskState::Ready;
        assert_eq!(suffix, entries[3..]);
    }

    #[tokio::test]
    async fn the_page_before_a_message_comes_on_request_and_a_missing_one_fails() {
        let (url, _) = board_pages(vec![
            Page::ok("GET", "/api/board/messages", include_str!("../tests/fixtures/board/messages.json")),
            Page::ok("GET", "/api/board/tasks", include_str!("../tests/fixtures/board/tasks.json")),
        ])
        .await;
        let host = host_on(&url, false).await;
        let mut phone = phone(host).await;
        let nails = ChannelId("nails".into());
        phone.say(&ClientMsg::ReadOlder { channel: nails.clone(), before: "5".into() }).await;
        match phone.until(|message| matches!(message, ServerMsg::ChannelOlder { .. } | ServerMsg::ChannelOlderFailed { .. })).await {
            ServerMsg::ChannelOlder { channel, before, entries, start } => {
                assert_eq!((channel, before.as_str()), (nails.clone(), "5"));
                let ids: Vec<&str> = entries
                    .iter()
                    .filter_map(|entry| match entry {
                        ChannelEntry::Message { id, .. } => Some(id.as_str()),
                        ChannelEntry::Task { id, .. } => Some(id.0.as_str()),
                        ChannelEntry::Goal(goal) => Some(goal.id.0.as_str()),
                        ChannelEntry::Host { .. } => None,
                    })
                    .collect();
                assert_eq!(ids, ["2", "4"], "the messages before #5, oldest first, and no host lines");
                assert!(start, "#2 is the channel's first");
            }
            other => panic!("expected the older page, got {other:?}"),
        }

        phone.say(&ClientMsg::ReadOlder { channel: nails.clone(), before: "999".into() }).await;
        match phone.until(|message| matches!(message, ServerMsg::ChannelOlder { .. } | ServerMsg::ChannelOlderFailed { .. })).await {
            ServerMsg::ChannelOlderFailed { channel, before, reason } => {
                assert_eq!((channel, before.as_str()), (nails, "999"));
                assert!(reason.contains("999"), "{reason}");
            }
            other => panic!("expected a failure, got {other:?}"),
        }
    }

    fn ffmpeg_present() -> bool {
        std::process::Command::new("ffmpeg").arg("-version").output().is_ok_and(|output| output.status.success())
    }

    #[tokio::test]
    async fn a_preview_is_answered_for_a_known_id_in_chunks_and_refused_for_any_other() {
        let mut phone = phone(Arc::new(host_with_runtime(Arc::new(FakeRuntime::new(fleet_with(Vec::new(), Vec::new(), Vec::new())))))).await;
        let stranger = "ee".repeat(32);
        phone.say(&ClientMsg::FetchPreview { id: stranger.clone() }).await;
        match phone.until(|message| matches!(message, ServerMsg::PreviewFailed { .. })).await {
            ServerMsg::PreviewFailed { id, reason } => {
                assert_eq!(id, stranger);
                assert!(reason.contains("does not know"), "{reason}");
            }
            other => panic!("expected a refusal, got {other:?}"),
        }
        phone.say(&ClientMsg::FetchPreview { id: "/etc/passwd".into() }).await;
        assert!(matches!(phone.until(|message| matches!(message, ServerMsg::PreviewFailed { .. })).await, ServerMsg::PreviewFailed { .. }));
    }

    #[tokio::test]
    async fn an_upload_made_before_a_restart_is_previewed_by_its_id() {
        if !ffmpeg_present() {
            return;
        }
        let dir = std::env::temp_dir().join("at-hh-test-uploads");
        std::fs::create_dir_all(&dir).expect("uploads folder");
        let staged = dir.join("staged-preview.png");
        let made = std::process::Command::new("ffmpeg")
            .args(["-v", "error", "-y", "-f", "lavfi", "-i", "color=c=orange:s=48x36", "-frames:v", "1"])
            .arg(&staged)
            .status()
            .expect("ffmpeg");
        assert!(made.success());
        use sha2::Digest as _;
        let id: String = sha2::Sha256::digest(std::fs::read(&staged).expect("bytes")).iter().map(|byte| format!("{byte:02x}")).collect();
        std::fs::rename(&staged, dir.join(format!("{id}.png"))).expect("named upload");
        let mut phone = phone(Arc::new(host_with_runtime(Arc::new(FakeRuntime::new(fleet_with(Vec::new(), Vec::new(), Vec::new())))))).await;
        phone.say(&ClientMsg::FetchPreview { id: id.clone() }).await;
        match phone.until(|message| matches!(message, ServerMsg::Preview { .. } | ServerMsg::PreviewFailed { .. })).await {
            ServerMsg::Preview { id: got, width, height, seconds, offset, data, last } => {
                assert_eq!((got, width, height, seconds, offset, last), (id, 48, 36, None, 0, true));
                let jpeg = base64::engine::general_purpose::STANDARD.decode(data).expect("base64");
                assert_eq!(&jpeg[..2], [0xff, 0xd8]);
            }
            other => panic!("expected the preview, got {other:?}"),
        }
    }

    #[test]
    fn a_preview_goes_out_in_ordered_chunks_that_fit_a_line() {
        let jpeg: Vec<u8> = (0..at_proto::UPLOAD_CHUNK * 2 + 5).map(|at| (at % 251) as u8).collect();
        let preview = Preview { width: 1600, height: 900, seconds: Some(4), jpeg: jpeg.clone() };
        let messages = preview_messages("ab", &preview);
        assert_eq!(messages.len(), 3);
        let mut rebuilt = Vec::new();
        for (index, message) in messages.iter().enumerate() {
            let ServerMsg::Preview { id, width, height, seconds, offset, data, last } = message else { panic!("a preview chunk") };
            assert_eq!((id.as_str(), *width, *height, *seconds, *last), ("ab", 1600, 900, Some(4), index == 2));
            assert_eq!(*offset, rebuilt.len() as u64);
            let bytes = base64::engine::general_purpose::STANDARD.decode(data).expect("base64");
            assert!(bytes.len() <= at_proto::UPLOAD_CHUNK);
            rebuilt.extend(bytes);
            assert!(encode_line(message).expect("encode").len() <= MAX_LINE);
        }
        assert_eq!(rebuilt, jpeg);
    }

    #[tokio::test]
    async fn only_what_an_agent_wrote_is_read_for_media() {
        let host = host_with_runtime(Arc::new(FakeRuntime::new(fleet_with(Vec::new(), Vec::new(), Vec::new()))));
        let dir = std::env::temp_dir().join(format!("at-agent-media-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("folder");
        let shot = dir.join("shot.png");
        std::fs::write(&shot, b"not really a png").expect("file");
        let text = format!("look ![shot]({})", shot.display());
        let message = |by: Author| ChannelEntry::Message { id: "1".into(), by, at: 1, text: text.clone(), thread: None, media: Vec::new() };
        let entries = host
            .with_agent_media(vec![message(Author::You), message(Author::Agent { pane: None, profile: "hermes".into() })])
            .await;
        let ChannelEntry::Message { text: yours, media: yours_media, .. } = &entries[0] else { panic!("a message") };
        assert_eq!((yours.as_str(), yours_media.len()), (text.as_str(), 0));
        let ChannelEntry::Message { text: theirs, media: theirs_media, .. } = &entries[1] else { panic!("a message") };
        assert_eq!(theirs, "look");
        assert_eq!(theirs_media.len(), 1);
        assert_eq!(theirs_media[0].kind, at_proto::MediaKind::Photo);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn channel_and_goal_entries_resolve_relative_and_linked_media() {
        let dir = std::env::temp_dir().join(format!("at-channel-media-{}", std::process::id()));
        let ws_root = dir.join("ws");
        let goal_wt = dir.join("goal-wt");
        std::fs::create_dir_all(&ws_root).expect("ws_root");
        std::fs::create_dir_all(&goal_wt).expect("goal_wt");
        let ws_shot = ws_root.join("shared.png");
        let goal_shot = goal_wt.join("shared.png");
        let linked = dir.join("my shot.png");
        std::fs::write(&ws_shot, b"ws-bytes").expect("ws_shot");
        std::fs::write(&goal_shot, b"goal-bytes").expect("goal_shot");
        std::fs::write(&linked, b"linked-bytes").expect("linked");

        let (url, _) = board_pages(Vec::new()).await;
        let mut goal_pane = fake_pane("w1:p2", "w1", Some(goal_wt.to_str().expect("utf8")));
        goal_pane.labels = channels::labels("hermes-2", "redil");
        goal_pane.labels.insert(crate::board::goals::GOAL_LABEL.into(), "g1".into());
        let fleet = fleet_with(
            vec![fake_workspace("w1", "redil", Some((ws_root.to_str().expect("utf8"), false)))],
            vec![goal_pane],
            vec![RuntimeAgent {
                pane_id: "w1:p2".into(),
                kind: Some("hermes".into()),
                name: Some("hermes-2".into()),
                status: Status::Idle,
                completion_seq: None,
                episode: Episode(1),
                interactive_ready: true,
                session: None,
            }],
        );
        let runtime = Arc::new(FakeRuntime::new(fleet));
        let host = Arc::new(Host::new(
            runtime,
            "at-hh".into(),
            "devbox".into(),
            Uploads::new(dir.join("uploads")),
            Arc::default(),
            Some(client::Client::for_test(&url, "local:user:ada")),
        ));
        host.refresh().await.expect("the fleet");
        host.state.write().await.fleet.workspaces[0].channel = Some(at_proto::ChannelSummary {
            id: ChannelId("redil".into()),
            on_hold: 0,
            in_play: 0,
            goals: Vec::new(),
        });

        let linked_url = format!("file://{}", linked.display().to_string().replace(' ', "%20"));
        let entries = host
            .with_agent_media_in(
                "redil",
                vec![
                    ChannelEntry::Message {
                        id: "1".into(),
                        by: Author::Agent { pane: None, profile: "hermes".into() },
                        at: 1,
                        text: format!("See ./shared.png and [shot]({linked_url})"),
                        thread: Some("g1".into()),
                        media: Vec::new(),
                    },
                    ChannelEntry::Message {
                        id: "2".into(),
                        by: Author::Agent { pane: None, profile: "hermes".into() },
                        at: 2,
                        text: "Root ![s](./shared.png)".into(),
                        thread: None,
                        media: Vec::new(),
                    },
                ],
            )
            .await;

        let ChannelEntry::Message { text: g_text, media: g_media, .. } = &entries[0] else { panic!("goal msg") };
        assert_eq!(g_text, &format!("See ./shared.png and [shot]({linked_url})"));
        assert_eq!(g_media.len(), 2);

        let ChannelEntry::Message { text: r_text, media: r_media, .. } = &entries[1] else { panic!("root msg") };
        assert_eq!(r_text, "Root");
        assert_eq!(r_media.len(), 1);
        assert_ne!(g_media[0].id, r_media[0].id, "goal thread prioritized goal worktree over workspace root");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn read_zen_resolves_relative_and_file_linked_media_from_pane_cwd() {
        let Some(home) = std::env::var_os("HOME") else { return };
        let dir = std::env::temp_dir().join(format!("at-zen-media-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("out")).expect("out");
        let rel_shot = dir.join("out/shot.png");
        let file_shot = dir.join("linked shot.png");
        std::fs::write(&rel_shot, b"rel-png").expect("rel_shot");
        std::fs::write(&file_shot, b"file-png").expect("file_shot");

        let cwd = dir.to_str().expect("utf8");
        let slug: String = cwd.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
        let project = std::path::PathBuf::from(home).join(".claude/projects").join(slug);
        std::fs::create_dir_all(&project).expect("project");
        let file_url = format!("file://{}", file_shot.display().to_string().replace(' ', "%20"));
        let jsonl = format!(
            "{}\n{}\n",
            serde_json::json!({
                "type": "user",
                "message": { "role": "user", "content": "check" }
            }),
            serde_json::json!({
                "type": "assistant",
                "message": {
                    "role": "assistant",
                    "content": [{ "type": "text", "text": format!("See ![shot](./out/shot.png) and [link]({file_url})") }],
                    "stop_reason": "end_turn"
                }
            })
        );
        std::fs::write(project.join("zen-media-test.jsonl"), jsonl).expect("jsonl");

        let mut agent = runtime_agent("w1:p1", "claude", None);
        agent.session = Some("zen-media-test".into());
        let fleet = fleet_with(
            vec![fake_workspace("w1", "a", None)],
            vec![fake_pane("w1:p1", "w1", Some(cwd))],
            vec![agent],
        );
        let runtime = Arc::new(FakeRuntime::new(fleet));
        let host = host_with_runtime(runtime);
        host.refresh().await.expect("the fleet");

        let (turns, _, _) = host.read_zen(&PaneId("w1:p1".into())).await.expect("zen");
        let agent_media: Vec<&at_proto::Media> = turns
            .iter()
            .filter_map(|turn| match turn {
                Turn::Agent { media, .. } => Some(media.iter()),
                _ => None,
            })
            .flatten()
            .collect();
        assert_eq!(agent_media.len(), 2, "turns: {turns:?}");
        let _ = std::fs::remove_dir_all(&project);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_host_with_no_board_says_why_a_channel_cannot_be_watched() {
        let host = Arc::new(host_with_runtime(Arc::new(FakeRuntime::new(fleet_with(Vec::new(), Vec::new(), Vec::new())))));
        let mut phone = phone(host).await;
        phone.say(&ClientMsg::WatchChannel { channel: ChannelId("nails".into()) }).await;
        match phone.until(|message| matches!(message, ServerMsg::ChannelFailed { .. })).await {
            ServerMsg::ChannelFailed { channel, reason } => {
                assert_eq!(channel, ChannelId("nails".into()));
                assert!(reason.contains("no board"), "{reason}");
            }
            other => panic!("expected a refusal, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn a_post_reaches_the_board_and_answers_its_id() {
        let (url, seen) = board_pages(vec![Page::ok("POST", "/api/board/messages", r#"{"message":{"id":"77"}}"#)]).await;
        let mut phone = phone(host_on(&url, false).await).await;
        phone
            .say(&ClientMsg::Post {
                request: 7,
                channel: ChannelId("nails".into()),
                text: "the hold is lifted".into(),
                thread: None,
                mentions: Vec::new(),
                media: Vec::new(),
                files: Vec::new(),
                resume: false,
                terms: None,
                agrees: None,
                hardline: None,
                notes: Vec::new(),
            })
            .await;
        match phone.until(|message| matches!(message, ServerMsg::Posted { .. })).await {
            ServerMsg::Posted { request, id } => {
                assert_eq!((request, id.as_str()), (7, "77"));
            }
            other => panic!("expected a post, got {other:?}"),
        }
        let posted: Vec<Saw> = seen.lock().expect("the request log").clone();
        assert_eq!(posted.len(), 1, "{posted:?}");
        assert_eq!(posted[0].path, "/api/board/messages");
        assert!(posted[0].body.contains("\"text\":\"the hold is lifted\""), "{}", posted[0].body);
    }

    #[tokio::test]
    async fn a_goal_keeps_its_terms_and_a_looks_right_marks_its_read_back_and_its_goal() {
        let (url, seen) = board_pages(vec![
            Page::ok("POST", "/api/board/messages", r#"{"message":{"id":"77"}}"#),
            Page::ok("POST", "/api/board/messages/77/labels", "{}"),
            Page::ok("POST", "/api/board/messages/30/labels", "{}"),
        ])
        .await;
        let mut phone = phone(host_on(&url, false).await).await;
        let post = |request, thread: Option<&str>, terms, agrees: Option<&str>| ClientMsg::Post {
            request,
            channel: ChannelId("nails".into()),
            text: "words".into(),
            thread: thread.map(str::to_owned),
            mentions: Vec::new(),
            media: Vec::new(),
            files: Vec::new(),
            resume: false,
            terms,
            agrees: agrees.map(str::to_owned),
            hardline: None,
            notes: Vec::new(),
        };
        let terms = at_proto::GoalTerms { done: at_proto::DoneMeans::Pr, access: at_proto::Access::Branch, back: Some(1_795_344_720), ask: at_proto::AskWhen::AtBack };
        phone.say(&post(1, None, Some(terms), None)).await;
        assert!(matches!(phone.until(|message| matches!(message, ServerMsg::Posted { .. })).await, ServerMsg::Posted { request: 1, .. }));
        phone.say(&post(2, Some("30"), None, Some("31"))).await;
        assert!(matches!(phone.until(|message| matches!(message, ServerMsg::Posted { .. })).await, ServerMsg::Posted { request: 2, .. }));
        let saw: Vec<Saw> = seen.lock().expect("the request log").clone();
        let labelled: Vec<(&str, &str)> = saw.iter().filter(|saw| saw.path.ends_with("/labels")).map(|saw| (saw.path.as_str(), saw.body.as_str())).collect();
        assert_eq!(labelled.len(), 3, "{saw:?}");
        assert!(labelled[0].0 == "/api/board/messages/77/labels" && labelled[0].1.contains(r#""terms.access":"branch""#) && labelled[0].1.contains(r#""terms.back":"1795344720""#), "{labelled:?}");
        assert!(labelled[1].0 == "/api/board/messages/77/labels" && labelled[1].1.contains(r#""goal.agrees":"31""#), "{labelled:?}");
        assert!(labelled[2].0 == "/api/board/messages/30/labels" && labelled[2].1.contains(r#""goal.agreed":"31@"#), "{labelled:?}");
    }

    #[tokio::test]
    async fn a_mention_of_a_bound_pane_is_written_the_boards_way() {
        let (url, seen) = board_pages(vec![Page::ok("POST", "/api/board/messages", r#"{"message":{"id":"78"}}"#)]).await;
        let mut phone = phone(host_on(&url, true).await).await;
        phone
            .say(&ClientMsg::Post {
                request: 8,
                channel: ChannelId("redil".into()),
                text: "@[w1:p1] take a look".into(),
                thread: None,
                mentions: vec![PaneId("w1:p1".into())],
                media: Vec::new(),
                files: Vec::new(),
                resume: false,
                terms: None,
                agrees: None,
                hardline: None,
                notes: Vec::new(),
            })
            .await;
        phone.until(|message| matches!(message, ServerMsg::Posted { .. })).await;
        let posted = seen.lock().expect("the request log").clone();
        let body: Value = serde_json::from_str(&posted[0].body).expect("a JSON body");
        assert_eq!(body["text"], "@[local:user:ada+codex-2] take a look", "{}", posted[0].body);
    }

    #[tokio::test]
    async fn an_image_only_post_succeeds_without_text() {
        use base64::Engine as _;
        use sha2::{Digest, Sha256};

        let bytes = b"fake-jpeg-bytes";
        let id: String = Sha256::digest(bytes).iter().map(|byte| format!("{byte:02x}")).collect();
        let name = format!("{id}.jpg");
        let (url, seen) = board_pages(vec![
            Page::ok("POST", "/api/board/attachments", r#"{"attachment":{"id":"att-1","name":"photo.jpg"}}"#),
            Page::ok("POST", "/api/board/messages", r#"{"message":{"id":"79"}}"#),
        ])
        .await;
        let mut phone = phone(host_on(&url, false).await).await;
        phone
            .say(&ClientMsg::Upload {
                name: name.clone(),
                offset: 0,
                data: base64::engine::general_purpose::STANDARD.encode(bytes),
                last: true,
            })
            .await;
        assert!(matches!(phone.until(|message| matches!(message, ServerMsg::Received { .. })).await, ServerMsg::Received { .. }));
        phone
            .say(&ClientMsg::Post {
                request: 10,
                channel: ChannelId("nails".into()),
                text: String::new(),
                thread: Some("23".into()),
                mentions: Vec::new(),
                media: vec![name],
                files: Vec::new(),
                resume: false,
                terms: None,
                agrees: None,
                hardline: None,
                notes: Vec::new(),
            })
            .await;
        assert!(matches!(phone.until(|message| matches!(message, ServerMsg::Posted { .. })).await, ServerMsg::Posted { request: 10, id } if id == "79"));
        let saw = seen.lock().expect("the request log").clone();
        let post = saw.iter().find(|req| req.path == "/api/board/messages").expect("posted message");
        let body: Value = serde_json::from_str(&post.body).expect("a JSON body");
        assert_eq!(body["text"], "");
        assert_eq!(body["re"], "23");
        assert_eq!(body["attachments"], serde_json::json!(["att-1"]));
    }

    #[tokio::test]
    async fn a_mention_of_a_pane_the_fleet_does_not_hold_fails_the_post() {
        let (url, seen) = board_pages(Vec::new()).await;
        let mut phone = phone(host_on(&url, false).await).await;
        phone
            .say(&ClientMsg::Post {
                request: 9,
                channel: ChannelId("nails".into()),
                text: "@[w9:p9] hello".into(),
                thread: None,
                mentions: vec![PaneId("w9:p9".into())],
                media: Vec::new(),
                files: Vec::new(),
                resume: false,
                terms: None,
                agrees: None,
                hardline: None,
                notes: Vec::new(),
            })
            .await;
        match phone.until(|message| matches!(message, ServerMsg::PostFailed { .. })).await {
            ServerMsg::PostFailed { request, reason } => {
                assert_eq!(request, 9);
                assert!(reason.contains("w9:p9") && reason.contains("not an agent bound"), "{reason}");
            }
            other => panic!("expected a failed post, got {other:?}"),
        }
        assert!(seen.lock().expect("the request log").is_empty(), "nothing reached the board");
    }

    #[tokio::test]
    async fn a_post_that_resumes_posts_the_words_then_lifts_the_hold() {
        let (url, seen) = board_pages(vec![
            Page::ok("POST", "/api/board/messages", r#"{"message":{"id":"79"}}"#),
            Page::ok("POST", "/api/board/tasks/5/unblock", "{}"),
        ])
        .await;
        let mut phone = phone(host_on(&url, false).await).await;
        phone
            .say(&ClientMsg::Post {
                request: 10,
                channel: ChannelId("nails".into()),
                text: "go ahead".into(),
                thread: Some("5".into()),
                mentions: Vec::new(),
                media: Vec::new(),
                files: Vec::new(),
                resume: true,
                terms: None,
                agrees: None,
                hardline: None,
                notes: Vec::new(),
            })
            .await;
        match phone.until(|message| matches!(message, ServerMsg::Posted { .. })).await {
            ServerMsg::Posted { request, id } => assert_eq!((request, id.as_str()), (10, "79")),
            other => panic!("expected a post, got {other:?}"),
        }
        let seen: Vec<String> = seen
            .lock()
            .expect("the request log")
            .iter()
            .filter(|request| request.method == "POST")
            .map(|request| format!("{} {}", request.method, request.path))
            .collect();
        assert_eq!(
            seen,
            vec!["POST /api/board/messages".to_owned(), "POST /api/board/tasks/5/unblock".to_owned()],
            "the words land before the hold is lifted"
        );
    }

    const READBACK_WAITS: &str = r#"{"message":{"id":"5","channel":"nails","text":"fix it","labels":{"goal":"5","terms.done":"merge","terms.access":"full"},"task":{"state":"claimed"}},"replies":[{"id":"6","channel":"nails","text":"Readback","re":"5","by":{"actor":"local:user:ada+claude-9","principal":"local:user:ada","profile":"claude-9"},"labels":{"goal.readback":"1"}}]}"#;

    #[tokio::test]
    async fn resume_on_a_read_back_says_looks_right_and_lifts_nothing() {
        let (url, seen) = board_pages(vec![
            Page::ok("GET", "/api/board/messages/5", READBACK_WAITS),
            Page::ok("POST", "/api/board/messages", r#"{"message":{"id":"80"}}"#),
            Page::ok("POST", "/api/board/messages/80/labels", "{}"),
            Page::ok("POST", "/api/board/messages/5/labels", "{}"),
        ])
        .await;
        let mut phone = phone(host_on(&url, false).await).await;
        phone.say(&ClientMsg::Resume { request: 13, channel: ChannelId("nails".into()), task: TaskId("5".into()) }).await;
        match phone.until(|message| matches!(message, ServerMsg::Resumed { .. } | ServerMsg::ResumeFailed { .. })).await {
            ServerMsg::Resumed { request } => assert_eq!(request, 13),
            other => panic!("expected a resume, got {other:?}"),
        }
        let seen = seen.lock().expect("the request log");
        let posts: Vec<String> = seen.iter().filter(|request| request.method == "POST").map(|request| request.path.clone()).collect();
        assert_eq!(posts, ["/api/board/messages", "/api/board/messages/80/labels", "/api/board/messages/5/labels"], "no hold is lifted");
        let said = seen.iter().find(|request| request.path == "/api/board/messages").expect("the reply");
        assert!(said.body.contains("Looks right"), "{}", said.body);
        let agrees = seen.iter().find(|request| request.path == "/api/board/messages/80/labels").expect("its label");
        assert!(agrees.body.contains("goal.agrees") && agrees.body.contains("\"6\""), "{}", agrees.body);
    }

    #[tokio::test]
    async fn a_reply_to_a_read_back_asks_for_a_change_and_lifts_nothing() {
        let (url, seen) = board_pages(vec![
            Page::ok("POST", "/api/board/messages", r#"{"message":{"id":"81"}}"#),
            Page::ok("GET", "/api/board/messages/5", READBACK_WAITS),
        ])
        .await;
        let mut phone = phone(host_on(&url, false).await).await;
        phone
            .say(&ClientMsg::Post {
                request: 14,
                channel: ChannelId("nails".into()),
                text: "also cover questions".into(),
                thread: Some("5".into()),
                mentions: Vec::new(),
                media: Vec::new(),
                files: Vec::new(),
                resume: true,
                terms: None,
                agrees: None,
                hardline: None,
                notes: Vec::new(),
            })
            .await;
        match phone.until(|message| matches!(message, ServerMsg::Posted { .. } | ServerMsg::PostFailed { .. })).await {
            ServerMsg::Posted { request, id } => assert_eq!((request, id.as_str()), (14, "81")),
            other => panic!("expected a post, got {other:?}"),
        }
        let posts: Vec<String> = seen.lock().expect("the request log").iter().filter(|request| request.method == "POST").map(|request| request.path.clone()).collect();
        assert_eq!(posts, ["/api/board/messages"]);
    }

    const HELD_ON_FORCE_PUSH: &str = r#"{"message":{"id":"5","channel":"nails","text":"push it","labels":{"hardline":"force-push","goal":"30"},"task":{"state":"blocked","blocked":{"reason":"may I force-push?"}}},"replies":[]}"#;
    const HELD_ON_NOTHING: &str = r#"{"message":{"id":"5","channel":"nails","text":"push it","labels":{"goal":"30"},"task":{"state":"blocked","blocked":{"reason":"which colour?"}}},"replies":[]}"#;

    fn answer(request: u32, answer: at_proto::HardLineAnswer, text: &str) -> ClientMsg {
        ClientMsg::Post {
            request,
            channel: ChannelId("nails".into()),
            text: text.into(),
            thread: Some("5".into()),
            mentions: Vec::new(),
            media: Vec::new(),
            files: Vec::new(),
            resume: false,
            terms: None,
            agrees: None,
            hardline: Some(answer),
            notes: Vec::new(),
        }
    }

    fn answered_pages(thread: &'static str) -> Vec<Page> {
        vec![
            Page::ok("GET", "/api/board/messages/5", thread),
            Page::ok("POST", "/api/board/messages", r#"{"message":{"id":"80"}}"#),
            Page::ok("POST", "/api/board/tasks/5/unblock", "{}"),
        ]
    }

    fn requests(seen: &Arc<Mutex<Vec<Saw>>>) -> Vec<String> {
        seen.lock().expect("the request log").iter().map(|request| format!("{} {}", request.method, request.path)).collect()
    }

    fn grants_folder(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-hardline-serve-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir
    }

    #[tokio::test]
    async fn a_denied_hard_line_posts_the_words_and_lifts_the_hold_with_no_grant() {
        let (url, seen) = board_pages(answered_pages(HELD_ON_FORCE_PUSH)).await;
        let dir = grants_folder("deny");
        let store = Arc::new(crate::board::hardline::Store::at(dir.clone()));
        let mut phone = phone(host_granting(&url, false, store.clone()).await).await;
        phone.say(&answer(30, at_proto::HardLineAnswer::Deny, "make a new branch instead")).await;
        match phone.until(|message| matches!(message, ServerMsg::Posted { .. })).await {
            ServerMsg::Posted { request, id } => assert_eq!((request, id.as_str()), (30, "80")),
            other => panic!("expected a post, got {other:?}"),
        }
        assert_eq!(requests(&seen), ["GET /api/board/messages/5", "POST /api/board/messages", "POST /api/board/tasks/5/unblock"]);
        let posted = seen.lock().expect("the request log")[1].body.clone();
        assert!(posted.contains("denied: make a new branch instead"), "{posted}");
        assert!(!store.path("30").is_some_and(|path| path.exists()), "a denial grants nothing");
    }

    #[tokio::test]
    async fn an_allow_once_writes_a_single_use_grant_for_that_line_on_that_task_then_lifts_the_hold() {
        let (url, seen) = board_pages(answered_pages(HELD_ON_FORCE_PUSH)).await;
        let dir = grants_folder("once");
        let store = Arc::new(crate::board::hardline::Store::at(dir.clone()));
        let mut phone = phone(host_granting(&url, false, store.clone()).await).await;
        phone.say(&answer(31, at_proto::HardLineAnswer::AllowOnce, "")).await;
        phone.until(|message| matches!(message, ServerMsg::Posted { .. })).await;
        assert_eq!(requests(&seen), ["GET /api/board/messages/5", "POST /api/board/messages", "POST /api/board/tasks/5/unblock"]);
        let written = std::fs::read_to_string(store.path("30").expect("a path")).expect("the grants file");
        let grants: at_harness::guard::Grants = serde_json::from_str(&written).expect("the guard reads it");
        assert_eq!(grants.allow_once.len(), 1);
        assert_eq!((grants.allow_once[0].line, grants.allow_once[0].task.as_deref(), grants.allow_once[0].command.as_deref()), (at_harness::guard::HardLine::ForcePush, Some("5"), None));
        assert!(grants.widen.is_empty());
        assert!(seen.lock().expect("the request log")[1].body.contains("allowed once: force-push"));
        std::fs::remove_dir_all(dir).expect("the scratch folder goes");
    }

    #[tokio::test]
    async fn a_widened_hard_line_is_granted_for_the_goal_and_the_hold_lifts() {
        let (url, seen) = board_pages(answered_pages(HELD_ON_FORCE_PUSH)).await;
        let dir = grants_folder("widen");
        let store = Arc::new(crate::board::hardline::Store::at(dir.clone()));
        let mut phone = phone(host_granting(&url, false, store.clone()).await).await;
        phone.say(&answer(32, at_proto::HardLineAnswer::Widen, "fine for this goal")).await;
        phone.until(|message| matches!(message, ServerMsg::Posted { .. })).await;
        assert_eq!(requests(&seen).last().map(String::as_str), Some("POST /api/board/tasks/5/unblock"));
        let grants: at_harness::guard::Grants = serde_json::from_str(&std::fs::read_to_string(store.path("30").expect("a path")).expect("the grants file")).expect("the guard reads it");
        assert_eq!((grants.allow_once.len(), grants.widen.len()), (0, 1));
        assert_eq!((grants.widen[0].line, grants.widen[0].matching.as_deref()), (at_harness::guard::HardLine::ForcePush, None));
        let posted = seen.lock().expect("the request log")[1].body.clone();
        assert!(posted.contains("widened for this goal: force-push") && posted.contains("fine for this goal"), "{posted}");
        std::fs::remove_dir_all(dir).expect("the scratch folder goes");
    }

    #[tokio::test]
    async fn a_grant_the_host_cannot_keep_leaves_the_task_held() {
        let (url, seen) = board_pages(answered_pages(HELD_ON_FORCE_PUSH)).await;
        let mut phone = phone(host_on(&url, false).await).await;
        phone.say(&answer(33, at_proto::HardLineAnswer::AllowOnce, "")).await;
        match phone.until(|message| matches!(message, ServerMsg::PostFailed { .. })).await {
            ServerMsg::PostFailed { request, reason } => {
                assert_eq!(request, 33);
                assert!(reason.contains("keeping the grant"), "{reason}");
            }
            other => panic!("expected a failed post, got {other:?}"),
        }
        assert_eq!(requests(&seen), ["GET /api/board/messages/5"], "nothing was posted and the hold stays");
    }

    #[tokio::test]
    async fn a_task_held_on_no_hard_line_takes_no_hard_line_answer() {
        let (url, seen) = board_pages(answered_pages(HELD_ON_NOTHING)).await;
        let mut phone = phone(host_on(&url, false).await).await;
        phone.say(&answer(34, at_proto::HardLineAnswer::Widen, "")).await;
        match phone.until(|message| matches!(message, ServerMsg::PostFailed { .. })).await {
            ServerMsg::PostFailed { reason, .. } => assert!(reason.contains("no hard line"), "{reason}"),
            other => panic!("expected a failed post, got {other:?}"),
        }
        assert_eq!(requests(&seen), ["GET /api/board/messages/5"]);
    }

    #[tokio::test]
    async fn a_resume_lifts_the_hold_on_its_own() {
        let (url, _) = board_pages(vec![Page::ok("POST", "/api/board/tasks/5/unblock", "{}")]).await;
        let mut phone = phone(host_on(&url, false).await).await;
        phone
            .say(&ClientMsg::Resume { request: 11, channel: ChannelId("nails".into()), task: TaskId("5".into()) })
            .await;
        match phone.until(|message| matches!(message, ServerMsg::Resumed { .. })).await {
            ServerMsg::Resumed { request } => assert_eq!(request, 11),
            other => panic!("expected a resume, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn a_resume_the_board_refuses_says_why() {
        let (url, _) = board_pages(vec![Page {
            method: "POST",
            path: "/api/board/tasks/5/unblock",
            status: 404,
            body: r#"{"error":{"code":"not_found","message":"no task 5"}}"#,
        }])
        .await;
        let mut phone = phone(host_on(&url, false).await).await;
        phone
            .say(&ClientMsg::Resume { request: 12, channel: ChannelId("nails".into()), task: TaskId("5".into()) })
            .await;
        match phone.until(|message| matches!(message, ServerMsg::ResumeFailed { .. })).await {
            ServerMsg::ResumeFailed { request, reason } => {
                assert_eq!(request, 12);
                assert!(reason.contains("no task 5"), "{reason}");
            }
            other => panic!("expected a failed resume, got {other:?}"),
        }
    }

    const GOAL_40: &str = r#"{"message":{"id":"40","channel":"nails","text":"ship it","labels":{"goal":"40"},"task":{"state":"claimed","claim":{"actor":"local:user:ada+hermes-2","until":"x"}}},"replies":[]}"#;
    const GOAL_40_TASKS: &str = r#"{"tasks":[
        {"message":{"id":"40","channel":"nails","text":"ship it","labels":{"goal":"40"},"task":{"state":"canceled"}},"replies":0,"last":null},
        {"message":{"id":"50","channel":"nails","text":"part one","labels":{"goal":"40"},"task":{"state":"ready"}},"replies":0,"last":null},
        {"message":{"id":"51","channel":"nails","text":"part two","labels":{"goal":"40"},"task":{"state":"completed"}},"replies":0,"last":null},
        {"message":{"id":"52","channel":"nails","text":"part three","labels":{"goal":"40"},"task":{"state":"blocked","blocked":{"kind":null,"reason":"commit?"}}},"replies":0,"last":null},
        {"message":{"id":"60","channel":"nails","text":"another goal's","labels":{"goal":"41"},"task":{"state":"ready"}},"replies":0,"last":null}
    ],"cursor":null}"#;

    async fn close_goal(url: &str, request: u32, channel: &str, goal: &str) -> ServerMsg {
        let mut phone = phone(host_on(url, false).await).await;
        phone
            .say(&ClientMsg::CloseGoal { request, channel: ChannelId(channel.into()), goal: TaskId(goal.into()) })
            .await;
        let answer = phone.until(|message| matches!(message, ServerMsg::GoalClosed { .. } | ServerMsg::CloseGoalFailed { .. })).await;
        match &answer {
            ServerMsg::GoalClosed { request: answered } | ServerMsg::CloseGoalFailed { request: answered, .. } => {
                assert_eq!(*answered, request);
            }
            other => panic!("expected a close goal answer, got {other:?}"),
        }
        answer
    }

    fn writes(seen: &Arc<Mutex<Vec<Saw>>>) -> Vec<String> {
        seen.lock()
            .expect("the request log")
            .iter()
            .filter(|request| request.method == "POST")
            .map(|request| format!("{} {} {}", request.method, request.path, request.body))
            .collect()
    }

    #[tokio::test]
    async fn closing_a_goal_cancels_it_then_every_open_task_of_it() {
        let (url, seen) = board_pages(vec![
            Page::ok("GET", "/api/board/messages/40", GOAL_40),
            Page::ok("POST", "/api/board/tasks/40/cancel", r#"{"task":{"id":"40"}}"#),
            Page::ok("GET", "/api/board/tasks", GOAL_40_TASKS),
            Page::ok("POST", "/api/board/tasks/50/cancel", r#"{"task":{"id":"50"}}"#),
            Page::ok("POST", "/api/board/tasks/52/cancel", r#"{"task":{"id":"52"}}"#),
        ])
        .await;
        assert_eq!(close_goal(&url, 20, "nails", "40").await, ServerMsg::GoalClosed { request: 20 });
        assert_eq!(
            writes(&seen),
            [
                r#"POST /api/board/tasks/40/cancel {"reason":"closed from the phone"}"#,
                r#"POST /api/board/tasks/50/cancel {"reason":"its goal was closed from the phone"}"#,
                r#"POST /api/board/tasks/52/cancel {"reason":"its goal was closed from the phone"}"#,
            ],
            "the goal first, then its open tasks; a finished task and another goal's are left"
        );
    }

    #[tokio::test]
    async fn a_goal_whose_cancel_went_through_is_closed_whatever_its_tasks_do() {
        let (url, seen) = board_pages(vec![
            Page::ok("GET", "/api/board/messages/40", GOAL_40),
            Page::ok("POST", "/api/board/tasks/40/cancel", r#"{"task":{"id":"40"}}"#),
            Page::ok("GET", "/api/board/tasks", GOAL_40_TASKS),
            Page {
                method: "POST",
                path: "/api/board/tasks/50/cancel",
                status: 404,
                body: r#"{"error":{"code":"not_found","message":"no task 50"}}"#,
            },
            Page::ok("POST", "/api/board/tasks/52/cancel", r#"{"task":{"id":"52"}}"#),
        ])
        .await;
        assert_eq!(close_goal(&url, 25, "nails", "40").await, ServerMsg::GoalClosed { request: 25 }, "a task that would not cancel is the host log's");
        assert_eq!(writes(&seen).len(), 3, "the goal, then both open tasks");

        let (unread, _) = board_pages(vec![
            Page::ok("GET", "/api/board/messages/40", GOAL_40),
            Page::ok("POST", "/api/board/tasks/40/cancel", r#"{"task":{"id":"40"}}"#),
        ])
        .await;
        assert_eq!(close_goal(&unread, 26, "nails", "40").await, ServerMsg::GoalClosed { request: 26 }, "tasks that would not read are the host log's");
    }

    #[tokio::test]
    async fn a_goal_that_is_not_this_channels_or_is_over_is_not_closed() {
        let (url, seen) = board_pages(vec![Page::ok("GET", "/api/board/messages/40", GOAL_40)]).await;
        match close_goal(&url, 21, "redil", "40").await {
            ServerMsg::CloseGoalFailed { reason, .. } => assert_eq!(reason, "#40 is not a goal of redil"),
            other => panic!("expected a refusal, got {other:?}"),
        }
        let task = r#"{"message":{"id":"7","channel":"nails","text":"a task","task":{"state":"ready"}},"replies":[]}"#;
        let done = r#"{"message":{"id":"41","channel":"nails","text":"done","labels":{"goal":"41"},"task":{"state":"completed"}},"replies":[]}"#;
        let (other, _) = board_pages(vec![Page::ok("GET", "/api/board/messages/7", task), Page::ok("GET", "/api/board/messages/41", done)]).await;
        match close_goal(&other, 22, "nails", "7").await {
            ServerMsg::CloseGoalFailed { reason, .. } => assert_eq!(reason, "#7 is not a goal of nails", "a plain task is no goal"),
            other => panic!("expected a refusal, got {other:?}"),
        }
        match close_goal(&other, 23, "nails", "41").await {
            ServerMsg::CloseGoalFailed { reason, .. } => assert_eq!(reason, "goal #41 is already completed"),
            other => panic!("expected a refusal, got {other:?}"),
        }
        assert!(writes(&seen).is_empty(), "nothing was canceled");
    }

    #[tokio::test]
    async fn a_goal_the_board_finished_first_is_refused_with_why() {
        let (url, seen) = board_pages(vec![
            Page::ok("GET", "/api/board/messages/40", GOAL_40),
            Page {
                method: "POST",
                path: "/api/board/tasks/40/cancel",
                status: 409,
                body: r##"{"error":{"code":"task_finished","message":"#40 is completed"}}"##,
            },
        ])
        .await;
        match close_goal(&url, 24, "nails", "40").await {
            ServerMsg::CloseGoalFailed { reason, .. } => assert_eq!(reason, "goal #40 is already finished"),
            other => panic!("expected a refusal, got {other:?}"),
        }
        assert_eq!(writes(&seen).len(), 1, "its tasks are not touched");
    }

    /// Closing a goal on a real board: the person cancels the goal and the
    /// open task its lead made, a finished task stays, a second close is
    /// refused, and the log reads the goal as closed by the person.
    ///
    /// ```sh
    /// AT_TEST_VB=/path/to/node_modules/.bin/vb cargo test -p redil -- --ignored board
    /// ```
    #[tokio::test]
    #[ignore = "starts a real vb serve: name its binary in AT_TEST_VB"]
    async fn a_real_board_closes_a_goal_and_its_open_tasks() {
        let Some(vb) = std::env::var_os("AT_TEST_VB").map(std::path::PathBuf::from) else {
            eprintln!("AT_TEST_VB is not set: name the vb binary of a local @vercel/board 0.54.0");
            return;
        };
        let dir = std::env::temp_dir().join(format!("at-board-close-goal-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("a scratch dir");
        let board = crate::board::served::Served::start(&vb, &dir);
        board.wait_ready().await;
        // The board writes the token the host reads a moment after it answers.
        let mut opened = None;
        for _ in 0..50 {
            if let Ok(ready) = client::Client::open(&board.url, None).await {
                opened = Some(ready.client);
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let client = opened.expect("the host reaches the board");

        // A goal as the host opens one, led by hermes-1, with two tasks of it.
        let goal = client.post_message("work", "ship it", None, &[]).await.expect("posted");
        client.label(&goal, &BTreeMap::from([("goal".to_owned(), goal.clone())])).await.expect("labelled");
        assert!(client.make_task(&goal).await.expect("a task"));
        board.cli(&vb, &["tasks", "claim", &goal, "--as", "hermes-1"]);
        let label = format!("goal={goal}");
        let open = board.cli(&vb, &["tasks", "create", "work", "part one", "--label", &label, "--as", "hermes-1"]).trim().to_owned();
        let done = board.cli(&vb, &["tasks", "create", "work", "part two", "--label", &label, "--as", "hermes-1"]).trim().to_owned();
        board.cli(&vb, &["tasks", "claim", &done, "--as", "hermes-2"]);
        board.cli(&vb, &["tasks", "complete", &done, "a1c9e30", "--as", "hermes-2"]);

        let runtime = Arc::new(FakeRuntime::new(fleet_with(Vec::new(), Vec::new(), Vec::new())));
        let host = Host::new(
            runtime,
            "at-hh".into(),
            "devbox".into(),
            Uploads::new(dir.join("uploads")),
            Arc::default(),
            Some(client.clone()),
        );
        let channel = ChannelId("work".into());
        host.close_goal(&channel, &TaskId(goal.clone())).await.expect("the goal closes");

        let states: BTreeMap<String, String> = client
            .task_threads("all", Some("work"))
            .await
            .expect("the tasks")
            .into_iter()
            .filter_map(|thread| Some((thread.message.id, thread.message.task?.state)))
            .collect();
        assert_eq!(states.get(&goal).map(String::as_str), Some("canceled"));
        assert_eq!(states.get(&open).map(String::as_str), Some("canceled"), "the person may cancel what a profile made");
        assert_eq!(states.get(&done).map(String::as_str), Some("completed"));
        assert_eq!(
            host.close_goal(&channel, &TaskId(goal.clone())).await,
            Err(format!("goal #{goal} is already canceled"))
        );

        let page = host.channel_log("work").await.expect("the log");
        let line = page
            .entries
            .iter()
            .find_map(|entry| match entry {
                ChannelEntry::Goal(line) if line.id.0 == goal => Some(line.clone()),
                _ => None,
            })
            .expect("the goal's line");
        assert_eq!(line.state, at_proto::TaskState::Canceled);
        assert_eq!(line.closed, Some(at_proto::GoalCloser::You));
        assert_eq!(line.tasks, 2);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_started_agent_is_bound_to_a_profile_and_its_workspaces_channel() {
        use crate::runtime::{RuntimeWorktree, RuntimeWorkspace};

        let fleet = fleet_with(
            vec![RuntimeWorkspace {
                id: "w1".into(),
                label: "redil".into(),
                worktree: Some(RuntimeWorktree {
                    repo_key: "/home/u/src/redil/.git".into(),
                    checkout_path: "/home/u/src/redil".into(),
                    linked: false,
                }),
            }],
            vec![fake_pane("w1:p1", "w1", Some("/home/u/src/redil"))],
            Vec::new(),
        );
        let runtime = Arc::new(FakeRuntime::new(fleet));
        let host = Host::new(
            runtime.clone(),
            "at-hh".into(),
            "devbox".into(),
            Uploads::new(std::env::temp_dir().join("at-hh-test-uploads")),
            Arc::default(),
            Some(client::Client::for_test("http://127.0.0.1:4100/api/board", "local:user:ada")),
        );
        host.refresh().await.expect("the workspace is in the fleet");
        assert_eq!(host.channel_of(&WorkspaceId("w1".into())).await.as_deref(), Some("redil"));

        let name = host
            .start_when_shell_ready(&at_proto::Launcher { kind: "codex".into(), args: vec!["--tui".to_owned()] }, "w1:p1", Vec::new(), Some("redil"), None, &[])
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
                channel: "redil".into(),
            }),
            "{calls:?}"
        );
    }

    #[tokio::test]
    async fn driver_panes_are_not_screen_read() {
        let driven = |id: &str| {
            let mut pane = fake_pane(id, "w1", Some("/src/a"));
            pane.labels.insert(crate::board::DRIVER_LABEL.into(), format!("/run/redil/{id}.sock"));
            pane
        };
        let agent = |pane: &str, status: Status| RuntimeAgent { status, ..runtime_agent(pane, "hermes", None) };
        let fleet = fleet_with(
            vec![fake_workspace("w1", "a", None)],
            vec![driven("w1:p1"), driven("w1:p2"), fake_pane("w1:p3", "w1", Some("/src/a"))],
            vec![agent("w1:p1", Status::Working), agent("w1:p2", Status::Blocked), agent("w1:p3", Status::Blocked)],
        );
        let runtime = Arc::new(FakeRuntime::new(fleet));
        let host = host_with_runtime(runtime.clone());
        host.refresh().await.expect("the fleet");
        host.state.write().await.fleet.workspaces[0].channel = Some(at_proto::ChannelSummary {
            id: ChannelId("redil".into()),
            on_hold: 0,
            in_play: 0,
            goals: Vec::new(),
        });
        host.current_questions().await;
        host.scan_failures().await;
        host.read_subagents().await.expect("subagents");
        for pane in ["w1:p1", "w1:p2", "w1:p3"] {
            host.read_zen(&PaneId(pane.into())).await;
        }
        let read: Vec<String> = runtime
            .calls()
            .into_iter()
            .filter_map(|call| match call {
                Call::Screen(pane) => Some(pane),
                _ => None,
            })
            .collect();
        assert!(read.iter().all(|pane| pane == "w1:p3"), "a driver prints a transcript, not a TUI: {read:?}");
        assert!(read.iter().any(|pane| pane == "w1:p3"), "the Hermes TUI beside them is still read: {read:?}");
    }

    fn driver_fleet() -> RuntimeFleet {
        let driven = |id: &str| {
            let mut pane = fake_pane(id, "w1", Some("/src/a"));
            pane.labels.insert(crate::board::DRIVER_LABEL.into(), format!("/run/redil/{id}.sock"));
            pane
        };
        let agent = |pane: &str, status: Status| RuntimeAgent { status, ..runtime_agent(pane, "hermes", None) };
        fleet_with(
            vec![fake_workspace("w1", "a", None)],
            vec![driven("w1:p1"), driven("w1:p2")],
            vec![agent("w1:p1", Status::Idle), agent("w1:p2", Status::Blocked)],
        )
    }

    #[tokio::test]
    async fn a_driver_pane_takes_no_typed_message_or_answer() {
        let runtime = Arc::new(FakeRuntime::new(driver_fleet()));
        let host = host_with_runtime(runtime.clone());
        host.refresh().await.expect("the fleet");
        host.state.write().await.fleet.workspaces[0].channel = Some(at_proto::ChannelSummary {
            id: ChannelId("redil".into()),
            on_hold: 0,
            in_play: 0,
            goals: Vec::new(),
        });
        assert!(host.send(&PaneId("w1:p1".into()), "hi", &[], &[]).await.is_err(), "its tasks come over its socket");
        assert!(host.ring("w1:p1", "board: task #1 is ready").await.is_err());
        assert!(host.answer(&PaneId("w1:p2".into()), 1, &Answer::Pick(0)).await.is_err(), "its questions are answered over its socket");
        let typed: Vec<Call> = runtime
            .calls()
            .into_iter()
            .filter(|call| matches!(call, Call::TypeRaw { .. } | Call::TypeInput { .. } | Call::Press { .. } | Call::Prompt { .. } | Call::Screen(_)))
            .collect();
        assert!(typed.is_empty(), "nothing reached a driver through an adapter: {typed:?}");
    }

    #[tokio::test]
    async fn the_waiting_fallback_never_ticks_for_a_working_driver() {
        let mut fleet = driver_fleet();
        fleet.agents.retain(|agent| agent.pane_id == "w1:p1");
        fleet.agents[0].status = Status::Working;
        let runtime = Arc::new(FakeRuntime::new(fleet));
        let host = host_with_runtime(runtime.clone());
        host.refresh().await.expect("the fleet");
        host.state.write().await.fleet.workspaces[0].channel = Some(at_proto::ChannelSummary {
            id: ChannelId("redil".into()),
            on_hold: 0,
            in_play: 0,
            goals: Vec::new(),
        });
        tokio::time::sleep(crate::waiting::POLL_INTERVAL).await;
        assert!(!host.waiting_in_use().await, "a driver's questions come over its socket, so nothing is due");
        host.refresh().await.expect("the fleet");
        host.state.write().await.fleet.workspaces[0].channel = Some(at_proto::ChannelSummary {
            id: ChannelId("redil".into()),
            on_hold: 0,
            in_play: 0,
            goals: Vec::new(),
        });
        assert!(lock(&host.waiting).overrides().is_empty());
        assert!(!runtime.calls().iter().any(|call| matches!(call, Call::Screen(_))), "{:?}", runtime.calls());
    }

    #[tokio::test]
    async fn a_host_with_no_board_starts_an_agent_unbound() {
        let fleet = fleet_with(
            vec![fake_workspace("w1", "redil", Some(("/home/u/src/redil", false)))],
            vec![fake_pane("w1:p1", "w1", Some("/home/u/src/redil"))],
            Vec::new(),
        );
        let runtime = Arc::new(FakeRuntime::new(fleet));
        let host = host_with_runtime(runtime.clone());
        host.refresh().await.expect("the workspace is in the fleet");
        assert_eq!(host.channel_of(&WorkspaceId("w1".into())).await, None);
        host.start_when_shell_ready(&at_proto::Launcher { kind: "codex".into(), args: Vec::new() }, "w1:p1", Vec::new(), None, None, &[]).await.expect("codex starts");
        let calls = runtime.calls();
        assert!(
            calls.iter().any(|call| matches!(call, Call::StartAgent { binding: None, .. })),
            "no board, no binding: {calls:?}"
        );
    }

    #[tokio::test]
    async fn a_worker_starts_in_its_tree_under_its_lead_in_the_leads_channel() {
        let (host, runtime) = host_that_starts_into_w1(true).await;
        let tree = worktree::Made {
            profile: "codex-2".into(),
            branch: "board/codex-2".into(),
            path: "/home/u/src/redil-codex-2".into(),
        };
        let pane = host
            .start_worker("w1:p1", &crate::agents::Role { harness: "codex".into(), model: None, effort: None }, "redil", &tree, None)
            .await
            .expect("the worker starts");
        assert_eq!(pane, PaneId("w1:p2".into()));
        let fleet = runtime.snapshot().await.expect("the fleet");
        let carried = channels::starts_of(&fleet);
        assert_eq!(
            carried.iter().map(|start| (&start.channel[..], &start.lead.0[..], &start.worker.0[..])).collect::<Vec<_>>(),
            vec![("redil", "w1:p1", "w1:p2")],
            "the terminal itself says when the host started it, so a restarted host still draws the line"
        );

        let calls = runtime.calls();
        assert!(
            calls.iter().any(|call| matches!(
                call,
                Call::CreateTab { workspace, cwd, parent, .. }
                    if workspace == "w1"
                        && cwd.as_deref() == Some("/home/u/src/redil-codex-2")
                        && parent.as_deref() == Some("w1:p1")
            )),
            "the worker joins its lead's workspace, in its own tree, under the lead: {calls:?}"
        );
        assert!(
            calls.iter().any(|call| matches!(
                call,
                Call::StartAgent { name, kind, pane, binding: Some(binding), .. }
                    if name == "codex-2"
                        && kind == "codex"
                        && pane == "w1:p2"
                        && binding.profile == "codex-2"
                        && binding.channel == "redil"
            )),
            "the profile is the branch's, and the channel is the lead's: {calls:?}"
        );
    }

    fn branch_terms() -> at_proto::GoalTerms {
        at_proto::GoalTerms {
            done: at_proto::DoneMeans::Pr,
            access: at_proto::Access::Branch,
            back: None,
            ask: at_proto::AskWhen::AtBack,
        }
    }

    fn codex_tree() -> worktree::Made {
        worktree::Made {
            profile: "codex-2".into(),
            branch: "board/codex-2".into(),
            path: "/home/u/src/redil-codex-2".into(),
        }
    }

    type Started = (Vec<String>, Vec<(String, String)>);

    fn started_with(runtime: &FakeRuntime) -> Option<Started> {
        runtime.calls().into_iter().find_map(|call| match call {
            Call::StartAgent { args, env, .. } => Some((args, env)),
            _ => None,
        })
    }

    #[tokio::test]
    async fn a_worker_of_a_goal_with_terms_starts_under_the_goals_access() {
        let dir = std::env::temp_dir().join(format!("at-hh-governed-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let (host, runtime) = host_that_starts_into_w1(true).await;
        let roots = crate::launch::Roots { program: "/opt/redil/redil".into(), state: dir.join("state"), user_home: dir.join("home"), hermes_base: dir.join("hermes") };
        let host = host.with_launch_roots(Some(roots));
        let terms = branch_terms();
        let codex = crate::agents::Role { harness: "codex".into(), model: None, effort: None };
        host.start_worker("w1:p1", &codex, "redil", &codex_tree(), Some(WorkerOf { goal: "40", task: "42", terms: Some(&terms) })).await.expect("the worker starts");
        let (args, env) = started_with(&runtime).expect("an agent started");
        assert_eq!(args, ["--approve-for-me", "-c", "features.hooks=true", "-c", "check_for_update_on_startup=false"]);
        let get = |name: &str| env.iter().find(|(key, _)| key == name).map(|(_, value)| value.as_str());
        assert_eq!(get("AT_GUARD_GOAL"), Some("40"));
        assert_eq!(get("AT_GUARD_TASK"), Some("42"));
        assert_eq!(get("AT_GUARD_ACCESS"), Some("branch"));
        assert_eq!(get("AT_GUARD_DONE"), Some("pr"));
        assert_eq!(get("AT_GUARD_BRANCH"), Some("board/codex-2"));
        assert_eq!(get("AT_GUARD_WORKTREE"), Some("/home/u/src/redil-codex-2"));
        assert!(get("CODEX_HOME").is_some_and(|home| home.ends_with("/state/launch/branch/codex/codex")), "{env:?}");
        assert!(dir.join("state/launch/branch/codex/codex/hooks.json").is_file(), "the hook is there before the line is typed");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_worker_is_labelled_with_the_task_it_was_started_for() {
        let (host, runtime) = host_that_starts_into_w1(true).await;
        let codex = crate::agents::Role { harness: "codex".into(), model: None, effort: None };
        host.start_worker("w1:p1", &codex, "redil", &codex_tree(), Some(WorkerOf { goal: "40", task: "42", terms: None })).await.expect("the worker starts");
        let labelled = runtime.calls().into_iter().find_map(|call| match call {
            Call::Label { labels, .. } if labels.contains_key(crate::board::STARTED_LABEL) => Some(labels),
            _ => None,
        });
        assert_eq!(labelled.and_then(|labels| labels.get(crate::board::TASK_LABEL).cloned()).as_deref(), Some("42"));
    }

    #[tokio::test]
    async fn a_worker_without_terms_starts_exactly_as_before() {
        let (host, runtime) = host_that_starts_into_w1(true).await;
        let codex = crate::agents::Role { harness: "codex".into(), model: None, effort: None };
        host.start_worker("w1:p1", &codex, "redil", &codex_tree(), Some(WorkerOf { goal: "40", task: "42", terms: None })).await.expect("the worker starts");
        let (args, env) = started_with(&runtime).expect("an agent started");
        assert_eq!(args, ["--approve-for-me"]);
        assert!(env.is_empty(), "{env:?}");
    }

    #[tokio::test]
    async fn a_host_that_cannot_keep_a_presets_files_starts_no_agent_under_terms() {
        let (host, runtime) = host_that_starts_into_w1(true).await;
        let terms = branch_terms();
        let error = host
            .start_worker("w1:p1", &crate::agents::Role { harness: "codex".into(), model: None, effort: None }, "redil", &codex_tree(), Some(WorkerOf { goal: "40", task: "42", terms: Some(&terms) }))
            .await
            .expect_err("no unguarded agent");
        assert!(error.to_string().contains("no folder to keep an access preset's files in"), "{error}");
        assert!(started_with(&runtime).is_none() && !runtime.calls().iter().any(|call| matches!(call, Call::CreateTab { .. })), "{:?}", runtime.calls());
    }

    #[tokio::test]
    async fn a_worker_that_took_a_turn_since_the_pass_read_it_is_not_retired() {
        let (host, runtime) = host_that_starts_into_w1(true).await;
        let tree = worktree::Made {
            profile: "codex-2".into(),
            branch: "board/codex-2".into(),
            path: "/home/u/src/redil-codex-2".into(),
        };
        let codex = crate::agents::Role { harness: "codex".into(), model: None, effort: None };
        host.start_worker("w1:p1", &codex, "redil", &tree, None).await.expect("the worker starts");
        let mut turned = runtime_agent("w1:p2", "codex", Some("codex-2"));
        turned.status = Status::Working;
        turned.episode = Episode(2);
        runtime.set_agent(turned);
        assert!(!host.retire_worker("w1:p2", "w1:p1", 1).await.expect("the host answers"), "a turn started between the read and the close");
        assert!(!runtime.calls().iter().any(|call| matches!(call, Call::ClosePane(_))), "{:?}", runtime.calls());
    }

    const TEAM_TASKS: &str = r#"{"tasks":[
        {"message":{"id":"23","channel":"redil","text":"remind","labels":{"goal":"23"},"task":{"state":"claimed","claim":{"actor":"local:user:ada+hermes-7","until":"2026-12-02T11:00:00.000Z"}}},"replies":0},
        {"message":{"id":"25","channel":"redil","text":"column","labels":{"goal":"23"},"task":{"state":"claimed","claim":{"actor":"local:user:ada+codex-2","until":"2026-12-02T11:00:00.000Z"}}},"replies":0}
    ],"cursor":"9"}"#;

    /// Goal #23: `hermes-7` leads it in `w1:p1` and `codex-2` in `w1:p2` holds
    /// its task #25.
    async fn goal_team(url: &str) -> (Arc<Host>, Arc<FakeRuntime>) {
        let member = |pane: &str, profile: &str, parent: Option<&str>| {
            let mut made = fake_pane(pane, "w1", Some("/home/u/src/redil"));
            made.parent = parent.map(str::to_owned);
            made.labels = channels::labels(profile, "redil");
            made.labels.insert(goals::GOAL_LABEL.to_owned(), "23".to_owned());
            made
        };
        let fleet = channel_fleet(
            vec![member("w1:p1", "hermes-7", None), member("w1:p2", "codex-2", Some("w1:p1"))],
            vec![runtime_agent("w1:p1", "hermes", Some("hermes-7")), runtime_agent("w1:p2", "codex", Some("codex-2"))],
        );
        let (host, runtime) = host_over(url, fleet).await;
        let tasks = serde_json::from_str::<serde_json::Value>(TEAM_TASKS).expect("tasks");
        host.directory.put("redil", serde_json::from_value(tasks["tasks"].clone()).expect("task threads"));
        (host, runtime)
    }

    #[tokio::test]
    async fn a_message_from_the_app_to_a_worker_goes_through_and_is_recorded_for_its_lead() {
        let (url, _) = board_pages(vec![
            Page::ok("GET", "/api/board/messages", r#"{"messages":[],"cursor":"9"}"#),
            Page::ok("GET", "/api/board/tasks", TEAM_TASKS),
        ])
        .await;
        let (host, runtime) = goal_team(&url).await;
        let mut first = phone(host.clone()).await;
        let say = |pane: &str, text: &str| ClientMsg::Send { pane: PaneId(pane.into()), text: text.into(), media: Vec::new(), files: Vec::new(), request: None };

        first.say(&say("w1:p2", "use sqlite")).await;
        let heard = first.until(|message| matches!(message, ServerMsg::LeadNotice(_))).await;
        let ServerMsg::LeadNotice(notice) = heard else { panic!("expected a notice, got {heard:?}") };
        assert_eq!(prompts_to(&runtime, "w1:p2"), ["use sqlite"], "the worker has it at once, unchanged");
        assert!(prompts_to(&runtime, "w1:p1").is_empty(), "the doorbell tells the lead, not the send");
        assert_eq!(
            (notice.pane.0.as_str(), notice.text.as_str(), notice.goal.0.as_str(), notice.task.0.as_str(), notice.state.clone()),
            ("w1:p2", "use sqlite", "23", "25", NoticeState::Telling),
        );
        assert_eq!(notice.lead, Some(PaneId("w1:p1".into())));
        assert_eq!(notice.lead_name.as_deref(), Some("hermes 01"));

        let log = host.channel_log("redil").await.expect("the log");
        let lines: Vec<&HostDid> = log.entries.iter().filter_map(|entry| match entry {
            ChannelEntry::Host { did: did @ HostDid::Wrote { .. }, .. } => Some(did),
            _ => None,
        }).collect();
        assert_eq!(lines, [&HostDid::Wrote { goal: TaskId("23".into()), task: TaskId("25".into()), worker: PaneId("w1:p2".into()), name: "codex 01".into(), words: "use sqlite".into() }]);

        host.notice_failed(&notice.id, "its lead has gone");
        let mut late = phone(host.clone()).await;
        let replayed = late.until(|message| matches!(message, ServerMsg::LeadNotice(_))).await;
        assert!(matches!(&replayed, ServerMsg::LeadNotice(again) if again.id == notice.id && matches!(again.state, NoticeState::Failed { .. })), "{replayed:?}");

        late.say(&ClientMsg::TellLead { notice: notice.id.clone() }).await;
        late.until(|message| matches!(message, ServerMsg::LeadNotice(again) if again.state == NoticeState::Telling)).await;
        assert_eq!(prompts_to(&runtime, "w1:p2"), ["use sqlite"], "a retry sends the worker nothing");
        assert_eq!(host.notices.of("redil").len(), 1, "and records no second line");
        late.say(&ClientMsg::TellLead { notice: "nope".into() }).await;
        late.until(|message| matches!(message, ServerMsg::Refused { .. })).await;
    }

    #[tokio::test]
    async fn a_message_to_a_goals_lead_and_a_line_the_host_types_tell_nobody() {
        let (host, runtime) = goal_team("http://127.0.0.1:9/api/board").await;
        host.send_from_app(&PaneId("w1:p1".into()), "how is it going", &[], &[]).await.expect("sent");
        host.ring("w1:p2", "board: task #25 is ready").await.expect("rung");
        assert_eq!(prompts_to(&runtime, "w1:p2").len(), 1);
        assert!(host.notices.of("redil").is_empty());
        host.refresh().await.expect("the fleet");
        host.state.write().await.fleet.workspaces[0].channel = Some(at_proto::ChannelSummary {
            id: ChannelId("redil".into()),
            on_hold: 0,
            in_play: 0,
            goals: Vec::new(),
        });
        let state = host.state.read().await;
        let tells = |pane: &str| {
            let found = state.fleet.workspaces.iter().flat_map(|workspace| &workspace.panes).find(|candidate| candidate.id.0 == pane);
            found.and_then(|found| found.member.as_ref()).map(|member| (member.goal.clone(), member.tells.clone()))
        };
        assert_eq!(tells("w1:p2"), Some((Some(TaskId("23".into())), Some(PaneId("w1:p1".into())))));
        assert_eq!(tells("w1:p1"), Some((Some(TaskId("23".into())), None)), "a lead is on its goal and nobody is told for it");
    }

    #[tokio::test]
    async fn an_ended_workers_record_outlives_its_goals_lead_and_a_restart() {
        let dir = std::env::temp_dir().join(format!("at-hh-ended-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let path = dir.join("board-ended.jsonl");
        let (host, runtime) = host_that_starts_into_w1(true).await;
        let host = host.with_ended(Arc::new(crate::board::ended::Ended::open(path.clone())));
        let tree = worktree::Made {
            profile: "codex-2".into(),
            branch: "board/codex-2".into(),
            path: "/home/u/src/redil-codex-2".into(),
        };
        let codex = crate::agents::Role { harness: "codex".into(), model: None, effort: None };
        host.start_worker("w1:p1", &codex, "redil", &tree, Some(WorkerOf { goal: "40", task: "42", terms: None })).await.expect("the worker starts");
        let started = channels::starts_of(&runtime.snapshot().await.expect("the fleet"));

        assert!(host.retire_worker("w1:p2", "w1:p1", 1).await.expect("the worker ends"));
        // The goal ends, and its lead with it.
        runtime.close_pane("w1:p1").await.expect("the lead ends");

        let calls = runtime.calls();
        assert!(
            !calls.iter().any(|call| matches!(call, Call::Label { labels, .. } if labels.keys().any(|key| key.starts_with("ended.")))),
            "the record is no longer kept on the lead's terminal: {calls:?}"
        );
        let restarted = crate::board::ended::Ended::open(path);
        let ends = restarted.all();
        assert_eq!(ends.len(), 1, "{ends:?}");
        assert_eq!(
            (&ends[0].channel[..], &ends[0].lead.0[..], &ends[0].worker.0[..], &ends[0].name[..]),
            ("redil", "w1:p1", "w1:p2", "codex 01")
        );
        assert_eq!(ends[0].started, started.first().map(|start| start.at), "the start outlives the worker's own label");
        assert_eq!(channels::starts_of_ends(&ends).len(), 1, "and draws the started line after a restart");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_configured_worker_starts_on_its_model_and_an_unconfigured_one_as_before() {
        let tree = |profile: &str| worktree::Made {
            profile: profile.into(),
            branch: format!("board/{profile}"),
            path: format!("/home/u/src/redil-{profile}"),
        };
        let args_of = |runtime: &FakeRuntime| {
            runtime
                .calls()
                .into_iter()
                .find_map(|call| match call {
                    Call::StartAgent { args, .. } => Some(args),
                    _ => None,
                })
                .expect("an agent started")
        };
        let model = at_harness::models::Model { provider: Some("anthropic".into()), id: "claude-sonnet-5-5".into() };

        let (host, runtime) = host_that_starts_into_w1(true).await;
        let hermes = crate::agents::Role { harness: "hermes".into(), model: Some(model), effort: Some("high".into()) };
        host.start_worker("w1:p1", &hermes, "redil", &tree("hermes-2"), None).await.expect("the worker starts");
        assert_eq!(args_of(&runtime), ["--tui", "--provider", "anthropic", "-m", "claude-sonnet-5-5"], "the TUI refuses --reasoning");

        let (host, runtime) = host_that_starts_into_w1(true).await;
        let bare = crate::agents::Role { harness: "hermes".into(), model: None, effort: None };
        host.start_worker("w1:p1", &bare, "redil", &tree("hermes-2"), None).await.expect("the worker starts");
        assert_eq!(args_of(&runtime), ["--tui"], "no config, the argv it always had");
    }

    #[tokio::test]
    async fn start_lead_uses_the_channels_configured_lead_or_default() {
        let started_of = |runtime: &FakeRuntime| {
            runtime
                .calls()
                .into_iter()
                .find_map(|call| match call {
                    Call::StartAgent { kind, args, .. } => Some((kind, args)),
                    _ => None,
                })
                .expect("an agent started")
        };

        // Channel override wins over agents config and default (`fake_workspace`
        // gives `w1` repo_key `"repo"`, so its channel is `"repo"`).
        let (host, runtime) = host_that_starts_into_w1(true).await;
        let store = Arc::new(crate::channel_settings::Store::in_memory());
        let role = crate::agents::Role {
            harness: "codex".into(),
            model: Some(at_harness::models::Model { provider: None, id: "gpt-6.2-sol".into() }),
            effort: Some("high".into()),
        };
        store.set("repo", at_proto::AgentRole::Lead, Some(role)).expect("set lead");
        let host = host.with_channel_settings(store);
        let pane = host.start_lead(&WorkspaceId("w1".into())).await.expect("lead starts");
        assert_eq!(pane, PaneId("w1:p2".into()));
        let (kind, args) = started_of(&runtime);
        assert_eq!(kind, "codex");
        assert_eq!(args, ["--approve-for-me", "--model", "gpt-6.2-sol", "-c", "model_reasoning_effort=\"high\""]);

        // Without channel override, falls back to default (hermes).
        let (host, runtime) = host_that_starts_into_w1(true).await;
        let pane = host.start_lead(&WorkspaceId("w1".into())).await.expect("default lead starts");
        assert_eq!(pane, PaneId("w1:p2".into()));
        let (kind, args) = started_of(&runtime);
        assert_eq!(kind, "hermes");
        assert_eq!(args, ["--tui"]);

        // Unknown workspace is refused.
        let err = host.start_lead(&WorkspaceId("w999".into())).await.expect_err("unknown workspace fails");
        assert!(err.contains("w999"), "{err}");
    }

    /// A host ready to start an agent into `w1` (the redil checkout),
    /// with a board when `board`, and a runtime that opens the tab `w1:t2` and
    /// puts the pane `w1:p2` in it.
    async fn host_that_starts_into_w1(board: bool) -> (Host, Arc<FakeRuntime>) {
        let fleet = fleet_with(
            vec![fake_workspace("w1", "redil", Some(("/home/u/src/redil", false)))],
            vec![fake_pane("w1:p1", "w1", Some("/home/u/src/redil"))],
            Vec::new(),
        );
        let runtime = Arc::new(FakeRuntime::new(fleet).with_tab("w1:t2", "w1:p2"));
        let host = Host::new(
            runtime.clone(),
            "at-hh".into(),
            "devbox".into(),
            Uploads::new(std::env::temp_dir().join("at-hh-test-uploads")),
            Arc::default(),
            board.then(|| client::Client::for_test("http://127.0.0.1:4100/api/board", "local:user:ada")),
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
            vec!["You are board profile hermes. Work in /home/u/src/redil. Pass --url http://127.0.0.1:4100/api/board --as hermes to every vb command.".to_owned()],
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

        let mut pane = fake_pane("t1", "w1", Some("/home/u/src/redil"));
        pane.labels.insert(crate::board::PROFILE_LABEL.into(), "codex".into());
        pane.labels.insert(crate::board::CHANNEL_LABEL.into(), "redil".into());
        let fleet = fleet_with(
            vec![RuntimeWorkspace {
                id: "w1".into(),
                label: "redil".into(),
                worktree: Some(RuntimeWorktree {
                    repo_key: "/home/u/src/redil/.git".into(),
                    checkout_path: "/home/u/src/redil".into(),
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
            channel: "redil".into(),
            assigned: None,
            wanted: None,
            goal: None,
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
    fn a_connection_watches_sixty_four_channels_and_no_more() {
        let mut watched = Vec::new();
        for index in 0..MAX_WATCHED {
            watch_channel(&mut watched, &ChannelId(format!("c{index}"))).expect("under the cap");
        }
        watch_channel(&mut watched, &ChannelId("c0".into())).expect("a repeat is a resync, not a new entry");
        assert_eq!(watched.len(), MAX_WATCHED);
        let refused = watch_channel(&mut watched, &ChannelId("c999".into())).expect_err("over the cap");
        assert!(refused.contains("64 channels"), "{refused}");
        watched.retain(|channel| channel != &ChannelId("c0".into()));
        watch_channel(&mut watched, &ChannelId("c999".into())).expect("a freed slot takes a new channel");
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
        assert_eq!(argv[5..], ["--runtime", "tui"], "core is the default, so a TUI host's mirror says so");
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
                channel: None,
                id: WorkspaceId("w1".into()),
                label: "at".into(),
                repo: None,
                linked_worktree: false,
                path: None,
                panes: vec![Pane {
                    member: None,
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

    #[test]
    fn resolve_osewa_bin_prefers_explicit_then_local_bin_then_path() {
        let dir = std::env::temp_dir().join(format!("redil-osewa-bin-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(resolve_osewa_bin(Some(std::path::Path::new("/custom/osewa")), Some(&dir)), PathBuf::from("/custom/osewa"));
        assert_eq!(resolve_osewa_bin(None, Some(&dir)), PathBuf::from("osewa"));
        assert_eq!(resolve_osewa_bin(None, None), PathBuf::from("osewa"));

        let local = dir.join(".local/bin");
        std::fs::create_dir_all(&local).expect("create .local/bin");
        let bin = local.join("osewa");
        std::fs::write(&bin, b"").expect("write stub");
        assert_eq!(resolve_osewa_bin(None, Some(&dir)), bin);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
