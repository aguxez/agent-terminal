//! The host's connections to its headless worker drivers: it starts them,
//! sends them board tasks, and is the one writer of their tasks' state.

pub mod conn;
pub mod registry;
pub mod think;

use std::collections::{BTreeSet, HashMap};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use anyhow::{anyhow, bail, Result};
use at_a2a::{FromDriver, Message, Part, Role, StopReason, TaskId, TaskState, TaskView, ToDriver};
use tokio::sync::watch;
use tokio::task::AbortHandle;
use tokio::time::{timeout_at, Instant};

use crate::a2a_events::{self, Event, Sink};
use crate::agent::client::{DriverReader, DriverWriter};
use crate::agent::socket::SocketStamp;
use crate::board::as_profile::{result_line, Vb};
use crate::board::client::Client;
use crate::board::doorbell::Terminal;
use crate::board::{goals, workers, worktree};
use crate::runtime::core::hc;
use crate::serve::Host;

pub use conn::{connect_ready, connect_ready_once, socket_for, Ready, READY_WITHIN};
use registry::{Action, Owed, Registry, Worker};

/// How long a glue pass waits on a driver it finds already running.
const ADOPT_WITHIN: Duration = Duration::from_secs(2);

/// How often a waiter on a task this host has not sent reads the board.
const BOARD_POLL: Duration = Duration::from_secs(2);

/// The waits between tries of a board write that tells a task's end: about
/// three minutes in all, inside a claim's lease, so the task is not sent out
/// again while the board is briefly away.
const SETTLE_BACKOFF: [Duration; 8] = [
    Duration::from_secs(1),
    Duration::from_secs(2),
    Duration::from_secs(4),
    Duration::from_secs(8),
    Duration::from_secs(16),
    Duration::from_secs(30),
    Duration::from_secs(60),
    Duration::from_secs(60),
];

/// The longest a wait waits, whatever it was asked for.
pub const LONGEST_WAIT: Duration = Duration::from_secs(24 * 60 * 60);

/// What `access` asks of a headless `kind` beyond its preset's environment:
/// Hermes takes `--yolo` for full access, Codex takes `-c features.hooks=true`
/// before `app-server`, and Claude keeps its governed launcher's
/// `--permission-mode <mode> --settings <file>`. agy takes its terminal
/// preset's `--dangerously-skip-permissions` for full access and nothing for
/// the branch, where its driver answers: headless, `--mode auto` still asks
/// for everything and `--sandbox` made the tree read-only to `rm`.
pub fn headless_args(kind: &str, access: at_proto::Access, launcher_args: &[String]) -> Vec<String> {
    match (kind, access) {
        ("hermes", at_proto::Access::Full) => vec!["--yolo".to_owned()],
        ("codex", _) => vec!["-c".to_owned(), "features.hooks=true".to_owned()],
        ("claude", _) => launcher_args.to_vec(),
        ("agy", at_proto::Access::Full) => vec!["--dangerously-skip-permissions".to_owned()],
        _ => Vec::new(),
    }
}

/// What holds a headless `kind` to reading, beside `--read-only`; None for a
/// harness that cannot be held to it. Codex takes its read-only sandbox from
/// `--read-only`. Claude is given only its tools that read, and no MCP server.
/// agy asks before it writes or runs, and every ask is refused. Hermes runs
/// ordinary commands without asking, so it is never asked to think.
pub fn read_only_args(kind: &str) -> Option<Vec<String>> {
    match kind {
        "codex" | "agy" => Some(Vec::new()),
        "claude" => Some(["--tools=Read,Glob,Grep", "--strict-mcp-config"].map(str::to_owned).into()),
        _ => None,
    }
}

/// The arguments that start a headless `kind` at `effort`, beyond
/// [`headless_args`]. A governed Claude driver already keeps its launcher's
/// arguments, effort among them, and Hermes reads its effort from its own
/// `config.yaml` (`hermes acp` drops `--reasoning`), so neither takes more here.
pub fn driver_effort_args(kind: &str, effort: Option<&str>, governed: bool) -> Vec<String> {
    let Some(effort) = effort else { return Vec::new() };
    if kind == "hermes" || (kind == "claude" && governed) {
        return Vec::new();
    }
    crate::adapters::by_agent(kind).map(|adapter| adapter.effort_args(effort)).unwrap_or_default()
}

/// Where a driver's guard reads the task it is on: beside its socket.
pub fn task_file_for(socket: &std::path::Path) -> PathBuf {
    let mut path = socket.as_os_str().to_owned();
    path.push(".task");
    PathBuf::from(path)
}

pub(crate) const KNOWN_DRIVER_KINDS: [&str; 4] = ["hermes", "agy", "codex", "claude"];

/// Which worker harnesses run as headless `redil agent` drivers rather than
/// TUIs. Defaults to `hermes,codex`; `claude` and `agy` stay TUIs until
/// approvals reach the phone (phase 4) unless opted in with `--driver-kinds`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DriverKinds(BTreeSet<String>);

impl Default for DriverKinds {
    fn default() -> Self {
        Self(BTreeSet::from(["hermes".to_owned(), "codex".to_owned()]))
    }
}

impl DriverKinds {
    pub fn parse(list: &str) -> Result<Self> {
        let mut kinds = BTreeSet::new();
        for raw in list.split(',') {
            let kind = raw.trim();
            if kind.is_empty() {
                continue;
            }
            if !KNOWN_DRIVER_KINDS.contains(&kind) {
                bail!(
                    "unknown driver kind {kind:?} (expected one of: {})",
                    KNOWN_DRIVER_KINDS.join(", ")
                );
            }
            kinds.insert(kind.to_owned());
        }
        Ok(Self(kinds))
    }

    pub fn has(&self, kind: &str) -> bool {
        self.0.contains(kind)
    }
}

impl std::str::FromStr for DriverKinds {
    type Err = anyhow::Error;

    fn from_str(s: &str) -> Result<Self> {
        Self::parse(s)
    }
}

impl std::fmt::Display for DriverKinds {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let mut iter = self.0.iter();
        if let Some(first) = iter.next() {
            f.write_str(first)?;
            for kind in iter {
                f.write_str(",")?;
                f.write_str(kind)?;
            }
        }
        Ok(())
    }
}

/// The driver workers this host is connected to. Dropping it stops every
/// reader and closes every socket; the drivers keep running.
pub struct Drivers {
    shared: Arc<Shared>,
    readers: Mutex<Vec<AbortHandle>>,
    /// Profiles whose `start` is still waiting on their Ready: `adopt` would
    /// otherwise open a second connection to the same driver.
    starting: Mutex<BTreeSet<String>>,
    ready_within: Duration,
    /// The socket this host's leads reach it on.
    lead_socket: Option<PathBuf>,
}

type Writer = Arc<tokio::sync::Mutex<DriverWriter>>;

struct Shared {
    registry: Mutex<Registry>,
    /// Each worker's writer, with the connection it belongs to.
    writers: Mutex<HashMap<String, (u64, Writer)>>,
    /// Each worker's socket file as its current connection found it: the
    /// host removes it when the driver ends, since a killed driver cannot.
    sockets: Mutex<HashMap<String, (u64, SocketStamp)>>,
    /// Bumped on every `Woke`, so a waiter reads its task again.
    woke: watch::Sender<u64>,
    vb: Vb,
    client: Client,
    dir: PathBuf,
    exe: PathBuf,
    hermes_home: Option<hc::HermesHome>,
    sent: AtomicU64,
    conns: AtomicU64,
    settle_backoff: Vec<Duration>,
    /// The guard's log, where a governed worker's refusals are read back.
    guard_log: Option<PathBuf>,
    /// When each task was last sent, so a refusal before an approval does
    /// not hold the turn that ran after it.
    sent_at: Mutex<HashMap<TaskId, Sent>>,
    events: Sink,
}

#[derive(Debug, Clone, Copy)]
struct Sent {
    /// Unix seconds, as the guard's log counts.
    at: u64,
    since: Instant,
}

impl Drop for Drivers {
    fn drop(&mut self) {
        lock(&self.readers).iter().for_each(AbortHandle::abort);
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

impl Shared {
    fn registry(&self) -> MutexGuard<'_, Registry> {
        lock(&self.registry)
    }

    fn writer(&self, profile: &str) -> Option<Writer> {
        lock(&self.writers).get(profile).map(|(_, writer)| writer.clone())
    }

    /// Drop `profile`'s writer when it is still the one of `conn`.
    fn forget_writer(&self, profile: &str, conn: u64) {
        let mut writers = lock(&self.writers);
        if writers.get(profile).is_some_and(|(current, _)| *current == conn) {
            writers.remove(profile);
        }
    }

    /// Remove `profile`'s socket file, when `conn` (any, for `None`) is the
    /// connection that found it and no driver bound the path since.
    fn remove_socket(&self, profile: &str, conn: Option<u64>) {
        let stamp = {
            let mut sockets = lock(&self.sockets);
            match sockets.get(profile) {
                Some((current, _)) if conn.is_none_or(|conn| conn == *current) => sockets.remove(profile).map(|(_, stamp)| stamp),
                _ => None,
            }
        };
        if let Some(stamp) = stamp {
            stamp.remove_if_unchanged();
        }
    }

    fn wake(&self) {
        self.woke.send_modify(|count| *count = count.wrapping_add(1));
    }

    async fn send(&self, profile: &str, msg: &ToDriver) -> Result<()> {
        let writer = self.writer(profile).ok_or_else(|| anyhow!("{profile} is not a driver this host is connected to"))?;
        let mut writer = writer.lock().await;
        writer.send(msg).await
    }
}

impl Drivers {
    /// `exe` is the `redil` a driver runs as; `dir` holds the drivers' sockets.
    pub fn new(vb: Vb, client: Client, dir: PathBuf, exe: PathBuf, hermes_home: Option<hc::HermesHome>) -> Self {
        let (woke, _) = watch::channel(0);
        Self {
            shared: Arc::new(Shared {
                registry: Mutex::new(Registry::default()),
                writers: Mutex::new(HashMap::new()),
                sockets: Mutex::new(HashMap::new()),
                woke,
                vb,
                client,
                dir,
                exe,
                hermes_home,
                sent: AtomicU64::new(0),
                conns: AtomicU64::new(0),
                settle_backoff: SETTLE_BACKOFF.to_vec(),
                guard_log: None,
                sent_at: Mutex::new(HashMap::new()),
                events: Sink::default(),
            }),
            readers: Mutex::new(Vec::new()),
            starting: Mutex::new(BTreeSet::new()),
            ready_within: READY_WITHIN,
            lead_socket: None,
        }
    }

    /// Leads reach this host on `socket`, which their introduction names.
    /// Read before any driver connects: `Shared` is not shared yet.
    pub fn with_guard_log(mut self, log: Option<PathBuf>) -> Self {
        if let Some(shared) = Arc::get_mut(&mut self.shared) {
            shared.guard_log = log;
        }
        self
    }

    /// Where what the drivers do is kept. Set, as the guard log is, before
    /// any driver connects.
    pub fn with_events(mut self, events: Sink) -> Self {
        if let Some(shared) = Arc::get_mut(&mut self.shared) {
            shared.events = events;
        }
        self
    }

    pub fn events(&self) -> &Sink {
        &self.shared.events
    }

    pub fn with_lead_socket(mut self, socket: PathBuf) -> Self {
        self.lead_socket = Some(socket);
        self
    }

    pub fn lead_socket(&self) -> Option<&std::path::Path> {
        self.lead_socket.as_deref()
    }

    /// The `redil a2a` this host's leads run: the binary drivers run as, on
    /// this host's lead socket.
    pub fn lead_cli(&self) -> crate::board::LeadCli {
        crate::board::LeadCli { exe: self.shared.exe.clone(), socket: self.lead_socket.clone() }
    }

    #[cfg(test)]
    pub(crate) fn with_ready_within(mut self, within: Duration) -> Self {
        self.ready_within = within;
        self
    }

    /// Called right after `new`, while nothing else holds the shared state.
    #[cfg(test)]
    pub(crate) fn with_settle_backoff(mut self, backoff: Vec<Duration>) -> Self {
        if let Some(shared) = Arc::get_mut(&mut self.shared) {
            shared.settle_backoff = backoff;
        }
        self
    }

    /// The registry as it stands, for the glue's choices.
    pub fn registry(&self) -> MutexGuard<'_, Registry> {
        self.shared.registry()
    }

    /// The CLI a lead's task is created through.
    pub fn vb(&self) -> &Vb {
        &self.shared.vb
    }

    pub fn client(&self) -> &Client {
        &self.shared.client
    }

    /// Open a driver for `start` under its lead, in `tree`, and connect to it,
    /// under a goal's access when `launch` is given: the driver's line carries
    /// the preset's environment, and its guard reads the task from the
    /// driver's task file, which the driver rewrites as each task arrives.
    /// Returns its pane. A driver that never says Ready is closed again.
    pub async fn start_governed(&self, host: &Host, start: &workers::Start, tree: &worktree::Made, launch: Option<hc::DriverLaunch>) -> Result<String> {
        let profile = tree.profile.as_str();
        lock(&self.starting).insert(profile.to_owned());
        let started = self.start_unguarded(host, start, tree, launch).await;
        lock(&self.starting).remove(profile);
        started
    }

    async fn start_unguarded(&self, host: &Host, start: &workers::Start, tree: &worktree::Made, launch: Option<hc::DriverLaunch>) -> Result<String> {
        let profile = tree.profile.as_str();
        let socket = socket_for(&self.shared.dir, profile);
        let adapter = crate::adapters::by_agent(&start.kind);
        let model = start.model.as_ref().map(|model| adapter.map_or_else(|| model.id.clone(), |adapter| adapter.driver_model(model)));
        let launch = launch.map(|mut launch| {
            launch.env.push((at_harness::guard::ENV_TASK_FILE.to_owned(), task_file_for(&socket).to_string_lossy().into_owned()));
            launch
        });
        let argv = hc::governed_driver_argv(&self.shared.exe, &start.kind, &socket, &tree.path, model.as_deref(), self.shared.hermes_home.as_ref(), launch.as_ref());
        let socket_label = socket.to_string_lossy().into_owned();
        let mut labels = vec![
            (hc::AGENT_LABEL, start.kind.as_str()),
            (hc::NAME_LABEL, profile),
            (crate::board::PROFILE_LABEL, profile),
            (crate::board::CHANNEL_LABEL, start.channel.as_str()),
            (crate::board::DRIVER_LABEL, socket_label.as_str()),
        ];
        if let Some(goal) = start.goal.as_deref() {
            labels.push((goals::GOAL_LABEL, goal));
        }
        let lead_cwd = lead_cwd(host, &start.lead).await;
        let never_came_up = |error: &anyhow::Error| {
            self.shared.events.record(Event::WorkerGone { worker: profile.to_owned(), why: format!("never came up: {error:#}") });
        };
        let (_tab, pane) = host
            .open_driver_worker(&start.lead, &start.channel, &tree.path, &argv, &labels)
            .await
            .map_err(|error| anyhow!(error))
            .inspect_err(never_came_up)?;
        let (ready, reader, writer) = match connect_ready(&socket, self.ready_within).await {
            Ok(connected) => connected,
            Err(error) => {
                never_came_up(&error);
                if let Err(close) = host.close_driver(&pane).await {
                    eprintln!("board: closing the driver {profile} that never came up failed: {close}");
                }
                return Err(error.context(format!("the driver for {profile} did not come up")));
            }
        };
        let worker = Worker {
            profile: profile.to_owned(),
            pane: pane.clone(),
            channel: start.channel.clone(),
            goal: start.goal.clone(),
            kind: start.kind.clone(),
            lead: start.lead.clone(),
            lead_cwd,
            busy: None,
            conn: 0,
            idle_since: 0,
        };
        // Said before its reader runs, so nothing it does is logged ahead of it.
        self.shared.events.record(Event::WorkerStarted {
            worker: profile.to_owned(),
            kind: start.kind.clone(),
            goal: start.goal.clone(),
            channel: start.channel.clone(),
        });
        self.connected(worker, &ready, reader, writer);
        Ok(pane)
    }

    /// Connect every driver terminal the registry does not know yet: a host
    /// that restarted finds the drivers that outlived it. Cheap when every
    /// driver is known.
    pub async fn adopt(&self, terminals: &[Terminal]) {
        for terminal in terminals.iter().filter(|terminal| terminal.driver) {
            if self.registry().knows(&terminal.profile) || lock(&self.starting).contains(&terminal.profile) {
                continue;
            }
            let Some(lead) = terminal.parent.clone() else { continue };
            let socket = socket_for(&self.shared.dir, &terminal.profile);
            // A driver removes its socket when it ends.
            if !socket.exists() {
                continue;
            }
            let (ready, reader, writer) = match connect_ready_once(&socket, ADOPT_WITHIN).await {
                Ok(connected) => connected,
                Err(error) => {
                    eprintln!("board: reconnecting to the driver {} failed: {error:#}", terminal.profile);
                    continue;
                }
            };
            let lead_cwd = terminals.iter().find(|candidate| candidate.pane == lead).and_then(|found| found.cwd.clone()).unwrap_or_default();
            let worker = Worker {
                profile: terminal.profile.clone(),
                pane: terminal.pane.clone(),
                channel: terminal.channel.clone(),
                goal: terminal.goal.clone(),
                kind: terminal.kind.clone().unwrap_or_default(),
                lead,
                lead_cwd,
                busy: None,
                conn: 0,
                idle_since: 0,
            };
            self.connected(worker, &ready, reader, writer);
        }
    }

    /// Register a worker that said Ready and read what it says from now on,
    /// as its current connection: a reader of an older one stops at its EOF
    /// without touching this one. A turn still running or asking keeps it
    /// busy. An open task whose turn already ended does not: the end it held
    /// for the host follows Ready.
    fn connected(&self, mut worker: Worker, ready: &Ready, reader: DriverReader, writer: DriverWriter) {
        let open = ready.open.as_ref().filter(|open| matches!(open.state, TaskState::Working | TaskState::InputRequired));
        worker.busy = open.map(|open| open.task.clone());
        let conn = self.shared.conns.fetch_add(1, Ordering::Relaxed) + 1;
        worker.conn = conn;
        let profile = worker.profile.clone();
        lock(&self.shared.writers).insert(profile.clone(), (conn, Arc::new(tokio::sync::Mutex::new(writer))));
        match SocketStamp::of(&socket_for(&self.shared.dir, &profile)) {
            Ok(stamp) => {
                lock(&self.shared.sockets).insert(profile.clone(), (conn, stamp));
            }
            Err(error) => eprintln!("board: the driver {profile}'s socket will outlive it: {error:#}"),
        }
        match open {
            Some(open) => self.registry().add_open(worker, open.state),
            None => self.registry().add(worker),
        }
        let handle = tokio::spawn(read(self.shared.clone(), profile, conn, reader)).abort_handle();
        let mut readers = lock(&self.readers);
        readers.retain(|reader| !reader.is_finished());
        readers.push(handle);
    }

    /// Claim `task` as `profile`, then send it the text. `false` when the
    /// board refuses the claim. The worker is held from the first step, so
    /// two passes cannot both pick it.
    pub async fn dispatch(&self, profile: &str, task: &TaskId, text: &str) -> Result<bool> {
        if self.shared.writer(profile).is_none() {
            bail!("{profile} is not a driver this host is connected to");
        }
        if !self.registry().reserve(profile, task) {
            bail!("{profile} is busy");
        }
        match self.shared.vb.claim(profile, task).await {
            Ok(true) => {}
            claimed => {
                self.registry().unreserve(profile, task);
                return claimed;
            }
        }
        // Marked before the send: the driver's first line can beat the send's return.
        let kind = {
            let mut registry = self.registry();
            registry.sent(profile, task);
            registry.worker(profile).map(|worker| worker.kind.clone()).unwrap_or_default()
        };
        let sent_at = Sent { at: crate::board::glue::unix_now().max(0) as u64, since: Instant::now() };
        lock(&self.shared.sent_at).insert(task.clone(), sent_at);
        self.shared.events.record(Event::Dispatched { worker: profile.to_owned(), kind, task: task.clone() });
        self.shared.wake();
        let sent = self.shared.sent.fetch_add(1, Ordering::Relaxed) + 1;
        let message = Message {
            message_id: format!("{}-h{sent}", task.0),
            task: task.clone(),
            role: Role::User,
            parts: vec![Part::Text { text: text.to_owned() }],
        };
        if let Err(error) = self.shared.send(profile, &ToDriver::Send { task: task.clone(), message }).await {
            let refused = FromDriver::Refused { task: task.clone(), reason: format!("{error:#}") };
            let actions = self.registry().on_driver(profile, refused);
            run(&self.shared, profile, actions).await;
            return Err(error.context(format!("sending task {} to {profile}", task.0)));
        }
        Ok(true)
    }

    /// The principal cancels `task`: its worker stops the turn, and the board
    /// reads canceled, so nothing sends it again.
    /// The registry decides first: a task that already ended stays as it
    /// ended, and its turn end, arriving later, settles nothing. A cancel the
    /// board missed is owed: cancelling again tells the board again.
    pub async fn cancel(&self, from: &str, task: &TaskId) -> Result<TaskView> {
        let (view, stop_turn) = {
            let mut registry = self.registry();
            match registry.view(task) {
                Some(view) if registry::ended(view.state) => {
                    if !(view.state == TaskState::Canceled && registry.owes(task)) {
                        return Ok(view);
                    }
                    (Some(view), false)
                }
                Some(_) => {
                    registry.cancelled(task, from);
                    (registry.view(task), true)
                }
                None => (None, false),
            }
        };
        match view {
            Some(view) => {
                if let Some(worker) = view.worker.as_deref().filter(|_| stop_turn) {
                    self.shared.wake();
                    if let Err(error) = self.shared.send(worker, &ToDriver::Cancel { task: task.clone() }).await {
                        eprintln!("board: telling {worker} to stop task {} failed: {error:#}", task.0);
                    }
                }
                settle(&self.shared, task, &[], false).await?;
                Ok(view)
            }
            None => {
                self.shared.client.cancel(&task.0, &format!("cancelled by {from}")).await?;
                Ok(TaskView { task: task.clone(), state: TaskState::Canceled, worker: None, reply: None })
            }
        }
    }

    /// Tell the board, once, how a task that ended here ended, when that is
    /// still owed: the board shows it ready again (a claim that ran out), and
    /// sending it out again would do its work twice.
    pub async fn resettle(&self, task: &TaskId) -> Result<()> {
        settle(&self.shared, task, &[], true).await
    }

    /// The task once it ends or asks a question, or as it stands after
    /// `within`. A task this host has not sent is read from the board until
    /// it ends there or the host sends it: a lead's new task waits for the
    /// glue to hand it over.
    pub async fn wait(&self, task: &TaskId, within: Duration) -> Result<TaskView> {
        let now = Instant::now();
        let deadline = now.checked_add(within).unwrap_or_else(|| now + LONGEST_WAIT);
        // Subscribed before the first read, so a wake between the two is not lost.
        let mut woke = self.shared.woke.subscribe();
        let mut last: Option<TaskView> = None;
        loop {
            if self.registry().watch(task) {
                break;
            }
            // Only the first read can fail the wait: after it, a board that
            // stops answering for a moment is read again at the next tick.
            let view = match (self.read_board(task).await, last.take()) {
                (Ok(view), _) => view,
                (Err(error), None) => return Err(error),
                (Err(error), Some(seen)) => {
                    eprintln!("board: reading task {} while waiting on it failed: {error:#}", task.0);
                    seen
                }
            };
            if registry::ended(view.state) || Instant::now() >= deadline {
                return Ok(view);
            }
            last = Some(view);
            let next = deadline.min(Instant::now() + BOARD_POLL);
            // A wake is a send, so the registry may know the task now; a
            // poll's end reads the board again for one another worker took.
            let _ = timeout_at(next, woke.changed()).await;
        }
        let mut watching = Watching { shared: &self.shared, task, armed: true };
        loop {
            {
                let mut registry = self.registry();
                let view = registry.view(task).ok_or_else(|| anyhow!("task {} was forgotten", task.0))?;
                if registry::ended(view.state) || view.state == TaskState::InputRequired {
                    registry.unwatch(task);
                    watching.armed = false;
                    return Ok(view);
                }
            }
            if !matches!(timeout_at(deadline, woke.changed()).await, Ok(Ok(()))) {
                watching.armed = false;
                return self.registry().take_view_and_unwatch(task).ok_or_else(|| anyhow!("task {} was forgotten", task.0));
            }
        }
    }

    async fn read_board(&self, task: &TaskId) -> Result<TaskView> {
        let detail = self.shared.client.thread(&task.0).await?;
        let found = detail.message.task.ok_or_else(|| anyhow!("#{} is not a task", task.0))?;
        let state = match found.state.as_str() {
            "claimed" => TaskState::Working,
            "completed" => TaskState::Completed,
            "failed" => TaskState::Failed,
            "canceled" => TaskState::Canceled,
            _ => TaskState::Submitted,
        };
        let worker = found.claim.as_ref().and_then(|claim| claim.actor.split_once('+')).map(|(_, profile)| profile.to_owned());
        Ok(TaskView { task: task.clone(), state, worker, reply: found.result.or(found.reason) })
    }

    /// Fail the task it is busy with, close a driver's pane, remove its
    /// socket and forget it. Its reader stops at the EOF the closed pane
    /// gives it, acting on nothing: the worker is no longer current.
    /// Let go of `profile` without ending its work: a task it was on goes back
    /// to the board. Its terminal is the caller's to close.
    pub async fn give_back(&self, profile: &str) {
        let (known, actions) = {
            let mut registry = self.registry();
            (registry.knows(profile), registry.give_back(profile))
        };
        if known {
            self.shared.events.record(Event::WorkerGone { worker: profile.to_owned(), why: "given back by the host".into() });
        }
        lock(&self.shared.writers).remove(profile);
        self.shared.remove_socket(profile, None);
        run(&self.shared, profile, actions).await;
    }

    pub async fn end(&self, host: &Host, profile: &str) -> Result<()> {
        let (pane, actions) = {
            let mut registry = self.registry();
            let pane = registry.worker(profile).map(|worker| worker.pane.clone());
            (pane, registry.end_worker(profile, "worker ended"))
        };
        if pane.is_some() {
            self.shared.events.record(Event::WorkerGone { worker: profile.to_owned(), why: "ended by the host".into() });
        }
        lock(&self.shared.writers).remove(profile);
        self.shared.remove_socket(profile, None);
        run(&self.shared, profile, actions).await;
        let Some(pane) = pane else { return Ok(()) };
        host.close_driver(&pane).await.map_err(|error| anyhow!(error))
    }
}

/// The lead's checkout, which the worker's commits are counted against.
async fn lead_cwd(host: &Host, lead: &str) -> String {
    match host.runtime_fleet().await {
        Ok(fleet) => fleet.panes.iter().find(|pane| pane.id == lead).and_then(|pane| pane.cwd.clone()).unwrap_or_default(),
        Err(error) => {
            eprintln!("board: reading the folder of {lead} failed: {error:#}");
            String::new()
        }
    }
}

/// A waiter whose lead hung up before its answer stops counting, and an end
/// it was woken for is collected by nobody. A waiter that returns disarms it.
struct Watching<'a> {
    shared: &'a Shared,
    task: &'a TaskId,
    armed: bool,
}

impl Drop for Watching<'_> {
    fn drop(&mut self) {
        if self.armed {
            self.shared.registry().abandon(self.task);
        }
    }
}

/// Everything one driver says on connection `conn`, until its socket closes
/// or another connection to the same driver replaces it.
async fn read(shared: Arc<Shared>, profile: String, conn: u64, mut reader: DriverReader) {
    loop {
        let msg = match reader.next().await {
            Ok(Some(msg)) => msg,
            Ok(None) => FromDriver::Exited { reason: "driver socket closed".into() },
            Err(error) if error.downcast_ref::<serde_json::Error>().is_some() => {
                eprintln!("board: skipped a line from the driver {profile}: {error:#}");
                continue;
            }
            Err(error) => {
                eprintln!("board: reading the driver {profile} failed: {error:#}");
                FromDriver::Exited { reason: "driver socket closed".into() }
            }
        };
        let exited = match &msg {
            FromDriver::Exited { reason } => Some(reason.clone()),
            _ => None,
        };
        let reported = a2a_events::reported(&msg);
        let held = match &msg {
            FromDriver::TurnEnded { task, stop: StopReason::EndTurn | StopReason::MaxTokens, .. } => hard_line(&shared, task).await,
            _ => None,
        };
        let applied = {
            let mut registry = shared.registry();
            registry.current(&profile, conn).then(|| match (held, msg) {
                (Some(line), FromDriver::TurnEnded { task, reply, .. }) => registry.held(&profile, task, &line, &reply),
                (_, msg) => registry.on_driver(&profile, msg),
            })
        };
        let Some(actions) = applied else {
            shared.forget_writer(&profile, conn);
            return;
        };
        if let Some((task, state)) = reported {
            shared.events.record(Event::TaskState { worker: profile.clone(), task, state });
        }
        if let Some(reason) = &exited {
            shared.events.record(Event::WorkerGone { worker: profile.clone(), why: format!("the driver exited: {reason}") });
        }
        run(&shared, &profile, actions).await;
        if exited.is_some() {
            shared.forget_writer(&profile, conn);
            shared.remove_socket(&profile, Some(conn));
            return;
        }
    }
}

/// The hard line the guard stopped `task`'s turn at, if it did.
async fn hard_line(shared: &Shared, task: &TaskId) -> Option<String> {
    let log = shared.guard_log.as_ref()?;
    let since = lock(&shared.sent_at).get(task).map_or(0, |sent| sent.at);
    let text = match tokio::fs::read_to_string(log).await {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return None,
        Err(error) => {
            eprintln!("board: reading the guard's log {} failed: {error}", log.display());
            return None;
        }
    };
    refused_line(&text, &task.0, since)
}

/// Wakes the waiters first, then writes the board as the worker.
async fn run(shared: &Shared, profile: &str, actions: Vec<Action>) {
    if actions.iter().any(|action| matches!(action, Action::Woke(_))) {
        shared.wake();
    }
    for action in actions {
        let written = match &action {
            Action::Complete { task, .. } | Action::Fail { task, .. } | Action::Hold { task, .. } => settle(shared, task, &shared.settle_backoff, false).await,
            Action::Release { profile, task } => {
                shared.events.record(Event::TaskState { worker: profile.clone(), task: task.clone(), state: TaskState::Submitted });
                shared.vb.release(profile, task).await
            }
            Action::Woke(_) => Ok(()),
        };
        if let Err(error) = written {
            eprintln!("board: {profile}'s {action:?} failed: {error:#}");
        }
    }
}

/// Tell the board what the registry owes it for `task`, trying again after
/// each wait of `backoff`. Each step is safe to repeat: a finish the task
/// has already counts as done, and a reply once posted is not posted again.
/// `claim` claims it first, for a task whose claim ran out.
async fn settle(shared: &Shared, task: &TaskId, backoff: &[Duration], claim: bool) -> Result<()> {
    let Some((owed, mut replied)) = shared.registry().take_owed(task) else { return Ok(()) };
    let mut waits = backoff.iter();
    let paid = loop {
        match settle_once(shared, task, &owed, &mut replied, claim).await {
            Ok(()) => break Ok(()),
            Err(error) => match waits.next() {
                Some(wait) => {
                    eprintln!("board: telling the board how task {} ended failed, trying again in {}s: {error:#}", task.0, wait.as_secs());
                    tokio::time::sleep(*wait).await;
                }
                None => break Err(error),
            },
        }
    };
    shared.registry().settled(task, paid.is_ok());
    if paid.is_ok() {
        let ms_since_dispatch = lock(&shared.sent_at).get(task).map(|sent| a2a_events::millis(sent.since.elapsed()));
        shared.events.record(Event::Settled { task: task.clone(), state: owed.ends_as(), ms_since_dispatch });
    }
    paid
}

async fn settle_once(shared: &Shared, task: &TaskId, owed: &Owed, replied: &mut bool, claim: bool) -> Result<()> {
    match owed {
        Owed::Complete { profile, reply, answer, lead_cwd } => {
            if claim {
                shared.vb.claim(profile, task).await?;
            }
            if !*replied && !reply.trim().is_empty() {
                shared.vb.reply(profile, task, reply).await?;
                *replied = true;
                shared.registry().replied(task);
            }
            complete(shared, profile, lead_cwd, task, answer).await
        }
        Owed::Hold { profile, reply, line } => {
            if !*replied && !reply.trim().is_empty() {
                shared.vb.reply(profile, task, reply).await?;
                *replied = true;
                shared.registry().replied(task);
            }
            shared.vb.label(profile, task, crate::board::hardline::LABEL, line).await?;
            shared.vb.block(profile, task, &hold_reason(reply, line), "awaiting_approval").await
        }
        Owed::Fail { profile, reason } => {
            if claim {
                shared.vb.claim(profile, task).await?;
            }
            shared.vb.fail(profile, task, reason).await
        }
        Owed::Cancel { by } => shared.client.cancel(&task.0, &format!("cancelled by {by}")).await,
    }
}

/// What the hold asks the person: the worker's own words, cut to what a hold
/// carries, or the line when it said nothing.
fn hold_reason(reply: &str, line: &str) -> String {
    let words = reply.trim();
    if words.is_empty() {
        return format!("hard line {line}");
    }
    words.chars().take(HOLD_REASON).collect()
}

const HOLD_REASON: usize = 1000;

/// The newest hard line the guard refused on `task` at or after `since`
/// (unix seconds), from its log. A log that does not read holds nothing: a
/// worker the guard never refused completes as before.
pub fn refused_line(log: &str, task: &str, since: u64) -> Option<String> {
    #[derive(serde::Deserialize)]
    struct Logged {
        at: u64,
        kind: String,
        task: Option<String>,
    }
    log.lines()
        .filter_map(|line| serde_json::from_str::<Logged>(line).ok())
        .rfind(|logged| logged.at >= since && logged.task.as_deref() == Some(task) && logged.kind != "allowed")
        .map(|logged| logged.kind)
}

/// The task's result: the first line of the turn's last message and the commits
/// the worker's branch holds over the lead's checkout. The whole reply is in its
/// thread.
async fn complete(shared: &Shared, profile: &str, lead_cwd: &str, task: &TaskId, answer: &str) -> Result<()> {
    let branch = worktree::branch_for(lead_cwd, profile).await.unwrap_or_else(|_| worktree::branch_of(profile));
    let commits = match worktree::commits(lead_cwd, &branch).await {
        Ok(commits) => commits,
        Err(error) => {
            eprintln!("board: reading {profile}'s commits for task {} failed: {error:#}", task.0);
            Vec::new()
        }
    };
    shared.vb.complete(profile, task, &result_line(answer, &commits)).await
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;
    use std::path::Path;

    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::task::JoinHandle;

    use super::*;
    use crate::agent::run::{run as drive, AgentOptions, Harness};
    use crate::runtime::fake::{fleet_with, pane as fake_pane, workspace as fake_workspace, Call, FakeRuntime};
    use crate::testing::{fake_board, logging_vb, write_script};

    const WAIT: Duration = Duration::from_secs(10);
    const PROFILE: &str = "hermes-2";

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("dr-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("a scratch dir");
        dir
    }

    fn git(dir: &Path, args: &[&str]) -> String {
        let out = std::process::Command::new("git")
            .current_dir(dir)
            .args(["-c", "user.name=t", "-c", "user.email=t@t"])
            .args(args)
            .output()
            .expect("git runs");
        assert!(out.status.success(), "git {args:?}");
        String::from_utf8_lossy(&out.stdout).trim().to_owned()
    }

    /// A lead's checkout whose `board/hermes-2` holds one commit over it.
    fn repo(dir: &Path) -> (String, String) {
        let repo = dir.join("repo");
        std::fs::create_dir_all(&repo).expect("repo dir");
        git(&repo, &["init", "-q", "-b", "main"]);
        git(&repo, &["commit", "-q", "--allow-empty", "-m", "base"]);
        git(&repo, &["checkout", "-q", "-b", "board/hermes-2"]);
        git(&repo, &["commit", "-q", "--allow-empty", "-m", "work"]);
        let sha = git(&repo, &["rev-parse", "HEAD"]);
        git(&repo, &["checkout", "-q", "main"]);
        (repo.display().to_string(), sha)
    }

    struct Bench {
        dir: PathBuf,
        repo: String,
        sha: String,
        log: PathBuf,
        vb: PathBuf,
        runtime: Arc<FakeRuntime>,
        host: Arc<Host>,
    }

    impl Bench {
        async fn new(name: &str) -> Self {
            let dir = scratch(name);
            let (repo, sha) = repo(&dir);
            let log = dir.join("vb.log");
            let vb = logging_vb(&dir, &log);
            let fleet = fleet_with(
                vec![fake_workspace("w1", "ch", Some((&repo, false)))],
                vec![fake_pane("w1:p1", "w1", Some(&repo))],
                Vec::new(),
            );
            let runtime = Arc::new(FakeRuntime::new(fleet).with_tab("w1:t2", "w1:p2"));
            let host = Arc::new(Host::new(
                runtime.clone(),
                "at-dr".into(),
                "devbox".into(),
                crate::uploads::Uploads::new(dir.join("uploads")),
                Arc::default(),
                None,
            ));
            host.refresh().await.expect("the fleet");
            Self { dir, repo, sha, log, vb, runtime, host }
        }

        fn drivers(&self, board: &str) -> Drivers {
            Drivers::new(
                Vb::new(self.vb.display().to_string(), "U"),
                Client::for_test(board, "local:user:ada"),
                self.dir.clone(),
                PathBuf::from("/opt/redil"),
                None,
            )
        }

        fn socket(&self, profile: &str) -> PathBuf {
            socket_for(&self.dir, profile)
        }

        fn driver(&self) -> JoinHandle<Result<()>> {
            tokio::spawn(drive(AgentOptions {
                harness: Harness::Hermes,
                socket: self.socket(PROFILE),
                cwd: self.dir.clone(),
                model: None,
                resume: None,
                command: vec![
                    "python3".into(),
                    "-I".into(),
                    concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/fake_acp.py").into(),
                ],
                harness_args: Vec::new(),
                task_file: None,
                access: None,
                read_only: false,
            }))
        }

        fn tree(&self, profile: &str) -> worktree::Made {
            worktree::Made { profile: profile.into(), branch: format!("board/{profile}"), path: self.dir.join(profile).display().to_string() }
        }

        fn calls(&self) -> Vec<String> {
            std::fs::read_to_string(&self.log).unwrap_or_default().lines().map(str::to_owned).collect()
        }

        /// The calls once `count` of them start with `prefix`.
        async fn logged(&self, prefix: &str, count: usize) -> Vec<String> {
            let found = tokio::time::timeout(WAIT, async {
                loop {
                    let calls = self.calls();
                    if calls.iter().filter(|call| call.starts_with(prefix)).count() >= count {
                        return calls;
                    }
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
            })
            .await;
            found.unwrap_or_else(|_| panic!("no {count} calls of {prefix}: {:?}", self.calls()))
        }

        fn cleanup(self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    async fn until(what: &str, done: impl Fn() -> bool) {
        let found = tokio::time::timeout(WAIT, async {
            while !done() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await;
        assert!(found.is_ok(), "{what} never happened");
    }

    /// Each event of `file` as its line, once one starts with `last`, with the
    /// time a task took left out.
    async fn said(file: &Path, last: &str) -> Vec<String> {
        let found = tokio::time::timeout(WAIT, async {
            loop {
                let lines: Vec<String> = std::fs::read_to_string(file)
                    .unwrap_or_default()
                    .lines()
                    .map(|line| serde_json::from_str::<a2a_events::Logged>(line).expect("an event").event)
                    .map(|event| event.to_string().split(" ms_since_dispatch=").next().unwrap_or_default().to_owned())
                    .collect();
                if lines.iter().any(|line| line.starts_with(last)) {
                    return lines;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await;
        found.unwrap_or_else(|_| panic!("no {last} in {:?}", std::fs::read_to_string(file)))
    }

    #[tokio::test]
    async fn a_task_is_logged_from_the_workers_start_to_the_boards_end_of_it() {
        let bench = Bench::new("events").await;
        let driver = bench.driver();
        let file = bench.dir.join("a2a.jsonl");
        let drivers = bench.drivers(NO_BOARD).with_events(Sink::file(file.clone()));
        drivers.start_governed(&bench.host, &start(Some("40")), &bench.tree(PROFILE), None).await.expect("the driver starts");
        assert!(drivers.dispatch(PROFILE, &tid("7"), "ping").await.expect("dispatched"));
        let lines = said(&file, "settled").await;
        assert_eq!(
            lines.iter().map(String::as_str).filter(|line| !line.ends_with("state=working")).collect::<Vec<_>>(),
            [
                "worker_started hermes-2 kind=hermes channel=ch goal=40",
                "dispatched task=7 worker=hermes-2 kind=hermes",
                "task_state task=7 worker=hermes-2 state=completed",
                "settled task=7 state=completed",
            ]
        );
        let timed = std::fs::read_to_string(&file).expect("the log");
        assert!(timed.lines().last().is_some_and(|line| line.contains("\"ms_since_dispatch\":")), "{timed}");

        assert!(drivers.dispatch(PROFILE, &tid("8"), "slow").await.expect("dispatched"));
        drivers.end(&bench.host, PROFILE).await.expect("ended");
        let lines = said(&file, "settled task=8").await;
        assert!(lines.contains(&"worker_gone hermes-2 why=\"ended by the host\"".to_owned()), "{lines:?}");
        assert_eq!(lines.last().map(String::as_str), Some("settled task=8 state=failed"));
        drivers.end(&bench.host, PROFILE).await.expect("ending twice is nothing");
        assert_eq!(said(&file, "settled task=8").await, lines);
        driver.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn a_driver_that_never_comes_up_or_drops_is_logged_as_gone() {
        let bench = Bench::new("goneevents").await;
        let file = bench.dir.join("a2a.jsonl");
        let silent = bench.drivers(NO_BOARD).with_events(Sink::file(file.clone())).with_ready_within(Duration::from_millis(300));
        silent.start_governed(&bench.host, &start(None), &bench.tree("agy-3"), None).await.expect_err("nothing listens");
        let lines = said(&file, "worker_gone agy-3").await;
        assert!(lines.last().is_some_and(|line| line.contains("never came up") && line.contains("not ready")), "{lines:?}");

        let listener = tokio::net::UnixListener::bind(bench.socket(PROFILE)).expect("a socket");
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.expect("the host connects");
            stream.write_all(&line(&ready(None))).await.expect("ready");
            let mut sent = [0_u8; 1024];
            let _ = stream.read(&mut sent).await;
            let refused = FromDriver::Refused { task: tid("7"), reason: "busy".into() };
            stream.write_all(&line(&refused)).await.expect("refused");
        });
        let drivers = bench.drivers(NO_BOARD).with_events(Sink::file(file.clone()));
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        assert!(drivers.dispatch(PROFILE, &tid("7"), "ping").await.expect("dispatched"));
        server.await.expect("the driver ran");
        let lines = said(&file, "worker_gone hermes-2").await;
        assert!(lines.contains(&"task_state task=7 worker=hermes-2 state=submitted".to_owned()), "{lines:?}");
        assert_eq!(lines.last().map(String::as_str), Some("worker_gone hermes-2 why=\"the driver exited: driver socket closed\""));
        bench.cleanup();
    }

    #[tokio::test]
    async fn a_hold_is_logged_as_a_task_waiting_on_the_person() {
        let bench = Bench::new("holdevents").await;
        let driver = bench.driver();
        let guard = bench.dir.join("calls.jsonl");
        let file = bench.dir.join("a2a.jsonl");
        let drivers = bench.drivers(NO_BOARD).with_guard_log(Some(guard.clone())).with_events(Sink::file(file.clone()));
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        let during = crate::board::glue::unix_now() + 5;
        std::fs::write(&guard, format!("{{\"at\":{during},\"kind\":\"force-push\",\"task\":\"7\"}}\n")).expect("the log is written");
        assert!(drivers.dispatch(PROFILE, &tid("7"), "ping").await.expect("dispatched"));
        assert_eq!(said(&file, "settled").await.last().map(String::as_str), Some("settled task=7 state=input-required"));
        driver.abort();
        bench.cleanup();
    }

    fn start(goal: Option<&str>) -> workers::Start {
        workers::Start { channel: "ch".into(), kind: "hermes".into(), lead: "w1:p1".into(), task: "7".into(), goal: goal.map(str::to_owned), model: None, effort: None }
    }

    fn tid(id: &str) -> TaskId {
        TaskId(id.into())
    }

    const NO_BOARD: &str = "http://127.0.0.1:1/api/board";

    #[tokio::test]
    async fn start_opens_a_labelled_driver_and_registers_it() {
        let bench = Bench::new("start").await;
        let driver = bench.driver();
        let drivers = bench.drivers(NO_BOARD);
        let tree = bench.tree(PROFILE);
        let pane = drivers.start_governed(&bench.host, &start(Some("40")), &tree, None).await.expect("the driver starts");
        assert_eq!(pane, "w1:p2");

        let socket = bench.socket(PROFILE);
        let opened = bench
            .runtime
            .calls()
            .into_iter()
            .find_map(|call| match call {
                Call::OpenDriver { workspace, cwd, argv, parent, labels } => Some((workspace, cwd, argv, parent, labels)),
                _ => None,
            })
            .expect("a driver opened");
        let (workspace, cwd, argv, parent, mut labels) = opened;
        assert_eq!((workspace.as_str(), cwd.as_str(), parent.as_deref()), ("w1", tree.path.as_str(), Some("w1:p1")));
        assert_eq!(argv, hc::driver_argv(Path::new("/opt/redil"), "hermes", &socket, &tree.path, None, None));
        assert!(labels.remove(crate::board::STARTED_LABEL).is_some_and(|at| at.parse::<i64>().is_ok()), "{labels:?}");
        let socket_label = socket.display().to_string();
        let want: BTreeMap<String, String> = [
            ("agent", "hermes"),
            ("name", PROFILE),
            ("board", PROFILE),
            ("channel", "ch"),
            ("goal", "40"),
            ("driver", socket_label.as_str()),
        ]
        .into_iter()
        .map(|(key, value)| (key.to_owned(), value.to_owned()))
        .collect();
        assert_eq!(labels, want);

        {
            let registry = drivers.registry();
            let worker = registry.idle_in("ch", Some("40"), Some("hermes")).expect("registered, idle");
            assert_eq!(
                (worker.profile.as_str(), worker.pane.as_str(), worker.lead.as_str(), worker.lead_cwd.as_str()),
                (PROFILE, "w1:p2", "w1:p1", bench.repo.as_str())
            );
        }

        // A driver that never comes up is closed again and never registered.
        let silent = bench.drivers(NO_BOARD).with_ready_within(Duration::from_millis(300));
        let error = silent.start_governed(&bench.host, &start(None), &bench.tree("agy-3"), None).await.expect_err("nothing listens");
        assert!(format!("{error:#}").contains("did not come up"), "{error:#}");
        assert!(bench.runtime.calls().contains(&Call::ClosePane("w1:p2".into())), "{:?}", bench.runtime.calls());
        assert!(!silent.registry().knows("agy-3"));
        driver.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn end_closes_the_pane_and_forgets_the_worker() {
        let bench = Bench::new("end").await;
        let driver = bench.driver();
        let drivers = bench.drivers(NO_BOARD);
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        drivers.end(&bench.host, PROFILE).await.expect("ended");
        assert!(!drivers.registry().knows(PROFILE));
        assert!(!bench.socket(PROFILE).exists(), "the ended driver's socket goes with it");
        assert!(bench.runtime.calls().contains(&Call::ClosePane("w1:p2".into())), "{:?}", bench.runtime.calls());
        assert!(drivers.dispatch(PROFILE, &tid("7"), "ping").await.is_err(), "no socket to send on");
        assert!(bench.calls().is_empty(), "nothing claimed: {:?}", bench.calls());
        drivers.end(&bench.host, PROFILE).await.expect("ending twice is nothing");
        driver.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn end_fails_the_busy_task() {
        let bench = Bench::new("endbusy").await;
        let driver = bench.driver();
        let drivers = bench.drivers(NO_BOARD);
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        assert!(drivers.dispatch(PROFILE, &tid("7"), "slow").await.expect("dispatched"));
        drivers.end(&bench.host, PROFILE).await.expect("ended");
        let calls = bench.logged("tasks fail", 1).await;
        assert_eq!(calls.last().map(String::as_str), Some(format!("tasks fail 7 --as {PROFILE} --url U --json -- worker ended <>").as_str()));
        assert_eq!(drivers.wait(&tid("7"), WAIT).await.expect("a view").state, TaskState::Failed);
        tokio::time::sleep(Duration::from_millis(1500)).await;
        assert!(!bench.calls().iter().any(|call| call.starts_with("tasks complete")), "the turn's end settles nothing: {:?}", bench.calls());
        driver.abort();
        bench.cleanup();
    }

    fn line(msg: &FromDriver) -> Vec<u8> {
        at_a2a::encode(msg).expect("encodes").into_bytes()
    }

    fn ready(open: Option<at_a2a::Open>) -> FromDriver {
        FromDriver::Ready { harness: "hermes".into(), session: "s1".into(), open }
    }

    #[tokio::test]
    async fn a_bad_line_is_skipped_and_a_stale_socket_costs_one_connect() {
        let bench = Bench::new("badline").await;
        crate::testing::leftover_socket(&bench.socket("stale"));
        let listener = tokio::net::UnixListener::bind(bench.socket(PROFILE)).expect("a socket");
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.expect("the host connects");
            stream.write_all(&line(&ready(None))).await.expect("ready");
            stream.write_all(b"not a driver line\n").await.expect("garbage");
            let reply = Message { message_id: "m".into(), task: tid("9"), role: Role::Agent, parts: vec![Part::Text { text: "late".into() }] };
            let ended = FromDriver::TurnEnded { task: tid("9"), stop: at_a2a::StopReason::EndTurn, reply };
            stream.write_all(&line(&ended)).await.expect("turn end");
            tokio::time::sleep(WAIT).await;
        });
        let terminals = [
            terminal("w1:p1", "lead-1", None, &bench.repo, false),
            terminal("w1:p3", "stale", Some("w1:p1"), &bench.repo, true),
            terminal("w1:p2", PROFILE, Some("w1:p1"), &bench.repo, true),
        ];
        let drivers = bench.drivers(NO_BOARD);
        let began = Instant::now();
        drivers.adopt(&terminals).await;
        assert!(began.elapsed() < Duration::from_secs(1), "a stale socket held the pass {:?}", began.elapsed());
        assert!(!drivers.registry().knows("stale"));
        let calls = bench.logged("tasks complete", 1).await;
        assert!(calls.iter().any(|call| call.starts_with("tasks complete 9 ")), "{calls:?}");
        assert!(drivers.registry().knows(PROFILE), "a bad line is no exit");
        server.abort();
        bench.cleanup();
    }

    /// A driver on `profile`'s socket that says Ready, then hangs up once
    /// `hang_up` fires, its socket file left where it was.
    fn hanging_up_driver(socket: &Path) -> (tokio::sync::oneshot::Sender<()>, JoinHandle<()>) {
        let listener = tokio::net::UnixListener::bind(socket).expect("a socket");
        let (hang_up, hung_up) = tokio::sync::oneshot::channel::<()>();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.expect("the host connects");
            stream.write_all(&line(&ready(None))).await.expect("ready");
            let _ = hung_up.await;
            drop(stream);
            tokio::time::sleep(WAIT).await;
        });
        (hang_up, server)
    }

    #[tokio::test]
    async fn a_driver_that_exits_takes_its_socket_but_not_a_newer_one() {
        let bench = Bench::new("exitsock").await;
        let socket = bench.socket(PROFILE);
        let terminals = [terminal("w1:p1", "lead-1", None, &bench.repo, false), terminal("w1:p2", PROFILE, Some("w1:p1"), &bench.repo, true)];
        let drivers = bench.drivers(NO_BOARD);
        let (hang_up, server) = hanging_up_driver(&socket);
        drivers.adopt(&terminals).await;
        assert!(drivers.registry().knows(PROFILE));
        hang_up.send(()).expect("the driver waits");
        let gone = tokio::time::timeout(WAIT, async {
            while socket.exists() {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await;
        assert!(gone.is_ok(), "a driver that exited leaves no socket to dial");
        assert!(!drivers.registry().knows(PROFILE));
        server.abort();

        // A driver started again on the same path since: its socket is not ours.
        let (hang_up, server) = hanging_up_driver(&socket);
        drivers.adopt(&terminals).await;
        assert!(drivers.registry().knows(PROFILE));
        std::fs::remove_file(&socket).expect("the old file goes");
        let newer = std::os::unix::net::UnixListener::bind(&socket).expect("a newer driver's socket");
        hang_up.send(()).expect("the driver waits");
        // The reader lets go of the path in one step with deciding whether to remove the file.
        until("the exit is read", || !lock(&drivers.shared.sockets).contains_key(PROFILE)).await;
        assert!(!drivers.registry().knows(PROFILE), "the exit was read");
        assert!(socket.exists(), "the newer driver's socket stays");
        drop(newer);
        server.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn an_old_connections_eof_leaves_the_new_one_alone() {
        let bench = Bench::new("conns").await;
        let socket = bench.socket(PROFILE);
        let listener = tokio::net::UnixListener::bind(&socket).expect("a socket");
        let (close_old, closed) = tokio::sync::oneshot::channel::<()>();
        let server = tokio::spawn(async move {
            let (mut old, _) = listener.accept().await.expect("first host");
            old.write_all(&line(&ready(None))).await.expect("ready");
            let (mut new, _) = listener.accept().await.expect("second host");
            let open = at_a2a::Open { task: tid("7"), state: TaskState::Working, question: None };
            new.write_all(&line(&ready(Some(open)))).await.expect("ready");
            let _ = closed.await;
            drop(old);
            tokio::time::sleep(WAIT).await;
        });
        let drivers = bench.drivers(NO_BOARD);
        let worker = Worker {
            profile: PROFILE.into(),
            pane: "w1:p2".into(),
            channel: "ch".into(),
            goal: None,
            kind: "hermes".into(),
            lead: "w1:p1".into(),
            lead_cwd: bench.repo.clone(),
            busy: None,
            conn: 0,
            idle_since: 0,
        };
        for _ in 0..2 {
            let (ready, reader, writer) = connect_ready(&socket, WAIT).await.expect("ready");
            drivers.connected(worker.clone(), &ready, reader, writer);
        }
        close_old.send(()).expect("the server waits");
        tokio::time::sleep(Duration::from_millis(300)).await;
        {
            let registry = drivers.registry();
            assert_eq!(registry.worker(PROFILE).and_then(|worker| worker.busy.clone()), Some(tid("7")));
            assert_eq!(registry.view(&tid("7")).map(|view| view.state), Some(TaskState::Working));
        }
        assert!(drivers.shared.writer(PROFILE).is_some(), "the new connection's writer stays");
        assert!(bench.calls().is_empty(), "nothing failed: {:?}", bench.calls());
        server.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn dispatch_claims_then_sends_and_complete_writes_reply_then_result() {
        let bench = Bench::new("dispatch").await;
        let driver = bench.driver();
        let drivers = bench.drivers(NO_BOARD);
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        assert!(drivers.dispatch(PROFILE, &tid("7"), "ping").await.expect("dispatched"));
        let view = drivers.wait(&tid("7"), WAIT).await.expect("a view");
        assert_eq!((view.state, view.reply.as_deref(), view.worker.as_deref()), (TaskState::Completed, Some("pong"), Some(PROFILE)));
        let calls = bench.logged("tasks complete", 1).await;
        assert_eq!(
            calls,
            vec![
                format!("tasks claim 7 --as {PROFILE} --url U --json <>"),
                format!("reply 7 --file - --as {PROFILE} --url U --json <pong>"),
                format!("tasks complete 7 --as {PROFILE} --url U --json -- pong — commits: {} <>", bench.sha),
            ]
        );
        assert!(drivers.registry().idle_in("ch", None, None).is_some(), "free for the next task");
        assert!(drivers.dispatch("nobody", &tid("8"), "x").await.is_err());
        let view = drivers.cancel("lead-1", &tid("7")).await.expect("no board call: there is no board");
        assert_eq!(view.state, TaskState::Completed, "a cancel after the end changes nothing");
        driver.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn the_result_is_the_answers_first_line_not_the_opening_narration() {
        for (name, prompt, answer, whole) in [
            (
                "narrate",
                "narrate",
                "Fixed the parser and its tests.",
                "I'll start with the repo rules.\n\nFixed the parser and its tests.\n\n**Left behind.** The worktree stays.",
            ),
            (
                "narra",
                "narra",
                "La propuesta está escrita y publicada.",
                "Empiezo leyendo los documentos de arquitectura.\n\nLa propuesta está escrita y publicada.\n\n`bun run test:harness-docs` pasa",
            ),
        ] {
            let bench = Bench::new(name).await;
            let driver = bench.driver();
            let drivers = bench.drivers(NO_BOARD);
            drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
            assert!(drivers.dispatch(PROFILE, &tid("7"), prompt).await.expect("dispatched"));
            let view = drivers.wait(&tid("7"), WAIT).await.expect("a view");
            assert_eq!(view.reply.as_deref(), Some(whole), "the lead reads the whole reply");
            let calls = bench.logged("tasks complete", 1).await.join("\n");
            assert!(calls.contains(&format!("--json <{whole}>")), "the thread keeps the whole reply: {calls}");
            assert!(calls.contains(&format!("--json -- {answer} — commits: {} <>", bench.sha)), "{calls}");
            driver.abort();
            bench.cleanup();
        }
    }

    #[tokio::test]
    async fn a_turn_after_a_refusal_holds_the_task_at_its_hard_line() {
        let bench = Bench::new("hold").await;
        let driver = bench.driver();
        let log = bench.dir.join("calls.jsonl");
        let drivers = bench.drivers(NO_BOARD).with_guard_log(Some(log.clone()));
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        // Ahead of the send, as the guard writes it during the turn.
        let during = crate::board::glue::unix_now() + 5;
        std::fs::write(&log, format!("{{\"at\":{during},\"kind\":\"force-push\",\"goal\":\"40\",\"task\":\"7\",\"harness\":\"hermes\"}}\n")).expect("the log is written");
        assert!(drivers.dispatch(PROFILE, &tid("7"), "ping").await.expect("dispatched"));
        let view = drivers.wait(&tid("7"), WAIT).await.expect("a view");
        assert_eq!((view.state, view.reply.as_deref()), (TaskState::InputRequired, Some("pong")));
        let calls = bench.logged("tasks block", 1).await;
        assert_eq!(
            calls,
            vec![
                format!("tasks claim 7 --as {PROFILE} --url U --json <>"),
                format!("reply 7 --file - --as {PROFILE} --url U --json <pong>"),
                format!("label 7 hardline=force-push --as {PROFILE} --url U --json <>"),
                format!("tasks block 7 --kind awaiting_approval --as {PROFILE} --url U --json -- pong <>"),
            ]
        );
        assert!(drivers.registry().idle_in("ch", None, None).is_some(), "free for the answer");
        driver.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn wait_times_out_with_working_then_returns_the_reply() {
        let bench = Bench::new("wait").await;
        let driver = bench.driver();
        let drivers = bench.drivers(NO_BOARD);
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        assert!(drivers.dispatch(PROFILE, &tid("7"), "slow").await.expect("dispatched"));
        let began = Instant::now();
        let view = drivers.wait(&tid("7"), Duration::from_millis(100)).await.expect("a view");
        assert_eq!(view.state, TaskState::Working);
        assert!(began.elapsed() < Duration::from_millis(900), "{:?}", began.elapsed());
        assert!(!drivers.registry().collected(&tid("7")));
        let view = drivers.wait(&tid("7"), WAIT).await.expect("a view");
        assert_eq!((view.state, view.reply.as_deref()), (TaskState::Completed, Some("pong")));
        assert!(drivers.registry().collected(&tid("7")), "the waiter had it, so its feed event rings nobody");
        let view = drivers.wait(&tid("7"), WAIT).await.expect("a view");
        assert_eq!(view.state, TaskState::Completed, "an ended task answers at once");
        driver.abort();
        bench.cleanup();
    }

    fn terminal(pane: &str, profile: &str, parent: Option<&str>, cwd: &str, driver: bool) -> Terminal {
        Terminal {
            channel: "ch".into(),
            kind: Some("hermes".into()),
            parent: parent.map(str::to_owned),
            cwd: Some(cwd.into()),
            since: 0,
            driver,
            ..Terminal::test(pane, profile)
        }
    }

    #[tokio::test]
    async fn adopt_reconnects_and_settles_the_held_turn_once() {
        let bench = Bench::new("adopt").await;
        let driver = bench.driver();
        let first = bench.drivers(NO_BOARD);
        let tree = bench.tree(PROFILE);
        first.start_governed(&bench.host, &start(None), &tree, None).await.expect("the driver starts");
        assert!(first.dispatch(PROFILE, &tid("7"), "slow").await.expect("dispatched"));
        drop(first);
        // The turn ends with no host connected, so the driver holds its end.
        tokio::time::sleep(Duration::from_millis(1500)).await;
        assert!(bench.calls().iter().all(|call| call.starts_with("tasks claim")), "{:?}", bench.calls());

        let terminals = [
            terminal("w1:p1", "lead-1", None, &bench.repo, false),
            terminal("w1:p2", PROFILE, Some("w1:p1"), &tree.path, true),
            terminal("w1:p3", "gone", Some("w1:p1"), &tree.path, true),
        ];
        let second = bench.drivers(NO_BOARD);
        second.adopt(&terminals).await;
        assert!(second.registry().knows(PROFILE));
        assert!(!second.registry().knows("gone"), "a driver with no socket is not there");
        let calls = bench.logged("tasks complete", 1).await;
        second.adopt(&terminals).await;
        tokio::time::sleep(Duration::from_millis(300)).await;
        let calls_after = bench.calls();
        assert_eq!(calls_after, calls, "settled once");
        assert_eq!(calls.iter().filter(|call| call.starts_with("tasks claim")).count(), 1);
        assert_eq!(calls.last().map(String::as_str), Some(format!("tasks complete 7 --as {PROFILE} --url U --json -- pong — commits: {} <>", bench.sha).as_str()));
        let view = second.wait(&tid("7"), WAIT).await.expect("a view");
        assert_eq!((view.state, view.reply.as_deref()), (TaskState::Completed, Some("pong")));
        assert!(second.registry().idle_in("ch", None, None).is_some());
        driver.abort();
        bench.cleanup();
    }

    #[test]
    fn a_driver_takes_its_effort_where_its_harness_reads_it() {
        assert_eq!(driver_effort_args("codex", Some("xhigh"), true), ["-c", "model_reasoning_effort=\"xhigh\""]);
        assert_eq!(driver_effort_args("codex", Some("low"), false), ["-c", "model_reasoning_effort=\"low\""]);
        assert!(driver_effort_args("claude", Some("max"), true).is_empty(), "the governed launcher already carries --effort");
        assert_eq!(driver_effort_args("claude", Some("max"), false), ["--effort", "max"]);
        assert!(driver_effort_args("hermes", Some("high"), true).is_empty(), "hermes reads it from its config.yaml");
        assert!(driver_effort_args("agy", Some("high"), false).is_empty(), "antigravity takes none beside its model");
        assert!(driver_effort_args("codex", None, true).is_empty());
    }

    #[test]
    fn a_lead_runs_this_hosts_binary_on_its_lead_socket() {
        let drivers = Drivers::new(Vb::new("vb", "U"), Client::for_test(NO_BOARD, "local:user:ada"), PathBuf::from("/run/d"), PathBuf::from("/opt/redil"), None);
        assert_eq!(drivers.lead_cli(), crate::board::LeadCli { exe: "/opt/redil".into(), socket: None });
        let drivers = drivers.with_lead_socket("/run/a2a.sock".into());
        assert_eq!(drivers.lead_cli(), crate::board::LeadCli { exe: "/opt/redil".into(), socket: Some("/run/a2a.sock".into()) });
    }

    #[tokio::test]
    async fn a_governed_start_carries_the_presets_env_and_the_task_file() {
        let bench = Bench::new("governed").await;
        let _driver = bench.driver();
        let drivers = bench.drivers(NO_BOARD);
        let tree = bench.tree(PROFILE);
        let launch = hc::DriverLaunch { env: vec![("AT_GUARD_GOAL".into(), "40".into())], harness_args: vec!["--yolo".into()], access: None };
        drivers.start_governed(&bench.host, &start(Some("40")), &tree, Some(launch)).await.expect("the driver starts");
        let argv = bench
            .runtime
            .calls()
            .into_iter()
            .find_map(|call| match call {
                Call::OpenDriver { argv, .. } => Some(argv),
                _ => None,
            })
            .expect("a driver opened");
        let task_file = format!("AT_GUARD_TASK_FILE={}", task_file_for(&bench.socket(PROFILE)).display());
        assert_eq!(argv[..3], ["env".to_owned(), "AT_GUARD_GOAL=40".to_owned(), task_file]);
        assert_eq!(argv.last().map(String::as_str), Some("--harness-arg=--yolo"));
        assert!(!argv.iter().any(|arg| arg.starts_with("HERMES_HOME=")), "the preset's env, not the host's home: {argv:?}");
    }

    #[test]
    fn a_refusal_of_the_task_since_it_was_sent_is_its_hard_line() {
        let log = concat!(
            r#"{"at":90,"kind":"force-push","goal":"44","task":"53","harness":"hermes"}"#, "\n",
            r#"{"at":100,"kind":"allowed","goal":"44","task":"53","harness":"hermes"}"#, "\n",
            r#"{"at":101,"kind":"deploy","goal":"44","task":"54","harness":"hermes"}"#, "\n",
            "not json\n",
            r#"{"at":102,"kind":"secret","goal":"44","task":"53","harness":"hermes"}"#, "\n",
            r#"{"at":103,"kind":"allowed","goal":"44","task":null,"harness":"claude"}"#, "\n",
        );
        assert_eq!(refused_line(log, "53", 95).as_deref(), Some("secret"));
        assert_eq!(refused_line(log, "53", 103), None, "a refusal before the send holds nothing");
        assert_eq!(refused_line(log, "55", 0), None);
    }

    #[test]
    fn a_hold_asks_in_the_workers_words() {
        assert_eq!(hold_reason("  I need to push --force  ", "force-push"), "I need to push --force");
        assert_eq!(hold_reason("", "force-push"), "hard line force-push");
        assert_eq!(hold_reason(&"x".repeat(5000), "deploy").chars().count(), HOLD_REASON);
    }

    #[test]
    fn full_access_hermes_is_yolo_headless_too() {
        assert_eq!(headless_args("hermes", at_proto::Access::Full, &[]), ["--yolo"]);
        assert!(headless_args("hermes", at_proto::Access::Branch, &[]).is_empty());
        assert_eq!(headless_args("codex", at_proto::Access::Full, &[]), ["-c", "features.hooks=true"]);
        assert_eq!(
            headless_args("claude", at_proto::Access::Branch, &["--permission-mode".into(), "acceptEdits".into(), "--settings".into(), "/s.json".into()]),
            ["--permission-mode", "acceptEdits", "--settings", "/s.json"]
        );
        assert_eq!(headless_args("agy", at_proto::Access::Full, &[]), ["--dangerously-skip-permissions"]);
        assert!(headless_args("agy", at_proto::Access::Branch, &["--mode".into(), "auto".into(), "--sandbox".into()]).is_empty());
    }

    #[test]
    fn headless_args_per_harness_and_access() {
        use at_proto::Access::{Branch, Full};
        let claude = |mode: &str| -> Vec<String> {
            vec!["--permission-mode".into(), mode.into(), "--settings".into(), "/s.json".into()]
        };
        let hooks = ["-c", "features.hooks=true"];
        assert_eq!(headless_args("hermes", Branch, &[]), Vec::<String>::new());
        assert_eq!(headless_args("hermes", Full, &[]), ["--yolo"]);
        assert_eq!(headless_args("codex", Branch, &[]), hooks);
        assert_eq!(headless_args("codex", Full, &[]), hooks);
        assert_eq!(headless_args("claude", Branch, &claude("acceptEdits")), claude("acceptEdits"));
        assert_eq!(headless_args("claude", Full, &claude("bypassPermissions")), claude("bypassPermissions"));
        let preset = ["--mode".to_owned(), "auto".to_owned(), "--sandbox".to_owned()];
        assert_eq!(headless_args("agy", Branch, &preset), Vec::<String>::new());
        assert_eq!(headless_args("agy", Full, &["--dangerously-skip-permissions".to_owned()]), ["--dangerously-skip-permissions"]);
    }

    #[test]
    fn hermes_and_codex_are_drivers_by_default() {
        let kinds = DriverKinds::default();
        assert!(kinds.has("hermes"));
        assert!(kinds.has("codex"));
        assert!(!kinds.has("agy"), "agy stays a TUI worker until its approvals can be answered");
        assert!(!kinds.has("claude") && !kinds.has(""));
    }

    #[test]
    fn driver_kinds_parse_a_list() {
        let kinds = DriverKinds::parse("hermes, codex, claude").expect("parses");
        assert!(kinds.has("hermes") && kinds.has("codex") && kinds.has("claude"));
        assert!(!kinds.has("agy"));
        assert!(!DriverKinds::parse("").expect("empty parses").has("hermes"));
    }

    #[test]
    fn an_unknown_driver_kind_is_refused() {
        let err = DriverKinds::parse("hermes,bogus").expect_err("refused");
        assert!(err.to_string().contains("bogus"), "err: {err}");
    }

    #[tokio::test]
    async fn two_dispatches_at_once_to_one_worker_send_one() {
        let bench = Bench::new("twice").await;
        let driver = bench.driver();
        let drivers = bench.drivers(NO_BOARD);
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        let (seven, eight) = (tid("7"), tid("8"));
        let (first, second) = tokio::join!(drivers.dispatch(PROFILE, &seven, "slow"), drivers.dispatch(PROFILE, &eight, "slow"));
        assert!(first.expect("the first is sent"));
        assert!(second.is_err(), "the worker was held for the first claim");
        let calls = bench.logged("tasks claim", 1).await;
        assert_eq!(calls.iter().filter(|call| call.starts_with("tasks claim")).count(), 1, "{calls:?}");
        driver.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn a_refused_claim_leaves_the_worker_idle() {
        let bench = Bench::new("refusedclaim").await;
        write_script(&bench.vb, "#!/bin/sh\necho '{\"reason\":\"task_claimed\",\"message\":\"taken\"}'\nexit 1\n");
        let driver = bench.driver();
        let drivers = bench.drivers(NO_BOARD);
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        assert!(!drivers.dispatch(PROFILE, &tid("7"), "ping").await.expect("a refusal is no error"));
        assert!(drivers.registry().idle_in("ch", None, None).is_some(), "free for the next task");
        assert!(drivers.registry().view(&tid("7")).is_none(), "nothing was sent");
        driver.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn adopt_leaves_a_driver_that_is_still_starting_alone() {
        let bench = Bench::new("inflight").await;
        let listener = tokio::net::UnixListener::bind(bench.socket(PROFILE)).expect("a socket");
        let accepted = Arc::new(AtomicU64::new(0));
        let counted = accepted.clone();
        let server = tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else { return };
                counted.fetch_add(1, Ordering::SeqCst);
                tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_millis(400)).await;
                    let _ = stream.write_all(&line(&ready(None))).await;
                    tokio::time::sleep(WAIT).await;
                });
            }
        });
        let drivers = Arc::new(bench.drivers(NO_BOARD));
        let starting = {
            let (drivers, host, tree) = (drivers.clone(), bench.host.clone(), bench.tree(PROFILE));
            tokio::spawn(async move { drivers.start_governed(&host, &start(None), &tree, None).await })
        };
        let opened = tokio::time::timeout(WAIT, async {
            while !bench.runtime.calls().iter().any(|call| matches!(call, Call::OpenDriver { .. })) {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await;
        assert!(opened.is_ok(), "the driver opened");
        until("the start connects", || accepted.load(Ordering::SeqCst) == 1).await;
        let terminals = [terminal("w1:p1", "lead-1", None, &bench.repo, false), terminal("w1:p2", PROFILE, Some("w1:p1"), &bench.repo, true)];
        drivers.adopt(&terminals).await;
        starting.await.expect("the start ran").expect("the driver starts");
        assert_eq!(accepted.load(Ordering::SeqCst), 1, "adopt did not connect to a driver its start was waiting on");
        assert!(drivers.registry().knows(PROFILE));
        server.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn cancel_stops_the_turn_and_cancels_on_the_board() {
        let bench = Bench::new("cancel").await;
        let driver = bench.driver();
        let (board, seen) = fake_board(vec![
            ("POST /api/board/tasks/7/cancel", "{}"),
            ("GET /api/board/messages/9", r#"{"message":{"id":"9","task":{"state":"completed","result":"done 9"}}}"#),
        ])
        .await;
        let drivers = bench.drivers(&board);
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        assert!(drivers.dispatch(PROFILE, &tid("7"), "slow").await.expect("dispatched"));
        let view = drivers.cancel("lead-1", &tid("7")).await.expect("cancelled");
        assert_eq!((view.state, view.worker.as_deref()), (TaskState::Canceled, Some(PROFILE)));
        let requests = lock(&seen).clone();
        assert!(requests.iter().any(|request| request.starts_with("POST /api/board/tasks/7/cancel") && request.contains("cancelled by lead-1")), "{requests:?}");
        until("the turn's end frees the worker", || drivers.registry().idle_in("ch", None, None).is_some()).await;
        assert!(!bench.calls().iter().any(|call| call.starts_with("tasks complete") || call.starts_with("tasks fail")), "{:?}", bench.calls());

        let view = drivers.wait(&tid("9"), WAIT).await.expect("read from the board");
        assert_eq!((view.state, view.reply.as_deref()), (TaskState::Completed, Some("done 9")));
        driver.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn a_wait_on_a_task_not_sent_yet_follows_it_once_it_is() {
        let bench = Bench::new("pending").await;
        let driver = bench.driver();
        let (board, seen) = fake_board(vec![("GET /api/board/messages/7", r#"{"message":{"id":"7","task":{"state":"open"}}}"#)]).await;
        let drivers = Arc::new(bench.drivers(&board));
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");

        let began = Instant::now();
        let view = drivers.wait(&tid("7"), Duration::ZERO).await.expect("read from the board");
        assert_eq!(view.state, TaskState::Submitted, "a get reads the board once");
        assert!(began.elapsed() < Duration::from_millis(900), "{:?}", began.elapsed());

        let waiting = {
            let drivers = drivers.clone();
            tokio::spawn(async move { drivers.wait(&tid("7"), WAIT).await })
        };
        until("the waiter reads the board", || lock(&seen).len() >= 2).await;
        assert!(!waiting.is_finished(), "a submitted task is waited on, not answered at once");
        assert!(drivers.dispatch(PROFILE, &tid("7"), "ping").await.expect("dispatched"));
        let view = waiting.await.expect("the waiter ran").expect("a view");
        assert_eq!((view.state, view.reply.as_deref(), view.worker.as_deref()), (TaskState::Completed, Some("pong"), Some(PROFILE)));
        assert!(lock(&seen).iter().all(|request| request.starts_with("GET /api/board/messages/7")), "{:?}", lock(&seen));

        let (board, _) = fake_board(vec![("GET /api/board/messages/8", r#"{"message":{"id":"8","task":{"state":"open"}}}"#)]).await;
        let quiet = bench.drivers(&board);
        let began = Instant::now();
        let view = quiet.wait(&tid("8"), Duration::from_millis(400)).await.expect("read from the board");
        assert_eq!(view.state, TaskState::Submitted, "the deadline reads the board as it stands");
        assert!(began.elapsed() >= Duration::from_millis(400), "{:?}", began.elapsed());
        driver.abort();
        bench.cleanup();
    }

    /// A board that answers `route` (`"GET /api/board/messages/7"`) with
    /// `answers` in turn, the last one from then on; `None` is a 500.
    async fn board_in_turn(route: &str, answers: Vec<Option<&'static str>>) -> String {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.expect("a port");
        let port = listener.local_addr().expect("its port").port();
        let route = route.to_owned();
        tokio::spawn(async move {
            let mut answered = 0;
            loop {
                let Ok((mut socket, _)) = listener.accept().await else { return };
                let mut buffer = vec![0_u8; 8192];
                let Ok(read) = socket.read(&mut buffer).await else { continue };
                let request = String::from_utf8_lossy(&buffer[..read]).into_owned();
                if crate::testing::is_port_probe(&request) {
                    continue;
                }
                let answer = if request.starts_with(&route) { answers[answered.min(answers.len() - 1)] } else { None };
                answered += 1;
                let (status, body) = match answer {
                    Some(body) => ("200 OK", body),
                    None => ("500 Internal Server Error", r#"{"error":{"code":"down","message":"down"}}"#),
                };
                let reply = format!("HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}", body.len());
                let _ = socket.write_all(reply.as_bytes()).await;
            }
        });
        format!("http://127.0.0.1:{port}/api/board")
    }

    #[tokio::test]
    async fn a_board_read_that_fails_mid_wait_is_retried() {
        let bench = Bench::new("retry").await;
        let open = r#"{"message":{"id":"7","task":{"state":"open"}}}"#;
        let done = r#"{"message":{"id":"7","task":{"state":"completed","result":"done 7"}}}"#;
        let drivers = bench.drivers(&board_in_turn("GET /api/board/messages/7", vec![Some(open), None, Some(done)]).await);
        let view = drivers.wait(&tid("7"), WAIT).await.expect("the failed read is retried");
        assert_eq!((view.state, view.reply.as_deref()), (TaskState::Completed, Some("done 7")));
        let failing = bench.drivers(&board_in_turn("GET /api/board/messages/7", vec![None]).await);
        assert!(failing.wait(&tid("7"), WAIT).await.is_err(), "a first read that fails is an error");
        bench.cleanup();
    }

    #[tokio::test]
    async fn a_wait_of_any_length_returns_normally() {
        let bench = Bench::new("forever").await;
        let done = r#"{"message":{"id":"7","task":{"state":"completed","result":"done 7"}}}"#;
        let drivers = bench.drivers(&board_in_turn("GET /api/board/messages/7", vec![Some(done)]).await);
        let view = drivers.wait(&tid("7"), Duration::MAX).await.expect("read from the board");
        assert_eq!(view.state, TaskState::Completed);
        bench.cleanup();
    }

    #[tokio::test]
    async fn a_board_failed_task_surfaces_its_reason_to_a_waiter() {
        let bench = Bench::new("failed-reason").await;
        let failed = r#"{"message":{"id":"7","task":{"state":"failed","reason":"worker has no worktree"}}}"#;
        let drivers = bench.drivers(&board_in_turn("GET /api/board/messages/7", vec![Some(failed)]).await);
        let view = drivers.wait(&tid("7"), WAIT).await.expect("read from the board");
        assert_eq!((view.state, view.reply.as_deref()), (TaskState::Failed, Some("worker has no worktree")));
        bench.cleanup();
    }

    /// A `vb` that logs each call as `logging_vb` does, and refuses the first
    /// `refusals` calls of `tasks <verb>`.
    fn flaky_vb(bench: &Bench, verb: &str, refusals: u32) {
        let count = bench.dir.join(format!("{verb}.count"));
        write_script(
            &bench.vb,
            &format!(
                "#!/bin/sh\nin=$(cat)\nprintf '%s <%s>\\n' \"$*\" \"$in\" >> {log}\n\
                 if [ \"$1 $2\" = \"tasks {verb}\" ]; then\n\
                 n=$(cat {count} 2>/dev/null || echo 0); n=$((n+1)); echo $n > {count}\n\
                 if [ $n -le {refusals} ]; then echo '{{\"reason\":\"down\",\"message\":\"board down\"}}'; exit 1; fi\nfi\n",
                log = bench.log.display(),
                count = count.display(),
            ),
        );
    }

    fn count(calls: &[String], prefix: &str) -> usize {
        calls.iter().filter(|call| call.starts_with(prefix)).count()
    }

    #[tokio::test]
    async fn a_complete_the_board_refuses_is_tried_again_and_the_reply_posted_once() {
        let bench = Bench::new("retrycomplete").await;
        flaky_vb(&bench, "complete", 2);
        let driver = bench.driver();
        let drivers = bench.drivers(NO_BOARD).with_settle_backoff(vec![Duration::from_millis(10); 5]);
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        assert!(drivers.dispatch(PROFILE, &tid("7"), "ping").await.expect("dispatched"));
        let calls = bench.logged("tasks complete", 3).await;
        assert_eq!(count(&calls, "reply 7 "), 1, "{calls:?}");
        until("the settle is over", || !drivers.registry().settling(&tid("7"))).await;
        assert_eq!(count(&bench.calls(), "tasks complete 7 "), 3, "it stops once the board has it: {:?}", bench.calls());
        assert!(!drivers.registry().owes(&tid("7")));
        driver.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn an_end_the_board_never_heard_is_settled_again_with_a_fresh_claim() {
        let bench = Bench::new("resettle").await;
        flaky_vb(&bench, "complete", 2);
        let driver = bench.driver();
        let drivers = bench.drivers(NO_BOARD).with_settle_backoff(vec![Duration::from_millis(10)]);
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        assert!(drivers.dispatch(PROFILE, &tid("7"), "ping").await.expect("dispatched"));
        bench.logged("tasks complete", 2).await;
        // A resettle while the last try is still being written does nothing.
        until("the settle gives up", || !drivers.registry().settling(&tid("7"))).await;
        assert!(drivers.registry().owes(&tid("7")), "every try failed");
        drivers.resettle(&tid("7")).await.expect("the board answers now");
        let calls = bench.calls();
        let after: Vec<&str> = calls[calls.len() - 2..].iter().map(String::as_str).collect();
        assert_eq!(
            after,
            [format!("tasks claim 7 --as {PROFILE} --url U --json <>"), format!("tasks complete 7 --as {PROFILE} --url U --json -- pong — commits: {} <>", bench.sha)]
        );
        assert_eq!(count(&calls, "reply 7 "), 1, "{calls:?}");
        assert!(!drivers.registry().owes(&tid("7")));
        drivers.resettle(&tid("7")).await.expect("nothing is owed");
        assert_eq!(bench.calls().len(), calls.len(), "a settled task is not settled again");
        driver.abort();
        bench.cleanup();
    }

    #[tokio::test]
    async fn a_cancel_the_board_missed_is_told_again_on_the_next_cancel() {
        let bench = Bench::new("recancel").await;
        let driver = bench.driver();
        let board = board_in_turn("POST /api/board/tasks/7/cancel", vec![None, Some("{}")]).await;
        let drivers = bench.drivers(&board);
        drivers.start_governed(&bench.host, &start(None), &bench.tree(PROFILE), None).await.expect("the driver starts");
        assert!(drivers.dispatch(PROFILE, &tid("7"), "slow").await.expect("dispatched"));
        assert!(drivers.cancel("lead-1", &tid("7")).await.is_err(), "the board was down");
        assert_eq!(drivers.registry().view(&tid("7")).map(|view| view.state), Some(TaskState::Canceled));
        let view = drivers.cancel("lead-1", &tid("7")).await.expect("the board has it now");
        assert_eq!((view.state, view.worker.as_deref()), (TaskState::Canceled, Some(PROFILE)));
        assert!(!drivers.registry().owes(&tid("7")));
        driver.abort();
        bench.cleanup();
    }
}
