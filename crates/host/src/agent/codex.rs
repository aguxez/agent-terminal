//! The Codex `app-server` binding: JSON-RPC 2.0 over stdio.

use std::path::Path;
use std::sync::{Arc, Mutex};

use at_a2a::{Choice, Question, StopReason};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::mpsc;

use super::binding::Event;
use super::jsonrpc::{Incoming, Peer, METHOD_NOT_FOUND};
use super::transcript;

/// The ids of approval requests Codex is still waiting on.
type Asked = Arc<Mutex<Vec<Value>>>;

pub struct Codex {
    peer: Peer,
    thread: String,
    turn: Arc<Mutex<Option<String>>>,
    asked: Asked,
}

#[derive(Default)]
struct TurnState {
    final_seen: bool,
    last_message: Option<String>,
}

#[derive(Deserialize)]
struct ThreadReply {
    thread: ThreadInfo,
}

#[derive(Deserialize)]
struct ThreadInfo {
    id: String,
}

#[derive(Deserialize)]
struct TurnReply {
    turn: TurnInfo,
}

#[derive(Deserialize)]
struct TurnInfo {
    id: String,
}

#[derive(Deserialize)]
struct ItemParams {
    item: Item,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
enum Item {
    AgentMessage {
        text: Option<String>,
        phase: Option<String>,
    },
    CommandExecution {
        id: String,
        command: Option<String>,
        status: Option<String>,
    },
    FileChange {
        id: String,
        changes: Option<Vec<FileChangeEntry>>,
        status: Option<String>,
    },
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
struct FileChangeEntry {
    path: String,
}

#[derive(Deserialize)]
struct TurnCompletedParams {
    turn: CompletedTurn,
}

#[derive(Deserialize)]
struct CompletedTurn {
    status: String,
    error: Option<TurnError>,
}

#[derive(Deserialize)]
struct TurnError {
    message: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CommandApprovalParams {
    command: Option<String>,
    parsed_cmd: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FileApprovalParams {
    changes: Option<Vec<FileChangeEntry>>,
    grant_root: Option<String>,
}

/// What a thread may write.
#[derive(Debug, Clone, Copy)]
enum Sandbox {
    Full,
    Workspace,
    ReadOnly,
}

impl Codex {
    pub async fn start<R, W>(
        reader: R,
        writer: W,
        cwd: &Path,
        resume: Option<&str>,
        model: Option<&str>,
    ) -> anyhow::Result<(Codex, String, mpsc::Receiver<Event>)>
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        Self::start_with(reader, writer, cwd, resume, model, None).await
    }

    /// [`Codex::start`] in Codex's read-only sandbox, where nothing is asked
    /// and nothing can be written.
    pub async fn start_reading<R, W>(
        reader: R,
        writer: W,
        cwd: &Path,
        model: Option<&str>,
    ) -> anyhow::Result<(Codex, String, mpsc::Receiver<Event>)>
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        Self::open(reader, writer, cwd, None, model, Sandbox::ReadOnly).await
    }

    pub async fn start_with<R, W>(
        reader: R,
        writer: W,
        cwd: &Path,
        resume: Option<&str>,
        model: Option<&str>,
        access: Option<at_proto::Access>,
    ) -> anyhow::Result<(Codex, String, mpsc::Receiver<Event>)>
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        let sandbox = match access {
            Some(at_proto::Access::Full) => Sandbox::Full,
            _ => Sandbox::Workspace,
        };
        Self::open(reader, writer, cwd, resume, model, sandbox).await
    }

    async fn open<R, W>(
        reader: R,
        writer: W,
        cwd: &Path,
        resume: Option<&str>,
        model: Option<&str>,
        sandbox: Sandbox,
    ) -> anyhow::Result<(Codex, String, mpsc::Receiver<Event>)>
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        let (peer, incoming) = Peer::spawn(reader, writer);
        let (events, events_rx) = mpsc::channel(256);
        let asked = Asked::default();
        let turn = Arc::new(Mutex::new(None));
        tokio::spawn(pump(
            peer.clone(),
            asked.clone(),
            turn.clone(),
            incoming,
            events,
        ));

        peer.call(
            "initialize",
            json!({"clientInfo": {"name": "redil", "version": env!("CARGO_PKG_VERSION")}}),
        )
        .await?;
        peer.notify("initialized", json!({}))?;

        let mut params = Map::new();
        params.insert("cwd".into(), json!(cwd.to_string_lossy()));
        match sandbox {
            Sandbox::Full => {
                params.insert("approvalPolicy".into(), json!("never"));
                params.insert("sandbox".into(), json!("danger-full-access"));
            }
            Sandbox::Workspace => {
                params.insert("approvalPolicy".into(), json!("on-request"));
                params.insert("approvalsReviewer".into(), json!("auto_review"));
                params.insert("sandbox".into(), json!("workspace-write"));
            }
            Sandbox::ReadOnly => {
                params.insert("approvalPolicy".into(), json!("never"));
                params.insert("sandbox".into(), json!("read-only"));
            }
        }
        if let Some(model) = model {
            params.insert("model".into(), json!(model));
        }

        let thread = match resume {
            Some(thread_id) => {
                params.insert("threadId".into(), json!(thread_id));
                let result = peer.call("thread/resume", Value::Object(params)).await?;
                serde_json::from_value::<ThreadReply>(result)
                    .map(|r| r.thread.id)
                    .unwrap_or_else(|_| thread_id.to_string())
            }
            None => {
                let result = peer.call("thread/start", Value::Object(params)).await?;
                let opened: ThreadReply = serde_json::from_value(result)?;
                opened.thread.id
            }
        };

        Ok((
            Codex {
                peer,
                thread: thread.clone(),
                turn,
                asked,
            },
            thread,
            events_rx,
        ))
    }

    pub async fn prompt(&self, text: &str) -> anyhow::Result<()> {
        let result = self
            .peer
            .call(
                "turn/start",
                json!({
                    "threadId": self.thread,
                    "input": [{"type": "text", "text": text}],
                }),
            )
            .await?;
        if let Ok(started) = serde_json::from_value::<TurnReply>(result) {
            if let Ok(mut slot) = self.turn.lock() {
                *slot = Some(started.turn.id);
            }
        }
        Ok(())
    }

    pub async fn answer(&self, request: Value, choice: &str) -> anyhow::Result<()> {
        if !self.take_asked(&request) {
            return Ok(());
        }
        let decision = if choice == "accept" || choice == "allow" {
            "accept"
        } else {
            "decline"
        };
        self.peer.respond(request, json!({"decision": decision}))
    }

    pub async fn decline(&self, request: Value) -> anyhow::Result<()> {
        if !self.take_asked(&request) {
            return Ok(());
        }
        self.peer.respond(request, json!({"decision": "cancel"}))
    }

    pub async fn cancel(&self) -> anyhow::Result<()> {
        let turn_id = self.turn.lock().ok().and_then(|slot| slot.clone());
        if let Some(turn_id) = turn_id {
            self.peer
                .send(
                    "turn/interrupt",
                    json!({"threadId": self.thread, "turnId": turn_id}),
                )?;
        }
        let open = match self.asked.lock() {
            Ok(mut asked) => std::mem::take(&mut *asked),
            Err(_) => anyhow::bail!("open approval requests poisoned"),
        };
        for id in open {
            self.peer.respond(id, json!({"decision": "cancel"}))?;
        }
        Ok(())
    }

    fn take_asked(&self, request: &Value) -> bool {
        match self.asked.lock() {
            Ok(mut asked) => {
                let before = asked.len();
                asked.retain(|id| id != request);
                asked.len() != before
            }
            Err(_) => true,
        }
    }
}

async fn pump(
    peer: Peer,
    asked: Asked,
    turn: Arc<Mutex<Option<String>>>,
    mut incoming: mpsc::UnboundedReceiver<Incoming>,
    events: mpsc::Sender<Event>,
) {
    let mut state = TurnState::default();
    while let Some(message) = incoming.recv().await {
        let last = matches!(message, Incoming::Closed(_));
        if matches!(&message, Incoming::Notification { method, .. } if method == "turn/completed") {
            if let Ok(mut slot) = turn.lock() {
                *slot = None;
            }
        }
        let emitted = match &message {
            Incoming::Request { id, method, params } => {
                match server_request(id, method, params) {
                    Some(event) => {
                        if let (Event::Permission { request, .. }, Ok(mut asked)) =
                            (&event, asked.lock())
                        {
                            asked.push(request.clone());
                        }
                        vec![event]
                    }
                    None => {
                        transcript::warn(&format!("refused unsupported codex request: {method}"));
                        if let Err(error) = peer.respond_error(
                            id.clone(),
                            METHOD_NOT_FOUND,
                            &format!("{method} is not supported"),
                        ) {
                            transcript::warn(&format!("could not refuse {method}: {error}"));
                        }
                        Vec::new()
                    }
                }
            }
            _ => read(&message, &mut state),
        };
        for event in emitted {
            if events.send(event).await.is_err() {
                return;
            }
        }
        if last {
            return;
        }
    }
}

fn read(incoming: &Incoming, state: &mut TurnState) -> Vec<Event> {
    match incoming {
        Incoming::Notification { method, params } => notification(method, params, state),
        Incoming::Closed(_) => vec![Event::Exited("codex app-server closed".into())],
        Incoming::Request { id, method, params } => server_request(id, method, params)
            .into_iter()
            .collect(),
        Incoming::Response { reply, .. } => {
            if let Err(error) = reply {
                transcript::warn(&format!(
                    "codex request failed: {} ({})",
                    error.message, error.code
                ));
            }
            Vec::new()
        }
    }
}

fn notification(method: &str, params: &Value, state: &mut TurnState) -> Vec<Event> {
    match method {
        "item/started" => {
            let Ok(parsed) = serde_json::from_value::<ItemParams>(params.clone()) else {
                return Vec::new();
            };
            match parsed.item {
                Item::CommandExecution { id, command, .. } => vec![Event::Tool {
                    id,
                    title: command.unwrap_or_default(),
                    status: Some("running".into()),
                }],
                Item::FileChange { id, changes, .. } => vec![Event::Tool {
                    id,
                    title: edit_title(changes.as_deref()),
                    status: Some("running".into()),
                }],
                Item::AgentMessage { .. } | Item::Other => Vec::new(),
            }
        }
        "item/completed" => {
            let Ok(parsed) = serde_json::from_value::<ItemParams>(params.clone()) else {
                return Vec::new();
            };
            match parsed.item {
                Item::AgentMessage { text, phase } => {
                    let text = text.unwrap_or_default();
                    if phase.as_deref() == Some("final_answer") {
                        state.final_seen = true;
                        vec![Event::Text(text)]
                    } else {
                        state.last_message = Some(text.clone());
                        vec![Event::Note(text)]
                    }
                }
                Item::CommandExecution {
                    id,
                    command,
                    status,
                } => vec![Event::Tool {
                    id,
                    title: command.unwrap_or_default(),
                    status: Some(completed_status(status.as_deref()).into()),
                }],
                Item::FileChange {
                    id,
                    changes,
                    status,
                } => vec![Event::Tool {
                    id,
                    title: edit_title(changes.as_deref()),
                    status: Some(completed_status(status.as_deref()).into()),
                }],
                Item::Other => Vec::new(),
            }
        }
        "turn/completed" => {
            let final_seen = std::mem::take(&mut state.final_seen);
            let last_message = state.last_message.take();
            let Ok(parsed) = serde_json::from_value::<TurnCompletedParams>(params.clone()) else {
                return vec![Event::TurnEnded(StopReason::EndTurn)];
            };
            let mut out = Vec::new();
            match parsed.turn.status.as_str() {
                "completed" => {
                    if !final_seen {
                        if let Some(msg) = last_message {
                            out.push(Event::Text(msg));
                        }
                    }
                    out.push(Event::TurnEnded(StopReason::EndTurn));
                }
                "interrupted" => out.push(Event::TurnEnded(StopReason::Cancelled)),
                "failed" => {
                    if !final_seen {
                        if let Some(msg) = parsed
                            .turn
                            .error
                            .and_then(|e| e.message)
                            .filter(|m| !m.is_empty())
                        {
                            out.push(Event::Text(msg));
                        } else if let Some(msg) = last_message {
                            out.push(Event::Text(msg));
                        }
                    }
                    out.push(Event::TurnEnded(StopReason::Refused));
                }
                _ => out.push(Event::TurnEnded(StopReason::EndTurn)),
            }
            out
        }
        _ => Vec::new(),
    }
}

fn completed_status(status: Option<&str>) -> &'static str {
    match status {
        Some("failed") | Some("declined") => "failed",
        _ => "completed",
    }
}

fn edit_title(changes: Option<&[FileChangeEntry]>) -> String {
    match changes.and_then(|list| list.first()) {
        Some(first) => format!("edit {}", first.path),
        None => "edit".into(),
    }
}

fn server_request(id: &Value, method: &str, params: &Value) -> Option<Event> {
    let title = match method {
        "item/commandExecution/requestApproval" => {
            let parsed: CommandApprovalParams = serde_json::from_value(params.clone()).ok()?;
            parsed
                .command
                .or(parsed.parsed_cmd)
                .unwrap_or_else(|| "Run command".into())
        }
        "item/fileChange/requestApproval" => {
            let parsed: FileApprovalParams = serde_json::from_value(params.clone()).ok()?;
            let paths = parsed
                .changes
                .unwrap_or_default()
                .into_iter()
                .map(|c| c.path)
                .collect::<Vec<_>>();
            if !paths.is_empty() {
                format!("Edit {}", paths.join(", "))
            } else if let Some(root) = parsed.grant_root {
                format!("Edit {root}")
            } else {
                "Edit files".into()
            }
        }
        _ => return None,
    };
    let question = Question {
        id: match id {
            Value::String(text) => text.clone(),
            other => other.to_string(),
        },
        title,
        options: vec![
            Choice {
                id: "accept".into(),
                label: "Allow".into(),
                allow: true,
            },
            Choice {
                id: "decline".into(),
                label: "Deny".into(),
                allow: false,
            },
        ],
    };
    Some(Event::Permission {
        request: id.clone(),
        question,
    })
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
    const TURN_FIXTURE: &str = include_str!("../../tests/fixtures/codex/turn.jsonl");
    const FAILED_FIXTURE: &str = include_str!("../../tests/fixtures/codex/failed.jsonl");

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

        async fn reply(&mut self, request: &Value, result: Value) {
            self.send(json!({"jsonrpc": "2.0", "id": request["id"], "result": result}))
                .await;
        }

        async fn handshake(&mut self, thread_id: &str) -> (Value, Value, Value) {
            let init = self.recv().await;
            self.reply(&init, json!({"userAgent": "codex/0.1"})).await;
            let initialized = self.recv().await;
            let open = self.recv().await;
            self.reply(&open, json!({"thread": {"id": thread_id}}))
                .await;
            (init, initialized, open)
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

    async fn started(fake: &mut Fake, client: Client) -> (Codex, String, mpsc::Receiver<Event>) {
        let (read, write) = client;
        let (started, _) = timeout(WAIT, async {
            tokio::join!(
                Codex::start(read, write, Path::new("/work"), None, None),
                fake.handshake("thr-1")
            )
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
    async fn a_turn_reads_as_tool_then_final_text_then_end() {
        let (client, mut fake) = pair();
        let (_codex, _id, mut events) = started(&mut fake, client).await;
        fake.send_fixture(TURN_FIXTURE).await;
        assert_eq!(
            next(&mut events).await,
            Event::Note("I will run the command in the workspace.".into())
        );
        assert_eq!(
            next(&mut events).await,
            Event::Tool {
                id: "exec-1".into(),
                title: "touch probe.txt".into(),
                status: Some("running".into()),
            }
        );
        assert_eq!(
            next(&mut events).await,
            Event::Tool {
                id: "exec-1".into(),
                title: "touch probe.txt".into(),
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
    async fn commentary_is_a_note_not_the_reply() {
        let (client, mut fake) = pair();
        let (_codex, _id, mut events) = started(&mut fake, client).await;
        fake.send_fixture(TURN_FIXTURE).await;
        let mut texts = Vec::new();
        let mut notes = Vec::new();
        loop {
            match next(&mut events).await {
                Event::Text(t) => texts.push(t),
                Event::Note(n) => notes.push(n),
                Event::TurnEnded(_) => break,
                _ => {}
            }
        }
        assert_eq!(notes, ["I will run the command in the workspace."]);
        assert_eq!(texts, ["done"]);
    }

    #[tokio::test]
    async fn a_turn_without_a_final_answer_replies_with_its_last_message() {
        let (client, mut fake) = pair();
        let (_codex, _id, mut events) = started(&mut fake, client).await;
        fake.send(json!({"method": "item/completed", "params": {
            "item": {"type": "agentMessage", "id": "m1", "text": "first", "phase": "commentary"}}}))
            .await;
        fake.send(json!({"method": "item/completed", "params": {
            "item": {"type": "agentMessage", "id": "m2", "text": "last", "phase": "commentary"}}}))
            .await;
        fake.send(json!({"method": "turn/completed", "params": {
            "turn": {"id": "turn-1", "status": "completed", "error": null}}}))
            .await;
        assert_eq!(next(&mut events).await, Event::Note("first".into()));
        assert_eq!(next(&mut events).await, Event::Note("last".into()));
        assert_eq!(next(&mut events).await, Event::Text("last".into()));
        assert_eq!(
            next(&mut events).await,
            Event::TurnEnded(StopReason::EndTurn)
        );
    }

    #[tokio::test]
    async fn a_failed_turn_is_refused_with_codexs_message() {
        let (client, mut fake) = pair();
        let (_codex, _id, mut events) = started(&mut fake, client).await;
        fake.send_fixture(FAILED_FIXTURE).await;
        assert_eq!(
            next(&mut events).await,
            Event::Text("The 'not-a-real-model' model is not supported.".into())
        );
        assert_eq!(
            next(&mut events).await,
            Event::TurnEnded(StopReason::Refused)
        );
    }

    #[tokio::test]
    async fn noise_is_ignored() {
        let (client, mut fake) = pair();
        let (_codex, _id, mut events) = started(&mut fake, client).await;
        for line in [
            json!({"method": "mcpServer/startupStatus/updated", "params": {"name": "x", "status": "ready"}}),
            json!({"method": "hook/started", "params": {"run": {"id": "h1"}}}),
            json!({"method": "account/updated", "params": {"planType": "plus"}}),
            json!({"method": "thread/tokenUsage/updated", "params": {"tokenUsage": {}}}),
            json!({"method": "warning", "params": {"message": "budget"}}),
            json!({"method": "item/started", "params": {"item": {"type": "futureUnknownItem", "id": "x"}}}),
            json!({"method": "item/completed", "params": {"item": {"type": "futureUnknownItem", "id": "x"}}}),
        ] {
            fake.send(line).await;
        }
        fake.send(json!({"method": "turn/completed", "params": {
            "turn": {"id": "turn-1", "status": "completed", "error": null}}}))
            .await;
        assert_eq!(
            next(&mut events).await,
            Event::TurnEnded(StopReason::EndTurn)
        );
    }

    #[tokio::test]
    async fn thread_start_says_approve_for_me() {
        let (client, mut fake) = pair();
        let (read, write) = client;
        let (started, (init, initialized, open)) = timeout(WAIT, async {
            tokio::join!(
                Codex::start(read, write, Path::new("/work"), None, None),
                fake.handshake("thr-1")
            )
        })
        .await
        .expect("start timed out");
        let (_codex, id, _events) = started.expect("start");
        assert_eq!(id, "thr-1");
        assert_eq!(init["method"], "initialize");
        assert_eq!(initialized["method"], "initialized");
        assert_eq!(open["method"], "thread/start");
        assert_eq!(open["params"]["cwd"], "/work");
        assert_eq!(open["params"]["approvalPolicy"], "on-request");
        assert_eq!(open["params"]["approvalsReviewer"], "auto_review");
        assert_eq!(open["params"]["sandbox"], "workspace-write");
        assert!(open["params"].get("model").is_none());

        let (client2, mut fake2) = pair();
        let (read2, write2) = client2;
        let (started2, (_, _, open2)) = timeout(WAIT, async {
            tokio::join!(
                Codex::start(read2, write2, Path::new("/work"), None, Some("o3")),
                fake2.handshake("thr-2")
            )
        })
        .await
        .expect("start timed out");
        started2.expect("start");
        assert_eq!(open2["params"]["model"], "o3");
    }

    #[tokio::test]
    async fn resume_uses_thread_resume() {
        let (client, mut fake) = pair();
        let (read, write) = client;
        let (started, (_, _, open)) = timeout(WAIT, async {
            tokio::join!(
                Codex::start(read, write, Path::new("/work"), Some("thr-0"), None),
                fake.handshake("thr-0")
            )
        })
        .await
        .expect("start timed out");
        let (_codex, id, _events) = started.expect("start");
        assert_eq!(id, "thr-0");
        assert_eq!(open["method"], "thread/resume");
        assert_eq!(open["params"]["threadId"], "thr-0");
        assert_eq!(open["params"]["approvalPolicy"], "on-request");
        assert_eq!(open["params"]["approvalsReviewer"], "auto_review");
        assert_eq!(open["params"]["sandbox"], "workspace-write");
    }

    #[tokio::test]
    async fn an_approval_is_a_permission_and_allow_accepts() {
        let (client, mut fake) = pair();
        let (codex, _id, mut events) = started(&mut fake, client).await;
        fake.send(json!({"jsonrpc": "2.0", "id": 7, "method": "item/commandExecution/requestApproval",
            "params": {"command": "rm -rf build"}}))
            .await;
        let Event::Permission { request, question } = next(&mut events).await else {
            panic!("expected permission");
        };
        assert_eq!(question.title, "rm -rf build");
        assert_eq!(
            question.options,
            vec![
                Choice {
                    id: "accept".into(),
                    label: "Allow".into(),
                    allow: true
                },
                Choice {
                    id: "decline".into(),
                    label: "Deny".into(),
                    allow: false
                },
            ]
        );
        timeout(WAIT, codex.answer(request, "accept"))
            .await
            .expect("answer timed out")
            .expect("answer");
        let reply = fake.recv().await;
        assert_eq!(reply["id"], 7);
        assert_eq!(reply["result"], json!({"decision": "accept"}));
    }

    #[tokio::test]
    async fn an_unknown_server_request_is_refused_not_hung() {
        let (client, mut fake) = pair();
        let (_codex, _id, _events) = started(&mut fake, client).await;
        fake.send(json!({"jsonrpc": "2.0", "id": 9, "method": "mcpServer/elicitation/request", "params": {}}))
            .await;
        let reply = fake.recv().await;
        assert_eq!(reply["id"], 9);
        assert_eq!(reply["error"]["code"], METHOD_NOT_FOUND);
    }

    #[tokio::test]
    async fn interrupt_names_the_running_turn() {
        let (client, mut fake) = pair();
        let (codex, _id, _events) = started(&mut fake, client).await;
        let (prompt_res, turn_req) = timeout(WAIT, async {
            tokio::join!(codex.prompt("hi"), async {
                let req = fake.recv().await;
                fake.reply(&req, json!({"turn": {"id": "turn-42"}})).await;
                req
            })
        })
        .await
        .expect("prompt timed out");
        prompt_res.expect("prompt");
        assert_eq!(turn_req["method"], "turn/start");
        assert_eq!(turn_req["params"]["threadId"], "thr-1");

        timeout(WAIT, codex.cancel())
            .await
            .expect("cancel timed out")
            .expect("cancel");
        let interrupt = fake.recv().await;
        assert_eq!(interrupt["method"], "turn/interrupt");
        assert_eq!(
            interrupt["params"],
            json!({"threadId": "thr-1", "turnId": "turn-42"})
        );
    }

    #[tokio::test]
    async fn full_access_opens_the_thread_with_never_and_full_access() {
        let (client, mut fake) = pair();
        let (read, write) = client;
        let (started, (_, _, open)) = timeout(WAIT, async {
            tokio::join!(
                Codex::start_with(
                    read,
                    write,
                    Path::new("/work"),
                    None,
                    None,
                    Some(at_proto::Access::Full),
                ),
                fake.handshake("thr-full")
            )
        })
        .await
        .expect("start timed out");
        started.expect("start");
        assert_eq!(open["method"], "thread/start");
        assert_eq!(open["params"]["approvalPolicy"], "never");
        assert_eq!(open["params"]["sandbox"], "danger-full-access");
        assert!(open["params"].get("approvalsReviewer").is_none());
    }

    #[tokio::test]
    async fn a_reading_thread_opens_read_only_and_asks_nothing() {
        let ((read, write), mut fake) = pair();
        let (started, (_, _, open)) = timeout(WAIT, async {
            tokio::join!(Codex::start_reading(read, write, Path::new("/work"), None), fake.handshake("thr-1"))
        })
        .await
        .expect("start timed out");
        started.expect("start");
        assert_eq!((open["params"]["sandbox"].as_str(), open["params"]["approvalPolicy"].as_str()), (Some("read-only"), Some("never")));
    }

    #[tokio::test]
    async fn the_thread_params_per_access() {
        use at_proto::Access::{Ask, Branch, Full};
        for (access, policy, sandbox, reviewer) in [
            (Some(Full), "never", "danger-full-access", None),
            (Some(Branch), "on-request", "workspace-write", Some("auto_review")),
            (Some(Ask), "on-request", "workspace-write", Some("auto_review")),
            (None, "on-request", "workspace-write", Some("auto_review")),
        ] {
            let (client, mut fake) = pair();
            let (read, write) = client;
            let (started, (_, _, open)) = timeout(WAIT, async {
                tokio::join!(
                    Codex::start_with(read, write, Path::new("/work"), None, None, access),
                    fake.handshake("thr-1")
                )
            })
            .await
            .expect("start timed out");
            started.expect("start");
            assert_eq!(open["params"]["approvalPolicy"], policy, "{access:?}");
            assert_eq!(open["params"]["sandbox"], sandbox, "{access:?}");
            assert_eq!(open["params"].get("approvalsReviewer").and_then(Value::as_str), reviewer, "{access:?}");
        }
    }

    #[test]
    fn the_hooks_flag_goes_before_app_server() {
        let opts = crate::agent::run::AgentOptions {
            harness: crate::agent::run::Harness::Codex,
            socket: std::path::PathBuf::from("/s"),
            cwd: std::path::PathBuf::from("/w"),
            model: None,
            resume: None,
            command: Vec::new(),
            harness_args: vec!["-c".into(), "features.hooks=true".into()],
            task_file: None,
            access: Some(at_proto::Access::Full),
            read_only: false,
        };
        assert_eq!(
            crate::agent::binding::command_line(&opts),
            ["codex", "-c", "features.hooks=true", "app-server"]
        );
    }
}
