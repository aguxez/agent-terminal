//! The conductor's brain: Hermes Agent, headless, one process per turn.
//!
//! `hermes chat --format stream-json` writes one JSON line per event and then a
//! `result` envelope, so a turn is a process that starts, answers and exits; the
//! next turn resumes the same session by id. The conductor only sees
//! [`BrainEvent`], which keeps the loop free of any driver's protocol — Claude
//! Code can come back later as a second process that streams the same events.
//!
//! The profile `redil-voice` is ours alone: it exists so the fleet MCP server
//! (this same binary's `mcp` subcommand) is the only tool the brain has, and so
//! its sessions can be deleted when voice turns off.

use std::fs;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex, PoisonError};

use anyhow::{bail, Context, Result};
use serde::Deserialize;
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::{Child, ChildStderr, ChildStdout, Command};

use crate::session::SessionDir;

/// The Hermes profile the brain runs under. Never any other profile.
pub const PROFILE: &str = "redil-voice";

/// The conductor's rules. Hermes has no `--system-prompt` and `--ignore-rules`
/// keeps it from loading the profile's SOUL.md, so they ride at the top of the
/// first message of a session; the session keeps them for every later turn.
const BRIEF: &str = include_str!("conductor.md");

const BLOCK_START: &str = "# >>> redil-voice: the fleet MCP server, rewritten by `redil-voice chat`";
const BLOCK_END: &str = "# <<< redil-voice: the fleet MCP server";
/// A turn is routing plus one tool call or two; more than this is a loop.
const MAX_TURNS: &str = "8";

/// What the brain did, as the conductor needs it.
#[derive(Debug, Clone)]
pub enum BrainEvent {
    /// A piece of the answer, as it is written.
    Text(String),
    ToolUse { name: String, input: Option<Value> },
    ToolResult { name: String, is_error: bool, output: String },
    /// The turn is over. `ok` is false when the run failed, with why.
    TurnEnd { ok: bool, error: Option<String> },
}

/// The conductor's port to a model. One message in, a stream of events out.
pub trait Brain {
    /// Gives the brain one turn's message. Its events arrive through `next`.
    fn send(&mut self, message: &str) -> Result<()>;
    /// Stops the turn in flight; the next message starts a new one.
    fn interrupt(&mut self) -> Result<()>;
    /// Forgets the conversation, keeping nothing on disk that it wrote.
    fn reset(&mut self) -> Result<()>;
    /// One event from the turn in flight, `None` once it is over.
    fn next(&mut self) -> impl Future<Output = Option<BrainEvent>> + Send;
    /// Frees what the run left behind (Hermes keeps every turn in a session file).
    fn close(&mut self) -> impl Future<Output = ()> + Send;
    /// Gets ready for a first message that is on its way, so its turn does not
    /// also pay for the start-up.
    fn warm(&mut self) -> Result<()> {
        Ok(())
    }
}

#[derive(Debug, Clone)]
pub struct BrainConfig {
    pub session: SessionDir,
    pub gateway: String,
    pub hermes: PathBuf,
    pub model: Option<String>,
    pub effort: String,
}

/// One running `hermes chat`, from the line it prints to the result envelope.
struct Turn {
    child: Child,
    out: BufReader<ChildStdout>,
    /// The result envelope has arrived; what is left in `pending` is the tail.
    finished: bool,
    said: bool,
    pending: std::collections::VecDeque<BrainEvent>,
}

pub struct HermesBrain {
    cfg: BrainConfig,
    /// The session the next turn resumes; None starts a fresh one.
    session_id: Option<String>,
    /// Every session this run opened, deleted when the voice session ends.
    sessions: Vec<String>,
    turn: Option<Turn>,
    /// `session_id:` from the child's stderr, for a turn killed before its result.
    announced: Arc<Mutex<Option<String>>>,
}

impl HermesBrain {
    pub fn new(cfg: BrainConfig) -> Self {
        Self { cfg, session_id: None, sessions: Vec::new(), turn: None, announced: Arc::new(Mutex::new(None)) }
    }

    /// The profile's home, created and pointed at the fleet server if needed.
    pub async fn prepare(cfg: &BrainConfig) -> Result<PathBuf> {
        let exe = std::env::current_exe().context("finding redil-voice's own path for the fleet tools")?;
        ensure_profile(&cfg.hermes, &exe, &cfg.gateway, cfg.session.path()).await
    }

    fn remember(&mut self, id: &str) {
        remember(&mut self.session_id, &mut self.sessions, id);
    }

    /// A turn killed before its result only named its session on stderr.
    fn drain_stderr(&mut self) {
        let announced = lock(&self.announced).take();
        if let Some(id) = announced {
            self.remember(&id);
        }
    }

    /// A new session is briefed before it hears anything; a resumed one
    /// already carries the brief in its history.
    fn briefed(&self, message: &str) -> String {
        if self.session_id.is_some() {
            message.to_owned()
        } else {
            format!("{BRIEF}\n{message}")
        }
    }

    fn command(&self, query: &Path) -> Vec<String> {
        let mut argv = vec![
            self.cfg.hermes.display().to_string(),
            "-p".to_owned(),
            PROFILE.to_owned(),
            "chat".to_owned(),
            "--query-file".to_owned(),
            query.display().to_string(),
            "--format".to_owned(),
            "stream-json".to_owned(),
            "-t".to_owned(),
            "mcp-fleet".to_owned(),
            "--ignore-rules".to_owned(),
            "--reasoning".to_owned(),
            self.cfg.effort.clone(),
            "--max-turns".to_owned(),
            MAX_TURNS.to_owned(),
        ];
        if let Some(model) = &self.cfg.model {
            argv.push("-m".to_owned());
            argv.push(model.clone());
        }
        if let Some(id) = &self.session_id {
            argv.push("--resume".to_owned());
            argv.push(id.clone());
        }
        argv
    }

    fn stop_child(&mut self) {
        if let Some(mut turn) = self.turn.take() {
            let _ = turn.child.start_kill();
        }
        forget_query(self.cfg.session.path());
    }
}

/// The run reads its message once, at start; what he said does not stay in the
/// session folder after that.
fn forget_query(session: &Path) {
    match fs::remove_file(session.join("query.txt")) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => eprintln!("redil-voice: could not remove query.txt: {error}"),
    }
}

impl Brain for HermesBrain {
    fn send(&mut self, message: &str) -> Result<()> {
        self.stop_child();
        self.drain_stderr();
        let dir = self.cfg.session.path();
        let query = dir.join("query.txt");
        fs::write(&query, self.briefed(message)).with_context(|| format!("writing {}", query.display()))?;
        let argv = self.command(&query);
        let mut child = Command::new(&argv[0])
            .args(&argv[1..])
            .current_dir(dir)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .with_context(|| format!("starting {}", argv[0]))?;
        let out = child.stdout.take().context("hermes has no stdout")?;
        let err = child.stderr.take().context("hermes has no stderr")?;
        let announced = self.announced.clone();
        tokio::spawn(relay_stderr(err, announced));
        self.turn = Some(Turn { child, out: BufReader::new(out), finished: false, said: false, pending: Default::default() });
        Ok(())
    }

    fn interrupt(&mut self) -> Result<()> {
        // The turn keeps its child handle so `next` still reads to its end.
        if let Some(turn) = &mut self.turn {
            turn.child.start_kill().context("stopping the brain's turn")?;
        }
        self.drain_stderr();
        forget_query(self.cfg.session.path());
        Ok(())
    }

    fn reset(&mut self) -> Result<()> {
        self.stop_child();
        self.drain_stderr();
        self.session_id = None;
        Ok(())
    }

    async fn next(&mut self) -> Option<BrainEvent> {
        let turn = self.turn.as_mut()?;
        if let Some(event) = turn.pending.pop_front() {
            return Some(event);
        }
        if turn.finished {
            return None;
        }
        let mut line = String::new();
        loop {
            line.clear();
            match turn.out.read_line(&mut line).await {
                Ok(0) | Err(_) => {
                    turn.finished = true;
                    return turn.pending.pop_front();
                }
                Ok(_) => {}
            }
            match frame(&line) {
                Frame::Ignore => {}
                // Written as fields, not `self.remember`, so the borrow of the
                // running turn does not cover the whole brain.
                Frame::Init { session_id } => remember(&mut self.session_id, &mut self.sessions, &session_id),
                Frame::Text(text) if !text.is_empty() => {
                    turn.said = true;
                    return Some(BrainEvent::Text(text));
                }
                Frame::Text(_) => {}
                Frame::ToolUse { name, input } => return Some(BrainEvent::ToolUse { name, input }),
                Frame::ToolResult { name, is_error, output } => return Some(BrainEvent::ToolResult { name, is_error, output }),
                Frame::Result { session_id, ok, error, text } => {
                    remember(&mut self.session_id, &mut self.sessions, &session_id);
                    turn.finished = true;
                    forget_query(self.cfg.session.path());
                    // A failed run's text is Hermes's own error notice; the conductor says that it failed.
                    if ok && !turn.said && !text.is_empty() {
                        turn.pending.push_back(BrainEvent::Text(text));
                    }
                    turn.pending.push_back(BrainEvent::TurnEnd { ok, error });
                    return turn.pending.pop_front();
                }
            }
        }
    }

    async fn close(&mut self) {
        self.stop_child();
        self.drain_stderr();
        for id in std::mem::take(&mut self.sessions) {
            let run = Command::new(&self.cfg.hermes)
                .args(["-p", PROFILE, "sessions", "delete", "-y", &id])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .await;
            match run {
                Ok(status) if status.success() => {}
                Ok(status) => eprintln!("redil-voice: could not delete session {id}: {status}"),
                Err(error) => eprintln!("redil-voice: could not delete session {id}: {error}"),
            }
        }
    }
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

fn remember(session: &mut Option<String>, sessions: &mut Vec<String>, id: &str) {
    let id = id.trim();
    if id.is_empty() {
        return;
    }
    *session = Some(id.to_owned());
    if !sessions.iter().any(|seen| seen == id) {
        sessions.push(id.to_owned());
    }
}

/// Hermes keeps its diagnostics on stderr, and names the session there too.
async fn relay_stderr(err: ChildStderr, announced: Arc<Mutex<Option<String>>>) {
    let mut reader = BufReader::new(err);
    let mut line = String::new();
    loop {
        line.clear();
        match reader.read_line(&mut line).await {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        let text = line.trim_end();
        if let Some(id) = text.strip_prefix("session_id:") {
            let id = id.trim();
            if !id.is_empty() {
                *lock(&announced) = Some(id.to_owned());
            }
        }
        eprintln!("[hermes] {text}");
    }
}

/// One stdout line of `hermes chat --format stream-json`
/// (`hermes_cli/stream_json.py` is the owner of these shapes).
#[derive(Debug, PartialEq)]
enum Frame {
    Init { session_id: String },
    Text(String),
    ToolUse { name: String, input: Option<Value> },
    ToolResult { name: String, is_error: bool, output: String },
    Result { session_id: String, ok: bool, error: Option<String>, text: String },
    /// Unknown, partial, or not JSON at all: the stream is allowed to change.
    Ignore,
}

#[derive(Deserialize)]
struct Envelope {
    #[serde(default, rename = "type")]
    kind: String,
    #[serde(default)]
    subtype: Option<String>,
    #[serde(default)]
    session_id: Option<String>,
    #[serde(default)]
    text: Option<String>,
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    input: Option<Value>,
    #[serde(default)]
    output: Option<String>,
    #[serde(default)]
    is_error: bool,
    #[serde(default)]
    exit_code: Option<i32>,
    #[serde(default)]
    error: Option<String>,
}

fn frame(line: &str) -> Frame {
    let line = line.trim();
    if line.is_empty() {
        return Frame::Ignore;
    }
    let envelope: Envelope = match serde_json::from_str(line) {
        Ok(envelope) => envelope,
        Err(error) => {
            eprintln!("redil-voice: skipped a brain line: {error}");
            return Frame::Ignore;
        }
    };
    match envelope.kind.as_str() {
        "system" if envelope.subtype.as_deref() == Some("init") => {
            Frame::Init { session_id: envelope.session_id.unwrap_or_default() }
        }
        "text" => Frame::Text(envelope.text.unwrap_or_default()),
        "tool_use" => Frame::ToolUse { name: envelope.name.unwrap_or_else(|| "unknown".to_owned()), input: envelope.input },
        "tool_result" => Frame::ToolResult {
            name: envelope.name.unwrap_or_else(|| "unknown".to_owned()),
            is_error: envelope.is_error,
            output: envelope.output.unwrap_or_default(),
        },
        "result" => Frame::Result {
            session_id: envelope.session_id.unwrap_or_default(),
            ok: envelope.exit_code.unwrap_or(0) == 0 && envelope.error.is_none(),
            error: envelope.error,
            text: envelope.text.unwrap_or_default(),
        },
        _ => Frame::Ignore,
    }
}

/// Creates the brain's profile once, then keeps its fleet server pointed at
/// this build and this gateway.
pub async fn ensure_profile(hermes: &Path, exe: &Path, gateway: &str, session: &Path) -> Result<PathBuf> {
    let home = profile_home().join("profiles").join(PROFILE);
    let config = home.join("config.yaml");
    if !config.exists() {
        eprintln!("redil-voice: creating the {PROFILE} profile for the brain");
        let status = Command::new(hermes)
            .args(["profile", "create", PROFILE, "--no-alias", "--no-skills"])
            .status()
            .await
            .with_context(|| format!("running {} profile create", hermes.display()))?;
        if !status.success() {
            bail!("{PROFILE} profile create failed: {status}");
        }
    }
    let text = fs::read_to_string(&config).with_context(|| format!("reading {}", config.display()))?;
    let updated = with_fleet_server(&text, &fleet_block(exe, gateway, session))?;
    if updated != text {
        fs::write(&config, updated).with_context(|| format!("writing {}", config.display()))?;
        // The Hermes gateway reconciles MCP servers by name, so a changed command keeps the old one running.
        eprintln!("redil-voice: the fleet server changed; run /reload-mcp in the {PROFILE} profile before the first turn");
    }
    Ok(home)
}

fn profile_home() -> PathBuf {
    let configured = std::env::var("HERMES_HOME").ok().filter(|dir| !dir.trim().is_empty());
    configured.map_or_else(|| PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".hermes"), PathBuf::from)
}

fn fleet_block(exe: &Path, gateway: &str, session: &Path) -> String {
    let dir = session.display().to_string();
    format!(
        "{BLOCK_START}\nmcp_servers:\n  fleet:\n    command: {}\n    args:\n      - mcp\n      - --gateway\n      - {}\n      - --session-dir\n      - {}\n{BLOCK_END}\n",
        scalar(&exe.display().to_string()),
        scalar(gateway),
        scalar(&dir)
    )
}

/// Replaces our block, or appends it to a profile that never had one. A
/// `mcp_servers` we did not write is somebody's config: refuse instead of
/// quietly producing a duplicate YAML key.
fn with_fleet_server(text: &str, block: &str) -> Result<String> {
    if let (Some(start), Some(end)) = (text.find(BLOCK_START), text.find(BLOCK_END)) {
        let after = end + BLOCK_END.len();
        let tail = text[after..].strip_prefix('\n').unwrap_or(&text[after..]);
        return Ok(format!("{}{block}{tail}", &text[..start]));
    }
    let foreign = text.lines().any(|line| line.starts_with("mcp_servers:"));
    if foreign {
        bail!("the {PROFILE} profile already declares mcp_servers; leaving it alone (see config.yaml)");
    }
    Ok(format!("{text}\n{block}"))
}

fn scalar(value: &str) -> String {
    let plain = !value.is_empty()
        && !value.starts_with([' ', '-', '?', ':', ',', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`', '#'])
        && !value.ends_with(' ')
        && !value.contains([':', '#', ',', '[', ']', '{', '}', '\n', '"', '\'']);
    if plain {
        value.to_owned()
    } else {
        format!("\"{}\"", value.replace('\\', "\\\\").replace('"', "\\\""))
    }
}

/// The test harness reads the same shapes the emitter writes; keep one place
/// that knows how a message reaches the child.
#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use std::time::Duration;

    fn scratch(name: &str) -> SessionDir {
        let dir = std::env::temp_dir().join(format!("redil-voice-brain-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("mkdir");
        SessionDir::new(dir)
    }

    fn config(dir: &SessionDir, hermes: PathBuf) -> BrainConfig {
        BrainConfig { session: dir.clone(), gateway: "127.0.0.1:7461".to_owned(), hermes, model: None, effort: "medium".to_owned() }
    }

    /// A stand-in for `hermes`: records the arguments it was called with in the
    /// session dir and runs that dir's `body.sh`, which is the frames a real run
    /// prints. The script is written once per process: exec of a file another
    /// thread is still writing fails with `Text file busy`.
    fn fake_hermes() -> PathBuf {
        static SCRIPT: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
        SCRIPT
            .get_or_init(|| {
                let dir = std::env::temp_dir().join(format!("redil-voice-fake-hermes-{}", std::process::id()));
                fs::create_dir_all(&dir).expect("mkdir");
                let path = dir.join("hermes");
                fs::write(&path, "#!/bin/sh\nprintf '%s\\n' \"$@\" > args.txt\nexec sh body.sh\n").expect("write");
                let mut perms = fs::metadata(&path).expect("stat").permissions();
                perms.set_mode(0o755);
                fs::set_permissions(&path, perms).expect("chmod");
                path
            })
            .clone()
    }

    fn body(dir: &SessionDir, body: &str) -> PathBuf {
        let path = dir.path().join("body.sh");
        fs::write(&path, format!("{body}\n")).expect("write the body");
        fake_hermes()
    }

    /// The child writes its arguments once it starts; nothing is synchronous.
    async fn wait_for(path: &Path) -> String {
        loop {
            if let Ok(args) = fs::read_to_string(path) {
                if args.lines().any(|arg| arg == "--resume") {
                    return args;
                }
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    }

    fn line(kind: &str) -> &'static str {
        match kind {
            "init" => r#"{"type": "system", "subtype": "init", "model": "hermes-4-70b", "session_id": "s-1", "timestamp": 1763000000000}"#,
            "text" => r#"{"type": "text", "text": "Listo, señor.", "timestamp": 1763000000001}"#,
            "tool_use" => r#"{"type": "tool_use", "name": "mcp__fleet__tell", "input": {"pane": "w1:p2", "text": "hola"}, "tool_call_id": "c1", "timestamp": 1763000000002}"#,
            "tool_result" => r#"{"type": "tool_result", "name": "mcp__fleet__tell", "tool_call_id": "c1", "output": "sent", "duration_ms": 4, "is_error": false, "timestamp": 1763000000003}"#,
            "result" => r#"{"type": "result", "session_id": "s-1", "exit_code": 0, "text": "Listo, señor.", "tokens": {"input": 10, "output": 4, "total": 14, "cache_read": 0, "cache_write": 0}, "duration_ms": 900, "timestamp": 1763000000004}"#,
            _ => unreachable!(),
        }
    }

    #[test]
    fn the_brain_reads_the_frames_hermes_writes() {
        assert_eq!(frame(line("init")), Frame::Init { session_id: "s-1".to_owned() });
        assert_eq!(frame(line("text")), Frame::Text("Listo, señor.".to_owned()));
        assert_eq!(
            frame(line("tool_use")),
            Frame::ToolUse { name: "mcp__fleet__tell".to_owned(), input: Some(serde_json::json!({"pane": "w1:p2", "text": "hola"})) }
        );
        assert_eq!(
            frame(line("tool_result")),
            Frame::ToolResult { name: "mcp__fleet__tell".to_owned(), is_error: false, output: "sent".to_owned() }
        );
        assert_eq!(
            frame(line("result")),
            Frame::Result { session_id: "s-1".to_owned(), ok: true, error: None, text: "Listo, señor.".to_owned() }
        );
    }

    #[test]
    fn anything_the_brain_does_not_know_is_skipped_not_fatal() {
        assert_eq!(frame(""), Frame::Ignore);
        assert_eq!(frame("not json at all"), Frame::Ignore);
        assert_eq!(frame(r#"{"type": "system", "subtype": "status"}"#), Frame::Ignore);
        assert_eq!(frame(r#"{"type": "reasoning", "text": "pensando"}"#), Frame::Ignore);
        assert_eq!(frame(r#"{"type": "result", "session_id": "s-2", "exit_code": 1, "error": "quota"}"#),
            Frame::Result { session_id: "s-2".to_owned(), ok: false, error: Some("quota".to_owned()), text: String::new() });
    }

    #[test]
    fn a_tool_use_without_input_still_names_its_tool() {
        assert_eq!(frame(r#"{"type": "tool_use", "name": "mcp__fleet__fleet"}"#), Frame::ToolUse { name: "mcp__fleet__fleet".to_owned(), input: None });
    }

    #[tokio::test]
    async fn a_turn_spawns_hermes_with_the_fleet_toolset_and_streams_its_events() {
        let dir = scratch("turn");
        let hermes = body(&dir, &format!("printf '%s\\n' '{}' '{}' '{}'", line("init"), line("text"), line("result")));
        let mut brain = HermesBrain::new(config(&dir, hermes));

        brain.send("Miguel dijo: hola").expect("send");
        let query = fs::read_to_string(dir.path().join("query.txt")).expect("query");
        assert!(query.contains("Redil's voice conductor"), "the first turn of a session carries the brief: {query}");
        assert!(query.ends_with("Miguel dijo: hola"), "{query}");
        let mut events = Vec::new();
        while let Some(event) = tokio::time::timeout(Duration::from_secs(5), brain.next()).await.expect("a turn ends") {
            events.push(event);
        }
        assert!(matches!(events[0], BrainEvent::Text(ref text) if text == "Listo, señor."), "{events:?}");
        assert!(matches!(events[1], BrainEvent::TurnEnd { ok: true, .. }), "{events:?}");
        assert_eq!(events.len(), 2);

        let args = fs::read_to_string(dir.path().join("args.txt")).expect("args");
        let args: Vec<&str> = args.lines().collect();
        assert_eq!(args[..10], ["-p", PROFILE, "chat", "--query-file", args[4], "--format", "stream-json", "-t", "mcp-fleet", "--ignore-rules"]);
        assert!(args.contains(&"--reasoning") && args.contains(&"medium"));
        assert!(args.contains(&"--max-turns") && args.contains(&MAX_TURNS));
        assert!(!args.contains(&"-m"), "no model means Hermes's own");
        assert!(!args.contains(&"--resume"), "the first turn opens the session");

        brain.send("Miguel dijo: otra vez").expect("send");
        assert_eq!(fs::read_to_string(dir.path().join("query.txt")).expect("query"), "Miguel dijo: otra vez", "a resumed session is already briefed");
        while tokio::time::timeout(Duration::from_secs(5), brain.next()).await.expect("a turn ends").is_some() {}
        let args = fs::read_to_string(dir.path().join("args.txt")).expect("args");
        let args: Vec<&str> = args.lines().collect();
        let resume = args.iter().position(|arg| *arg == "--resume").expect("resume");
        assert_eq!(args[resume + 1], "s-1", "the second turn resumes the session the first one opened");
        fs::remove_dir_all(dir.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn a_result_with_no_text_events_still_reaches_the_mouth() {
        let dir = scratch("fallback");
        let hermes = body(&dir, &format!("printf '%s\\n' '{}' '{}'", line("init"), line("result")));
        let mut brain = HermesBrain::new(config(&dir, hermes));
        brain.send("Miguel dijo: hola").expect("send");
        let first = tokio::time::timeout(Duration::from_secs(5), brain.next()).await.expect("ends").expect("an event");
        assert!(matches!(first, BrainEvent::Text(ref text) if text == "Listo, señor."));
        fs::remove_dir_all(dir.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn a_failed_run_ends_the_turn_with_its_reason() {
        let dir = scratch("failed");
        let hermes = body(
            &dir,
            r#"printf '%s\n' '{"type": "system", "subtype": "init", "session_id": "s-9"}' '{"type": "result", "session_id": "s-9", "exit_code": 1, "text": "", "error": "no quota"}'"#,
        );
        let mut brain = HermesBrain::new(config(&dir, hermes));
        brain.send("Miguel dijo: hola").expect("send");
        let first = tokio::time::timeout(Duration::from_secs(5), brain.next()).await.expect("ends").expect("an event");
        let BrainEvent::TurnEnd { ok, error } = first else { panic!("expected the end of the turn, got {first:?}") };
        assert!(!ok);
        assert_eq!(error.as_deref(), Some("no quota"));
        fs::remove_dir_all(dir.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn interrupting_kills_the_turn_and_keeps_its_session() {
        let dir = scratch("interrupt");
        let hermes = body(&dir, &format!("printf '%s\\n' '{}'\nexec sleep 30", line("init")));
        let mut brain = HermesBrain::new(config(&dir, hermes));
        brain.send("Miguel dijo: hola").expect("send");
        tokio::time::sleep(Duration::from_millis(200)).await;
        brain.interrupt().expect("interrupt");
        assert!(tokio::time::timeout(Duration::from_secs(5), brain.next()).await.expect("the pipe closes").is_none());
        brain.send("Miguel dijo: sigue").expect("send");
        let args = tokio::time::timeout(Duration::from_secs(5), wait_for(&dir.path().join("args.txt"))).await.expect("the second turn starts");
        assert!(args.lines().any(|arg| arg == "s-1"), "the session survives the kill: {args}");
        fs::remove_dir_all(dir.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn what_he_said_does_not_stay_in_the_session_folder() {
        let dir = scratch("query");
        let hermes = body(&dir, &format!("printf '%s\\n' '{}' '{}'", line("init"), line("result")));
        let mut brain = HermesBrain::new(config(&dir, hermes));
        brain.send("Miguel dijo: hola").expect("send");
        assert!(dir.path().join("query.txt").is_file(), "the run reads its message once");
        while tokio::time::timeout(Duration::from_secs(5), brain.next()).await.expect("ends").is_some() {}
        assert!(!dir.path().join("query.txt").exists(), "and the words are gone once the turn is over");
        fs::remove_dir_all(dir.path()).expect("cleanup");
    }

    #[test]
    fn our_fleet_block_is_rewritten_in_place_and_nothing_else_changes() {
        let text = "agent:\n  max_turns: 5\n";
        let first = with_fleet_server(text, &fleet_block(Path::new("/bin/redil-voice"), "127.0.0.1:7461", Path::new("/run/redil/session"))).expect("append");
        assert!(first.starts_with("agent:\n  max_turns: 5\n"), "{first}");
        assert!(first.contains("    command: /bin/redil-voice"));
        assert!(first.contains("      - --gateway\n      - \"127.0.0.1:7461\"\n"), "{first}");
        assert!(first.contains("      - --session-dir\n      - /run/redil/session\n"), "{first}");

        let moved = with_fleet_server(&first, &fleet_block(Path::new("/bin/redil-voice"), "127.0.0.1:7999", Path::new("/run/redil/session"))).expect("rewrite");
        assert!(moved.contains("7999"), "{moved}");
        assert_eq!(moved.matches("mcp_servers:").count(), 1, "{moved}");
        assert_eq!(moved.matches(BLOCK_START).count(), 1, "{moved}");
    }

    #[test]
    fn a_profile_that_declares_its_own_servers_is_left_alone() {
        let text = "mcp_servers:\n  mine:\n    command: echo\n";
        let error = with_fleet_server(text, &fleet_block(Path::new("/bin/x"), "g", Path::new("/d"))).expect_err("refused");
        assert!(error.to_string().contains("mcp_servers"), "{error}");
    }

    #[test]
    fn a_path_with_a_colon_is_quoted() {
        assert_eq!(scalar("/run/user/1000/redil-voice/session"), "/run/user/1000/redil-voice/session");
        assert_eq!(scalar("127.0.0.1:7461"), "\"127.0.0.1:7461\"");
        assert_eq!(scalar("/home/a b/x"), "/home/a b/x", "a plain scalar may hold a space");
        assert_eq!(scalar("/tmp/a#b"), "\"/tmp/a#b\"", "a hash starts a comment");
    }
}
