//! The Claude Code `stream-json` binding: newline-delimited JSON with the
//! stdio control protocol (`--permission-prompt-tool stdio`).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use anyhow::bail;
use at_a2a::{Choice, Question, StopReason};
use at_harness::permission::Request;
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::sync::mpsc;

use super::binding::Event;
use super::transcript;
use crate::checkout;

/// Pending `can_use_tool` requests: `request_id` → original tool `input` to echo on allow.
type Asked = Arc<Mutex<HashMap<String, Value>>>;

pub struct Claude {
    writer: mpsc::UnboundedSender<Value>,
    asked: Asked,
    requests: AtomicU64,
    cancelled: Arc<AtomicBool>,
}

#[derive(Default)]
struct TurnState {
    saw_text: bool,
}

impl Claude {
    pub async fn start<R, W>(
        reader: R,
        writer: W,
    ) -> anyhow::Result<(Claude, String, mpsc::Receiver<Event>)>
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        Self::start_with(reader, writer, Path::new("/"), None, None).await
    }

    /// [`Claude::start`], answering every `can_use_tool` itself under a goal's
    /// Branch or Full `access`: a driver's question reaches nobody yet, so one
    /// left to the event stream stalls the worker. The `PreToolUse` guard in
    /// the access preset's `--settings` runs before the permission check and
    /// still refuses the hard lines. Under Branch a file write that leaves
    /// `tree` is the exception, and is left to be asked. Ask access and no
    /// access keep asking.
    pub async fn start_with<R, W>(
        reader: R,
        writer: W,
        tree: &Path,
        resume: Option<&str>,
        access: Option<at_proto::Access>,
    ) -> anyhow::Result<(Claude, String, mpsc::Receiver<Event>)>
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        let (tx, rx) = mpsc::unbounded_channel();
        tokio::spawn(write_lines(writer, rx));

        let init_id = "redil-1";
        tx.send(json!({
            "type": "control_request",
            "request_id": init_id,
            "request": {"subtype": "initialize"},
        }))
        .map_err(|_| anyhow::anyhow!("claude's input is closed"))?;

        let mut lines = BufReader::new(reader).lines();
        loop {
            let Some(line) = lines.next_line().await? else {
                bail!("claude exited before initialize completed");
            };
            if line.trim().is_empty() {
                continue;
            }
            let Ok(value) = serde_json::from_str::<Value>(&line) else {
                transcript::warn("skipped a non-JSON line from claude during initialize");
                continue;
            };
            if value.get("type").and_then(Value::as_str) != Some("control_response") {
                continue;
            }
            let Some(resp) = value.get("response") else {
                continue;
            };
            if resp.get("request_id").and_then(Value::as_str) != Some(init_id) {
                continue;
            }
            match resp.get("subtype").and_then(Value::as_str) {
                Some("success") => break,
                Some("error") => {
                    let msg = resp
                        .get("error")
                        .and_then(Value::as_str)
                        .unwrap_or("initialize failed");
                    bail!("claude initialize failed: {msg}");
                }
                _ => bail!("claude initialize returned an unexpected control_response"),
            }
        }

        let (events, events_rx) = mpsc::channel(256);
        let asked = Asked::default();
        let cancelled = Arc::new(AtomicBool::new(false));
        tokio::spawn(pump(
            tx.clone(),
            asked.clone(),
            cancelled.clone(),
            lines,
            events,
            answers(access, tree),
        ));

        let session = resume.unwrap_or_default().to_string();
        Ok((
            Claude {
                writer: tx,
                asked,
                requests: AtomicU64::new(2),
                cancelled,
            },
            session,
            events_rx,
        ))
    }

    pub async fn prompt(&self, text: &str) -> anyhow::Result<()> {
        self.cancelled.store(false, Ordering::SeqCst);
        self.send(json!({
            "type": "user",
            "message": {"role": "user", "content": text},
        }))
    }

    pub async fn answer(&self, request: Value, choice: &str) -> anyhow::Result<()> {
        let Some(request_id) = request.as_str() else {
            return Ok(());
        };
        let Some(input) = self.take_asked(request_id) else {
            return Ok(());
        };
        if choice == "allow" {
            return self.send(allow_response(request_id, input));
        }
        self.send_deny(request_id, "denied from the phone")
    }

    pub async fn decline(&self, request: Value) -> anyhow::Result<()> {
        let Some(request_id) = request.as_str() else {
            return Ok(());
        };
        if self.take_asked(request_id).is_none() {
            return Ok(());
        }
        self.send_deny(request_id, "no turn is running")
    }

    pub async fn cancel(&self) -> anyhow::Result<()> {
        self.cancelled.store(true, Ordering::SeqCst);
        let id = format!("redil-{}", self.requests.fetch_add(1, Ordering::Relaxed));
        self.send(json!({
            "type": "control_request",
            "request_id": id,
            "request": {"subtype": "interrupt"},
        }))?;
        let open: Vec<String> = match self.asked.lock() {
            Ok(mut asked) => asked.drain().map(|(id, _)| id).collect(),
            Err(_) => bail!("open permission requests poisoned"),
        };
        for request_id in open {
            self.send_deny(&request_id, "turn cancelled")?;
        }
        Ok(())
    }

    fn send_deny(&self, request_id: &str, message: &str) -> anyhow::Result<()> {
        self.send(json!({
            "type": "control_response",
            "response": {
                "subtype": "success",
                "request_id": request_id,
                "response": {"behavior": "deny", "message": message},
            }
        }))
    }

    fn send(&self, value: Value) -> anyhow::Result<()> {
        self.writer
            .send(value)
            .map_err(|_| anyhow::anyhow!("claude's input is closed"))
    }

    fn take_asked(&self, request_id: &str) -> Option<Value> {
        self.asked
            .lock()
            .ok()
            .and_then(|mut asked| asked.remove(request_id))
    }
}

async fn write_lines<W: AsyncWrite + Unpin>(
    mut writer: W,
    mut lines: mpsc::UnboundedReceiver<Value>,
) {
    while let Some(value) = lines.recv().await {
        let mut line = value.to_string();
        line.push('\n');
        if let Err(error) = writer.write_all(line.as_bytes()).await {
            transcript::warn(&format!("writing to claude failed: {error}"));
            return;
        }
        if let Err(error) = writer.flush().await {
            transcript::warn(&format!("writing to claude failed: {error}"));
            return;
        }
    }
}

/// Which `can_use_tool` requests the driver allows by itself.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Allows {
    Nothing,
    Everything,
    /// Everything but a file write that leaves this tree.
    OnBranch(PathBuf),
}

impl Allows {
    fn allows(&self, request: Option<&Value>) -> bool {
        match self {
            Self::Nothing => false,
            Self::Everything => true,
            Self::OnBranch(tree) => {
                let read = request.zip(crate::adapters::by_agent("claude")).map(|(request, adapter)| adapter.permission_request(request));
                match read {
                    Some(edit @ Request::Edit(_)) => checkout::stays_on_branch(&edit, tree),
                    Some(Request::Command | Request::Other) => true,
                    None => false,
                }
            }
        }
    }
}

fn answers(access: Option<at_proto::Access>, tree: &Path) -> Allows {
    match access {
        Some(at_proto::Access::Branch) => Allows::OnBranch(tree.to_path_buf()),
        Some(at_proto::Access::Full) => Allows::Everything,
        Some(at_proto::Access::Ask) | None => Allows::Nothing,
    }
}

async fn pump<R: AsyncRead + Unpin>(
    writer: mpsc::UnboundedSender<Value>,
    asked: Asked,
    cancelled: Arc<AtomicBool>,
    mut lines: tokio::io::Lines<BufReader<R>>,
    events: mpsc::Sender<Event>,
    allows: Allows,
) {
    let mut state = TurnState::default();
    loop {
        match lines.next_line().await {
            Ok(Some(line)) => {
                if line.trim().is_empty() {
                    continue;
                }
                let value: Value = match serde_json::from_str(&line) {
                    Ok(value) => value,
                    Err(error) => {
                        transcript::warn(&format!("skipped a non-JSON line from claude ({error})"));
                        continue;
                    }
                };
                if value.get("type").and_then(Value::as_str) == Some("control_request") {
                    if let Some((request_id, input, event)) = control_request(&value) {
                        if allows.allows(value.get("request")) {
                            let _ = writer.send(allow_response(&request_id, input));
                            continue;
                        }
                        if let Ok(mut map) = asked.lock() {
                            map.insert(request_id, input);
                        }
                        if events.send(event).await.is_err() {
                            return;
                        }
                    } else if let Some(request_id) =
                        value.get("request_id").and_then(Value::as_str)
                    {
                        let _ = writer.send(json!({
                            "type": "control_response",
                            "response": {
                                "subtype": "error",
                                "request_id": request_id,
                                "error": "not supported",
                            }
                        }));
                    }
                    continue;
                }
                let was_cancelled = if value.get("type").and_then(Value::as_str) == Some("result") {
                    cancelled.swap(false, Ordering::SeqCst)
                } else {
                    false
                };
                for event in read(&value, &mut state, was_cancelled) {
                    if events.send(event).await.is_err() {
                        return;
                    }
                }
            }
            Ok(None) => {
                let _ = events.send(Event::Exited("claude exited".into())).await;
                return;
            }
            Err(error) => {
                let _ = events
                    .send(Event::Exited(format!("reading from claude failed: {error}")))
                    .await;
                return;
            }
        }
    }
}

fn allow_response(request_id: &str, input: Value) -> Value {
    json!({
        "type": "control_response",
        "response": {
            "subtype": "success",
            "request_id": request_id,
            "response": {"behavior": "allow", "updatedInput": input},
        }
    })
}

fn control_request(line: &Value) -> Option<(String, Value, Event)> {
    let request_id = line.get("request_id").and_then(Value::as_str)?.to_string();
    let req = line.get("request")?;
    if req.get("subtype").and_then(Value::as_str) != Some("can_use_tool") {
        return None;
    }
    let tool_name = req
        .get("tool_name")
        .and_then(Value::as_str)
        .unwrap_or("Tool");
    let title = req
        .get("description")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or(tool_name)
        .to_string();
    let input = req.get("input").cloned().unwrap_or_else(|| json!({}));
    let question = Question {
        id: request_id.clone(),
        title,
        options: vec![
            Choice {
                id: "allow".into(),
                label: "Allow".into(),
                allow: true,
            },
            Choice {
                id: "deny".into(),
                label: "Deny".into(),
                allow: false,
            },
        ],
    };
    Some((
        request_id.clone(),
        input,
        Event::Permission {
            request: Value::String(request_id),
            question,
        },
    ))
}

fn read(line: &Value, state: &mut TurnState, was_cancelled: bool) -> Vec<Event> {
    let Some(kind) = line.get("type").and_then(Value::as_str) else {
        return Vec::new();
    };
    match kind {
        "system" => {
            if line.get("subtype").and_then(Value::as_str) == Some("init") {
                if let Some(id) = line
                    .get("session_id")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    return vec![Event::Session(id.to_string())];
                }
            }
            Vec::new()
        }
        "assistant" => {
            let Some(blocks) = line
                .pointer("/message/content")
                .and_then(Value::as_array)
            else {
                return Vec::new();
            };
            let mut out = Vec::new();
            for block in blocks {
                match block.get("type").and_then(Value::as_str) {
                    Some("text") => {
                        if let Some(text) = block.get("text").and_then(Value::as_str) {
                            state.saw_text = true;
                            out.push(Event::Text(text.to_string()));
                        }
                    }
                    Some("tool_use") => {
                        let id = block
                            .get("id")
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                            .to_string();
                        let name = block
                            .get("name")
                            .and_then(Value::as_str)
                            .unwrap_or("tool");
                        let detail = block
                            .pointer("/input/command")
                            .or_else(|| block.pointer("/input/file_path"))
                            .and_then(Value::as_str)
                            .filter(|s| !s.is_empty());
                        let title = match detail {
                            Some(d) => format!("{name} {d}"),
                            None => name.to_string(),
                        };
                        out.push(Event::Tool {
                            id,
                            title,
                            status: Some("running".into()),
                        });
                    }
                    _ => {}
                }
            }
            out
        }
        "user" => {
            let Some(blocks) = line
                .pointer("/message/content")
                .and_then(Value::as_array)
            else {
                return Vec::new();
            };
            let mut out = Vec::new();
            for block in blocks {
                if block.get("type").and_then(Value::as_str) == Some("tool_result") {
                    let id = block
                        .get("tool_use_id")
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_string();
                    let is_error = block
                        .get("is_error")
                        .and_then(Value::as_bool)
                        .unwrap_or(false);
                    out.push(Event::Tool {
                        id,
                        title: String::new(),
                        status: Some(if is_error { "failed" } else { "completed" }.into()),
                    });
                }
            }
            out
        }
        "result" => {
            let saw_text = std::mem::take(&mut state.saw_text);
            if was_cancelled {
                return vec![Event::TurnEnded(StopReason::Cancelled)];
            }
            let is_error = line
                .get("is_error")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            if is_error {
                let mut out = Vec::new();
                if !saw_text {
                    if let Some(text) = line
                        .get("result")
                        .and_then(Value::as_str)
                        .filter(|s| !s.is_empty())
                    {
                        out.push(Event::Text(text.to_string()));
                    }
                }
                out.push(Event::TurnEnded(StopReason::Refused));
                return out;
            }
            let stop = match line.get("stop_reason").and_then(Value::as_str) {
                Some("max_tokens") => StopReason::MaxTokens,
                _ => StopReason::EndTurn,
            };
            vec![Event::TurnEnded(stop)]
        }
        "control_response" => {
            if line.pointer("/response/subtype").and_then(Value::as_str) == Some("error") {
                let error = line
                    .pointer("/response/error")
                    .and_then(Value::as_str)
                    .unwrap_or("unknown error");
                transcript::warn(&format!("claude control_response error: {error}"));
            }
            Vec::new()
        }
        _ => Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    use tokio::io::{
        AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream, Lines, ReadHalf, WriteHalf,
    };
    use tokio::time::timeout;

    const WAIT: Duration = Duration::from_secs(5);
    const TURN_FIXTURE: &str = include_str!("../../tests/fixtures/claude/turn.jsonl");
    const ASK_FIXTURE: &str = include_str!("../../tests/fixtures/claude/ask.jsonl");

    struct Fake {
        lines: Lines<BufReader<ReadHalf<DuplexStream>>>,
        writer: WriteHalf<DuplexStream>,
    }

    impl Fake {
        async fn recv(&mut self) -> Value {
            let line = timeout(WAIT, self.lines.next_line())
                .await
                .expect("fake timed out")
                .expect("read")
                .expect("eof");
            serde_json::from_str(&line).expect("json")
        }

        async fn send(&mut self, value: Value) {
            let mut line = value.to_string();
            line.push('\n');
            timeout(WAIT, self.writer.write_all(line.as_bytes()))
                .await
                .expect("fake write timed out")
                .expect("write");
        }

        async fn send_fixture(&mut self, fixture: &str) {
            for line in fixture.lines().filter(|l| !l.trim().is_empty()) {
                let value: Value = serde_json::from_str(line).expect("fixture json");
                self.send(value).await;
            }
        }

        async fn handshake(&mut self) -> Value {
            let init = self.recv().await;
            self.send(json!({
                "type": "control_response",
                "response": {
                    "subtype": "success",
                    "request_id": init["request_id"],
                    "response": {},
                }
            }))
            .await;
            init
        }
    }

    type Client = (ReadHalf<DuplexStream>, WriteHalf<DuplexStream>);

    fn pair() -> (Client, Fake) {
        let (client, agent) = tokio::io::duplex(64 * 1024);
        let (agent_read, agent_write) = tokio::io::split(agent);
        let fake = Fake {
            lines: BufReader::new(agent_read).lines(),
            writer: agent_write,
        };
        (tokio::io::split(client), fake)
    }

    async fn started(fake: &mut Fake, client: Client) -> (Claude, String, mpsc::Receiver<Event>) {
        let (read, write) = client;
        let (started, _) = timeout(WAIT, async {
            tokio::join!(Claude::start(read, write), fake.handshake())
        })
        .await
        .expect("start timed out");
        started.expect("start")
    }

    async fn next(events: &mut mpsc::Receiver<Event>) -> Event {
        timeout(WAIT, events.recv())
            .await
            .expect("event timed out")
            .expect("event channel closed")
    }

    #[tokio::test]
    async fn start_sends_initialize_and_waits_for_success() {
        let (client, mut fake) = pair();
        let (read, write) = client;
        let (started, init) = timeout(WAIT, async {
            tokio::join!(Claude::start(read, write), fake.handshake())
        })
        .await
        .expect("start timed out");
        let (_claude, session, _events) = started.expect("start");
        assert_eq!(session, "");
        assert_eq!(init["type"], "control_request");
        assert_eq!(init["request"]["subtype"], "initialize");
    }

    #[tokio::test]
    async fn start_fails_on_an_initialize_error() {
        let (client, mut fake) = pair();
        let (read, write) = client;
        let (started, ()) = timeout(WAIT, async {
            tokio::join!(Claude::start(read, write), async {
                let init = fake.recv().await;
                fake.send(json!({
                    "type": "control_response",
                    "response": {
                        "subtype": "error",
                        "request_id": init["request_id"],
                        "error": "bad token",
                    }
                }))
                .await;
            })
        })
        .await
        .expect("start timed out");
        let err = started.err().expect("must fail");
        assert!(err.to_string().contains("bad token"), "err: {err}");
    }

    #[tokio::test]
    async fn a_turn_reads_as_text_tool_text_end() {
        let (client, mut fake) = pair();
        let (_claude, _id, mut events) = started(&mut fake, client).await;
        fake.send_fixture(TURN_FIXTURE).await;
        assert_eq!(next(&mut events).await, Event::Session("sess-1".into()));
        assert_eq!(next(&mut events).await, Event::Text("Running touch.".into()));
        assert_eq!(
            next(&mut events).await,
            Event::Tool {
                id: "toolu-1".into(),
                title: "Bash touch probe.txt".into(),
                status: Some("running".into()),
            }
        );
        assert_eq!(
            next(&mut events).await,
            Event::Tool {
                id: "toolu-1".into(),
                title: String::new(),
                status: Some("completed".into()),
            }
        );
        assert_eq!(next(&mut events).await, Event::Text("done".into()));
        assert_eq!(
            next(&mut events).await,
            Event::TurnEnded(StopReason::EndTurn)
        );
    }

    #[tokio::test]
    async fn init_reports_the_session_id() {
        let (client, mut fake) = pair();
        let (_claude, _id, mut events) = started(&mut fake, client).await;
        fake.send(json!({"type": "system", "subtype": "init", "session_id": "cs-42"}))
            .await;
        assert_eq!(next(&mut events).await, Event::Session("cs-42".into()));
    }

    #[tokio::test]
    async fn can_use_tool_is_a_permission_and_allow_echoes_the_input() {
        let (client, mut fake) = pair();
        let (claude, _id, mut events) = started(&mut fake, client).await;
        fake.send_fixture(ASK_FIXTURE).await;
        assert_eq!(next(&mut events).await, Event::Session("sess-1".into()));
        assert!(matches!(next(&mut events).await, Event::Tool { .. }));
        let Event::Permission { request, question } = next(&mut events).await else {
            panic!("expected permission");
        };
        assert_eq!(question.title, "Create empty probe file");
        assert_eq!(
            question.options,
            vec![
                Choice {
                    id: "allow".into(),
                    label: "Allow".into(),
                    allow: true
                },
                Choice {
                    id: "deny".into(),
                    label: "Deny".into(),
                    allow: false
                },
            ]
        );
        claude.answer(request, "allow").await.expect("answer");
        let reply = fake.recv().await;
        assert_eq!(reply["type"], "control_response");
        assert_eq!(reply["response"]["subtype"], "success");
        assert_eq!(reply["response"]["request_id"], "req-ask-1");
        assert_eq!(reply["response"]["response"]["behavior"], "allow");
        assert_eq!(
            reply["response"]["response"]["updatedInput"],
            json!({"command": "touch probe.txt", "description": "Create empty probe file"})
        );
    }

    #[tokio::test]
    async fn a_tool_request_is_allowed_by_the_driver_under_branch_and_full_only() {
        use at_proto::Access;
        let table = [
            (Some(Access::Branch), true),
            (Some(Access::Full), true),
            (Some(Access::Ask), false),
            (None, false),
        ];
        for (access, allowed) in table {
            let (client, mut fake) = pair();
            let (read, write) = client;
            let (started, _) = timeout(WAIT, async {
                tokio::join!(Claude::start_with(read, write, Path::new("/src/tree"), None, access), fake.handshake())
            })
            .await
            .expect("start timed out");
            let (_claude, _id, mut events) = started.expect("start");
            let input = json!({"command": "cargo test"});
            fake.send(json!({
                "type": "control_request",
                "request_id": "req-bash",
                "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": input}
            }))
            .await;
            if allowed {
                let reply = fake.recv().await;
                assert_eq!(reply["response"]["request_id"], "req-bash", "{access:?}");
                assert_eq!(reply["response"]["response"]["behavior"], "allow", "{access:?}");
                assert_eq!(reply["response"]["response"]["updatedInput"], input, "{access:?}");
                assert!(events.try_recv().is_err(), "{access:?}: nothing is asked");
            } else {
                assert!(
                    matches!(next(&mut events).await, Event::Permission { .. }),
                    "{access:?}: the request reaches the event stream"
                );
            }
        }
    }

    #[tokio::test]
    async fn a_file_write_that_leaves_the_tree_is_asked_on_the_branch_only() {
        use at_proto::Access;
        const OUTSIDE: &str = include_str!("../../../claude/tests/fixtures/control-can-use-tool-write-outside.json");
        let tree = std::env::temp_dir().join(format!("at-claude-writes-{}", std::process::id()));
        std::fs::create_dir_all(&tree).expect("tree");
        let outside: Value = serde_json::from_str(OUTSIDE).expect("json");
        let mut inside = outside.clone();
        inside["request"]["input"]["file_path"] = tree.join("in.txt").to_string_lossy().into_owned().into();
        for (access, request, allowed) in [
            (Access::Branch, &inside, true),
            (Access::Branch, &outside, false),
            (Access::Full, &outside, true),
        ] {
            let (client, mut fake) = pair();
            let (read, write) = client;
            let (started, _) = timeout(WAIT, async {
                tokio::join!(Claude::start_with(read, write, &tree, None, Some(access)), fake.handshake())
            })
            .await
            .expect("start timed out");
            let (_claude, _id, mut events) = started.expect("start");
            fake.send(request.clone()).await;
            if allowed {
                assert_eq!(fake.recv().await["response"]["response"]["behavior"], "allow", "{access:?}");
                assert!(events.try_recv().is_err(), "{access:?}: nothing is asked");
            } else {
                assert!(matches!(next(&mut events).await, Event::Permission { .. }), "{access:?}: left to be asked");
            }
        }
        std::fs::remove_dir_all(&tree).expect("tree goes");
    }

    #[tokio::test]
    async fn a_driver_allowed_request_does_not_swallow_the_next_turn() {
        let (client, mut fake) = pair();
        let (read, write) = client;
        let (started, _) = timeout(WAIT, async {
            tokio::join!(
                Claude::start_with(read, write, Path::new("/src/tree"), None, Some(at_proto::Access::Branch)),
                fake.handshake()
            )
        })
        .await
        .expect("start timed out");
        let (_claude, _id, mut events) = started.expect("start");
        fake.send(json!({
            "type": "control_request",
            "request_id": "req-1",
            "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "ls"}}
        }))
        .await;
        assert_eq!(fake.recv().await["response"]["response"]["behavior"], "allow");
        fake.send(json!({"type": "result", "is_error": false, "stop_reason": "end_turn", "result": ""}))
            .await;
        assert_eq!(next(&mut events).await, Event::TurnEnded(StopReason::EndTurn));
    }

    #[tokio::test]
    async fn deny_sends_behavior_deny() {
        let (client, mut fake) = pair();
        let (claude, _id, mut events) = started(&mut fake, client).await;
        fake.send(json!({
            "type": "control_request",
            "request_id": "req-2",
            "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "rm -rf /"}}
        }))
        .await;
        let Event::Permission { request, .. } = next(&mut events).await else {
            panic!("expected permission");
        };
        claude.answer(request, "deny").await.expect("answer");
        let reply = fake.recv().await;
        assert_eq!(reply["response"]["request_id"], "req-2");
        assert_eq!(reply["response"]["response"]["behavior"], "deny");
    }

    #[tokio::test]
    async fn decline_after_a_cancel_sends_one_deny() {
        let (client, mut fake) = pair();
        let (claude, _id, mut events) = started(&mut fake, client).await;
        claude.cancel().await.expect("cancel");
        let interrupt = fake.recv().await;
        assert_eq!(interrupt["request"]["subtype"], "interrupt");
        // A late control_request arriving while winding down gets declined through Driver's Decline path.
        fake.send(json!({
            "type": "control_request",
            "request_id": "req-late",
            "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "ls"}}
        }))
        .await;
        let Event::Permission { request, .. } = next(&mut events).await else {
            panic!("expected permission");
        };
        claude.decline(request.clone()).await.expect("decline");
        claude.decline(request).await.expect("second decline is a no-op");
        let reply = fake.recv().await;
        assert_eq!(reply["response"]["request_id"], "req-late");
        assert_eq!(reply["response"]["response"]["behavior"], "deny");
        // Next message is our prompt, proving no duplicate deny was sent.
        claude.prompt("next").await.expect("prompt");
        assert_eq!(fake.recv().await["type"], "user");
    }

    #[tokio::test]
    async fn an_unknown_control_request_gets_an_error_response() {
        let (client, mut fake) = pair();
        let (_claude, _id, _events) = started(&mut fake, client).await;
        fake.send(json!({
            "type": "control_request",
            "request_id": "req-unk",
            "request": {"subtype": "future_hook"}
        }))
        .await;
        let reply = fake.recv().await;
        assert_eq!(reply["type"], "control_response");
        assert_eq!(reply["response"]["subtype"], "error");
        assert_eq!(reply["response"]["request_id"], "req-unk");
    }

    #[tokio::test]
    async fn an_error_result_is_refused_with_its_text() {
        let (client, mut fake) = pair();
        let (_claude, _id, mut events) = started(&mut fake, client).await;
        fake.send(json!({
            "type": "result",
            "subtype": "error_during_execution",
            "is_error": true,
            "result": "API overloaded"
        }))
        .await;
        assert_eq!(next(&mut events).await, Event::Text("API overloaded".into()));
        assert_eq!(
            next(&mut events).await,
            Event::TurnEnded(StopReason::Refused)
        );
    }

    #[tokio::test]
    async fn a_result_after_interrupt_is_cancelled() {
        let (client, mut fake) = pair();
        let (claude, _id, mut events) = started(&mut fake, client).await;
        claude.prompt("work").await.expect("prompt");
        let _user = fake.recv().await;
        claude.cancel().await.expect("cancel");
        let interrupt = fake.recv().await;
        assert_eq!(interrupt["request"]["subtype"], "interrupt");
        fake.send(json!({
            "type": "result",
            "subtype": "success",
            "is_error": false,
            "stop_reason": "end_turn",
            "result": ""
        }))
        .await;
        assert_eq!(
            next(&mut events).await,
            Event::TurnEnded(StopReason::Cancelled)
        );
    }

    #[tokio::test]
    async fn noise_is_ignored() {
        let (client, mut fake) = pair();
        let (_claude, _id, mut events) = started(&mut fake, client).await;
        for line in [
            json!({"type": "system", "subtype": "hook_started", "hook_id": "h1"}),
            json!({"type": "system", "subtype": "hook_response", "hook_id": "h1"}),
            json!({"type": "system", "subtype": "thinking_tokens", "tokens": 12}),
            json!({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed"}}),
            json!({"type": "unknown_future_event", "data": 1}),
        ] {
            fake.send(line).await;
        }
        fake.send(json!({
            "type": "result",
            "subtype": "success",
            "is_error": false,
            "stop_reason": "end_turn",
            "result": ""
        }))
        .await;
        assert_eq!(
            next(&mut events).await,
            Event::TurnEnded(StopReason::EndTurn)
        );
    }
}
