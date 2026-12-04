//! `redil a2a dashboard`: a read-only web view of what agents said to each
//! other, from the board's threads and the host's `a2a.jsonl`.
//!
//! [`build_snapshot`] is pure: board channels, their recent threads and the
//! logged events go in, the shapes the page draws come out. [`serve`] is a
//! small bounded HTTP/1.1 server over them, bound to loopback only; publishing
//! it is `devbox-expose`'s job.

use std::collections::{BTreeMap, BTreeSet};
use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result};
use serde::Serialize;
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Semaphore;

use crate::a2a_events::{self, Event, Logged};
use crate::a2a_log;
use crate::board::channels::finished;
use crate::board::client::{Client, ChannelInfo, Detail, Message, TaskThread};
use crate::board::goals;

pub const PAGE: &str = include_str!("a2a_dashboard.html");

/// The label a task carries when it was sent over `redil a2a`.
const VIA_LABEL: &str = "via";
const VIA_A2A: &str = "a2a";

/// How many of a channel's latest threads one snapshot reads.
const THREADS_PER_CHANNEL: u32 = 200;
/// The newest events the raw view lists.
const MAX_EVENTS: usize = 200;
/// How much of the end of `a2a.jsonl` one read takes.
const MAX_LOG_BYTES: u64 = 16 * 1024 * 1024;
const PREVIEW_CHARS: usize = 160;
const TITLE_CHARS: usize = 80;
const MAX_TEXT_CHARS: usize = 20_000;

const MAX_HEAD: usize = 8 * 1024;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_CONNECTIONS: usize = 32;
const DRAIN: Duration = Duration::from_secs(5);
/// The longest a thread id in a path may be, as the board's own ids are.
const MAX_ID: usize = 64;

/// What the page asks the snapshot to keep.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct Filter {
    pub workspace: Option<String>,
    pub session: Option<String>,
    pub a2a_only: bool,
}

impl Filter {
    /// A query string's `workspace`, `session` and `a2a_only`; anything else is
    /// ignored, and an empty value is no filter.
    pub fn parse(query: &str) -> Self {
        let mut filter = Self::default();
        for pair in query.split('&').filter(|pair| !pair.is_empty()) {
            let (key, value) = pair.split_once('=').unwrap_or((pair, ""));
            let value = percent_decode(value);
            match percent_decode(key).as_str() {
                "workspace" if !value.is_empty() => filter.workspace = Some(value),
                "session" if !value.is_empty() => filter.session = Some(value),
                "a2a_only" => filter.a2a_only = matches!(value.as_str(), "1" | "true" | "yes" | "on"),
                _ => {}
            }
        }
        filter
    }
}

fn percent_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut at = 0;
    while at < bytes.len() {
        match bytes[at] {
            b'+' => out.push(b' '),
            b'%' if at + 2 < bytes.len() && hex(bytes[at + 1]).is_some() && hex(bytes[at + 2]).is_some() => {
                out.push(hex(bytes[at + 1]).unwrap_or(0) << 4 | hex(bytes[at + 2]).unwrap_or(0));
                at += 2;
            }
            byte => out.push(byte),
        }
        at += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex(byte: u8) -> Option<u8> {
    char::from(byte).to_digit(16).and_then(|digit| u8::try_from(digit).ok())
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct DashboardSnapshot {
    pub generated_at: u64,
    pub board_configured: bool,
    /// Why the board could not be read, when it could not; the events are
    /// still there.
    pub board_error: Option<String>,
    pub filter: Filter,
    pub workspaces: Vec<Workspace>,
    pub messages: Vec<AgentMessage>,
    pub events: Vec<EventRow>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Workspace {
    pub name: String,
    /// Threads the board counts, or the ones read, whichever is more.
    pub threads: u64,
    /// Agent messages sent over `redil a2a`.
    pub a2a_count: u32,
    /// Agent messages whose task is not finished.
    pub active_count: u32,
    pub sessions: Vec<Session>,
}

/// A goal's thread and what agents said under it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Session {
    pub goal: String,
    pub title: Option<String>,
    pub agents: Vec<String>,
    pub messages: u32,
    pub active_count: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct AgentMessage {
    pub id: String,
    pub workspace: String,
    pub session: Option<String>,
    pub from: String,
    pub to: Option<String>,
    pub via_a2a: bool,
    pub state: String,
    pub created_at: Option<String>,
    pub preview: String,
    pub text: String,
    pub replies: u32,
    pub last_reply: Option<String>,
    pub result: Option<String>,
    pub reason: Option<String>,
    pub blocked_reason: Option<String>,
    pub events: Vec<EventRow>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct EventRow {
    /// Unix milliseconds.
    pub at: u64,
    pub kind: &'static str,
    pub task: Option<String>,
    pub worker: Option<String>,
    pub from: Option<String>,
    pub to: Option<String>,
    pub state: Option<String>,
    pub channel: Option<String>,
    pub goal: Option<String>,
    /// The line `redil a2a log` shows for it.
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct MessageView {
    pub id: String,
    pub author: String,
    pub created_at: Option<String>,
    pub text: String,
    pub state: Option<String>,
    pub result: Option<String>,
    pub reason: Option<String>,
    pub blocked_reason: Option<String>,
    pub labels: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ThreadDetail {
    pub id: String,
    pub root: Option<MessageView>,
    pub replies: Vec<MessageView>,
    pub events: Vec<EventRow>,
    pub board_error: Option<String>,
}

fn event_task(event: &Event) -> Option<&str> {
    match event {
        Event::LeadRequest { task, .. } | Event::LeadReply { task, .. } => task.as_ref().map(|task| task.0.as_str()),
        Event::Dispatched { task, .. } | Event::TaskState { task, .. } | Event::Settled { task, .. } => Some(task.0.as_str()),
        Event::WorkerStarted { .. } | Event::WorkerGone { .. } => None,
    }
}

fn event_worker(event: &Event) -> Option<&str> {
    match event {
        Event::LeadReply { worker, .. } => worker.as_deref(),
        Event::WorkerStarted { worker, .. } | Event::WorkerGone { worker, .. } | Event::Dispatched { worker, .. } | Event::TaskState { worker, .. } => {
            Some(worker.as_str())
        }
        Event::LeadRequest { .. } | Event::Settled { .. } => None,
    }
}

/// The worker that took a task, as the last event that names one says.
fn event_assignee(event: &Event) -> Option<&str> {
    match event {
        Event::LeadReply { worker, .. } => worker.as_deref(),
        Event::Dispatched { worker, .. } | Event::TaskState { worker, .. } => Some(worker.as_str()),
        _ => None,
    }
}

fn event_row(logged: &Logged) -> EventRow {
    let event = &logged.event;
    let kind = match event {
        Event::LeadRequest { .. } => "lead_request",
        Event::LeadReply { .. } => "lead_reply",
        Event::WorkerStarted { .. } => "worker_started",
        Event::WorkerGone { .. } => "worker_gone",
        Event::Dispatched { .. } => "dispatched",
        Event::TaskState { .. } => "task_state",
        Event::Settled { .. } => "settled",
    };
    let (from, to) = match event {
        Event::LeadRequest { from, to, .. } => (from.clone(), to.clone()),
        Event::LeadReply { from, .. } => (from.clone(), None),
        _ => (None, None),
    };
    let state = match event {
        Event::LeadReply { state, .. } => state.map(|state| a2a_events::state_word(state).to_owned()),
        Event::TaskState { state, .. } | Event::Settled { state, .. } => Some(a2a_events::state_word(*state).to_owned()),
        _ => None,
    };
    let (channel, goal) = match event {
        Event::WorkerStarted { channel, goal, .. } => (Some(channel.clone()), goal.clone()),
        _ => (None, None),
    };
    EventRow {
        at: logged.at,
        kind,
        task: event_task(event).map(str::to_owned),
        worker: event_worker(event).map(str::to_owned),
        from,
        to,
        state,
        channel,
        goal,
        text: event.to_string(),
    }
}

/// `local:user:ada+lead-2` is `lead-2`; a plain actor is its last segment.
fn profile(actor: &str) -> String {
    let tail = actor.rsplit_once('+').map_or(actor, |(_, profile)| profile);
    tail.rsplit(':').next().unwrap_or(tail).to_owned()
}

fn is_profile_actor(actor: &str) -> bool {
    actor.contains('+')
}

fn clip(text: &str, chars: usize) -> String {
    let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
    match flat.char_indices().nth(chars) {
        Some((end, _)) => format!("{}…", &flat[..end]),
        None => flat,
    }
}

fn cap(text: &str) -> String {
    match text.char_indices().nth(MAX_TEXT_CHARS) {
        Some((end, _)) => format!("{}…", &text[..end]),
        None => text.to_owned(),
    }
}

fn title_of(root: &Message) -> Option<String> {
    let line = root.text.lines().map(|line| line.trim_start_matches('#').trim()).find(|line| !line.is_empty())?;
    Some(clip(line, TITLE_CHARS))
}

/// Whether the thread is something agents said to each other: sent over
/// `redil a2a`, or a task an agent profile wrote, holds or was handed.
fn agent_thread(message: &Message) -> (bool, bool) {
    let via = message.labels.get(VIA_LABEL).map(String::as_str) == Some(VIA_A2A);
    let by_agent = message.task.as_ref().is_some_and(|task| {
        message.author.as_ref().is_some_and(|author| author.kind == "agent")
            || message.actor().is_some_and(is_profile_actor)
            || task.by.as_deref().is_some_and(is_profile_actor)
            || task.claim.as_ref().is_some_and(|claim| is_profile_actor(&claim.actor))
            || task.assigned.as_deref().is_some_and(is_profile_actor)
    });
    (via, via || by_agent)
}

fn sender(message: &Message) -> String {
    message
        .actor()
        .or_else(|| message.task.as_ref().and_then(|task| task.by.as_deref()))
        .map(profile)
        .or_else(|| message.author.as_ref().map(|author| author.handle.clone()).filter(|handle| !handle.is_empty()))
        .unwrap_or_else(|| "unknown".to_owned())
}

fn receiver(message: &Message, assignee: Option<&str>) -> Option<String> {
    let task = message.task.as_ref();
    task.and_then(|task| task.claim.as_ref().map(|claim| profile(&claim.actor)))
        .or_else(|| task.and_then(|task| task.assigned.as_deref()).map(profile))
        .or_else(|| assignee.map(str::to_owned))
}

#[derive(Default)]
struct SessionAcc {
    title: Option<String>,
    agents: BTreeSet<String>,
    messages: u32,
    active: u32,
}

#[derive(Default)]
struct WorkspaceAcc {
    threads: u64,
    a2a: u32,
    active: u32,
    sessions: BTreeMap<String, SessionAcc>,
}

/// Combines what the board holds with what the log says.
///
/// `threads` is each channel's recent threads; a channel that only the log
/// names (a worker started in it) is still a workspace. Counts and sessions
/// ignore `filter`, so the workspace list stays whole while the messages and
/// events narrow to it.
pub fn build_snapshot(
    channels: &[ChannelInfo],
    threads: &[(String, Vec<TaskThread>)],
    events: &[Logged],
    filter: &Filter,
    now: u64,
) -> DashboardSnapshot {
    let mut by_task: BTreeMap<&str, Vec<&Logged>> = BTreeMap::new();
    let mut assignee: BTreeMap<&str, &str> = BTreeMap::new();
    for logged in events {
        if let Some(task) = event_task(&logged.event) {
            by_task.entry(task).or_default().push(logged);
            if let Some(worker) = event_assignee(&logged.event) {
                assignee.insert(task, worker);
            }
        }
    }

    let mut workspaces: BTreeMap<String, WorkspaceAcc> = BTreeMap::new();
    for channel in channels {
        workspaces.entry(channel.path.clone()).or_default().threads = channel.threads;
    }
    for logged in events {
        if let Event::WorkerStarted { worker, channel, goal, .. } = &logged.event {
            let workspace = workspaces.entry(channel.clone()).or_default();
            if let Some(goal) = goal {
                workspace.sessions.entry(goal.clone()).or_default().agents.insert(worker.clone());
            }
        }
    }

    let mut all: Vec<AgentMessage> = Vec::new();
    for (name, list) in threads {
        let workspace = workspaces.entry(name.clone()).or_default();
        workspace.threads = workspace.threads.max(list.len() as u64);
        for thread in list {
            let message = &thread.message;
            if goals::is_goal(message) {
                workspace.sessions.entry(message.id.clone()).or_default().title = title_of(message);
                continue;
            }
            let (via_a2a, wanted) = agent_thread(message);
            if !wanted {
                continue;
            }
            let session = goals::goal_label(&message.labels);
            let state = message.task.as_ref().map_or_else(|| "message".to_owned(), |task| task.state.clone());
            let task_events: Vec<EventRow> = by_task.get(message.id.as_str()).map(|rows| rows.iter().map(|row| event_row(row)).collect()).unwrap_or_default();
            let from = sender(message);
            let to = receiver(message, assignee.get(message.id.as_str()).copied());
            let active = message.task.is_some() && !finished(&state);

            workspace.a2a += u32::from(via_a2a);
            workspace.active += u32::from(active);
            if let Some(goal) = &session {
                let acc = workspace.sessions.entry(goal.clone()).or_default();
                acc.messages += 1;
                acc.active += u32::from(active);
                acc.agents.insert(from.clone());
                acc.agents.extend(to.clone());
            }
            let task = message.task.as_ref();
            all.push(AgentMessage {
                id: message.id.clone(),
                workspace: name.clone(),
                session,
                from,
                to,
                via_a2a,
                state,
                created_at: message.created_at.clone(),
                preview: clip(&message.text, PREVIEW_CHARS),
                text: cap(&message.text),
                replies: thread.replies,
                last_reply: thread.last.as_ref().map(|last| clip(&last.text, PREVIEW_CHARS)),
                result: task.and_then(|task| task.result.clone()),
                reason: task.and_then(|task| task.reason.clone()),
                blocked_reason: task.and_then(|task| task.blocked.as_ref()).map(|blocked| blocked.reason.clone()).filter(|reason| !reason.is_empty()),
                events: task_events,
            });
        }
    }

    let in_scope = |message: &AgentMessage| {
        filter.workspace.as_deref().is_none_or(|workspace| workspace == message.workspace)
            && filter.session.as_deref().is_none_or(|session| Some(session) == message.session.as_deref())
    };
    let scoped_tasks: BTreeSet<&str> = all.iter().filter(|message| in_scope(message)).map(|message| message.id.as_str()).collect();
    let mut messages: Vec<AgentMessage> = all.iter().filter(|message| in_scope(message) && (!filter.a2a_only || message.via_a2a)).cloned().collect();
    messages.sort_by_key(|message| std::cmp::Reverse((message.created_at.clone().unwrap_or_default(), message.id.parse::<u64>().unwrap_or(0))));

    let narrowed = filter.workspace.is_some() || filter.session.is_some();
    let mut rows: Vec<EventRow> = events
        .iter()
        .map(event_row)
        .filter(|row| {
            !narrowed
                || row.task.as_deref().is_some_and(|task| scoped_tasks.contains(task))
                || (row.channel.is_some()
                    && filter.workspace.as_deref().is_none_or(|workspace| row.channel.as_deref() == Some(workspace))
                    && filter.session.as_deref().is_none_or(|session| row.goal.as_deref() == Some(session)))
        })
        .collect();
    rows.sort_by_key(|row| std::cmp::Reverse(row.at));
    rows.truncate(MAX_EVENTS);

    let workspaces = workspaces
        .into_iter()
        .map(|(name, acc)| Workspace {
            name,
            threads: acc.threads,
            a2a_count: acc.a2a,
            active_count: acc.active,
            sessions: acc
                .sessions
                .into_iter()
                .map(|(goal, session)| Session { goal, title: session.title, agents: session.agents.into_iter().collect(), messages: session.messages, active_count: session.active })
                .collect(),
        })
        .collect();

    DashboardSnapshot { generated_at: now, board_configured: false, board_error: None, filter: filter.clone(), workspaces, messages, events: rows }
}

fn message_view(message: &Message) -> MessageView {
    let task = message.task.as_ref();
    MessageView {
        id: message.id.clone(),
        author: sender(message),
        created_at: message.created_at.clone(),
        text: cap(&message.text),
        state: task.map(|task| task.state.clone()),
        result: task.and_then(|task| task.result.clone()),
        reason: task.and_then(|task| task.reason.clone()),
        blocked_reason: task.and_then(|task| task.blocked.as_ref()).map(|blocked| blocked.reason.clone()).filter(|reason| !reason.is_empty()),
        labels: message.labels.clone(),
    }
}

/// One thread's root and replies from the board, and the logged events that
/// name its task. `read` is the board's answer, or why there was none.
pub fn build_detail(id: &str, read: Option<Result<&Detail, &str>>, events: &[Logged]) -> ThreadDetail {
    let mut detail = ThreadDetail {
        id: id.to_owned(),
        root: None,
        replies: Vec::new(),
        events: events.iter().filter(|logged| event_task(&logged.event) == Some(id)).map(event_row).collect(),
        board_error: None,
    };
    match read {
        Some(Ok(thread)) => {
            detail.root = Some(message_view(&thread.message));
            detail.replies = thread.replies.iter().map(message_view).collect();
        }
        Some(Err(error)) => detail.board_error = Some(error.to_owned()),
        None => {}
    }
    detail
}

/// Where the dashboard reads from.
pub struct Source {
    client: Option<Client>,
    events: PathBuf,
    timeout: Duration,
}

impl Source {
    pub fn new(client: Option<Client>, events: PathBuf) -> Self {
        Self { client, events, timeout: REQUEST_TIMEOUT }
    }

    /// How long one request may take, head and answer together.
    pub fn with_timeout(self, timeout: Duration) -> Self {
        Self { timeout, ..self }
    }

    async fn read_events(&self) -> Vec<Logged> {
        read_log(&self.events).await.unwrap_or_default()
    }

    pub async fn snapshot(&self, filter: &Filter) -> DashboardSnapshot {
        let events = self.read_events().await;
        let mut threads = Vec::new();
        let mut channels = Vec::new();
        let mut board_error = None;
        if let Some(client) = &self.client {
            match client.channels().await {
                Ok(found) => {
                    for channel in &found {
                        match client.threads(&channel.path, THREADS_PER_CHANNEL).await {
                            Ok(list) => threads.push((channel.path.clone(), list)),
                            Err(error) => board_error = Some(format!("{}: {error:#}", channel.path)),
                        }
                    }
                    channels = found;
                }
                Err(error) => board_error = Some(format!("{error:#}")),
            }
        }
        let mut snapshot = build_snapshot(&channels, &threads, &events, filter, a2a_events::now_ms());
        snapshot.board_configured = self.client.is_some();
        snapshot.board_error = board_error;
        snapshot
    }

    pub async fn thread(&self, id: &str) -> ThreadDetail {
        let events = self.read_events().await;
        match &self.client {
            Some(client) => match client.thread(id).await {
                Ok(detail) => build_detail(id, Some(Ok(&detail)), &events),
                Err(error) => build_detail(id, Some(Err(&format!("{error:#}"))), &events),
            },
            None => build_detail(id, None, &events),
        }
    }
}

/// The events at the end of the log; a log not written yet has none.
async fn read_log(path: &Path) -> Result<Vec<Logged>> {
    let mut file = match tokio::fs::File::open(path).await {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error).with_context(|| format!("opening {}", path.display())),
    };
    let len = file.metadata().await?.len();
    let start = len.saturating_sub(MAX_LOG_BYTES);
    file.seek(std::io::SeekFrom::Start(start)).await?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).await?;
    let text = String::from_utf8_lossy(&bytes);
    let text = match (start, text.split_once('\n')) {
        (0, _) => text.as_ref(),
        (_, Some((_, rest))) => rest,
        (_, None) => "",
    };
    Ok(a2a_log::parse(text).0)
}

struct Response {
    status: &'static str,
    content_type: &'static str,
    body: Vec<u8>,
}

impl Response {
    fn text(status: &'static str, body: &str) -> Self {
        Self { status, content_type: "text/plain; charset=utf-8", body: body.as_bytes().to_vec() }
    }

    fn json<T: Serialize>(value: &T) -> Self {
        match serde_json::to_vec(value) {
            Ok(body) => Self { status: "200 OK", content_type: "application/json", body },
            Err(_) => Self::text("500 Internal Server Error", "could not encode the answer\n"),
        }
    }
}

fn plain_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= MAX_ID && id.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

async fn route(source: &Source, method: &str, target: &str) -> Response {
    if method != "GET" {
        return Response::text("405 Method Not Allowed", "GET only\n");
    }
    let (path, query) = target.split_once('?').unwrap_or((target, ""));
    match path {
        "/" => Response { status: "200 OK", content_type: "text/html; charset=utf-8", body: PAGE.as_bytes().to_vec() },
        "/healthz" => Response::text("200 OK", "ok\n"),
        "/api/snapshot" => Response::json(&source.snapshot(&Filter::parse(query)).await),
        _ => match path.strip_prefix("/api/thread/") {
            Some(id) if plain_id(id) => Response::json(&source.thread(id).await),
            Some(_) => Response::text("400 Bad Request", "not a thread id\n"),
            None => Response::text("404 Not Found", "not found\n"),
        },
    }
}

/// The request line's method and target, from a head read so far; `None` until
/// the blank line that ends the head has arrived.
fn request_line(head: &[u8]) -> Option<(String, String)> {
    let end = head.windows(4).position(|window| window == b"\r\n\r\n")?;
    let text = String::from_utf8_lossy(&head[..end]);
    let mut words = text.lines().next().unwrap_or_default().split_whitespace();
    Some((words.next().unwrap_or_default().to_owned(), words.next().unwrap_or_default().to_owned()))
}

async fn read_head(stream: &mut TcpStream) -> Result<Option<Vec<u8>>> {
    let mut head = Vec::with_capacity(1024);
    let mut chunk = [0_u8; 1024];
    loop {
        let read = stream.read(&mut chunk).await?;
        if read == 0 {
            return Ok(None);
        }
        head.extend_from_slice(&chunk[..read]);
        if head.len() > MAX_HEAD || head.windows(4).any(|window| window == b"\r\n\r\n") {
            return Ok(Some(head));
        }
    }
}

async fn answer(stream: &mut TcpStream, response: &Response) -> std::io::Result<()> {
    let head = format!(
        "HTTP/1.1 {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n",
        response.status,
        response.content_type,
        response.body.len()
    );
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(&response.body).await?;
    stream.shutdown().await
}

async fn handle(mut stream: TcpStream, source: Arc<Source>) {
    let served = tokio::time::timeout(source.timeout, async {
        let response = match read_head(&mut stream).await {
            Ok(Some(head)) if head.len() > MAX_HEAD => Response::text("431 Request Header Fields Too Large", "head too large\n"),
            Ok(Some(head)) => match request_line(&head) {
                Some((method, target)) if target.starts_with('/') => route(&source, &method, &target).await,
                _ => Response::text("400 Bad Request", "bad request\n"),
            },
            Ok(None) | Err(_) => return,
        };
        let _ = answer(&mut stream, &response).await;
    })
    .await;
    if served.is_err() {
        let _ = answer(&mut stream, &Response::text("408 Request Timeout", "timed out\n")).await;
    }
}

/// Serves until `shutdown` resolves, then waits briefly for the requests in
/// flight. The listener's address is the caller's to choose: `run` binds
/// loopback only.
pub async fn serve(listener: TcpListener, source: Arc<Source>, shutdown: impl Future<Output = ()>) {
    let permits = Arc::new(Semaphore::new(MAX_CONNECTIONS));
    tokio::pin!(shutdown);
    loop {
        tokio::select! {
            () = &mut shutdown => break,
            accepted = listener.accept() => {
                let Ok((stream, _)) = accepted else { continue };
                let Ok(permit) = permits.clone().try_acquire_owned() else { continue };
                let source = source.clone();
                tokio::spawn(async move {
                    handle(stream, source).await;
                    drop(permit);
                });
            }
        }
    }
    let all = u32::try_from(MAX_CONNECTIONS).unwrap_or(u32::MAX);
    let _ = tokio::time::timeout(DRAIN, permits.acquire_many(all)).await;
}

/// What `redil a2a dashboard` was asked.
#[derive(Debug, Clone)]
pub struct Config {
    pub port: u16,
    pub board_url: Option<String>,
    pub file: PathBuf,
}

async fn terminated() {
    let mut term = match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
        Ok(term) => term,
        Err(_) => return std::future::pending().await,
    };
    tokio::select! {
        _ = tokio::signal::ctrl_c() => {}
        _ = term.recv() => {}
    }
}

/// Binds `127.0.0.1:<port>` and serves until Ctrl-C or SIGTERM.
pub async fn run(config: Config) -> Result<()> {
    let client = match &config.board_url {
        Some(url) => Some(Client::open(url, None).await.with_context(|| format!("opening the board at {url}"))?.client),
        None => None,
    };
    let listener = TcpListener::bind(("127.0.0.1", config.port)).await.with_context(|| format!("binding 127.0.0.1:{}", config.port))?;
    let bound = listener.local_addr()?;
    println!("a2a dashboard on http://{bound} (events: {})", config.file.display());
    serve(listener, Arc::new(Source::new(client, config.file)), terminated()).await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_a2a::{TaskId, TaskState};

    fn thread(json: &str) -> TaskThread {
        serde_json::from_str(json).expect("a thread")
    }

    fn goal_root(id: &str, text: &str) -> TaskThread {
        thread(&format!(
            r#"{{"message":{{"id":"{id}","channel":"ws","text":{text:?},"labels":{{"goal":"{id}"}},"task":{{"state":"claimed","by":"local:user:ada"}},"created_at":"2026-12-01T10:00:00Z"}},"replies":0,"last":null}}"#
        ))
    }

    fn a2a_task(id: &str, goal: &str, state: &str, by: &str, extra: &str) -> TaskThread {
        thread(&format!(
            r#"{{"message":{{"id":"{id}","channel":"ws","text":"do {id}\nsecond line","labels":{{"goal":"{goal}","via":"a2a"}},"by":{{"actor":"{by}"}},"created_at":"2026-12-01T10:{id}:00Z","task":{{"state":"{state}","by":"{by}"{extra}}}}},"replies":2,"last":{{"id":"x","text":"done it"}}}}"#
        ))
    }

    fn logged(at: u64, event: Event) -> Logged {
        Logged { at, event }
    }

    fn tid(id: &str) -> TaskId {
        TaskId(id.into())
    }

    fn info(path: &str, threads: u64) -> ChannelInfo {
        ChannelInfo { path: path.into(), last_index: None, messages: 0, threads }
    }

    type Fixture = (Vec<ChannelInfo>, Vec<(String, Vec<TaskThread>)>, Vec<Logged>);

    fn fixture() -> Fixture {
        let human = thread(r#"{"message":{"id":"70","channel":"ws","text":"plain human task","by":{"actor":"local:user:ada"},"task":{"state":"ready","by":"local:user:ada"}},"replies":0,"last":null}"#);
        let by_agent_no_via = thread(
            r#"{"message":{"id":"71","channel":"ws","text":"agent made this","labels":{"goal":"40"},"by":{"actor":"local:user:ada+hermes-2"},"created_at":"2026-12-01T11:00:00Z","task":{"state":"blocked","by":"local:user:ada+hermes-2","blocked":{"reason":"needs a key"}}},"replies":0,"last":null}"#,
        );
        let reply_only_via = thread(
            r#"{"message":{"id":"72","channel":"ws","text":"a note","labels":{"via":"a2a"},"created_at":"2026-12-01T12:00:00Z"},"replies":0,"last":null}"#,
        );
        let ws = vec![
            goal_root("40", "# Ship the dashboard\nmore"),
            a2a_task("5", "40", "completed", "local:user:ada+lead-1", r#","claim":{"actor":"local:user:ada+codex-3","until":"x"},"result":"ok""#),
            a2a_task("6", "40", "working", "local:user:ada+lead-1", r#","for":"local:user:ada+hermes-9""#),
            a2a_task("7", "41", "ready", "local:user:ada+lead-2", ""),
            human,
            by_agent_no_via,
            reply_only_via,
        ];
        let other = vec![thread(r#"{"message":{"id":"90","channel":"side","text":"by hand","by":{"actor":"local:user:ada"},"task":{"state":"ready"}},"replies":0,"last":null}"#)];
        let events = vec![
            logged(1_000, Event::WorkerStarted { worker: "codex-3".into(), kind: "codex".into(), goal: Some("40".into()), channel: "ws".into() }),
            logged(2_000, Event::Dispatched { worker: "codex-3".into(), kind: "codex".into(), task: tid("5") }),
            logged(3_000, Event::Settled { task: tid("5"), state: TaskState::Completed, ms_since_dispatch: Some(5) }),
            logged(4_000, Event::Dispatched { worker: "hermes-9".into(), kind: "hermes".into(), task: tid("7") }),
            logged(5_000, Event::WorkerStarted { worker: "hermes-4".into(), kind: "hermes".into(), goal: None, channel: "log-only".into() }),
        ];
        (vec![info("ws", 3), info("side", 1), info("quiet", 0)], vec![("ws".into(), ws), ("side".into(), other)], events)
    }

    fn snapshot(filter: &Filter) -> DashboardSnapshot {
        let (channels, threads, events) = fixture();
        build_snapshot(&channels, &threads, &events, filter, 9_000)
    }

    fn ids(snapshot: &DashboardSnapshot) -> Vec<&str> {
        snapshot.messages.iter().map(|message| message.id.as_str()).collect()
    }

    #[test]
    fn agent_messages_are_via_a2a_or_agent_tasks_never_goal_roots_or_human_tasks() {
        let snapshot = snapshot(&Filter::default());
        assert_eq!(ids(&snapshot), ["72", "71", "7", "6", "5"], "newest first; the root 40, human 70 and 90 are not agent messages");
    }

    #[test]
    fn a_message_names_who_sent_it_and_who_took_it() {
        let snapshot = snapshot(&Filter::default());
        let row = |id: &str| snapshot.messages.iter().find(|message| message.id == id).expect("a row");
        let done = row("5");
        assert_eq!((done.from.as_str(), done.to.as_deref()), ("lead-1", Some("codex-3")), "a claim names the worker");
        assert_eq!(done.result.as_deref(), Some("ok"));
        assert_eq!((done.preview.as_str(), done.replies, done.last_reply.as_deref()), ("do 5 second line", 2, Some("done it")));
        assert!(done.text.contains('\n'), "the full text keeps its lines");
        assert_eq!(row("6").to.as_deref(), Some("hermes-9"), "an assignment names it");
        assert_eq!(row("7").to.as_deref(), Some("hermes-9"), "else the worker the log dispatched it to");
        let held = row("71");
        assert!(!held.via_a2a);
        assert_eq!((held.state.as_str(), held.blocked_reason.as_deref(), held.from.as_str()), ("blocked", Some("needs a key"), "hermes-2"));
        assert_eq!((row("72").state.as_str(), row("72").session.as_deref()), ("message", None));
    }

    #[test]
    fn a_message_carries_the_logged_events_of_its_task() {
        let snapshot = snapshot(&Filter::default());
        let done = snapshot.messages.iter().find(|message| message.id == "5").expect("a row");
        let kinds: Vec<&str> = done.events.iter().map(|row| row.kind).collect();
        assert_eq!(kinds, ["dispatched", "settled"]);
        assert_eq!(done.events[1].state.as_deref(), Some("completed"));
        assert!(snapshot.messages.iter().find(|message| message.id == "6").expect("a row").events.is_empty());
    }

    #[test]
    fn workspaces_come_from_channels_and_from_the_log_alone() {
        let snapshot = snapshot(&Filter::default());
        let names: Vec<&str> = snapshot.workspaces.iter().map(|workspace| workspace.name.as_str()).collect();
        assert_eq!(names, ["log-only", "quiet", "side", "ws"]);
        let ws = snapshot.workspaces.iter().find(|workspace| workspace.name == "ws").expect("ws");
        assert_eq!(ws.threads, 7, "the threads read when the board counts fewer");
        assert_eq!((ws.a2a_count, ws.active_count), (4, 3), "4 via a2a (5, 6, 7, 72); 6, 7 and the held 71 are not finished");
        let side = snapshot.workspaces.iter().find(|workspace| workspace.name == "side").expect("side");
        assert_eq!((side.threads, side.a2a_count, side.active_count), (1, 0, 0));
        let quiet = snapshot.workspaces.iter().find(|workspace| workspace.name == "quiet").expect("quiet");
        assert_eq!((quiet.threads, quiet.sessions.len()), (0, 0));
    }

    #[test]
    fn sessions_group_by_goal_with_a_title_agents_and_counts() {
        let snapshot = snapshot(&Filter::default());
        let ws = snapshot.workspaces.iter().find(|workspace| workspace.name == "ws").expect("ws");
        let goals: Vec<&str> = ws.sessions.iter().map(|session| session.goal.as_str()).collect();
        assert_eq!(goals, ["40", "41"]);
        let forty = &ws.sessions[0];
        assert_eq!(forty.title.as_deref(), Some("Ship the dashboard"));
        assert_eq!(forty.agents, ["codex-3", "hermes-2", "hermes-9", "lead-1"]);
        assert_eq!((forty.messages, forty.active_count), (3, 2));
        let forty_one = &ws.sessions[1];
        assert_eq!((forty_one.title.as_deref(), forty_one.messages, forty_one.agents.as_slice()), (None, 1, ["hermes-9".to_owned(), "lead-2".to_owned()].as_slice()));
    }

    #[test]
    fn a_goal_a_worker_started_for_is_a_session_before_it_has_messages() {
        let channels = [info("ws", 0)];
        let events = [logged(1, Event::WorkerStarted { worker: "codex-1".into(), kind: "codex".into(), goal: Some("8".into()), channel: "ws".into() })];
        let snapshot = build_snapshot(&channels, &[], &events, &Filter::default(), 2);
        assert_eq!(snapshot.workspaces[0].sessions, [Session { goal: "8".into(), title: None, agents: vec!["codex-1".into()], messages: 0, active_count: 0 }]);
    }

    #[test]
    fn filters_narrow_messages_by_workspace_session_and_via() {
        let by = |query: &str| ids(&snapshot(&Filter::parse(query))).into_iter().map(str::to_owned).collect::<Vec<_>>();
        assert_eq!(by("workspace=ws&session=40"), ["71", "6", "5"]);
        assert_eq!(by("session=41"), ["7"]);
        assert_eq!(by("workspace=side"), Vec::<String>::new());
        assert_eq!(by("a2a_only=1"), ["72", "7", "6", "5"], "71 is an agent's task but not sent over a2a");
        assert_eq!(by("workspace=ws&session=40&a2a_only=1"), ["6", "5"]);
        let narrowed = snapshot(&Filter::parse("workspace=ws"));
        assert_eq!(narrowed.workspaces.len(), 4, "the workspace list stays whole while the left pane narrows");
        assert_eq!(narrowed.filter.workspace.as_deref(), Some("ws"));
    }

    #[test]
    fn events_are_newest_first_capped_and_narrowed_to_the_scope() {
        let all = snapshot(&Filter::default());
        let ats: Vec<u64> = all.events.iter().map(|row| row.at).collect();
        assert_eq!(ats, [5_000, 4_000, 3_000, 2_000, 1_000]);
        assert_eq!(all.events[0].text, "worker_started hermes-4 kind=hermes channel=log-only");

        let session = snapshot(&Filter::parse("workspace=ws&session=40"));
        let ats: Vec<u64> = session.events.iter().map(|row| row.at).collect();
        assert_eq!(ats, [3_000, 2_000, 1_000], "task 5's events and the worker started for goal 40");

        let many: Vec<Logged> = (0..500).map(|at| logged(at, Event::WorkerGone { worker: "w".into(), why: "x".into() })).collect();
        let capped = build_snapshot(&[], &[], &many, &Filter::default(), 1);
        assert_eq!((capped.events.len(), capped.events[0].at, capped.events[199].at), (200, 499, 300));
    }

    #[test]
    fn an_empty_board_and_log_make_an_empty_snapshot() {
        let snapshot = build_snapshot(&[], &[], &[], &Filter::default(), 3);
        assert_eq!((snapshot.generated_at, snapshot.workspaces.len(), snapshot.messages.len(), snapshot.events.len()), (3, 0, 0, 0));
    }

    #[test]
    fn long_text_is_clipped_in_the_preview_only() {
        let long = "word ".repeat(200);
        let task = thread(&format!(r#"{{"message":{{"id":"3","channel":"ws","text":{long:?},"labels":{{"via":"a2a"}}}},"replies":0,"last":null}}"#));
        let snapshot = build_snapshot(&[], &[("ws".into(), vec![task])], &[], &Filter::default(), 1);
        let message = &snapshot.messages[0];
        assert!(message.preview.chars().count() <= PREVIEW_CHARS + 1 && message.preview.ends_with('…'), "{}", message.preview);
        assert_eq!(message.text, long);
    }

    #[test]
    fn the_query_is_decoded_and_unknown_keys_are_ignored() {
        assert_eq!(Filter::parse(""), Filter::default());
        let filter = Filter::parse("workspace=agent%2Dterminal&session=40&a2a_only=true&junk=1&x");
        assert_eq!(filter, Filter { workspace: Some("agent-terminal".into()), session: Some("40".into()), a2a_only: true });
        assert_eq!(Filter::parse("workspace=my+space%2Fx&a2a_only=0").workspace.as_deref(), Some("my space/x"));
        assert_eq!(Filter::parse("workspace=&session=").workspace, None);
        assert!(!Filter::parse("a2a_only=no").a2a_only);
        assert_eq!(Filter::parse("workspace=%zz%4").workspace.as_deref(), Some("%zz%4"), "a bad escape stays as typed");
        assert_eq!(Filter::parse("workspace=%C3%A9").workspace.as_deref(), Some("é"));
    }

    #[test]
    fn a_detail_has_the_root_the_replies_and_the_events_of_its_task() {
        let detail: Detail = serde_json::from_str(
            r#"{"message":{"id":"5","channel":"ws","text":"root","by":{"actor":"local:user:ada+lead-1"},"task":{"state":"completed","result":"ok"}},"replies":[{"id":"6","re":"5","text":"answer","by":{"actor":"local:user:ada+codex-3"}}]}"#,
        )
        .expect("a detail");
        let (_, _, events) = fixture();
        let built = build_detail("5", Some(Ok(&detail)), &events);
        assert_eq!(built.root.as_ref().map(|root| (root.author.as_str(), root.result.as_deref())), Some(("lead-1", Some("ok"))));
        assert_eq!(built.replies.iter().map(|reply| (reply.author.as_str(), reply.text.as_str())).collect::<Vec<_>>(), [("codex-3", "answer")]);
        assert_eq!(built.events.len(), 2);
        assert_eq!(build_detail("5", Some(Err("down")), &events).board_error.as_deref(), Some("down"));
        let none = build_detail("5", None, &[]);
        assert_eq!((none.root, none.replies.len(), none.board_error), (None, 0, None));
    }

    #[tokio::test]
    async fn the_log_is_read_from_a_file_and_a_missing_one_is_empty() {
        let dir = std::env::temp_dir().join(format!("a2a-dash-log-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a dir");
        assert!(read_log(&dir.join("nope.jsonl")).await.expect("missing is empty").is_empty());
        let path = dir.join("a2a.jsonl");
        std::fs::write(&path, "{\"at\":1,\"event\":\"worker_gone\",\"worker\":\"w\",\"why\":\"x\"}\nnot json\n\n").expect("a log");
        assert_eq!(read_log(&path).await.expect("read").len(), 1, "a broken line is skipped");
        let _ = std::fs::remove_dir_all(&dir);
    }

    async fn fetch(port: u16, request: &str) -> String {
        let mut stream = TcpStream::connect(("127.0.0.1", port)).await.expect("connect");
        stream.write_all(request.as_bytes()).await.expect("send");
        let mut out = Vec::new();
        let _ = stream.read_to_end(&mut out).await;
        String::from_utf8_lossy(&out).into_owned()
    }

    async fn get(port: u16, target: &str) -> String {
        fetch(port, &format!("GET {target} HTTP/1.1\r\nHost: localhost\r\n\r\n")).await
    }

    fn body(response: &str) -> &str {
        response.split_once("\r\n\r\n").map_or("", |(_, body)| body)
    }

    async fn started(source: Source) -> (u16, tokio::sync::oneshot::Sender<()>, tokio::task::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("a port");
        let addr = listener.local_addr().expect("its address");
        assert!(addr.ip().is_loopback(), "the dashboard binds loopback only");
        let (stop, stopped) = tokio::sync::oneshot::channel::<()>();
        let task = tokio::spawn(serve(listener, Arc::new(source), async move {
            let _ = stopped.await;
        }));
        (addr.port(), stop, task)
    }

    /// A board answering the routes the dashboard reads.
    async fn fake_board() -> String {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("a port");
        let port = listener.local_addr().expect("port").port();
        tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else { return };
                tokio::spawn(async move {
                    let mut buffer = vec![0_u8; 8192];
                    let Ok(read) = socket.read(&mut buffer).await else { return };
                    let request = String::from_utf8_lossy(&buffer[..read]).into_owned();
                    let target = request.split_whitespace().nth(1).unwrap_or("/").to_owned();
                    let (status, body) = match target.split('?').next().unwrap_or("/") {
                        "/api/board" => ("200 OK", format!(r#"{{"version":"{}","url":"x","audience":"x"}}"#, crate::board::WRITTEN_FOR)),
                        "/api/board/me" => ("200 OK", r#"{"actor":"local:user:ada","principal":"local:user:ada","handle":"ada"}"#.to_owned()),
                        "/api/board/channels" => ("200 OK", r#"{"channels":[{"path":"ws","threads":2}],"next":null}"#.to_owned()),
                        "/api/board/threads" => (
                            "200 OK",
                            r##"{"threads":[{"message":{"id":"40","channel":"ws","text":"# Goal forty","labels":{"goal":"40"},"task":{"state":"claimed"}},"replies":0,"last":null},{"message":{"id":"5","channel":"ws","text":"sent over a2a","labels":{"goal":"40","via":"a2a"},"by":{"actor":"local:user:ada+lead-1"},"task":{"state":"working","by":"local:user:ada+lead-1"}},"replies":1,"last":null}]}"##.to_owned(),
                        ),
                        "/api/board/messages/5" => (
                            "200 OK",
                            r#"{"message":{"id":"5","channel":"ws","text":"sent over a2a","task":{"state":"working"}},"replies":[{"id":"6","re":"5","text":"on it"}]}"#.to_owned(),
                        ),
                        _ => ("404 Not Found", r#"{"error":{"code":"not_found","message":"nope"}}"#.to_owned()),
                    };
                    let answer = format!("HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}", body.len());
                    let _ = socket.write_all(answer.as_bytes()).await;
                });
            }
        });
        format!("http://127.0.0.1:{port}/api/board")
    }

    #[tokio::test]
    async fn the_server_answers_the_page_the_health_check_and_the_snapshot() {
        let dir = std::env::temp_dir().join(format!("a2a-dash-srv-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a dir");
        let log = dir.join("a2a.jsonl");
        let line = serde_json::to_string(&logged(7, Event::Dispatched { worker: "codex-3".into(), kind: "codex".into(), task: tid("5") })).expect("a line");
        std::fs::write(&log, format!("{line}\n")).expect("a log");
        let client = Client::open(&fake_board().await, Some("t".into())).await.expect("a board").client;
        let (port, stop, task) = started(Source::new(Some(client), log)).await;

        let page = get(port, "/").await;
        assert!(page.starts_with("HTTP/1.1 200 OK"), "{page}");
        assert!(page.contains("Content-Type: text/html; charset=utf-8"), "{page}");
        assert!(body(&page).contains("<title>a2a</title>"));
        let health = get(port, "/healthz").await;
        assert!(health.starts_with("HTTP/1.1 200 OK") && body(&health) == "ok\n", "{health}");

        let response = get(port, "/api/snapshot?workspace=ws&a2a_only=1").await;
        assert!(response.contains("Cache-Control: no-store"), "{response}");
        assert!(response.contains("Content-Type: application/json"), "{response}");
        let snapshot: serde_json::Value = serde_json::from_str(body(&response)).expect("json");
        assert_eq!(snapshot["board_configured"], true);
        assert_eq!(snapshot["board_error"], serde_json::Value::Null);
        assert_eq!(snapshot["messages"][0]["id"], "5");
        assert_eq!(snapshot["messages"][0]["to"], "codex-3", "the log says who took it");
        assert_eq!(snapshot["messages"][0]["events"][0]["kind"], "dispatched");
        assert_eq!(snapshot["workspaces"][0]["sessions"][0]["title"], "Goal forty");
        assert_eq!(snapshot["events"].as_array().map(Vec::len), Some(1));
        let none = get(port, "/api/snapshot?workspace=elsewhere").await;
        let none: serde_json::Value = serde_json::from_str(body(&none)).expect("json");
        assert_eq!(none["messages"].as_array().map(Vec::len), Some(0));

        let thread = get(port, "/api/thread/5").await;
        let thread: serde_json::Value = serde_json::from_str(body(&thread)).expect("json");
        assert_eq!(thread["root"]["text"], "sent over a2a");
        assert_eq!(thread["replies"][0]["text"], "on it");
        assert_eq!(thread["events"][0]["worker"], "codex-3");
        let missing = get(port, "/api/thread/99").await;
        let missing: serde_json::Value = serde_json::from_str(body(&missing)).expect("json");
        assert!(missing["board_error"].as_str().is_some_and(|error| error.contains("not_found") || error.contains("nope")), "{missing}");

        let _ = stop.send(());
        tokio::time::timeout(Duration::from_secs(10), task).await.expect("shuts down").expect("joined");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn without_a_board_the_snapshot_is_the_log_and_says_so() {
        let dir = std::env::temp_dir().join(format!("a2a-dash-nb-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a dir");
        let (port, stop, task) = started(Source::new(None, dir.join("absent.jsonl"))).await;
        let snapshot: serde_json::Value = serde_json::from_str(body(&get(port, "/api/snapshot").await)).expect("json");
        assert_eq!((snapshot["board_configured"].clone(), snapshot["messages"].as_array().map(Vec::len)), (false.into(), Some(0)));
        let thread: serde_json::Value = serde_json::from_str(body(&get(port, "/api/thread/5").await)).expect("json");
        assert_eq!(thread["root"], serde_json::Value::Null);
        let _ = stop.send(());
        let _ = task.await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn the_server_refuses_what_it_does_not_serve() {
        let (port, stop, task) = started(Source::new(None, PathBuf::from("/nonexistent/a2a.jsonl"))).await;
        assert!(get(port, "/nope").await.starts_with("HTTP/1.1 404"));
        assert!(get(port, "/api/thread/a%2Fb").await.starts_with("HTTP/1.1 400"));
        assert!(get(port, "/api/thread/..").await.starts_with("HTTP/1.1 400"));
        assert!(fetch(port, "POST /api/snapshot HTTP/1.1\r\n\r\n").await.starts_with("HTTP/1.1 405"));
        assert!(fetch(port, "garbage\r\n\r\n").await.starts_with("HTTP/1.1 400"));
        let big = format!("GET / HTTP/1.1\r\nX-Pad: {}\r\n\r\n", "a".repeat(MAX_HEAD + 100));
        assert!(fetch(port, &big).await.starts_with("HTTP/1.1 431"));
        let endless = format!("GET / HTTP/1.1\r\nX-Pad: {}", "a".repeat(MAX_HEAD + 100));
        assert!(fetch(port, &endless).await.starts_with("HTTP/1.1 431"), "a head that never ends is cut at the cap");
        let _ = stop.send(());
        let _ = task.await;
    }

    #[tokio::test]
    async fn a_client_that_never_finishes_its_head_is_timed_out() {
        let (port, stop, task) = started(Source::new(None, PathBuf::from("/nonexistent/a2a.jsonl")).with_timeout(Duration::from_millis(200))).await;
        let mut stream = TcpStream::connect(("127.0.0.1", port)).await.expect("connect");
        stream.write_all(b"GET / HTTP/1.1\r\n").await.expect("a partial head");
        let mut out = Vec::new();
        let _ = stream.read_to_end(&mut out).await;
        assert!(String::from_utf8_lossy(&out).starts_with("HTTP/1.1 408"), "{}", String::from_utf8_lossy(&out));
        let _ = stop.send(());
        let _ = task.await;
    }
}
