//! The conductor's connection to the host's gateway: the same line protocol
//! the phone speaks, introduced as `client: "conductor"`. It never sends
//! `Opened`: only the phone marks an agent seen.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use at_proto::{decode_line, encode_line, Answer, ClientMsg, PaneId, ServerMsg, Turn, WorkspaceId, PROTO_VERSION};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::tcp::OwnedWriteHalf;
use tokio::net::TcpStream;
use tokio::sync::{broadcast, oneshot, Mutex as AsyncMutex};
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

type Waiters<K> = Mutex<HashMap<K, oneshot::Sender<ServerMsg>>>;

struct Shared {
    view: Mutex<FleetView>,
    events: broadcast::Sender<FleetEvent>,
    refused: broadcast::Sender<String>,
    replies: Waiters<u32>,
    turns: Waiters<PaneId>,
    resolved: Waiters<(PaneId, u64)>,
    welcome: Mutex<Option<oneshot::Sender<()>>>,
    closed: Mutex<Option<String>>,
}

#[derive(Clone)]
pub struct Gateway {
    shared: Arc<Shared>,
    writer: Arc<AsyncMutex<OwnedWriteHalf>>,
    next_request: Arc<AtomicU32>,
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Gateway {
    /// Says Hello and returns once the host has sent its first `Fleet`.
    pub async fn connect(addr: &str) -> Result<Self> {
        let stream = TcpStream::connect(addr).await.with_context(|| format!("connecting to the gateway at {addr}"))?;
        let (read, write) = stream.into_split();
        let (events, _) = broadcast::channel(64);
        let (refused, _) = broadcast::channel(16);
        let (ready_tx, ready_rx) = oneshot::channel();
        let shared = Arc::new(Shared {
            view: Mutex::new(FleetView::default()),
            events,
            refused,
            replies: Mutex::new(HashMap::new()),
            turns: Mutex::new(HashMap::new()),
            resolved: Mutex::new(HashMap::new()),
            welcome: Mutex::new(Some(ready_tx)),
            closed: Mutex::new(None),
        });
        let gateway = Self { shared: shared.clone(), writer: Arc::new(AsyncMutex::new(write)), next_request: Arc::new(AtomicU32::new(1)) };
        gateway.write(&ClientMsg::Hello { proto: PROTO_VERSION, client: "conductor".into() }).await?;
        tokio::spawn(read_loop(BufReader::new(read), shared));
        match timeout(READ_TIMEOUT, ready_rx).await {
            Ok(Ok(())) => Ok(gateway),
            Ok(Err(_)) => Err(anyhow!(gateway.closed_reason())),
            Err(_) => bail!("the gateway at {addr} sent no fleet within {}s", READ_TIMEOUT.as_secs()),
        }
    }

    /// A copy of the fleet as of the last message.
    pub fn fleet(&self) -> FleetView {
        lock(&self.shared.view).clone()
    }

    pub fn events(&self) -> broadcast::Receiver<FleetEvent> {
        self.shared.events.subscribe()
    }

    /// Why the connection ended, once it has.
    pub fn closed(&self) -> Option<String> {
        lock(&self.shared.closed).clone()
    }

    fn closed_reason(&self) -> String {
        self.closed().unwrap_or_else(|| "the link to the host dropped".to_owned())
    }

    async fn write(&self, msg: &ClientMsg) -> Result<()> {
        if let Some(reason) = self.closed() {
            bail!(reason);
        }
        let line = encode_line(msg)?;
        let mut writer = self.writer.lock().await;
        writer.write_all(line.as_bytes()).await.context("writing to the gateway")
    }

    /// Sends a message that carries a request id and waits for the reply that
    /// names it, or the `Refused` that turns it away.
    async fn call(&self, build: impl FnOnce(u32) -> ClientMsg) -> Result<ServerMsg> {
        let request = self.next_request.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        lock(&self.shared.replies).insert(request, tx);
        let mut refused = self.shared.refused.subscribe();
        let result = async {
            self.write(&build(request)).await?;
            tokio::select! {
                reply = rx => reply.map_err(|_| anyhow!(self.closed_reason())),
                reason = refused.recv() => Err(anyhow!("the host refused it: {}", reason.unwrap_or_default())),
                _ = tokio::time::sleep(CALL_TIMEOUT) => Err(anyhow!("the host did not answer within {}s", CALL_TIMEOUT.as_secs())),
            }
        }
        .await;
        lock(&self.shared.replies).remove(&request);
        result
    }

    /// Prompts an agent. Ok once the host has had time to say it failed.
    pub async fn send(&self, pane: &PaneId, text: &str) -> Result<()> {
        let reply = timeout(SEND_SETTLE, self.call(|request| ClientMsg::Send { pane: pane.clone(), text: text.to_owned(), media: vec![], request: Some(request) })).await;
        match reply {
            Err(_) => Ok(()),
            Ok(Err(error)) => Err(error),
            Ok(Ok(ServerMsg::SendFailed { reason, .. })) => bail!("not sent: {reason}"),
            Ok(Ok(other)) => bail!("unexpected answer to a send: {other:?}"),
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
        let key = (pane.clone(), episode);
        let (tx, rx) = oneshot::channel();
        lock(&self.shared.resolved).insert(key.clone(), tx);
        let mut refused = self.shared.refused.subscribe();
        let result = async {
            self.write(&ClientMsg::Answer { pane: pane.clone(), episode, answer }).await?;
            tokio::select! {
                reply = rx => reply.map(|_| ()).map_err(|_| anyhow!(self.closed_reason())),
                reason = refused.recv() => Err(anyhow!("the host refused it: {}", reason.unwrap_or_default())),
                _ = tokio::time::sleep(ANSWER_TIMEOUT) => Err(anyhow!("the question was not resolved within {}s", ANSWER_TIMEOUT.as_secs())),
            }
        }
        .await;
        lock(&self.shared.resolved).remove(&key);
        result
    }

    /// The pane's whole zen transcript, read through one Watch.
    pub async fn turns(&self, pane: &PaneId) -> Result<Vec<Turn>> {
        let (tx, rx) = oneshot::channel();
        lock(&self.shared.turns).insert(pane.clone(), tx);
        let result = async {
            self.write(&ClientMsg::Watch { pane: pane.clone() }).await?;
            match timeout(READ_TIMEOUT, rx).await {
                Ok(Ok(ServerMsg::Turns { turns, .. })) => Ok(turns),
                Ok(Ok(other)) => bail!("unexpected answer to a watch: {other:?}"),
                Ok(Err(_)) => Err(anyhow!(self.closed_reason())),
                Err(_) => bail!("no transcript for {} within {}s (only Hermes, Claude and Codex panes have one)", pane.0, READ_TIMEOUT.as_secs()),
            }
        }
        .await;
        lock(&self.shared.turns).remove(pane);
        let unwatch = self.write(&ClientMsg::Unwatch { pane: pane.clone() }).await;
        let turns = result?;
        unwatch?;
        Ok(turns)
    }
}

async fn read_loop(mut reader: BufReader<tokio::net::tcp::OwnedReadHalf>, shared: Arc<Shared>) {
    let mut line = String::new();
    let reason = loop {
        line.clear();
        match reader.read_line(&mut line).await {
            Ok(0) => break "the host closed the gateway connection".to_owned(),
            Err(error) => break format!("reading the gateway: {error}"),
            Ok(_) => {}
        }
        match decode_line::<ServerMsg>(&line) {
            Ok(msg) => dispatch(&shared, msg),
            // A newer host may add messages this build cannot read.
            Err(error) => eprintln!("redil-voice: skipped a gateway line: {error}"),
        }
    };
    *lock(&shared.closed) = Some(reason);
    lock(&shared.replies).clear();
    lock(&shared.turns).clear();
    lock(&shared.resolved).clear();
    lock(&shared.welcome).take();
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
        | ServerMsg::SendFailed { request, .. } => Some(*request),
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
    use at_proto::{AgentStatus, Fleet, Harness, Pane, PaneKind, Revision, Workspace};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpListener;

    fn hermes(id: &str, status: AgentStatus) -> Pane {
        Pane {
            id: PaneId(id.into()),
            tab: 1,
            kind: PaneKind::Agent { harness: Harness::Hermes, status, completion_seq: 0, state_change_seq: 1 },
            title: String::new(),
            size: None,
            seen: true,
            subagents: 0,
        }
    }

    /// A gateway that answers Hello with a fleet, then lets the test script the rest.
    async fn fake_host() -> (String, tokio::task::JoinHandle<(Vec<ClientMsg>, tokio::net::TcpStream)>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr").to_string();
        let task = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.expect("accept");
            let mut stream = BufReader::new(stream);
            let mut line = String::new();
            stream.read_line(&mut line).await.expect("hello");
            let hello: ClientMsg = decode_line(&line).expect("decode hello");
            let fleet = ServerMsg::Fleet(Fleet {
                revision: Revision(1),
                workspaces: vec![Workspace {
                    id: WorkspaceId("w1".into()),
                    label: "lab".into(),
                    repo: None,
                    linked_worktree: false,
                    path: None,
                    panes: vec![hermes("w1:p1", AgentStatus::Working)],
                }],
            });
            stream.get_mut().write_all(encode_line(&fleet).expect("encode").as_bytes()).await.expect("write");
            (vec![hello], stream.into_inner())
        });
        (addr, task)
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
        assert_eq!(seen, [ClientMsg::Hello { proto: PROTO_VERSION, client: "conductor".into() }]);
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
        let turns = vec![Turn::Agent { text: "listo".into(), complete: true }];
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
        assert_eq!(gateway.closed(), Some(error.to_string()), "the call fails with the reason the link ended");
    }
}
