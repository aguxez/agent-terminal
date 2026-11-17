//! herdr socket API client: one request per connection, JSON object per line.
//!
//! Wire facts this module encodes (herdr 0.9.5, protocol 22):
//! - the socket lives in `~/.config/herdr/sessions/<session>/herdr.sock`, except
//!   the session named `default`, whose socket is `~/.config/herdr/herdr.sock`;
//! - a request is `{"id","method","params"}\n` and the server answers one line
//!   with either `result` or `error`, then closes: one request per connection;
//! - `events.subscribe` keeps the connection and streams `{"event","data"}`
//!   lines. A connection carries exactly one subscription set.

use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;

/// herdr 0.9.5 answers a `recent` read with at most this many lines.
pub const RECENT_LINES: u32 = 1000;

/// Every exchange is bounded: herdr answers from memory in milliseconds, so a
/// call still silent after this long is a server that stopped serving, and the
/// host's refresh runs behind one lock that no client can afford to lose.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);

/// `agent.start` waits for the agent to come up, and herdr is asked for a
/// 30 s startup timeout, so its own answer can take longer than a plain read.
const LAUNCH_TIMEOUT: Duration = Duration::from_secs(40);

/// Refusal codes the host tells apart: a name another agent took, and a fresh
/// tab's shell that is not at its prompt yet.
pub const AGENT_NAME_TAKEN: &str = "agent_name_taken";
pub const AGENT_PANE_BUSY: &str = "agent_pane_busy";
pub const AGENT_NOT_FOUND: &str = "agent_not_found";

/// A refusal herdr itself sent, kept as data so callers can act on its code.
#[derive(Debug, Clone)]
pub struct Refused {
    method: String,
    pub code: String,
    message: String,
}

impl std::fmt::Display for Refused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "herdr {} failed: {} {}", self.method, self.code, self.message)
    }
}

impl std::error::Error for Refused {}

/// The code of herdr's own refusal, when the error is one.
pub fn code_of(error: &anyhow::Error) -> Option<&str> {
    error.downcast_ref::<Refused>().map(|refused| refused.code.as_str())
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct Snapshot {
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub protocol: u32,
    #[serde(default)]
    pub workspaces: Vec<WorkspaceInfo>,
    #[serde(default)]
    pub tabs: Vec<TabInfo>,
    #[serde(default)]
    pub panes: Vec<PaneInfo>,
    #[serde(default)]
    pub layouts: Vec<LayoutSnapshot>,
    #[serde(default)]
    pub agents: Vec<AgentInfo>,
    #[serde(default)]
    pub focused_workspace_id: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct WorkspaceInfo {
    pub workspace_id: String,
    #[serde(default)]
    pub number: u32,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub focused: bool,
    #[serde(default)]
    pub pane_count: u32,
    #[serde(default)]
    pub tab_count: u32,
    #[serde(default)]
    pub active_tab_id: Option<String>,
    #[serde(default)]
    pub agent_status: String,
    #[serde(default)]
    pub worktree: Option<WorkspaceWorktree>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct WorkspaceWorktree {
    #[serde(default)]
    pub repo_key: String,
    #[serde(default)]
    pub repo_name: String,
    #[serde(default)]
    pub repo_root: String,
    #[serde(default)]
    pub checkout_path: String,
    #[serde(default)]
    pub is_linked_worktree: bool,
}

#[derive(Debug, Clone, Deserialize)]
pub struct TabInfo {
    pub tab_id: String,
    pub workspace_id: String,
    #[serde(default)]
    pub number: u32,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub focused: bool,
    #[serde(default)]
    pub pane_count: u32,
    #[serde(default)]
    pub agent_status: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct PaneInfo {
    pub pane_id: String,
    #[serde(default)]
    pub terminal_id: String,
    #[serde(default)]
    pub workspace_id: String,
    #[serde(default)]
    pub tab_id: String,
    #[serde(default)]
    pub focused: bool,
    #[serde(default)]
    pub agent_status: String,
    #[serde(default)]
    pub revision: u64,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub display_agent: Option<String>,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub foreground_cwd: Option<String>,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub terminal_title: Option<String>,
    #[serde(default)]
    pub terminal_title_stripped: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub scroll: Option<PaneScroll>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct PaneScroll {
    #[serde(default)]
    pub offset_from_bottom: u64,
    /// Lines in herdr's host scrollback; alternate-screen rows never enter it.
    #[serde(default)]
    pub max_offset_from_bottom: u64,
    #[serde(default)]
    pub viewport_rows: Option<u32>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct LayoutSnapshot {
    pub workspace_id: String,
    pub tab_id: String,
    #[serde(default)]
    pub zoomed: bool,
    #[serde(default)]
    pub panes: Vec<LayoutPane>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct LayoutPane {
    pub pane_id: String,
    #[serde(default)]
    pub focused: bool,
    #[serde(default)]
    pub rect: Rect,
}

#[derive(Debug, Clone, Copy, Default, Deserialize)]
pub struct Rect {
    #[serde(default)]
    pub x: u64,
    #[serde(default)]
    pub y: u64,
    #[serde(default)]
    pub width: u64,
    #[serde(default)]
    pub height: u64,
}

#[derive(Debug, Clone, Deserialize)]
pub struct AgentInfo {
    pub pane_id: String,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub agent_status: String,
    #[serde(default)]
    pub completion_seq: Option<u64>,
    #[serde(default)]
    pub state_change_seq: u64,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub workspace_id: String,
    #[serde(default)]
    pub tab_id: String,
    #[serde(default)]
    pub terminal_title: Option<String>,
    #[serde(default)]
    pub terminal_title_stripped: Option<String>,
    #[serde(default)]
    pub interactive_ready: bool,
    /// The harness's own session, when herdr's integration reports it.
    #[serde(default)]
    pub agent_session: Option<AgentSession>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct AgentSession {
    pub value: String,
}

/// herdr's own folder: `~/.config/herdr`.
fn config_dir() -> Result<PathBuf> {
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".config")))
        .ok_or_else(|| anyhow!("neither HOME nor XDG_CONFIG_HOME is set"))?;
    Ok(base.join("herdr"))
}

/// herdr's name for the session that runs when none is named.
const DEFAULT_SESSION: &str = "default";

/// Socket path herdr uses for a named session.
pub fn socket_path(session: &str) -> Result<PathBuf> {
    Ok(socket_in(&config_dir()?, session))
}

fn socket_in(dir: &std::path::Path, session: &str) -> PathBuf {
    if session == DEFAULT_SESSION {
        return dir.join("herdr.sock");
    }
    dir.join("sessions").join(session).join("herdr.sock")
}

/// A name a phone may ask for: one folder name under herdr's sessions, never a path.
pub fn is_session_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && !name.starts_with('.')
        && name.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
}

/// Every session herdr has a socket for, running or not, by name; the same set
/// `herdr session list` shows. Which of them answer is for the caller to find out.
pub fn session_names() -> Result<Vec<String>> {
    sessions_in(&config_dir()?)
}

fn sessions_in(dir: &std::path::Path) -> Result<Vec<String>> {
    let mut names = Vec::new();
    if dir.join("herdr.sock").exists() {
        names.push(DEFAULT_SESSION.to_owned());
    }
    let sessions = dir.join("sessions");
    let entries = match std::fs::read_dir(&sessions) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(names),
        Err(error) => return Err(error).with_context(|| format!("reading {}", sessions.display())),
    };
    for entry in entries {
        let entry = entry.with_context(|| format!("reading {}", sessions.display()))?;
        let Some(name) = entry.file_name().to_str().map(str::to_owned) else { continue };
        if is_session_name(&name) && name != DEFAULT_SESSION && entry.path().join("herdr.sock").exists() {
            names.push(name);
        }
    }
    names.sort();
    Ok(names)
}

#[derive(Clone)]
pub struct Client {
    socket: PathBuf,
    seq: Arc<AtomicU64>,
}

impl std::fmt::Debug for Client {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Client").field("socket", &self.socket).finish()
    }
}

impl Client {
    pub fn new(socket: PathBuf) -> Self {
        Self { socket, seq: Arc::new(AtomicU64::new(0)) }
    }

    pub fn for_session(session: &str) -> Result<Self> {
        Ok(Self::new(socket_path(session)?))
    }

    pub fn socket(&self) -> &std::path::Path {
        &self.socket
    }

    async fn connect(&self) -> Result<UnixStream> {
        UnixStream::connect(&self.socket)
            .await
            .with_context(|| format!("connecting to herdr socket {}", self.socket.display()))
    }

    /// One request on its own connection; returns the `result` object.
    pub async fn request(&self, method: &str, params: Value) -> Result<Value> {
        self.request_within(method, params, REQUEST_TIMEOUT).await
    }

    /// Connect, write and read, all inside one deadline: a herdr that stops
    /// answering must fail the call instead of holding it open.
    pub async fn request_within(&self, method: &str, params: Value, limit: Duration) -> Result<Value> {
        match tokio::time::timeout(limit, self.exchange(method, params)).await {
            Ok(answer) => answer,
            Err(_) => Err(anyhow!("herdr did not answer {method} within {}s", limit.as_secs())),
        }
    }

    async fn exchange(&self, method: &str, params: Value) -> Result<Value> {
        let id = format!("at-host:{}", self.seq.fetch_add(1, Ordering::Relaxed));
        let mut line = serde_json::to_string(&json!({ "id": id, "method": method, "params": params }))?;
        line.push('\n');
        let mut stream = self.connect().await?;
        stream.write_all(line.as_bytes()).await?;
        stream.flush().await?;
        let mut reader = BufReader::new(stream);
        let mut response = String::new();
        let read = reader.read_line(&mut response).await?;
        if read == 0 {
            return Err(anyhow!("herdr closed the connection without answering {method}"));
        }
        let value: Value = serde_json::from_str(response.trim_end())
            .with_context(|| format!("herdr sent a non-JSON answer to {method}"))?;
        if let Some(error) = value.get("error") {
            let code = error.get("code").and_then(Value::as_str).unwrap_or("error");
            let message = error.get("message").and_then(Value::as_str).unwrap_or("");
            return Err(anyhow::Error::new(Refused {
                method: method.to_owned(),
                code: code.to_owned(),
                message: message.to_owned(),
            }));
        }
        Ok(value.get("result").cloned().unwrap_or(Value::Null))
    }

    pub async fn call<T: DeserializeOwned>(&self, method: &str, params: Value) -> Result<T> {
        let result = self.request(method, params).await?;
        serde_json::from_value(result).with_context(|| format!("decoding herdr {method} result"))
    }

    pub async fn snapshot(&self) -> Result<Snapshot> {
        let result = self.request("session.snapshot", json!({})).await?;
        let snapshot = result
            .get("snapshot")
            .ok_or_else(|| anyhow!("session.snapshot answer has no snapshot"))?;
        serde_json::from_value(snapshot.clone()).context("decoding herdr session snapshot")
    }

    pub async fn pane(&self, pane_id: &str) -> Result<PaneInfo> {
        let result = self.request("pane.get", json!({ "pane_id": pane_id })).await?;
        let pane = result.get("pane").ok_or_else(|| anyhow!("pane.get answer has no pane"))?;
        serde_json::from_value(pane.clone()).with_context(|| format!("decoding pane.get for {pane_id}"))
    }

    /// The agent herdr reports in a pane right now, with its status and
    /// episode; `None` when the pane holds a shell. Reading it live is how the
    /// host tells a phone's picture from the session's own state.
    pub async fn agent(&self, pane_id: &str) -> Result<Option<AgentInfo>> {
        let result = match self.request("agent.get", json!({ "target": pane_id })).await {
            Ok(result) => result,
            Err(error) if code_of(&error) == Some(AGENT_NOT_FOUND) => return Ok(None),
            Err(error) => return Err(error),
        };
        let agent = result.get("agent").ok_or_else(|| anyhow!("agent.get answer has no agent"))?;
        serde_json::from_value(agent.clone())
            .with_context(|| format!("decoding agent.get for {pane_id}"))
            .map(Some)
    }

    pub async fn pane_text(&self, pane_id: &str) -> Result<String> {
        self.read_text(pane_id, "visible", "text", None).await
    }

    pub async fn pane_ansi(&self, pane_id: &str) -> Result<String> {
        self.read_text(pane_id, "visible", "ansi", None).await
    }

    /// Host scrollback and screen, oldest first, up to [`RECENT_LINES`].
    /// Always ANSI: herdr keeps ANSI reads passive, while a long text read of
    /// an idle alternate-screen agent scrolls the agent with the mouse wheel.
    pub async fn pane_recent_ansi(&self, pane_id: &str) -> Result<String> {
        self.read_text(pane_id, "recent", "ansi", Some(RECENT_LINES)).await
    }

    async fn read_text(&self, pane_id: &str, source: &str, format: &str, lines: Option<u32>) -> Result<String> {
        let mut params = json!({
            "pane_id": pane_id,
            "source": source,
            "format": format,
            "strip_ansi": format == "text",
        });
        if let Some(lines) = lines {
            params["lines"] = json!(lines);
        }
        let result = self.request("pane.read", params).await?;
        result
            .get("read")
            .and_then(|read| read.get("text"))
            .and_then(Value::as_str)
            .map(str::to_owned)
            .ok_or_else(|| anyhow!("pane.read answer has no text"))
    }

    pub async fn send_text(&self, pane_id: &str, text: &str) -> Result<()> {
        self.request("pane.send_text", json!({ "pane_id": pane_id, "text": text }))
            .await
            .map(|_| ())
    }

    pub async fn send_keys(&self, pane_id: &str, keys: &[String]) -> Result<()> {
        self.request("pane.send_keys", json!({ "pane_id": pane_id, "keys": keys }))
            .await
            .map(|_| ())
    }

    /// Raw bytes for a pane, as a terminal would have written them.
    pub async fn send_input(&self, pane_id: &str, text: &str) -> Result<()> {
        self.request("pane.send_input", json!({ "pane_id": pane_id, "text": text }))
            .await
            .map(|_| ())
    }

    /// Prompt a recognised agent (Enter included by herdr).
    pub async fn prompt_agent(&self, target: &str, text: &str) -> Result<()> {
        self.request("agent.prompt", json!({ "target": target, "text": text }))
            .await
            .map(|_| ())
    }

    /// Open a tab in a workspace without moving anyone's focus; returns (tab, root pane).
    pub async fn create_tab(&self, workspace_id: &str, cwd: Option<&str>, label: &str) -> Result<(String, String)> {
        let result = self
            .request(
                "tab.create",
                json!({ "workspace_id": workspace_id, "cwd": cwd, "label": label, "focus": false }),
            )
            .await?;
        let tab = result.pointer("/tab/tab_id").and_then(Value::as_str);
        let pane = result.pointer("/root_pane/pane_id").and_then(Value::as_str);
        match (tab, pane) {
            (Some(tab), Some(pane)) => Ok((tab.to_owned(), pane.to_owned())),
            _ => bail!("tab.create answer has no tab or root pane"),
        }
    }

    /// Launch a supported agent in a pane at its shell prompt. herdr answers
    /// before the agent is ready (`launch_pending`); detection follows, so this
    /// is the one call that may outlast the plain request deadline.
    pub async fn start_agent(&self, name: &str, kind: &str, pane_id: &str, args: &[String]) -> Result<()> {
        self.request_within(
            "agent.start",
            json!({ "name": name, "kind": kind, "pane_id": pane_id, "args": args, "timeout_ms": 30_000 }),
            LAUNCH_TIMEOUT,
        )
        .await
        .map(|_| ())
    }

    /// Open a workspace at `cwd` without moving anyone's focus; returns its id.
    /// herdr falls back to its own folder for a path that is not a directory,
    /// so callers check the folder first.
    pub async fn create_workspace(&self, cwd: &str, label: Option<&str>) -> Result<String> {
        let result = self
            .request("workspace.create", json!({ "cwd": cwd, "label": label, "focus": false }))
            .await?;
        result
            .pointer("/workspace/workspace_id")
            .and_then(Value::as_str)
            .map(str::to_owned)
            .ok_or_else(|| anyhow!("workspace.create answer has no workspace"))
    }

    /// Branch a workspace's checkout into a new git worktree, which herdr opens
    /// as a new workspace in its own folder for it, without moving anyone's
    /// focus; returns (workspace, root pane). Without `base` git branches from HEAD.
    pub async fn create_worktree(&self, workspace_id: &str, branch: &str, base: Option<&str>) -> Result<(String, String)> {
        let mut params = json!({ "workspace_id": workspace_id, "branch": branch, "focus": false });
        if let Some(base) = base {
            params["base"] = json!(base);
        }
        let result = self.request("worktree.create", params).await?;
        let workspace = result.pointer("/workspace/workspace_id").and_then(Value::as_str);
        let pane = result.pointer("/root_pane/pane_id").and_then(Value::as_str);
        match (workspace, pane) {
            (Some(workspace), Some(pane)) => Ok((workspace.to_owned(), pane.to_owned())),
            _ => bail!("worktree.create answer has no workspace or root pane"),
        }
    }

    pub async fn close_workspace(&self, workspace_id: &str) -> Result<()> {
        self.request("workspace.close", json!({ "workspace_id": workspace_id })).await.map(|_| ())
    }

    pub async fn close_tab(&self, tab_id: &str) -> Result<()> {
        self.request("tab.close", json!({ "tab_id": tab_id })).await.map(|_| ())
    }

    /// Ends the pane's process. herdr also closes a tab, then a workspace, the pane leaves empty.
    pub async fn close_pane(&self, pane_id: &str) -> Result<()> {
        self.request("pane.close", json!({ "pane_id": pane_id })).await.map(|_| ())
    }

    /// Subscribe to events. The returned stream carries this connection's events.
    pub async fn subscribe(&self, subscriptions: Vec<Value>) -> Result<EventStream> {
        let id = format!("at-host:{}", self.seq.fetch_add(1, Ordering::Relaxed));
        let mut line = serde_json::to_string(
            &json!({ "id": id, "method": "events.subscribe", "params": { "subscriptions": subscriptions } }),
        )?;
        line.push('\n');
        match tokio::time::timeout(REQUEST_TIMEOUT, self.subscribed(line)).await {
            Ok(stream) => stream,
            Err(_) => Err(anyhow!("herdr did not acknowledge events.subscribe within {}s", REQUEST_TIMEOUT.as_secs())),
        }
    }

    async fn subscribed(&self, line: String) -> Result<EventStream> {
        let stream = self.connect().await?;
        let mut reader = BufReader::new(stream);
        reader.get_mut().write_all(line.as_bytes()).await?;
        reader.get_mut().flush().await?;
        let mut ack = String::new();
        if reader.read_line(&mut ack).await? == 0 {
            return Err(anyhow!("herdr closed the connection before acknowledging events.subscribe"));
        }
        let value: Value = serde_json::from_str(ack.trim_end()).context("decoding events.subscribe ack")?;
        if let Some(error) = value.get("error") {
            let code = error.get("code").and_then(Value::as_str).unwrap_or("error");
            let message = error.get("message").and_then(Value::as_str).unwrap_or("");
            return Err(anyhow::Error::new(Refused {
                method: "events.subscribe".to_owned(),
                code: code.to_owned(),
                message: message.to_owned(),
            }));
        }
        Ok(EventStream { reader })
    }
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

/// A live event subscription.
pub struct EventStream {
    reader: BufReader<UnixStream>,
}

impl EventStream {
    /// Next event name (`pane.agent_status_changed`, ...). Errors when herdr hangs up.
    pub async fn next(&mut self) -> Result<String> {
        let mut line = String::new();
        if self.reader.read_line(&mut line).await? == 0 {
            bail!("herdr event stream closed");
        }
        let value: Value = serde_json::from_str(line.trim_end()).context("decoding herdr event")?;
        value
            .get("event")
            .and_then(Value::as_str)
            .map(str::to_owned)
            .ok_or_else(|| anyhow!("herdr event without a name"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fake_herdr::{FakeHerdr, Reply};

    #[tokio::test]
    async fn a_request_that_is_never_answered_times_out() {
        let fake = FakeHerdr::start(std::sync::Arc::new(|_, _| Reply::Silence));
        let error = fake
            .client()
            .request_within("pane.get", json!({ "pane_id": "w1:p1" }), Duration::from_millis(100))
            .await
            .expect_err("a herdr that never answers must fail the call");
        assert!(format!("{error}").contains("did not answer pane.get"), "{error}");
    }

    #[tokio::test]
    async fn an_agent_get_is_none_for_a_shell_and_carries_the_episode_for_an_agent() {
        let shell = FakeHerdr::start(std::sync::Arc::new(|_, _| Reply::Refused {
            code: AGENT_NOT_FOUND,
            message: "agent target w1:p1 not found",
        }));
        assert!(shell.client().agent("w1:p1").await.expect("read").is_none());

        let agent = FakeHerdr::start(std::sync::Arc::new(|_, _| {
            Reply::Result(json!({ "agent": {
                "pane_id": "w1:p2",
                "agent": "hermes",
                "agent_status": "blocked",
                "state_change_seq": 41,
                "completion_seq": 40,
                "interactive_ready": true,
                "name": "hermes-2",
            }}))
        }));
        let found = agent.client().agent("w1:p2").await.expect("read").expect("an agent");
        assert_eq!(found.agent.as_deref(), Some("hermes"));
        assert_eq!(found.agent_status, "blocked");
        assert_eq!(found.state_change_seq, 41);
        assert_eq!(found.name.as_deref(), Some("hermes-2"));
    }

    #[tokio::test]
    async fn a_refusal_keeps_the_code_callers_switch_on() {
        let fake = FakeHerdr::start(std::sync::Arc::new(|_, _| Reply::Refused {
            code: AGENT_NAME_TAKEN,
            message: "agent name hermes is taken",
        }));
        let error = fake.client().start_agent("hermes", "hermes", "w1:p2", &[]).await.expect_err("refused");
        assert_eq!(code_of(&error), Some(AGENT_NAME_TAKEN));
        assert!(format!("{error}").contains("agent_name_taken"), "{error}");
    }

    #[test]
    fn parses_the_captured_pi_snapshot() {
        let raw = include_str!("../tests/fixtures/pi-snapshot.json");
        let value: Value = serde_json::from_str(raw).expect("fixture is JSON");
        let snapshot: Snapshot =
            serde_json::from_value(value["result"]["snapshot"].clone()).expect("fixture decodes");
        assert_eq!(snapshot.protocol, 22);
        assert!(!snapshot.workspaces.is_empty());
        assert!(!snapshot.panes.is_empty());
        assert!(!snapshot.layouts.is_empty(), "layouts carry pane grid sizes");
        assert!(snapshot.agents.iter().any(|agent| agent.agent.as_deref() == Some("hermes")));
    }

    #[test]
    fn socket_path_is_under_the_session_config_dir() {
        let path = socket_path("pi").expect("path");
        assert!(path.ends_with("herdr/sessions/pi/herdr.sock"), "{}", path.display());
        let default = socket_path("default").expect("path");
        assert!(default.ends_with("herdr/herdr.sock"), "{}", default.display());
    }

    #[test]
    fn sessions_are_the_folders_with_a_socket_plus_the_default() {
        let dir = std::env::temp_dir().join(format!("at-herdr-sessions-{}", std::process::id()));
        for (name, socket) in [("pi", true), ("at-voice-lab", true), ("half-made", false), (".hidden", true)] {
            let folder = dir.join("sessions").join(name);
            std::fs::create_dir_all(&folder).expect("mkdir");
            if socket {
                std::fs::write(folder.join("herdr.sock"), b"").expect("touch");
            }
        }
        assert_eq!(sessions_in(&dir).expect("list"), ["at-voice-lab", "pi"]);
        std::fs::write(dir.join("herdr.sock"), b"").expect("touch");
        assert_eq!(sessions_in(&dir).expect("list"), ["at-voice-lab", "default", "pi"]);
        std::fs::remove_dir_all(&dir).expect("clean");
    }

    #[test]
    fn a_session_name_is_never_a_path() {
        for good in ["pi", "at-voice-lab", "v1.2", "a_b"] {
            assert!(is_session_name(good), "{good}");
        }
        for bad in ["", "..", ".", "../pi", "a/b", "pi\n", "x y", &"a".repeat(65)] {
            assert!(!is_session_name(bad), "{bad:?}");
        }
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
}
