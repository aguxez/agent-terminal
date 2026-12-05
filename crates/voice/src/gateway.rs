//! The conductor's connection to the host's gateway: the same line protocol
//! the phone speaks, introduced as `client: "conductor"`. It never sends
//! `Opened`: only the phone marks an agent seen.
//!
//! The host is redeployed often, so the link is not a one-shot: when it closes,
//! the gateway reconnects on its own (half a second, doubling to ten), says
//! hello again and takes the fleet that has arrived. The view is replaced, not
//! merged — a new host process numbers its revisions from the start — and
//! nothing is said about the gap unless something asks.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, PoisonError, Weak};
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use at_proto::{
    decode_line, encode_line, Answer, Canvas, ChannelId, ClientMsg, GoalAct, NoteAct, PaneId, ServerMsg, TaskId, ThinkKind, Turn, WorkspaceId,
    PROTO_VERSION,
};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::tcp::{OwnedReadHalf, OwnedWriteHalf};
use tokio::net::TcpStream;
use tokio::sync::{broadcast, oneshot, Mutex as AsyncMutex, Notify};
use tokio::time::timeout;

use crate::fleet::{FleetEvent, FleetView};

/// The host answers a `Send` it could not deliver within its own 1.5 s
/// composer check; silence past this means the agent has the message.
const SEND_SETTLE: Duration = Duration::from_millis(2500);
/// Start, worktree and workspace calls wait on herdr and the harness's own
/// start-up (about 6 s for Hermes).
const CALL_TIMEOUT: Duration = Duration::from_secs(45);
const READ_TIMEOUT: Duration = Duration::from_secs(10);
const ANSWER_TIMEOUT: Duration = Duration::from_secs(8);
/// A `Refused` arrives within a round trip; past this a `Stop` went through.
const STOP_SETTLE: Duration = Duration::from_millis(800);
/// The first wait before a dropped link is tried again, and the longest.
const BACKOFF_FIRST: Duration = Duration::from_millis(500);
const BACKOFF_MAX: Duration = Duration::from_secs(10);

type Waiters<K> = Mutex<HashMap<K, oneshot::Sender<ServerMsg>>>;

struct Shared {
    addr: String,
    view: Mutex<FleetView>,
    events: broadcast::Sender<FleetEvent>,
    refused: broadcast::Sender<String>,
    replies: Waiters<u32>,
    turns: Waiters<PaneId>,
    canvases: Waiters<ChannelId>,
    resolved: Waiters<(PaneId, u64)>,
    welcome: Mutex<Option<oneshot::Sender<()>>>,
    writer: AsyncMutex<Option<OwnedWriteHalf>>,
    /// One connection at a time: a link that opened while another was still
    /// introducing itself would take its writer away, and the host would see a
    /// connection that closed before it said hello.
    linking: AsyncMutex<()>,
    /// Why the link is down; None while it is up.
    closed: Mutex<Option<String>>,
    /// The `Gateway` handles that hold this link open.
    live: AtomicUsize,
    /// Fires when the last handle is dropped, so the link can let go.
    gone: Notify,
}

impl Shared {
    fn new(addr: &str) -> Self {
        let (events, _) = broadcast::channel(64);
        let (refused, _) = broadcast::channel(16);
        Self {
            addr: addr.to_owned(),
            view: Mutex::new(FleetView::default()),
            events,
            refused,
            replies: Mutex::new(HashMap::new()),
            turns: Mutex::new(HashMap::new()),
            canvases: Mutex::new(HashMap::new()),
            resolved: Mutex::new(HashMap::new()),
            welcome: Mutex::new(None),
            writer: AsyncMutex::new(None),
            linking: AsyncMutex::new(()),
            closed: Mutex::new(Some("not connected to the host yet".to_owned())),
            live: AtomicUsize::new(1),
            gone: Notify::new(),
        }
    }
}

pub struct Gateway {
    shared: Arc<Shared>,
    next_request: Arc<AtomicU32>,
}

impl Clone for Gateway {
    fn clone(&self) -> Self {
        self.shared.live.fetch_add(1, Ordering::SeqCst);
        Self { shared: Arc::clone(&self.shared), next_request: Arc::clone(&self.next_request) }
    }
}

impl Drop for Gateway {
    fn drop(&mut self) {
        if self.shared.live.fetch_sub(1, Ordering::SeqCst) == 1 {
            self.shared.gone.notify_one();
        }
    }
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A waiter that leaves the map however the call ends: a call cancelled by its
/// own caller must not leave a sender behind for the next reply to fill.
struct Waiter<'a, K: Eq + std::hash::Hash> {
    map: &'a Waiters<K>,
    key: Option<K>,
}

impl<'a, K: Eq + std::hash::Hash + Clone> Waiter<'a, K> {
    fn open(map: &'a Waiters<K>, key: K) -> (Self, oneshot::Receiver<ServerMsg>) {
        let (tx, rx) = oneshot::channel();
        lock(map).insert(key.clone(), tx);
        (Self { map, key: Some(key) }, rx)
    }
}

impl<K: Eq + std::hash::Hash> Drop for Waiter<'_, K> {
    fn drop(&mut self) {
        if let Some(key) = self.key.take() {
            lock(self.map).remove(&key);
        }
    }
}

impl Gateway {
    /// Says Hello and returns once the host has sent its first `Fleet`.
    pub async fn connect(addr: &str) -> Result<Self> {
        let shared = Arc::new(Shared::new(addr));
        let gateway = Self { shared: Arc::clone(&shared), next_request: Arc::new(AtomicU32::new(1)) };
        link(Arc::clone(&shared)).await?;
        Ok(gateway)
    }

    /// A copy of the fleet as of the last message.
    pub fn fleet(&self) -> FleetView {
        lock(&self.shared.view).clone()
    }

    pub fn events(&self) -> broadcast::Receiver<FleetEvent> {
        self.shared.events.subscribe()
    }

    /// Why the link is down, while it is.
    pub fn closed(&self) -> Option<String> {
        lock(&self.shared.closed).clone()
    }

    fn closed_reason(&self) -> String {
        reason(&self.shared)
    }

    async fn write(&self, msg: &ClientMsg) -> Result<()> {
        let line = encode_line(msg)?;
        let mut writer = self.shared.writer.lock().await;
        if let Some(reason) = self.closed() {
            bail!(reason);
        }
        let Some(writer) = writer.as_mut() else { bail!("{}", self.closed_reason()) };
        writer.write_all(line.as_bytes()).await.context("writing to the gateway")
    }

    /// Sends a message that carries a request id and waits for the reply that
    /// names it, or the `Refused` that turns it away. `None` means no answer
    /// within `within`, which only some messages read as a success.
    async fn ask(&self, within: Duration, build: impl FnOnce(u32) -> ClientMsg) -> Result<Option<ServerMsg>> {
        let request = self.next_request.fetch_add(1, Ordering::Relaxed);
        let (_waiter, reply) = Waiter::open(&self.shared.replies, request);
        let mut refused = self.shared.refused.subscribe();
        self.write(&build(request)).await?;
        tokio::select! {
            reply = reply => reply.map(Some).map_err(|_| anyhow!(self.closed_reason())),
            reason = refused.recv() => Err(anyhow!("the host refused it: {}", reason.unwrap_or_default())),
            _ = tokio::time::sleep(within) => Ok(None),
        }
    }

    async fn call(&self, build: impl FnOnce(u32) -> ClientMsg) -> Result<ServerMsg> {
        match self.ask(CALL_TIMEOUT, build).await? {
            Some(msg) => Ok(msg),
            None => bail!("the host did not answer within {} s", CALL_TIMEOUT.as_secs()),
        }
    }

    /// Prompts an agent. Ok once the host has had time to say it failed.
    pub async fn send(&self, pane: &PaneId, text: &str) -> Result<()> {
        let reply = self.ask(SEND_SETTLE, |request| ClientMsg::Send { pane: pane.clone(), text: text.to_owned(), media: vec![], files: vec![], request: Some(request) }).await?;
        match reply {
            None => Ok(()),
            Some(ServerMsg::SendFailed { reason, .. }) => bail!("not sent: {reason}"),
            Some(other) => bail!("unexpected answer to a send: {other:?}"),
        }
    }

    /// Starts a launcher's agent in a new tab; returns its pane.
    pub async fn start(&self, workspace: &WorkspaceId, kind: &str) -> Result<PaneId> {
        match self.call(|request| ClientMsg::Start { request, workspace: workspace.clone(), kind: kind.to_owned() }).await? {
            ServerMsg::Started { pane, .. } => Ok(pane),
            ServerMsg::StartFailed { reason, .. } => bail!("not started: {reason}"),
            other => bail!("unexpected answer to a start: {other:?}"),
        }
    }

    pub async fn create_workspace(&self, cwd: &str, label: Option<&str>) -> Result<WorkspaceId> {
        match self.call(|request| ClientMsg::CreateWorkspace { request, cwd: cwd.to_owned(), label: label.map(str::to_owned) }).await? {
            ServerMsg::WorkspaceCreated { workspace, .. } => Ok(workspace),
            ServerMsg::CreateWorkspaceFailed { reason, .. } => bail!("no workspace: {reason}"),
            other => bail!("unexpected answer to a new workspace: {other:?}"),
        }
    }

    /// Returns the worktree's workspace and, with `start`, the agent's pane or
    /// why it did not start.
    pub async fn create_worktree(&self, workspace: &WorkspaceId, branch: &str, start: Option<&str>) -> Result<(WorkspaceId, std::result::Result<Option<PaneId>, String>)> {
        let reply = self
            .call(|request| ClientMsg::CreateWorktree { request, workspace: workspace.clone(), branch: branch.to_owned(), base: None, start: start.map(str::to_owned) })
            .await?;
        match reply {
            ServerMsg::WorktreeCreated { workspace, pane, start_failed: None, .. } => Ok((workspace, Ok(pane))),
            ServerMsg::WorktreeCreated { workspace, start_failed: Some(reason), .. } => Ok((workspace, Err(reason))),
            ServerMsg::CreateWorktreeFailed { reason, .. } => bail!("no worktree: {reason}"),
            other => bail!("unexpected answer to a new worktree: {other:?}"),
        }
    }

    pub async fn terminate(&self, pane: &PaneId) -> Result<()> {
        match self.call(|request| ClientMsg::Terminate { request, pane: pane.clone() }).await? {
            ServerMsg::Terminated { .. } => Ok(()),
            ServerMsg::TerminateFailed { reason, .. } => bail!("not closed: {reason}"),
            other => bail!("unexpected answer to a terminate: {other:?}"),
        }
    }

    pub async fn close_workspace(&self, workspace: &WorkspaceId) -> Result<()> {
        match self.call(|request| ClientMsg::CloseWorkspace { request, workspace: workspace.clone() }).await? {
            ServerMsg::WorkspaceClosed { .. } => Ok(()),
            ServerMsg::CloseWorkspaceFailed { reason, .. } => bail!("not closed: {reason}"),
            other => bail!("unexpected answer to a close: {other:?}"),
        }
    }

    /// Interrupts the agent's running turn with its harness's own keys.
    pub async fn stop(&self, pane: &PaneId) -> Result<()> {
        let mut refused = self.shared.refused.subscribe();
        self.write(&ClientMsg::Stop { pane: pane.clone() }).await?;
        match timeout(STOP_SETTLE, refused.recv()).await {
            Ok(Ok(reason)) => bail!("the host refused it: {reason}"),
            _ => Ok(()),
        }
    }

    /// Answers the question shown for `episode`; Ok once the host says it is resolved.
    pub async fn answer(&self, pane: &PaneId, episode: u64, answer: Answer) -> Result<()> {
        let (_waiter, reply) = Waiter::open(&self.shared.resolved, (pane.clone(), episode));
        let mut refused = self.shared.refused.subscribe();
        self.write(&ClientMsg::Answer { pane: pane.clone(), episode, answer }).await?;
        tokio::select! {
            reply = reply => reply.map(|_| ()).map_err(|_| anyhow!(self.closed_reason())),
            reason = refused.recv() => Err(anyhow!("the host refused it: {}", reason.unwrap_or_default())),
            _ = tokio::time::sleep(ANSWER_TIMEOUT) => Err(anyhow!("the question was not resolved within {} s", ANSWER_TIMEOUT.as_secs())),
        }
    }

    /// The pane's whole zen transcript, read through one Watch.
    pub async fn turns(&self, pane: &PaneId) -> Result<Vec<Turn>> {
        let (_waiter, reply) = Waiter::open(&self.shared.turns, pane.clone());
        self.write(&ClientMsg::Watch { pane: pane.clone() }).await?;
        let turns = match timeout(READ_TIMEOUT, reply).await {
            Ok(Ok(ServerMsg::Turns { turns, .. })) => Ok(turns),
            Ok(Ok(other)) => Err(anyhow!("unexpected answer to a watch: {other:?}")),
            Ok(Err(_)) => Err(anyhow!(self.closed_reason())),
            Err(_) => Err(anyhow!("no transcript for {} within {} s (only Hermes, Claude and Codex panes have one)", pane.0, READ_TIMEOUT.as_secs())),
        };
        let unwatch = self.write(&ClientMsg::Unwatch { pane: pane.clone() }).await;
        let turns = turns?;
        unwatch?;
        Ok(turns)
    }

    /// The workspace channel's whole canvas. Uses the live watched copy when
    /// already cached (0 ms), falling back to a one-shot WatchChannel otherwise.
    pub async fn canvas(&self, channel: &ChannelId) -> Result<Canvas> {
        if let Some(cached) = lock(&self.shared.view).canvas(channel).cloned() {
            return Ok(cached);
        }
        let (_waiter, reply) = Waiter::open(&self.shared.canvases, channel.clone());
        self.write(&ClientMsg::WatchChannel { channel: channel.clone() }).await?;
        let canvas = match timeout(READ_TIMEOUT, reply).await {
            Ok(Ok(ServerMsg::Canvas { canvas, .. })) => Ok(canvas),
            Ok(Ok(ServerMsg::ChannelFailed { reason, .. })) => Err(anyhow!("cannot read canvas {}: {reason}", channel.0)),
            Ok(Ok(other)) => Err(anyhow!("unexpected answer to a canvas watch: {other:?}")),
            Ok(Err(_)) => Err(anyhow!(self.closed_reason())),
            Err(_) => Err(anyhow!("no canvas for {} within {} s", channel.0, READ_TIMEOUT.as_secs())),
        };
        let unwatch = self.write(&ClientMsg::UnwatchChannel { channel: channel.clone() }).await;
        let canvas = canvas?;
        unwatch?;
        Ok(canvas)
    }

    pub async fn add_note(&self, channel: &ChannelId, text: &str) -> Result<Option<String>> {
        match self
            .call(|request| ClientMsg::AddNote {
                request,
                channel: channel.clone(),
                text: text.to_owned(),
                media: vec![],
                files: vec![],
                brought: None,
            })
            .await?
        {
            ServerMsg::CanvasActed { id, .. } => Ok(id),
            ServerMsg::CanvasActFailed { reason, .. } => bail!("note not added: {reason}"),
            other => bail!("unexpected answer to add_note: {other:?}"),
        }
    }

    pub async fn note_act(&self, channel: &ChannelId, notes: Vec<String>, act: NoteAct) -> Result<()> {
        match self.call(|request| ClientMsg::NoteAct { request, channel: channel.clone(), notes, act }).await? {
            ServerMsg::CanvasActed { .. } => Ok(()),
            ServerMsg::CanvasActFailed { reason, .. } => bail!("note action failed: {reason}"),
            other => bail!("unexpected answer to note_act: {other:?}"),
        }
    }

    pub async fn goal_act(&self, channel: &ChannelId, goal: &TaskId, act: GoalAct) -> Result<()> {
        match self.call(|request| ClientMsg::GoalAct { request, channel: channel.clone(), goal: goal.clone(), act }).await? {
            ServerMsg::CanvasActed { .. } => Ok(()),
            ServerMsg::CanvasActFailed { reason, .. } => bail!("goal action failed: {reason}"),
            other => bail!("unexpected answer to goal_act: {other:?}"),
        }
    }

    pub async fn think(&self, channel: &ChannelId, kind: ThinkKind, notes: Vec<String>) -> Result<Option<String>> {
        match self.call(|request| ClientMsg::Think { request, channel: channel.clone(), kind, notes }).await? {
            ServerMsg::CanvasActed { id, .. } => Ok(id),
            ServerMsg::CanvasActFailed { reason, .. } => bail!("think failed: {reason}"),
            other => bail!("unexpected answer to think: {other:?}"),
        }
    }

    /// Starts a new goal on the channel's board, optionally gathering existing note ids.
    pub async fn post_goal(&self, channel: &ChannelId, text: &str, notes: Vec<String>) -> Result<String> {
        match self
            .call(|request| ClientMsg::Post {
                request,
                channel: channel.clone(),
                text: text.to_owned(),
                thread: None,
                mentions: vec![],
                media: vec![],
                files: vec![],
                resume: false,
                terms: None,
                agrees: None,
                hardline: None,
                notes,
            })
            .await?
        {
            ServerMsg::Posted { id, .. } => Ok(id),
            ServerMsg::PostFailed { reason, .. } => bail!("goal not started: {reason}"),
            other => bail!("unexpected answer to post: {other:?}"),
        }
    }

    /// Replies in an existing goal or thought thread.
    pub async fn reply_thread(&self, channel: &ChannelId, thread: &str, text: &str) -> Result<String> {
        match self
            .call(|request| ClientMsg::Post {
                request,
                channel: channel.clone(),
                text: text.to_owned(),
                thread: Some(thread.to_owned()),
                mentions: vec![],
                media: vec![],
                files: vec![],
                resume: false,
                terms: None,
                agrees: None,
                hardline: None,
                notes: vec![],
            })
            .await?
        {
            ServerMsg::Posted { id, .. } => Ok(id),
            ServerMsg::PostFailed { reason, .. } => bail!("reply not sent: {reason}"),
            other => bail!("unexpected answer to reply: {other:?}"),
        }
    }

    pub async fn close_goal(&self, channel: &ChannelId, goal: &TaskId) -> Result<()> {
        match self.call(|request| ClientMsg::CloseGoal { request, channel: channel.clone(), goal: goal.clone() }).await? {
            ServerMsg::GoalClosed { .. } => Ok(()),
            ServerMsg::CloseGoalFailed { reason, .. } => bail!("goal not closed: {reason}"),
            other => bail!("unexpected answer to close_goal: {other:?}"),
        }
    }
}

fn reason(shared: &Shared) -> String {
    lock(&shared.closed).clone().unwrap_or_else(|| "the link to the host dropped".to_owned())
}

/// Opens one connection: hello, the fleet it starts with, and the task that
/// reads it until it closes. Boxed so that a link and the retry that opens the
/// next one are not one recursive future type.
fn link(shared: Arc<Shared>) -> Pin<Box<dyn Future<Output = Result<()>> + Send>> {
    Box::pin(async move {
        // Held until this link's fleet is in: a second link would take its writer.
        let _one_at_a_time = shared.linking.lock().await;
        let stream = TcpStream::connect(&shared.addr).await.with_context(|| format!("connecting to the gateway at {}", shared.addr))?;
        let (read, write) = stream.into_split();
        let (ready, ready_rx) = oneshot::channel();
        *lock(&shared.welcome) = Some(ready);
        // A new host process numbers its revisions again, so the old fleet is
        // dropped whole: keeping it would announce finishes the gap never showed.
        *lock(&shared.view) = FleetView::default();
        let hello = encode_line(&ClientMsg::Hello { proto: PROTO_VERSION, client: "conductor".into(), session: None })?;
        {
            let mut slot = shared.writer.lock().await;
            slot.insert(write).write_all(hello.as_bytes()).await.context("writing the gateway hello")?;
        }
        let reading = tokio::spawn(read_until_closed(BufReader::new(read), Arc::clone(&shared)));
        match timeout(READ_TIMEOUT, ready_rx).await {
            Ok(Ok(())) => {
                *lock(&shared.closed) = None;
                // Subscribe to every board channel in the fleet so Canvas state
                // stays live in FleetView without a per-turn WatchChannel roundtrip.
                let channels = lock(&shared.view).channels();
                if !channels.is_empty() {
                    let mut slot = shared.writer.lock().await;
                    if let Some(writer) = slot.as_mut() {
                        for channel in channels {
                            if let Ok(line) = encode_line(&ClientMsg::WatchChannel { channel }) {
                                let _ = writer.write_all(line.as_bytes()).await;
                            }
                        }
                    }
                }
                Ok(())
            }
            Ok(Err(_)) => {
                reading.abort();
                bail!("{}", reason(&shared))
            }
            Err(_) => {
                reading.abort();
                bail!("the gateway at {} sent no fleet within {} s", shared.addr, READ_TIMEOUT.as_secs())
            }
        }
    })
}

/// Reads one connection to its end, then starts the next one if anyone still
/// holds the gateway.
async fn read_until_closed(mut reader: BufReader<OwnedReadHalf>, shared: Arc<Shared>) {
    let mut line = String::new();
    let why = loop {
        line.clear();
        tokio::select! {
            biased;
            _ = shared.gone.notified() => break "voice turned off".to_owned(),
            read = reader.read_line(&mut line) => match read {
                Ok(0) => break "the host closed the gateway connection".to_owned(),
                Err(error) => break format!("reading the gateway: {error}"),
                Ok(_) => {}
            },
        }
        match decode_line::<ServerMsg>(&line) {
            Ok(msg) => dispatch(&shared, msg),
            // A newer host may add messages this build cannot read.
            Err(error) => eprintln!("redil-voice: skipped a gateway line: {error}"),
        }
    };
    mark_down(&shared, why);
    if shared.live.load(Ordering::SeqCst) > 0 {
        tokio::spawn(reconnect(Arc::downgrade(&shared), BACKOFF_FIRST));
    }
}

/// Says why the link is down and fails whatever was waiting on it, so a caller
/// hears that the host is gone instead of waiting out its own timeout.
fn mark_down(shared: &Shared, why: String) {
    let down = format!("the link to the host dropped ({why}); reconnecting");
    eprintln!("[gateway] {down}");
    *lock(&shared.closed) = Some(down);
    lock(&shared.replies).clear();
    lock(&shared.turns).clear();
    lock(&shared.canvases).clear();
    lock(&shared.resolved).clear();
    lock(&shared.welcome).take();
    if let Ok(mut slot) = shared.writer.try_lock() {
        *slot = None;
    }
}

async fn reconnect(shared: Weak<Shared>, mut backoff: Duration) {
    loop {
        tokio::time::sleep(backoff).await;
        let Some(shared) = shared.upgrade() else { return };
        match link(Arc::clone(&shared)).await {
            Ok(()) => {
                eprintln!("[gateway] the host is back");
                return;
            }
            Err(error) => eprintln!("[gateway] still down: {error:#}"),
        }
        backoff = (backoff * 2).min(BACKOFF_MAX);
    }
}

fn dispatch(shared: &Shared, msg: ServerMsg) {
    let events = lock(&shared.view).apply(&msg);
    for event in events {
        let _ = shared.events.send(event);
    }
    let request = match &msg {
        ServerMsg::Fleet(_) => {
            if let Some(ready) = lock(&shared.welcome).take() {
                let _ = ready.send(());
            }
            None
        }
        ServerMsg::Refused { reason } => {
            let _ = shared.refused.send(reason.clone());
            None
        }
        ServerMsg::Resolved { pane, episode } => {
            if let Some(tx) = lock(&shared.resolved).remove(&(pane.clone(), *episode)) {
                let _ = tx.send(msg);
            }
            return;
        }
        ServerMsg::Turns { pane, from: 0, .. } => {
            if let Some(tx) = lock(&shared.turns).remove(pane) {
                let _ = tx.send(msg);
            }
            return;
        }
        ServerMsg::Canvas { channel, .. } | ServerMsg::ChannelFailed { channel, .. } => {
            if let Some(tx) = lock(&shared.canvases).remove(channel) {
                let _ = tx.send(msg);
            }
            return;
        }
        ServerMsg::Started { request, .. }
        | ServerMsg::StartFailed { request, .. }
        | ServerMsg::Terminated { request, .. }
        | ServerMsg::TerminateFailed { request, .. }
        | ServerMsg::WorkspaceClosed { request, .. }
        | ServerMsg::CloseWorkspaceFailed { request, .. }
        | ServerMsg::WorkspaceCreated { request, .. }
        | ServerMsg::CreateWorkspaceFailed { request, .. }
        | ServerMsg::WorktreeCreated { request, .. }
        | ServerMsg::CreateWorktreeFailed { request, .. }
        | ServerMsg::SendFailed { request, .. }
        | ServerMsg::CanvasActed { request, .. }
        | ServerMsg::CanvasActFailed { request, .. }
        | ServerMsg::Posted { request, .. }
        | ServerMsg::PostFailed { request, .. }
        | ServerMsg::GoalClosed { request }
        | ServerMsg::CloseGoalFailed { request, .. } => Some(*request),
        _ => None,
    };
    if let Some(request) = request {
        if let Some(tx) = lock(&shared.replies).remove(&request) {
            let _ = tx.send(msg);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::{AgentStatus, Fleet, Harness, Pane, PaneKind, Question, QuestionKind, Revision, Workspace};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpListener;
    use tokio::time::Instant;

    fn hermes(id: &str, status: AgentStatus) -> Pane {
        Pane {
            id: PaneId(id.into()),
            tab: 1,
            kind: PaneKind::Agent { harness: Harness::Hermes, status, completion_seq: 0, state_change_seq: 1 },
            title: String::new(),
            size: None,
            seen: true,
            subagents: 0,
            member: None,
        }
    }

    fn fleet(revision: u64, panes: Vec<Pane>) -> ServerMsg {
        ServerMsg::Fleet(Fleet {
            revision: Revision(revision),
            workspaces: vec![Workspace {
                id: WorkspaceId("w1".into()),
                label: "lab".into(),
                repo: None,
                linked_worktree: false,
                path: None,
                panes,
                channel: None,
            }],
        })
    }

    /// A gateway that answers Hello with a fleet, then lets the test script the rest.
    async fn fake_host() -> (String, tokio::task::JoinHandle<(Vec<ClientMsg>, tokio::net::TcpStream)>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr").to_string();
        let task = tokio::spawn(async move {
            let mut stream = hello(&listener).await;
            say(stream.get_mut(), fleet(1, vec![hermes("w1:p1", AgentStatus::Working)])).await;
            (vec![ClientMsg::Hello { proto: PROTO_VERSION, client: "conductor".into(), session: None }], stream.into_inner())
        });
        (addr, task)
    }

    /// One connection as the host sees it: the hello it read, then its stream.
    /// Something else that lands on the port (this machine has a probe that
    /// opens every loopback port with an HTTP request) is dropped, as the real
    /// server does, and the next connection is taken.
    async fn hello(listener: &TcpListener) -> BufReader<TcpStream> {
        for _ in 0..8 {
            let (stream, _) = listener.accept().await.expect("accept");
            let mut reader = BufReader::new(stream);
            let mut line = String::new();
            if reader.read_line(&mut line).await.is_err() {
                continue;
            }
            let Ok(ClientMsg::Hello { proto, client, .. }) = decode_line(&line) else { continue };
            assert_eq!((proto, client.as_str()), (PROTO_VERSION, "conductor"), "the hello names the conductor");
            return reader;
        }
        panic!("no hello in eight connections");
    }

    async fn next(stream: &mut BufReader<&mut tokio::net::TcpStream>) -> ClientMsg {
        let mut line = String::new();
        stream.read_line(&mut line).await.expect("read");
        decode_line(&line).expect("decode")
    }

    async fn say(stream: &mut tokio::net::TcpStream, msg: ServerMsg) {
        stream.write_all(encode_line(&msg).expect("encode").as_bytes()).await.expect("write");
    }

    #[tokio::test]
    async fn hello_names_the_conductor_and_the_fleet_arrives_before_connect_returns() {
        let (addr, host) = fake_host().await;
        let gateway = Gateway::connect(&addr).await.expect("connect");
        let (seen, _stream) = host.await.expect("host");
        assert_eq!(seen, [ClientMsg::Hello { proto: PROTO_VERSION, client: "conductor".into(), session: None }]);
        assert!(gateway.fleet().pane(&PaneId("w1:p1".into())).is_some());
    }

    #[tokio::test]
    async fn a_start_returns_the_pane_its_reply_names() {
        let (addr, host) = fake_host().await;
        let gateway = Gateway::connect(&addr).await.expect("connect");
        let (_, mut stream) = host.await.expect("host");
        let call = tokio::spawn(async move { gateway.start(&WorkspaceId("w1".into()), "hermes").await });
        let mut reader = BufReader::new(&mut stream);
        let ClientMsg::Start { request, kind, .. } = next(&mut reader).await else { panic!("expected a start") };
        assert_eq!(kind, "hermes");
        say(&mut stream, ServerMsg::Started { request: request + 100, pane: PaneId("w1:p9".into()) }).await;
        say(&mut stream, ServerMsg::Started { request, pane: PaneId("w1:p2".into()) }).await;
        assert_eq!(call.await.expect("join").expect("started"), PaneId("w1:p2".into()));
    }

    #[tokio::test]
    async fn a_send_fails_only_when_the_host_says_so() {
        let (addr, host) = fake_host().await;
        let gateway = Gateway::connect(&addr).await.expect("connect");
        let (_, mut stream) = host.await.expect("host");
        let pane = PaneId("w1:p1".into());
        let quiet = {
            let gateway = gateway.clone();
            let pane = pane.clone();
            tokio::spawn(async move { gateway.send(&pane, "hola").await })
        };
        let mut reader = BufReader::new(&mut stream);
        assert!(matches!(next(&mut reader).await, ClientMsg::Send { .. }));
        assert!(quiet.await.expect("join").is_ok(), "no SendFailed means sent");
        let failing = tokio::spawn(async move { gateway.send(&pane, "otra").await });
        let mut reader = BufReader::new(&mut stream);
        let ClientMsg::Send { request: Some(request), pane, .. } = next(&mut reader).await else { panic!("expected a send with a request") };
        say(&mut stream, ServerMsg::SendFailed { pane, request, reason: "stayed in the composer".into() }).await;
        let error = failing.await.expect("join").expect_err("failed");
        assert!(error.to_string().contains("stayed in the composer"), "{error}");
    }

    #[tokio::test]
    async fn turns_come_from_one_watch_and_the_pane_is_unwatched_after() {
        let (addr, host) = fake_host().await;
        let gateway = Gateway::connect(&addr).await.expect("connect");
        let (_, mut stream) = host.await.expect("host");
        let pane = PaneId("w1:p1".into());
        let read = {
            let pane = pane.clone();
            tokio::spawn(async move { gateway.turns(&pane).await })
        };
        let mut reader = BufReader::new(&mut stream);
        assert_eq!(next(&mut reader).await, ClientMsg::Watch { pane: pane.clone() });
        let turns = vec![Turn::Agent { text: "listo".into(), complete: true, media: Vec::new() }];
        say(&mut stream, ServerMsg::Turns { pane: pane.clone(), from: 0, turns: turns.clone() }).await;
        let mut reader = BufReader::new(&mut stream);
        assert_eq!(next(&mut reader).await, ClientMsg::Unwatch { pane });
        assert_eq!(read.await.expect("join").expect("turns"), turns);
    }

    #[tokio::test]
    async fn a_dropped_link_fails_the_waiting_call_with_its_reason() {
        let (addr, host) = fake_host().await;
        let gateway = Gateway::connect(&addr).await.expect("connect");
        let (_, stream) = host.await.expect("host");
        let call = {
            let gateway = gateway.clone();
            tokio::spawn(async move { gateway.start(&WorkspaceId("w1".into()), "hermes").await })
        };
        tokio::time::sleep(Duration::from_millis(50)).await;
        drop(stream);
        let error = call.await.expect("join").expect_err("dropped");
        assert!(error.to_string().starts_with("the link to the host dropped"), "{error}");
        assert_eq!(gateway.closed(), Some(error.to_string()), "the call fails with the reason the link ended");
    }

    #[tokio::test]
    async fn a_link_that_drops_takes_the_next_fleet_and_a_question_after_it_is_forwarded() {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr").to_string();
        let (ask_when, asked) = oneshot::channel();
        let host = tokio::spawn(async move {
            let mut first = hello(&listener).await;
            say(first.get_mut(), fleet(1, vec![hermes("w1:p1", AgentStatus::Working)])).await;
            drop(first);
            let mut second = hello(&listener).await;
            say(second.get_mut(), fleet(2, vec![hermes("w1:p9", AgentStatus::Blocked)])).await;
            let _ = asked.await;
            let question = Question { pane: PaneId("w1:p9".into()), episode: 4, text: "¿Ejecuto push?".into(), kind: QuestionKind::Approve { command: None, more: Vec::new() } };
            say(second.get_mut(), ServerMsg::Asked(question.clone())).await;
            second
        });
        let gateway = Gateway::connect(&addr).await.expect("connect");
        let mut events = gateway.events();
        let _ = ask_when.send(());
        let event = timeout(Duration::from_secs(5), events.recv()).await.expect("the reconnect forwards events").expect("an event");
        assert!(matches!(event, FleetEvent::Blocked(_)), "{event:?}");
        assert_eq!(gateway.closed(), None, "the link came back");
        assert!(gateway.fleet().pane(&PaneId("w1:p1".into())).is_none(), "the fresh fleet replaced the old one");
        assert!(gateway.fleet().pane(&PaneId("w1:p9".into())).is_some());
        drop(host);
    }

    #[tokio::test]
    async fn while_the_host_is_gone_a_call_fails_at_once_with_the_reason() {
        let (addr, host) = fake_host().await;
        let gateway = Gateway::connect(&addr).await.expect("connect");
        let (_, stream) = host.await.expect("host");
        drop(stream);
        timeout(Duration::from_secs(5), async {
            while gateway.closed().is_none() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("the gateway notices the host is gone");
        let started = Instant::now();
        let error = gateway.start(&WorkspaceId("w1".into()), "hermes").await.expect_err("no host to ask");
        assert!(started.elapsed() < Duration::from_secs(1), "it does not wait out the call timeout");
        assert!(error.to_string().contains("dropped") && error.to_string().contains("reconnecting"), "{error}");
    }
}
