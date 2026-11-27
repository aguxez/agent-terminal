//! herdr-core (`hc`) client: JSON-RPC 2.0 over the core's Unix socket.
//!
//! Wire facts this module encodes (hc 0.1.21, protocol generation 1):
//! - the socket is `$HC_SOCKET`, else `$XDG_RUNTIME_DIR/herdr-core/<session>.sock`;
//! - plain mode is one JSON-RPC message per line; this client opens one
//!   connection per request, like the herdr client;
//! - `events.subscribe` keeps its connection and streams notifications;
//! - raw input has no plain-mode method: it goes as DATA on an attach channel,
//!   which needs framed mode (`[channel u32 LE][kind u8][len u32 LE][payload]`);
//! - status is whatever the program reported through OSC 7501, or null.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::net::unix::OwnedWriteHalf;
use tokio::net::UnixStream;
use tokio::sync::mpsc;

use crate::board::Binding;
use crate::runtime::{
    shell_word, Episode, Refusal, Refused, RuntimeAgent, RuntimeFleet, RuntimeLayout, RuntimeLayoutPane, RuntimePane, RuntimeTab,
    RuntimeWorkspace, Status as RuntimeStatus,
};

const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);

/// Labels the host puts on terminals it starts; core never interprets them.
pub const WORKSPACE_LABEL: &str = "workspace";
pub const AGENT_LABEL: &str = "agent";
/// The name the host gave an agent it started; core's own `name` stays unset.
pub const NAME_LABEL: &str = "name";

pub const FRAME_DATA: u8 = 0;
pub const FRAME_CREDIT: u8 = 1;
pub const FRAME_CLOSE: u8 = 2;
pub const FRAME_RESIZE: u8 = 3;

/// Core's size for a terminal nobody views (`headless`, default 200x120). It
/// says nothing about a screen, so it is not reported as the pane's size.
const HEADLESS: (u16, u16) = (200, 120);

/// Programs the host recognises from a terminal's command line.
const AGENTS: [&str; 4] = ["hermes", "claude", "codex", "agy"];

#[derive(Debug, Clone, Deserialize)]
pub struct Terminal {
    pub address: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub cwd: String,
    #[serde(default)]
    pub argv: Vec<String>,
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub status: Option<Status>,
    #[serde(default)]
    pub status_ms: Option<u64>,
    #[serde(default)]
    pub turn: u64,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub cols: u16,
    #[serde(default)]
    pub rows: u16,
    #[serde(default)]
    pub foreground: Option<Foreground>,
    #[serde(default)]
    pub labels: BTreeMap<String, String>,
    /// The terminal that started this one (`t3`), set once at start.
    #[serde(default)]
    pub parent: Option<String>,
    #[serde(default)]
    pub reported: bool,
    #[serde(default)]
    pub created_ms: u64,
}

/// One OSC 7501 root record, in the program's own words.
#[derive(Debug, Clone, Deserialize)]
pub struct Status {
    pub state: String,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub msg: String,
    #[serde(default)]
    pub app: String,
    /// The harness's own session id, when it reports one: on core this is the
    /// only thing that ties a terminal to one transcript.
    #[serde(default)]
    pub id: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct Foreground {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub argv: Vec<String>,
    #[serde(default)]
    pub cwd: String,
}

#[derive(Deserialize)]
struct List {
    terminals: Vec<Terminal>,
}

#[derive(Deserialize)]
struct Read {
    text: String,
}

pub fn socket_path(session: &str) -> Result<PathBuf> {
    if let Some(socket) = std::env::var_os("HC_SOCKET").filter(|value| !value.is_empty()) {
        return Ok(PathBuf::from(socket));
    }
    let run = std::env::var_os("XDG_RUNTIME_DIR").ok_or_else(|| anyhow!("XDG_RUNTIME_DIR is not set"))?;
    Ok(PathBuf::from(run).join("herdr-core").join(format!("{session}.sock")))
}

#[derive(Clone)]
pub struct Client {
    socket: PathBuf,
    seq: Arc<AtomicU64>,
}

impl std::fmt::Debug for Client {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("hc::Client").field("socket", &self.socket).finish()
    }
}

impl Client {
    pub fn new(socket: PathBuf) -> Self {
        Self { socket, seq: Arc::new(AtomicU64::new(1)) }
    }

    pub fn socket(&self) -> &Path {
        &self.socket
    }

    async fn connect(&self) -> Result<UnixStream> {
        UnixStream::connect(&self.socket)
            .await
            .with_context(|| format!("connecting to herdr-core socket {}", self.socket.display()))
    }

    fn message(&self, method: &str, params: Value) -> (u64, String) {
        let id = self.seq.fetch_add(1, Ordering::Relaxed);
        (id, json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params }).to_string())
    }

    pub async fn request(&self, method: &str, params: Value) -> Result<Value> {
        match tokio::time::timeout(REQUEST_TIMEOUT, self.exchange(method, params)).await {
            Ok(answer) => answer,
            Err(_) => Err(anyhow!("herdr-core did not answer {method} within {}s", REQUEST_TIMEOUT.as_secs())),
        }
    }

    async fn exchange(&self, method: &str, params: Value) -> Result<Value> {
        let (_, mut line) = self.message(method, params);
        line.push('\n');
        let mut stream = self.connect().await?;
        stream.write_all(line.as_bytes()).await?;
        stream.flush().await?;
        let mut reader = BufReader::new(stream);
        let mut answer = String::new();
        if reader.read_line(&mut answer).await? == 0 {
            bail!("herdr-core closed the connection without answering {method}");
        }
        let value: Value =
            serde_json::from_str(answer.trim_end()).with_context(|| format!("herdr-core sent a non-JSON answer to {method}"))?;
        result_of(method, value)
    }

    async fn call<T: DeserializeOwned>(&self, method: &str, params: Value) -> Result<T> {
        let result = self.request(method, params).await?;
        serde_json::from_value(result).with_context(|| format!("decoding hc {method} result"))
    }

    /// Live terminals.
    pub async fn list(&self) -> Result<Vec<Terminal>> {
        Ok(self.call::<List>("terminal.list", json!({})).await?.terminals)
    }

    pub async fn get(&self, terminal: &str) -> Result<Terminal> {
        self.call("terminal.get", json!({ "terminal": terminal })).await
    }

    /// The screen only: asking for history can make core scroll a full-screen
    /// app to collect it, which is input to the program.
    pub async fn screen(&self, terminal: &str) -> Result<String> {
        Ok(self.call::<Read>("terminal.read", json!({ "terminal": terminal, "lines": 0 })).await?.text)
    }

    pub async fn keys(&self, terminal: &str, keys: &[String]) -> Result<()> {
        self.request("terminal.keys", json!({ "terminal": terminal, "keys": keys })).await.map(drop)
    }

    /// Paste and submit; core refuses a program that reported itself blocked.
    pub async fn send(&self, terminal: &str, text: &str) -> Result<()> {
        self.request("terminal.send", json!({ "terminal": terminal, "text": text })).await.map(drop)
    }

    pub async fn run(
        &self,
        argv: Option<&[String]>,
        cwd: Option<&str>,
        labels: &[(&str, &str)],
        parent: Option<&str>,
    ) -> Result<Terminal> {
        let mut params = json!({ "labels": label_map(labels) });
        if let Some(argv) = argv {
            params["argv"] = json!(argv);
        }
        if let Some(cwd) = cwd {
            params["cwd"] = json!(cwd);
        }
        if let Some(parent) = parent {
            params["parent"] = json!(parent);
        }
        self.call("terminal.run", params).await
    }

    pub async fn label(&self, terminal: &str, labels: &[(&str, &str)]) -> Result<()> {
        self.request("terminal.label", json!({ "terminal": terminal, "labels": label_map(labels) })).await.map(drop)
    }

    pub async fn kill(&self, terminal: &str) -> Result<()> {
        self.request("terminal.kill", json!({ "terminal": terminal })).await.map(drop)
    }

    /// Write bytes to the program as typed, through a short attach at the
    /// terminal's current size, so a person viewing it keeps their size.
    pub async fn type_raw(&self, terminal: &str, bytes: &[u8]) -> Result<()> {
        let typed = async {
            let size = self.get(terminal).await?;
            let mut attached = self.attach(terminal, size.cols, size.rows).await?;
            attached.write(FRAME_DATA, bytes).await?;
            attached.write(FRAME_CLOSE, &[]).await?;
            while let Some(frame) = attached.frames.recv().await {
                if frame.channel == attached.channel && frame.kind == FRAME_CLOSE {
                    return Ok(());
                }
            }
            bail!("herdr-core hung up before taking input for {terminal}")
        };
        match tokio::time::timeout(REQUEST_TIMEOUT, typed).await {
            Ok(done) => done,
            Err(_) => Err(anyhow!("herdr-core did not take input for {terminal} within {}s", REQUEST_TIMEOUT.as_secs())),
        }
    }

    /// Attach as a viewer of `terminal` at `cols`x`rows`: frames arrive on
    /// `frames` (first paint, then live output), input goes through `write`.
    pub async fn attach(&self, terminal: &str, cols: u16, rows: u16) -> Result<Attached> {
        let mut stream = self.connect().await?;
        let (_, mut hello) = self.message("hello", json!({ "framed": true }));
        hello.push('\n');
        stream.write_all(hello.as_bytes()).await?;
        read_line_unbuffered(&mut stream).await?;
        let (mut reader, mut writer) = stream.into_split();
        let (id, attach) =
            self.message("terminal.attach", json!({ "terminal": terminal, "cols": cols.max(1), "rows": rows.max(1) }));
        write_frame(&mut writer, 0, FRAME_DATA, attach.as_bytes()).await?;
        let channel = loop {
            let frame = read_frame(&mut reader).await?;
            if frame.channel != 0 || frame.kind != FRAME_DATA {
                continue;
            }
            let message: Value = serde_json::from_slice(&frame.payload).context("decoding hc attach answer")?;
            if message.get("id").and_then(Value::as_u64) != Some(id) {
                continue;
            }
            let result = result_of("terminal.attach", message)?;
            break result
                .get("channel")
                .and_then(Value::as_u64)
                .and_then(|channel| u32::try_from(channel).ok())
                .ok_or_else(|| anyhow!("hc attach answered without a channel"))?;
        };
        // Frames are read on a task of their own: a frame read raced in a
        // select! and dropped halfway would lose the rest of the stream.
        let (sender, frames) = mpsc::channel(64);
        tokio::spawn(async move {
            while let Ok(frame) = read_frame(&mut reader).await {
                if sender.send(frame).await.is_err() {
                    return;
                }
            }
        });
        Ok(Attached { channel, writer, frames })
    }

    pub async fn subscribe(&self) -> Result<EventStream> {
        let (_, mut line) = self.message("events.subscribe", json!({}));
        line.push('\n');
        let mut stream = self.connect().await?;
        stream.write_all(line.as_bytes()).await?;
        stream.flush().await?;
        let mut reader = BufReader::new(stream);
        let mut answer = String::new();
        if reader.read_line(&mut answer).await? == 0 {
            bail!("herdr-core closed the event subscription");
        }
        let value: Value = serde_json::from_str(answer.trim_end()).context("decoding hc subscribe answer")?;
        result_of("events.subscribe", value)?;
        Ok(EventStream { reader })
    }
}

/// The API takes labels as an object; `key=value` is only the CLI's spelling.
fn label_map(labels: &[(&str, &str)]) -> Value {
    Value::Object(labels.iter().map(|(key, value)| ((*key).to_owned(), json!(value))).collect())
}

fn result_of(method: &str, value: Value) -> Result<Value> {
    if let Some(error) = value.get("error") {
        let kind = error.pointer("/data/kind").and_then(Value::as_str).unwrap_or("error");
        let message = error.get("message").and_then(Value::as_str).unwrap_or("");
        return Err(anyhow::Error::new(Refused::new(
            Refusal::of_code(kind),
            format!("hc {method} failed: {message} ({kind})"),
        )));
    }
    Ok(value.get("result").cloned().unwrap_or(Value::Null))
}

/// The hello answer arrives before framing starts; a buffered reader could
/// swallow the first frame with it.
async fn read_line_unbuffered(stream: &mut UnixStream) -> Result<()> {
    let mut byte = [0u8; 1];
    loop {
        if stream.read(&mut byte).await? == 0 {
            bail!("herdr-core closed the connection during hello");
        }
        if byte[0] == b'\n' {
            return Ok(());
        }
    }
}

async fn write_frame<W: AsyncWrite + Unpin>(stream: &mut W, channel: u32, kind: u8, payload: &[u8]) -> Result<()> {
    let len = u32::try_from(payload.len()).context("frame payload too large")?;
    let mut frame = Vec::with_capacity(9 + payload.len());
    frame.extend_from_slice(&channel.to_le_bytes());
    frame.push(kind);
    frame.extend_from_slice(&len.to_le_bytes());
    frame.extend_from_slice(payload);
    stream.write_all(&frame).await?;
    stream.flush().await?;
    Ok(())
}

async fn read_frame<R: AsyncRead + Unpin>(stream: &mut R) -> Result<Frame> {
    let mut head = [0u8; 9];
    stream.read_exact(&mut head).await?;
    let channel = u32::from_le_bytes([head[0], head[1], head[2], head[3]]);
    let len = u32::from_le_bytes([head[5], head[6], head[7], head[8]]) as usize;
    let mut payload = vec![0u8; len];
    stream.read_exact(&mut payload).await?;
    Ok(Frame { channel, kind: head[4], payload })
}

/// One framed-mode frame.
#[derive(Debug)]
pub struct Frame {
    pub channel: u32,
    pub kind: u8,
    pub payload: Vec<u8>,
}

/// A viewer's attach: its stream channel, the write half, and every frame read.
pub struct Attached {
    pub channel: u32,
    writer: OwnedWriteHalf,
    pub frames: mpsc::Receiver<Frame>,
}

impl Attached {
    /// A frame of `kind` on this attach's channel.
    pub async fn write(&mut self, kind: u8, payload: &[u8]) -> Result<()> {
        write_frame(&mut self.writer, self.channel, kind, payload).await
    }
}

/// A live notification stream.
pub struct EventStream {
    reader: BufReader<UnixStream>,
}

impl EventStream {
    /// Next notification's method (`event`, `heartbeat`, `missed`).
    pub async fn next(&mut self) -> Result<String> {
        let mut line = String::new();
        if self.reader.read_line(&mut line).await? == 0 {
            bail!("herdr-core event stream closed");
        }
        let value: Value = serde_json::from_str(line.trim_end()).context("decoding hc event")?;
        Ok(value.get("method").and_then(Value::as_str).unwrap_or("").to_owned())
    }
}

/// The agent a terminal runs: the host's label, the program's own 7501
/// `app`, or a known program name in its command line or foreground.
pub fn agent_of(terminal: &Terminal) -> Option<String> {
    if let Some(agent) = terminal.labels.get(AGENT_LABEL).filter(|agent| !agent.is_empty()) {
        return Some(agent.clone());
    }
    let app = terminal.status.as_ref().map(|status| status.app.to_lowercase()).unwrap_or_default();
    if app.contains("antigravity") {
        return Some("agy".to_owned());
    }
    if let Some(known) = AGENTS.iter().find(|known| app.contains(*known)) {
        return Some((*known).to_owned());
    }
    let programs = terminal
        .argv
        .first()
        .into_iter()
        .chain(terminal.foreground.iter().flat_map(|foreground| foreground.argv.first()))
        .chain(terminal.foreground.iter().map(|foreground| &foreground.name));
    for program in programs {
        let base = program.rsplit('/').next().unwrap_or(program);
        if let Some(known) = AGENTS.iter().find(|known| base == **known) {
            return Some((*known).to_owned());
        }
    }
    None
}

/// The host's status for a 7501 state. `error` needs the person like a
/// finished turn does; it is not a question, so it is not `blocked`.
pub fn status_of(state: &str) -> RuntimeStatus {
    match state {
        "working" => RuntimeStatus::Working,
        "blocked" => RuntimeStatus::Blocked,
        "done" | "error" => RuntimeStatus::Done,
        _ => RuntimeStatus::Idle,
    }
}

/// The workspace a terminal belongs to: the label the host gave it, else the
/// folder it started in. Core has no workspaces of its own.
pub fn workspace_of(terminal: &Terminal) -> String {
    terminal
        .labels
        .get(WORKSPACE_LABEL)
        .filter(|workspace| !workspace.is_empty())
        .cloned()
        .unwrap_or_else(|| terminal.cwd.clone())
}

/// What the host decided about an agent that reports no status itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Derived {
    pub word: RuntimeStatus,
    pub since_ms: u64,
    pub turn: u64,
}

/// Core's terminals in the shape the host's fleet mapping reads. Each terminal
/// is a tab of its own; `derived` fills in agents that report no status.
pub fn fleet_of(terminals: &[Terminal], derived: &BTreeMap<String, Derived>) -> RuntimeFleet {
    let live: Vec<&Terminal> = terminals.iter().filter(|terminal| terminal.state != "finished").collect();
    let mut order: Vec<String> = Vec::new();
    for terminal in &live {
        let workspace = workspace_of(terminal);
        if !order.contains(&workspace) {
            order.push(workspace);
        }
    }
    let mut fleet = RuntimeFleet::default();
    for workspace in &order {
        let label = Path::new(workspace).file_name().and_then(|name| name.to_str()).unwrap_or(workspace).to_owned();
        fleet.workspaces.push(RuntimeWorkspace { id: workspace.clone(), label, worktree: None });
    }
    for terminal in &live {
        let workspace = workspace_of(terminal);
        let agent = agent_of(terminal);
        let (status, since_ms, turn) = match (&terminal.status, derived.get(&terminal.address)) {
            (Some(status), _) => (status_of(&status.state), terminal.status_ms.unwrap_or(terminal.created_ms), terminal.turn),
            (None, Some(derived)) => (derived.word, derived.since_ms, derived.turn),
            (None, None) => (RuntimeStatus::Idle, terminal.created_ms, terminal.turn),
        };
        let cwd = terminal.foreground.as_ref().map(|foreground| foreground.cwd.clone()).filter(|cwd| !cwd.is_empty());
        let title = Some(terminal.title.clone()).filter(|title| !title.is_empty());
        fleet.tabs.push(RuntimeTab { id: terminal.address.clone(), workspace_id: workspace.clone() });
        fleet.panes.push(RuntimePane {
            id: terminal.address.clone(),
            workspace_id: workspace.clone(),
            tab_id: terminal.address.clone(),
            parent: terminal.parent.clone(),
            cwd: Some(terminal.cwd.clone()),
            foreground_cwd: cwd,
            label: terminal.name.clone(),
            title: title.clone(),
            raw_title: title,
            display_agent: agent.clone(),
            scroll: None,
            labels: terminal.labels.clone(),
        });
        let viewed = (terminal.cols, terminal.rows) != HEADLESS;
        fleet.layouts.push(RuntimeLayout {
            panes: if viewed {
                vec![RuntimeLayoutPane {
                    pane_id: terminal.address.clone(),
                    cols: u64::from(terminal.cols),
                    rows: u64::from(terminal.rows),
                }]
            } else {
                Vec::new()
            },
        });
        if let Some(agent) = agent {
            let shell = terminal.foreground.as_ref().is_none_or(|foreground| is_shell(&foreground.name));
            fleet.agents.push(RuntimeAgent {
                pane_id: terminal.address.clone(),
                kind: Some(agent),
                name: terminal.name.clone().or_else(|| terminal.labels.get(NAME_LABEL).cloned()),
                status,
                completion_seq: Some(turn),
                episode: Episode(since_ms),
                interactive_ready: terminal.reported || !shell,
                session: terminal.status.as_ref().and_then(|status| status.id.clone()),
            });
        }
    }
    fleet
}

fn is_shell(name: &str) -> bool {
    matches!(name, "bash" | "zsh" | "fish" | "sh" | "dash")
}

/// A Hermes home and gateway lock directory of their own, for the Hermes
/// agents the host starts: Hermes serves every window of one home from one
/// gateway process, one request at a time (decision 66).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HermesHome {
    pub home: PathBuf,
    pub lock_dir: PathBuf,
}

/// The line the host types into a fresh shell to start an agent. A bound agent
/// gets its board in the environment: core's `terminal.send` has no env of its
/// own, and every other harness (and its `vb`) reads this one. A Hermes agent
/// also gets its own home when the host has one; no other harness does. `env`
/// is a goal's access preset (its guard, and a home of its own for Hermes or
/// Codex): a name it sets is the line's, so the board's Hermes home steps aside
/// for the preset's.
pub fn agent_line(kind: &str, args: &[String], binding: Option<&Binding>, hermes_home: Option<&HermesHome>, env: &[(String, String)]) -> String {
    let hermes = if env.iter().any(|(name, _)| name == "HERMES_HOME") { Vec::new() } else { hermes_env(kind, hermes_home) };
    let mut words = Vec::new();
    if binding.is_some() || !hermes.is_empty() || !env.is_empty() {
        words.push("env".to_owned());
    }
    if let Some(binding) = binding {
        words.push(format!("BOARD_URL={}", shell_word(&binding.url)));
        words.push(format!("BOARD_PROFILE={}", shell_word(&binding.profile)));
    }
    words.extend(hermes.iter().map(|(name, value)| format!("{name}={}", shell_word(value))));
    words.extend(env.iter().map(|(name, value)| format!("{name}={}", shell_word(value))));
    words.push(kind.to_owned());
    words.extend(args.iter().map(|arg| shell_word(arg)));
    words.join(" ")
}

/// What a `kind` agent's environment gets from the host's own Hermes home:
/// nothing unless it is Hermes and the host has one.
fn hermes_env(kind: &str, hermes_home: Option<&HermesHome>) -> Vec<(&'static str, String)> {
    match hermes_home.filter(|_| kind == "hermes") {
        Some(own) => vec![
            ("HERMES_HOME", own.home.to_string_lossy().into_owned()),
            ("HERMES_GATEWAY_LOCK_DIR", own.lock_dir.to_string_lossy().into_owned()),
        ],
        None => Vec::new(),
    }
}

/// The argv core runs for a `redil agent` driver of `kind`. A driver talks to
/// the host over `socket` rather than to the board, so it gets no `BOARD_*`;
/// a Hermes driver gets the host's own Hermes home, as a Hermes TUI does.
pub fn driver_argv(
    exe: &Path,
    kind: &str,
    socket: &Path,
    cwd: &str,
    model: Option<&str>,
    hermes_home: Option<&HermesHome>,
) -> Vec<String> {
    governed_driver_argv(exe, kind, socket, cwd, model, hermes_home, None)
}

/// What a goal's access puts on a driver's line: the preset's environment
/// (its own Hermes home, the guard's context), the harness's arguments, and
/// the access word for bindings that configure access on the wire (Codex).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct DriverLaunch {
    pub env: Vec<(String, String)>,
    pub harness_args: Vec<String>,
    pub access: Option<at_proto::Access>,
}

/// [`driver_argv`] under a goal's access. The preset's environment replaces
/// the host's Hermes home: the preset's home is made from it.
pub fn governed_driver_argv(
    exe: &Path,
    kind: &str,
    socket: &Path,
    cwd: &str,
    model: Option<&str>,
    hermes_home: Option<&HermesHome>,
    launch: Option<&DriverLaunch>,
) -> Vec<String> {
    let env: Vec<String> = match launch {
        Some(launch) => launch.env.iter().map(|(name, value)| format!("{name}={value}")).collect(),
        None => hermes_env(kind, hermes_home).into_iter().map(|(name, value)| format!("{name}={value}")).collect(),
    };
    let mut argv = Vec::new();
    if !env.is_empty() {
        argv.push("env".to_owned());
    }
    argv.extend(env);
    argv.push(exe.to_string_lossy().into_owned());
    argv.extend(["agent", kind, "--socket"].map(str::to_owned));
    argv.push(socket.to_string_lossy().into_owned());
    argv.extend(["--cwd".to_owned(), cwd.to_owned()]);
    if let Some(model) = model {
        argv.extend(["--model".to_owned(), model.to_owned()]);
    }
    if let Some(access) = launch.and_then(|launch| launch.access) {
        argv.extend(["--access".to_owned(), at_harness::launch::access_word(access).to_owned()]);
    }
    argv.extend(launch.into_iter().flat_map(|launch| launch.harness_args.iter().map(|arg| format!("--harness-arg={arg}"))));
    argv
}

#[cfg(test)]
mod tests {
    use super::*;

    fn terminal(value: Value) -> Terminal {
        serde_json::from_value(value).expect("terminal record")
    }

    #[test]
    fn terminals_become_one_tab_each_grouped_by_workspace() {
        let terminals = [
            terminal(json!({ "address": "t1", "cwd": "/src/redil", "state": "live", "argv": ["bash"], "cols": 80, "rows": 24 })),
            terminal(json!({ "address": "t2", "cwd": "/src/redil", "state": "live", "argv": ["claude"],
                "status": { "state": "blocked", "kind": "permission" }, "status_ms": 9000, "turn": 3, "reported": true })),
            terminal(json!({ "address": "t3", "cwd": "/tmp", "state": "live", "labels": { "workspace": "/src/redil" } })),
            terminal(json!({ "address": "t4", "cwd": "/src/old", "state": "finished" })),
        ];
        let fleet = fleet_of(&terminals, &BTreeMap::new());
        let workspaces: Vec<&str> = fleet.workspaces.iter().map(|workspace| workspace.label.as_str()).collect();
        assert_eq!(workspaces, vec!["redil"], "a finished terminal leaves no workspace, a label beats the folder");
        assert_eq!(fleet.panes.len(), 3);
        assert_eq!(fleet.layouts[0].panes[0].cols, 80);
        let claude = &fleet.agents[0];
        assert_eq!((claude.pane_id.as_str(), claude.status), ("t2", RuntimeStatus::Blocked));
        assert_eq!((claude.episode, claude.completion_seq), (Episode(9000), Some(3)), "episode is status_ms");
    }

    #[test]
    fn a_terminal_nobody_views_reports_no_size() {
        let headless = terminal(json!({ "address": "t1", "cwd": "/w", "cols": 200, "rows": 120 }));
        let viewed = terminal(json!({ "address": "t2", "cwd": "/w", "cols": 130, "rows": 42 }));
        let fleet = fleet_of(&[headless, viewed], &BTreeMap::new());
        let sized: Vec<&str> = fleet.layouts.iter().flat_map(|layout| &layout.panes).map(|pane| pane.pane_id.as_str()).collect();
        assert_eq!(sized, vec!["t2"]);
    }

    #[test]
    fn an_agent_is_named_by_the_label_the_host_gave_it() {
        let terminals = vec![
            terminal(json!({ "address": "t7", "cwd": "/src/a", "state": "live", "labels": { "agent": "codex", "name": "codex", "workspace": "/src/a" } })),
            terminal(json!({ "address": "t8", "cwd": "/src/b", "state": "live", "name": "own", "labels": { "agent": "codex", "name": "codex-2" } })),
            terminal(json!({ "address": "t9", "cwd": "/src/b", "state": "live", "labels": { "agent": "hermes" } })),
        ];
        let fleet = fleet_of(&terminals, &BTreeMap::new());
        let names: Vec<Option<&str>> = fleet.agents.iter().map(|agent| agent.name.as_deref()).collect();
        assert_eq!(names, vec![Some("codex"), Some("own"), None], "core leaves its own name unset, so the label names the agent");
    }

    #[test]
    fn the_agent_comes_from_the_label_then_7501_then_the_program() {
        let labelled = terminal(json!({ "address": "t1", "argv": ["bash"], "labels": { "agent": "hermes" } }));
        let reported = terminal(json!({ "address": "t2", "argv": ["node"], "status": { "state": "idle", "app": "Claude Code" } }));
        let by_path = terminal(json!({ "address": "t3", "argv": ["/home/u/.local/bin/codex", "--yolo"] }));
        let foreground = terminal(json!({ "address": "t4", "argv": ["bash"], "foreground": { "name": "hermes", "argv": ["hermes"] } }));
        let shell = terminal(json!({ "address": "t5", "argv": ["bash"], "foreground": { "name": "bash", "argv": ["bash"] } }));
        assert_eq!(agent_of(&labelled).as_deref(), Some("hermes"));
        assert_eq!(agent_of(&reported).as_deref(), Some("claude"));
        assert_eq!(agent_of(&by_path).as_deref(), Some("codex"));
        assert_eq!(agent_of(&foreground).as_deref(), Some("hermes"));
        assert_eq!(agent_of(&shell), None);
    }

    #[test]
    fn antigravity_is_an_agent_in_core_snapshots() {
        for (index, shape) in [
            json!({ "argv": ["/home/u/.local/bin/agy"] }),
            json!({ "argv": ["bash"], "foreground": { "name": "agy", "argv": ["agy"] } }),
            json!({ "argv": ["bash"], "status": { "state": "working", "app": "Antigravity" } }),
        ].into_iter().enumerate() {
            let mut shape = shape;
            shape["address"] = json!(format!("agy-{index}"));
            shape["cwd"] = json!("/src/redil");
            let fleet = fleet_of(&[terminal(shape)], &BTreeMap::new());
            assert_eq!(fleet.agents.len(), 1, "Antigravity must not become a shell");
            assert_eq!(fleet.agents[0].kind.as_deref(), Some("agy"));
        }
    }

    #[test]
    fn an_agent_without_7501_takes_what_the_host_derived() {
        let hermes = terminal(json!({ "address": "t1", "cwd": "/w", "argv": ["hermes"], "created_ms": 5 }));
        let derived = BTreeMap::from([("t1".to_owned(), Derived { word: RuntimeStatus::Blocked, since_ms: 77, turn: 2 })]);
        let fleet = fleet_of(std::slice::from_ref(&hermes), &derived);
        assert_eq!(fleet.agents[0].status, RuntimeStatus::Blocked);
        assert_eq!(fleet.agents[0].episode, Episode(77));
        let bare = fleet_of(&[hermes], &BTreeMap::new());
        assert_eq!((bare.agents[0].status, bare.agents[0].episode), (RuntimeStatus::Idle, Episode(5)));
    }

    #[test]
    fn labels_go_to_the_api_as_an_object() {
        assert_eq!(label_map(&[("workspace", "/w"), ("agent", "hermes")]), json!({ "workspace": "/w", "agent": "hermes" }));
    }

    #[test]
    fn a_bound_agent_starts_with_its_board_in_the_environment() {
        let binding = Binding {
            url: "http://127.0.0.1:4100/api/board".into(),
            profile: "codex-2".into(),
            channel: "agent-terminal".into(),
        };
        assert_eq!(
            agent_line("codex", &["--tui".to_owned()], Some(&binding), None, &[]),
            "env BOARD_URL=http://127.0.0.1:4100/api/board BOARD_PROFILE=codex-2 codex --tui"
        );
        assert_eq!(agent_line("hermes", &["--tui".to_owned()], None, None, &[]), "hermes --tui", "an unbound agent starts as it always did");
        let awkward = Binding { profile: "it's".into(), ..binding };
        assert_eq!(
            agent_line("codex", &[], Some(&awkward), None, &[]),
            "env BOARD_URL=http://127.0.0.1:4100/api/board BOARD_PROFILE='it'\\''s' codex"
        );
    }

    #[test]
    fn a_hermes_agent_starts_on_the_hosts_own_hermes_home_and_no_other_harness_does() {
        let own = HermesHome { home: "/srv/hermes-board".into(), lock_dir: "/srv/hermes-board-locks".into() };
        let binding = Binding {
            url: "http://127.0.0.1:4100/api/board".into(),
            profile: "hermes-3".into(),
            channel: "agent-terminal".into(),
        };
        let args = ["--tui".to_owned()];
        assert_eq!(
            agent_line("hermes", &args, Some(&binding), Some(&own), &[]),
            "env BOARD_URL=http://127.0.0.1:4100/api/board BOARD_PROFILE=hermes-3 HERMES_HOME=/srv/hermes-board HERMES_GATEWAY_LOCK_DIR=/srv/hermes-board-locks hermes --tui"
        );
        assert_eq!(
            agent_line("hermes", &args, None, Some(&own), &[]),
            "env HERMES_HOME=/srv/hermes-board HERMES_GATEWAY_LOCK_DIR=/srv/hermes-board-locks hermes --tui",
            "an unbound Hermes agent has its own home too"
        );
        assert_eq!(
            agent_line("codex", &args, Some(&binding), Some(&own), &[]),
            "env BOARD_URL=http://127.0.0.1:4100/api/board BOARD_PROFILE=hermes-3 codex --tui"
        );
        assert_eq!(agent_line("claude", &[], None, Some(&own), &[]), "claude");
        let spaced = HermesHome { home: "/srv/my home".into(), lock_dir: "/srv/locks".into() };
        assert_eq!(
            agent_line("hermes", &[], None, Some(&spaced), &[]),
            "env HERMES_HOME='/srv/my home' HERMES_GATEWAY_LOCK_DIR=/srv/locks hermes"
        );
    }

    #[test]
    fn a_goals_preset_environment_rides_the_line_and_its_home_replaces_the_boards() {
        let own = HermesHome { home: "/srv/hermes-board".into(), lock_dir: "/srv/hermes-board-locks".into() };
        let binding = Binding {
            url: "http://127.0.0.1:4100/api/board".into(),
            profile: "hermes-3".into(),
            channel: "agent-terminal".into(),
        };
        let env = [
            ("HERMES_HOME".to_owned(), "/state/launch/branch/hermes/hermes".to_owned()),
            ("AT_GUARD_GOAL".to_owned(), "3726".to_owned()),
            ("AT_GUARD_WORKTREE".to_owned(), "/src/my tree".to_owned()),
        ];
        assert_eq!(
            agent_line("hermes", &["--tui".to_owned()], Some(&binding), Some(&own), &env),
            "env BOARD_URL=http://127.0.0.1:4100/api/board BOARD_PROFILE=hermes-3 HERMES_HOME=/state/launch/branch/hermes/hermes AT_GUARD_GOAL=3726 AT_GUARD_WORKTREE='/src/my tree' hermes --tui"
        );
        assert_eq!(
            agent_line("claude", &["--permission-mode".to_owned(), "manual".to_owned()], None, None, &env[1..2]),
            "env AT_GUARD_GOAL=3726 claude --permission-mode manual",
            "no board and no Hermes home: the preset alone still gets its env"
        );
    }

    #[test]
    fn a_hermes_driver_gets_the_hosts_hermes_home_and_no_board_env() {
        let own = HermesHome { home: "/srv/my home".into(), lock_dir: "/srv/hermes-board-locks".into() };
        assert_eq!(
            driver_argv(Path::new("/usr/bin/redil"), "hermes", Path::new("/run/redil/w1.sock"), "/src/a", None, Some(&own)),
            [
                "env",
                "HERMES_HOME=/srv/my home",
                "HERMES_GATEWAY_LOCK_DIR=/srv/hermes-board-locks",
                "/usr/bin/redil",
                "agent",
                "hermes",
                "--socket",
                "/run/redil/w1.sock",
                "--cwd",
                "/src/a",
            ],
            "argv goes to core as words, so nothing is shell-quoted"
        );
        assert_eq!(
            driver_argv(Path::new("/usr/bin/redil"), "hermes", Path::new("/run/redil/w1.sock"), "/src/a", None, None),
            ["/usr/bin/redil", "agent", "hermes", "--socket", "/run/redil/w1.sock", "--cwd", "/src/a"],
            "a host with no Hermes home of its own leaves Hermes on its default"
        );
    }

    #[test]
    fn an_agy_driver_has_no_env_prefix() {
        let own = HermesHome { home: "/srv/hermes-board".into(), lock_dir: "/srv/hermes-board-locks".into() };
        assert_eq!(
            driver_argv(Path::new("/usr/bin/redil"), "agy", Path::new("/run/redil/w2.sock"), "/src/b", None, Some(&own)),
            ["/usr/bin/redil", "agent", "agy", "--socket", "/run/redil/w2.sock", "--cwd", "/src/b"]
        );
    }

    #[test]
    fn a_codex_driver_has_no_env_prefix() {
        let own = HermesHome { home: "/srv/hermes-board".into(), lock_dir: "/srv/hermes-board-locks".into() };
        assert_eq!(
            driver_argv(Path::new("/usr/bin/redil"), "codex", Path::new("/run/redil/w3.sock"), "/src/c", None, Some(&own)),
            ["/usr/bin/redil", "agent", "codex", "--socket", "/run/redil/w3.sock", "--cwd", "/src/c"]
        );
    }

    #[test]
    fn a_governed_driver_takes_the_presets_env_instead_of_the_hosts_home() {
        let own = HermesHome { home: "/srv/hermes-board".into(), lock_dir: "/srv/hermes-board-locks".into() };
        let launch = DriverLaunch {
            env: vec![("HERMES_HOME".into(), "/state/launch/full/hermes/hermes".into()), ("AT_GUARD_GOAL".into(), "4416".into())],
            harness_args: vec!["--yolo".into()],
            access: None,
        };
        assert_eq!(
            governed_driver_argv(Path::new("/usr/bin/redil"), "hermes", Path::new("/run/redil/w1.sock"), "/src/a", None, Some(&own), Some(&launch)),
            [
                "env",
                "HERMES_HOME=/state/launch/full/hermes/hermes",
                "AT_GUARD_GOAL=4416",
                "/usr/bin/redil",
                "agent",
                "hermes",
                "--socket",
                "/run/redil/w1.sock",
                "--cwd",
                "/src/a",
                "--harness-arg=--yolo",
            ]
        );
    }

    #[test]
    fn a_model_is_passed_by_id() {
        assert_eq!(
            driver_argv(Path::new("/usr/bin/redil"), "agy", Path::new("/run/redil/w2.sock"), "/src/b", Some("gemini-3-pro"), None),
            ["/usr/bin/redil", "agent", "agy", "--socket", "/run/redil/w2.sock", "--cwd", "/src/b", "--model", "gemini-3-pro"]
        );
    }

    #[test]
    fn error_reads_as_a_finished_turn_not_a_question() {
        assert_eq!(status_of("error"), RuntimeStatus::Done);
        assert_eq!(status_of("blocked"), RuntimeStatus::Blocked);
        assert_eq!(status_of("something-new"), RuntimeStatus::Idle);
    }
}
