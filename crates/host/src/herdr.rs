//! herdr socket API client: one request per connection, JSON object per line.
//!
//! Wire facts this module encodes (herdr 0.9.5, protocol 22):
//! - the socket lives in `~/.config/herdr/sessions/<session>/herdr.sock`;
//! - a request is `{"id","method","params"}\n` and the server answers one line
//!   with either `result` or `error`, then closes: one request per connection;
//! - `events.subscribe` keeps the connection and streams `{"event","data"}`
//!   lines. A connection carries exactly one subscription set.

use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use anyhow::{anyhow, bail, Context, Result};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;

/// herdr 0.9.5 answers a `recent` read with at most this many lines.
pub const RECENT_LINES: u32 = 1000;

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

/// Socket path herdr uses for a named session.
pub fn socket_path(session: &str) -> Result<PathBuf> {
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".config")))
        .ok_or_else(|| anyhow!("neither HOME nor XDG_CONFIG_HOME is set"))?;
    Ok(base.join("herdr").join("sessions").join(session).join("herdr.sock"))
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
            bail!("herdr closed the connection without answering {method}");
        }
        let value: Value = serde_json::from_str(response.trim_end())
            .with_context(|| format!("herdr sent a non-JSON answer to {method}"))?;
        if let Some(error) = value.get("error") {
            let code = error.get("code").and_then(Value::as_str).unwrap_or("error");
            let message = error.get("message").and_then(Value::as_str).unwrap_or("");
            bail!("herdr {method} failed: {code} {message}");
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
    /// before the agent is ready (`launch_pending`); detection follows.
    pub async fn start_agent(&self, name: &str, kind: &str, pane_id: &str, args: &[String]) -> Result<()> {
        self.request(
            "agent.start",
            json!({ "name": name, "kind": kind, "pane_id": pane_id, "args": args, "timeout_ms": 30_000 }),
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
        let stream = self.connect().await?;
        let mut reader = BufReader::new(stream);
        reader.get_mut().write_all(line.as_bytes()).await?;
        reader.get_mut().flush().await?;
        let mut ack = String::new();
        if reader.read_line(&mut ack).await? == 0 {
            bail!("herdr closed the connection before acknowledging events.subscribe");
        }
        let value: Value = serde_json::from_str(ack.trim_end()).context("decoding events.subscribe ack")?;
        if let Some(error) = value.get("error") {
            let message = error.get("message").and_then(Value::as_str).unwrap_or("");
            bail!("events.subscribe refused: {message}");
        }
        Ok(EventStream { reader })
    }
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
    }
}
