//! The ACP (Agent Client Protocol) binding: the client side of `hermes acp`
//! and `agy acp`, over any byte stream.

use std::path::Path;
use std::sync::{Arc, Mutex};

use at_a2a::{Choice, Question, StopReason};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::mpsc;

use super::jsonrpc::{Incoming, Peer, Reply, METHOD_NOT_FOUND};
use super::transcript;

#[derive(Debug, Clone, PartialEq)]
pub enum Event {
    Text(String),
    Tool { id: String, title: String, status: Option<String> },
    /// `request` is the JSON-RPC id to hand back to [`Acp::answer`].
    Permission { request: Value, question: Question },
    TurnEnded(StopReason),
    Exited(String),
}

/// The ids of permission requests the agent is still waiting on.
type Asked = Arc<Mutex<Vec<Value>>>;

pub struct Acp {
    peer: Peer,
    session: String,
    asked: Asked,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Opened {
    session_id: Option<String>,
    config_options: Option<Vec<ConfigOption>>,
    models: Option<Value>,
}

#[derive(Deserialize)]
struct ConfigOption {
    id: String,
    category: Option<String>,
}

#[derive(Deserialize)]
struct UpdateParams {
    update: Update,
}

#[derive(Deserialize)]
#[serde(tag = "sessionUpdate", rename_all = "snake_case")]
enum Update {
    AgentMessageChunk { content: Content },
    ToolCall(ToolFields),
    #[serde(rename = "tool_call_update")]
    ToolChanged(ToolFields),
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
struct Content {
    text: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ToolFields {
    tool_call_id: String,
    title: Option<String>,
    status: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PermissionParams {
    options: Vec<PermissionOption>,
    tool_call: PermissionTool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PermissionOption {
    option_id: String,
    name: String,
    kind: String,
}

#[derive(Deserialize)]
struct PermissionTool {
    title: Option<String>,
    kind: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PromptResult {
    stop_reason: String,
}

impl Acp {
    /// Opens a session (or loads `resume`) and returns once the agent has
    /// answered every setup call.
    pub async fn start<R, W>(
        reader: R,
        writer: W,
        cwd: &Path,
        resume: Option<&str>,
        model: Option<&str>,
    ) -> anyhow::Result<(Acp, String, mpsc::Receiver<Event>)>
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        Self::start_with(reader, writer, cwd, resume, model, false).await
    }

    /// [`Acp::start`], answering the agent's file-edit requests itself when
    /// `allow_edits`: `hermes acp` asks before every write, which its TUI
    /// never does, and a driver's question reaches nobody yet.
    pub async fn start_with<R, W>(
        reader: R,
        writer: W,
        cwd: &Path,
        resume: Option<&str>,
        model: Option<&str>,
        allow_edits: bool,
    ) -> anyhow::Result<(Acp, String, mpsc::Receiver<Event>)>
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        let (peer, incoming) = Peer::spawn(reader, writer);
        let (events, events_rx) = mpsc::channel(256);
        let asked = Asked::default();
        tokio::spawn(pump(peer.clone(), asked.clone(), incoming, events, allow_edits));

        peer.call(
            "initialize",
            json!({"protocolVersion": 1,
                "clientCapabilities": {"fs": {"readTextFile": false, "writeTextFile": false}, "terminal": false}}),
        )
        .await?;
        let cwd = cwd.to_string_lossy();
        let (session, opened) = match resume {
            Some(session) => {
                let result = peer
                    .call("session/load", json!({"sessionId": session, "cwd": cwd, "mcpServers": []}))
                    .await?;
                (session.to_string(), result)
            }
            None => {
                let result = peer.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await?;
                let opened: Opened = serde_json::from_value(result.clone())?;
                let Some(session) = opened.session_id else {
                    anyhow::bail!("session/new answered without a sessionId");
                };
                (session, result)
            }
        };
        if let Some(model) = model {
            set_model(&peer, &session, opened, model).await?;
        }
        Ok((Acp { peer, session: session.clone(), asked }, session, events_rx))
    }

    /// Sends the prompt and returns at once; the turn's end arrives as
    /// [`Event::TurnEnded`].
    pub async fn prompt(&self, text: &str) -> anyhow::Result<()> {
        self.peer
            .send("session/prompt", json!({"sessionId": self.session, "prompt": [{"type": "text", "text": text}]}))
            .map(|_| ())
    }

    pub async fn answer(&self, request: Value, choice: &str) -> anyhow::Result<()> {
        if !self.take_asked(&request) {
            return Ok(());
        }
        self.peer.respond(request, json!({"outcome": {"outcome": "selected", "optionId": choice}}))
    }

    /// Answers one permission request as cancelled.
    pub async fn decline(&self, request: Value) -> anyhow::Result<()> {
        if !self.take_asked(&request) {
            return Ok(());
        }
        self.peer.respond(request, json!({"outcome": {"outcome": "cancelled"}}))
    }

    /// False when a cancel already answered the request, so it must not be answered twice.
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

    /// ACP has the client answer every permission request still open as
    /// cancelled; an agent may wait on those before it ends the turn.
    pub async fn cancel(&self) -> anyhow::Result<()> {
        self.peer.notify("session/cancel", json!({"sessionId": self.session}))?;
        let open = match self.asked.lock() {
            Ok(mut asked) => std::mem::take(&mut *asked),
            Err(_) => anyhow::bail!("open permission requests poisoned"),
        };
        for id in open {
            self.peer.respond(id, json!({"outcome": {"outcome": "cancelled"}}))?;
        }
        Ok(())
    }
}

async fn set_model(peer: &Peer, session: &str, opened: Value, model: &str) -> anyhow::Result<()> {
    let opened: Opened = if opened.is_null() {
        Opened { session_id: None, config_options: None, models: None }
    } else {
        serde_json::from_value(opened)?
    };
    let by_option = opened.config_options.iter().flatten().find(|option| option.category.as_deref() == Some("model"));
    if let Some(option) = by_option {
        peer.call("session/set_config_option", json!({"sessionId": session, "configId": option.id, "value": model}))
            .await?;
    } else if opened.models.as_ref().is_some_and(|models| models.get("availableModels").is_some()) {
        peer.call("session/set_model", json!({"sessionId": session, "modelId": model})).await?;
    } else {
        anyhow::bail!("this harness takes no model over ACP");
    }
    Ok(())
}

async fn pump(peer: Peer, asked: Asked, mut incoming: mpsc::UnboundedReceiver<Incoming>, events: mpsc::Sender<Event>, allow_edits: bool) {
    while let Some(message) = incoming.recv().await {
        let (event, last) = match message {
            Incoming::Notification { method, params } => (notification(&method, params), false),
            Incoming::Request { id, method, params } => {
                let event = request(&peer, id, &method, params, allow_edits);
                if let (Some(Event::Permission { request, .. }), Ok(mut asked)) = (&event, asked.lock()) {
                    asked.push(request.clone());
                }
                (event, false)
            }
            Incoming::Response { reply, .. } => (Some(Event::TurnEnded(turn_end(reply))), false),
            Incoming::Closed(reason) => (Some(Event::Exited(reason)), true),
        };
        if let Some(event) = event {
            if events.send(event).await.is_err() {
                return;
            }
        }
        if last {
            return;
        }
    }
}

fn notification(method: &str, params: Value) -> Option<Event> {
    if method != "session/update" {
        return None;
    }
    let params: UpdateParams = serde_json::from_value(params).ok()?;
    match params.update {
        Update::AgentMessageChunk { content } => content.text.map(Event::Text),
        Update::ToolCall(tool) | Update::ToolChanged(tool) => Some(Event::Tool {
            id: tool.tool_call_id,
            title: tool.title.unwrap_or_default(),
            status: tool.status,
        }),
        Update::Other => None,
    }
}

fn request(peer: &Peer, id: Value, method: &str, params: Value, allow_edits: bool) -> Option<Event> {
    let asked = (method == "session/request_permission")
        .then(|| serde_json::from_value::<PermissionParams>(params).ok())
        .flatten();
    let Some(asked) = asked else {
        if let Err(error) = peer.respond_error(id, METHOD_NOT_FOUND, &format!("{method} is not supported")) {
            transcript::warn(&format!("could not refuse {method}: {error}"));
        }
        return None;
    };
    if allow_edits && asked.tool_call.kind.as_deref() == Some("edit") {
        if let Some(allow) = asked.options.iter().find(|option| option.kind == "allow_once") {
            if let Err(error) = peer.respond(id, json!({"outcome": {"outcome": "selected", "optionId": allow.option_id}})) {
                transcript::warn(&format!("could not allow an edit: {error}"));
            }
            return None;
        }
    }
    let question = Question {
        id: match &id {
            Value::String(text) => text.clone(),
            other => other.to_string(),
        },
        title: asked.tool_call.title.unwrap_or_default(),
        options: asked
            .options
            .into_iter()
            .map(|option| Choice { allow: option.kind.starts_with("allow"), id: option.option_id, label: option.name })
            .collect(),
    };
    Some(Event::Permission { request: id, question })
}

fn turn_end(reply: Reply) -> StopReason {
    let result = match reply {
        Ok(result) => result,
        Err(error) => {
            transcript::warn(&format!("session/prompt failed: {} ({})", error.message, error.code));
            return StopReason::Refused;
        }
    };
    match serde_json::from_value::<PromptResult>(result) {
        Ok(result) => match result.stop_reason.as_str() {
            "cancelled" => StopReason::Cancelled,
            "refusal" => StopReason::Refused,
            "max_tokens" | "max_turn_requests" => StopReason::MaxTokens,
            _ => StopReason::EndTurn,
        },
        Err(_) => StopReason::EndTurn,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    use std::time::Duration;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream, Lines, ReadHalf, WriteHalf};
    use tokio::time::timeout;

    const WAIT: Duration = Duration::from_secs(5);

    struct Fake {
        lines: Lines<BufReader<ReadHalf<DuplexStream>>>,
        writer: WriteHalf<DuplexStream>,
    }

    impl Fake {
        async fn recv(&mut self) -> Value {
            let line = timeout(WAIT, self.lines.next_line()).await.expect("fake timed out").expect("read").expect("eof");
            serde_json::from_str(&line).expect("json")
        }

        async fn send(&mut self, value: Value) {
            let mut line = value.to_string();
            line.push('\n');
            timeout(WAIT, self.writer.write_all(line.as_bytes())).await.expect("fake write timed out").expect("write");
        }

        async fn reply(&mut self, request: &Value, result: Value) {
            self.send(json!({"jsonrpc": "2.0", "id": request["id"], "result": result})).await;
        }

        /// Answers `initialize` and the session call, returning both requests.
        async fn handshake(&mut self, session: Value) -> (Value, Value) {
            let init = self.recv().await;
            self.reply(&init, json!({"protocolVersion": 1, "agentCapabilities": {"loadSession": true}})).await;
            let open = self.recv().await;
            self.reply(&open, session).await;
            (init, open)
        }
    }

    type Client = (ReadHalf<DuplexStream>, WriteHalf<DuplexStream>);

    fn pair() -> (Client, Fake) {
        let (client, agent) = tokio::io::duplex(64 * 1024);
        let (agent_read, agent_write) = tokio::io::split(agent);
        let fake = Fake { lines: BufReader::new(agent_read).lines(), writer: agent_write };
        (tokio::io::split(client), fake)
    }

    async fn started(fake: &mut Fake, client: Client) -> (Acp, String, mpsc::Receiver<Event>) {
        let (read, write) = client;
        let (started, _) = timeout(WAIT, async {
            tokio::join!(
                Acp::start(read, write, Path::new("/work"), None, None),
                fake.handshake(json!({"sessionId": "s1"}))
            )
        })
        .await
        .expect("start timed out");
        started.expect("start")
    }

    async fn next(events: &mut mpsc::Receiver<Event>) -> Event {
        timeout(WAIT, events.recv()).await.expect("event timed out").expect("event channel closed")
    }

    #[tokio::test]
    async fn start_returns_the_session() {
        let (client, mut fake) = pair();
        let (read, write) = client;
        let (started, (init, open)) = timeout(WAIT, async {
            tokio::join!(
                Acp::start(read, write, Path::new("/work"), None, None),
                fake.handshake(json!({"sessionId": "s1"}))
            )
        })
        .await
        .expect("start timed out");
        let (_acp, session, _events) = started.expect("start");
        assert_eq!(session, "s1");
        assert_eq!(init["method"], "initialize");
        assert_eq!(init["params"]["protocolVersion"], 1);
        assert_eq!(init["params"]["clientCapabilities"]["terminal"], false);
        assert_eq!(open["method"], "session/new");
        assert_eq!(open["params"]["cwd"], "/work");
        assert_eq!(open["params"]["mcpServers"], json!([]));
    }

    #[tokio::test]
    async fn resume_loads_instead_of_new() {
        let (client, mut fake) = pair();
        let (read, write) = client;
        let (started, (_init, open)) = timeout(WAIT, async {
            tokio::join!(
                Acp::start(read, write, Path::new("/work"), Some("s0"), None),
                fake.handshake(Value::Null)
            )
        })
        .await
        .expect("start timed out");
        let (_acp, session, _events) = started.expect("start");
        assert_eq!(session, "s0");
        assert_eq!(open["method"], "session/load");
        assert_eq!(open["params"]["sessionId"], "s0");
        assert_eq!(open["params"]["cwd"], "/work");
    }

    #[tokio::test]
    async fn a_prompt_streams_text_then_ends() {
        let (client, mut fake) = pair();
        let (acp, _session, mut events) = started(&mut fake, client).await;
        timeout(WAIT, acp.prompt("hi")).await.expect("prompt timed out").expect("prompt");
        let prompt = fake.recv().await;
        assert_eq!(prompt["method"], "session/prompt");
        assert_eq!(prompt["params"]["sessionId"], "s1");
        assert_eq!(prompt["params"]["prompt"][0]["text"], "hi");
        for text in ["he", "llo"] {
            fake.send(json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1",
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}}))
                .await;
        }
        fake.reply(&prompt, json!({"stopReason": "end_turn"})).await;
        assert_eq!(next(&mut events).await, Event::Text("he".into()));
        assert_eq!(next(&mut events).await, Event::Text("llo".into()));
        assert_eq!(next(&mut events).await, Event::TurnEnded(StopReason::EndTurn));
    }

    async fn started_allowing_edits(fake: &mut Fake, client: Client) -> (Acp, String, mpsc::Receiver<Event>) {
        let (read, write) = client;
        let (started, _) = timeout(WAIT, async {
            tokio::join!(
                Acp::start_with(read, write, Path::new("/work"), None, None, true),
                fake.handshake(json!({"sessionId": "s1"}))
            )
        })
        .await
        .expect("start timed out");
        started.expect("start")
    }

    fn edit_request(id: u64) -> Value {
        json!({"jsonrpc": "2.0", "id": id, "method": "session/request_permission", "params": {
            "sessionId": "s1",
            "toolCall": {"toolCallId": "edit-approval-1", "title": "Approve edit: /w/hello.txt", "kind": "edit"},
            "options": [
                {"optionId": "allow_once", "name": "Allow edit", "kind": "allow_once"},
                {"optionId": "deny", "name": "Deny", "kind": "reject_once"}
            ]}})
    }

    #[tokio::test]
    async fn an_edit_is_allowed_without_asking_when_edits_are_allowed() {
        let (client, mut fake) = pair();
        let (_acp, _session, mut events) = started_allowing_edits(&mut fake, client).await;
        fake.send(edit_request(9)).await;
        let reply = fake.recv().await;
        assert_eq!(reply["id"], 9);
        assert_eq!(reply["result"], json!({"outcome": {"outcome": "selected", "optionId": "allow_once"}}));
        assert!(events.try_recv().is_err(), "nothing is asked");
    }

    #[tokio::test]
    async fn a_command_is_still_asked_when_edits_are_allowed() {
        let (client, mut fake) = pair();
        let (_acp, _session, mut events) = started_allowing_edits(&mut fake, client).await;
        fake.send(json!({"jsonrpc": "2.0", "id": 7, "method": "session/request_permission", "params": {
            "sessionId": "s1",
            "toolCall": {"toolCallId": "t1", "title": "rm -rf build", "kind": "execute"},
            "options": [{"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"}]}}))
            .await;
        assert!(matches!(next(&mut events).await, Event::Permission { .. }));
    }

    #[tokio::test]
    async fn an_edit_is_asked_by_default() {
        let (client, mut fake) = pair();
        let (_acp, _session, mut events) = started(&mut fake, client).await;
        fake.send(edit_request(9)).await;
        assert!(matches!(next(&mut events).await, Event::Permission { .. }));
    }

    #[tokio::test]
    async fn permission_is_asked_and_answered() {
        let (client, mut fake) = pair();
        let (acp, _session, mut events) = started(&mut fake, client).await;
        fake.send(json!({"jsonrpc": "2.0", "id": 7, "method": "session/request_permission", "params": {
            "sessionId": "s1",
            "toolCall": {"toolCallId": "t1", "title": "rm -rf build"},
            "options": [
                {"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"},
                {"optionId": "deny", "name": "Deny", "kind": "reject_once"}
            ]}}))
            .await;
        let Event::Permission { request, question } = next(&mut events).await else {
            panic!("expected a permission event");
        };
        assert_eq!(question.title, "rm -rf build");
        assert_eq!(
            question.options,
            vec![
                Choice { id: "allow_once".into(), label: "Allow once".into(), allow: true },
                Choice { id: "deny".into(), label: "Deny".into(), allow: false },
            ]
        );
        timeout(WAIT, acp.answer(request, "allow_once")).await.expect("answer timed out").expect("answer");
        let reply = fake.recv().await;
        assert_eq!(reply["id"], 7);
        assert_eq!(reply["result"], json!({"outcome": {"outcome": "selected", "optionId": "allow_once"}}));
    }

    #[tokio::test]
    async fn unknown_agent_request_gets_method_not_found() {
        let (client, mut fake) = pair();
        let (_acp, _session, _events) = started(&mut fake, client).await;
        fake.send(json!({"jsonrpc": "2.0", "id": 9, "method": "fs/read_text_file", "params": {"path": "/etc/passwd"}}))
            .await;
        let reply = fake.recv().await;
        assert_eq!(reply["id"], 9);
        assert_eq!(reply["error"]["code"], -32601);
    }

    #[tokio::test]
    async fn closed_stream_is_exited() {
        let (client, mut fake) = pair();
        let (acp, _session, mut events) = started(&mut fake, client).await;
        timeout(WAIT, acp.prompt("hi")).await.expect("prompt timed out").expect("prompt");
        let _prompt = fake.recv().await;
        drop(fake);
        assert!(matches!(next(&mut events).await, Event::Exited(_)));
    }

    #[tokio::test]
    async fn model_goes_by_config_option() {
        let (client, mut fake) = pair();
        let (read, write) = client;
        let (started, ()) = timeout(WAIT, async {
            tokio::join!(Acp::start(read, write, Path::new("/work"), None, Some("m")), async {
                fake.handshake(json!({"sessionId": "s1", "configOptions": [{"id": "model", "category": "model"}]}))
                    .await;
                let set = fake.recv().await;
                assert_eq!(set["method"], "session/set_config_option");
                assert_eq!(set["params"], json!({"sessionId": "s1", "configId": "model", "value": "m"}));
                fake.reply(&set, json!({})).await;
            })
        })
        .await
        .expect("start timed out");
        let (_acp, session, _events) = started.expect("start");
        assert_eq!(session, "s1");
    }
    #[tokio::test]
    async fn cancel_answers_pending_permissions_as_cancelled() {
        let (client, mut fake) = pair();
        let (acp, _session, mut events) = started(&mut fake, client).await;
        fake.send(json!({"jsonrpc": "2.0", "id": 7, "method": "session/request_permission", "params": {
            "sessionId": "s1", "toolCall": {"toolCallId": "t1", "title": "rm"},
            "options": [{"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"}]}}))
            .await;
        assert!(matches!(next(&mut events).await, Event::Permission { .. }));
        timeout(WAIT, acp.cancel()).await.expect("cancel timed out").expect("cancel");
        let cancel = fake.recv().await;
        assert_eq!(cancel["method"], "session/cancel");
        assert_eq!(cancel["params"]["sessionId"], "s1");
        let reply = fake.recv().await;
        assert_eq!(reply["id"], 7);
        assert_eq!(reply["result"], json!({"outcome": {"outcome": "cancelled"}}));
    }

    #[tokio::test]
    async fn decline_answers_cancelled_once() {
        let (client, mut fake) = pair();
        let (acp, _session, mut events) = started(&mut fake, client).await;
        fake.send(json!({"jsonrpc": "2.0", "id": 7, "method": "session/request_permission", "params": {
            "sessionId": "s1", "toolCall": {"toolCallId": "t1", "title": "rm"},
            "options": [{"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"}]}}))
            .await;
        let Event::Permission { request, .. } = next(&mut events).await else {
            panic!("expected a permission event");
        };
        timeout(WAIT, acp.decline(request)).await.expect("decline timed out").expect("decline");
        let reply = fake.recv().await;
        assert_eq!(reply["id"], 7);
        assert_eq!(reply["result"], json!({"outcome": {"outcome": "cancelled"}}));
        timeout(WAIT, acp.cancel()).await.expect("cancel timed out").expect("cancel");
        assert_eq!(fake.recv().await["method"], "session/cancel");
        timeout(WAIT, acp.prompt("next")).await.expect("prompt timed out").expect("prompt");
        assert_eq!(fake.recv().await["method"], "session/prompt");
    }

    #[tokio::test]
    async fn an_answered_permission_is_not_cancelled_again() {
        let (client, mut fake) = pair();
        let (acp, _session, mut events) = started(&mut fake, client).await;
        fake.send(json!({"jsonrpc": "2.0", "id": 7, "method": "session/request_permission", "params": {
            "sessionId": "s1", "toolCall": {"toolCallId": "t1", "title": "rm"},
            "options": [{"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"}]}}))
            .await;
        let Event::Permission { request, .. } = next(&mut events).await else {
            panic!("expected a permission event");
        };
        timeout(WAIT, acp.answer(request, "allow_once")).await.expect("answer timed out").expect("answer");
        let _answer = fake.recv().await;
        timeout(WAIT, acp.cancel()).await.expect("cancel timed out").expect("cancel");
        let cancel = fake.recv().await;
        assert_eq!(cancel["method"], "session/cancel");
        timeout(WAIT, acp.prompt("next")).await.expect("prompt timed out").expect("prompt");
        assert_eq!(fake.recv().await["method"], "session/prompt");
    }

    async fn cancelled_request(fake: &mut Fake, acp: &Acp, events: &mut mpsc::Receiver<Event>) -> Value {
        fake.send(json!({"jsonrpc": "2.0", "id": 7, "method": "session/request_permission", "params": {
            "sessionId": "s1", "toolCall": {"toolCallId": "t1", "title": "rm"},
            "options": [{"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"}]}}))
            .await;
        let Event::Permission { request, .. } = next(events).await else {
            panic!("expected a permission event");
        };
        timeout(WAIT, acp.cancel()).await.expect("cancel timed out").expect("cancel");
        assert_eq!(fake.recv().await["method"], "session/cancel");
        assert_eq!(fake.recv().await["id"], 7);
        request
    }

    #[tokio::test]
    async fn answer_after_cancel_sends_nothing() {
        let (client, mut fake) = pair();
        let (acp, _session, mut events) = started(&mut fake, client).await;
        let request = cancelled_request(&mut fake, &acp, &mut events).await;
        timeout(WAIT, acp.answer(request, "allow_once")).await.expect("answer timed out").expect("answer");
        timeout(WAIT, acp.prompt("next")).await.expect("prompt timed out").expect("prompt");
        assert_eq!(fake.recv().await["method"], "session/prompt");
    }

    #[tokio::test]
    async fn decline_after_cancel_sends_nothing() {
        let (client, mut fake) = pair();
        let (acp, _session, mut events) = started(&mut fake, client).await;
        let request = cancelled_request(&mut fake, &acp, &mut events).await;
        timeout(WAIT, acp.decline(request)).await.expect("decline timed out").expect("decline");
        timeout(WAIT, acp.prompt("next")).await.expect("prompt timed out").expect("prompt");
        assert_eq!(fake.recv().await["method"], "session/prompt");
    }

    #[tokio::test]
    async fn a_failed_prompt_ends_the_turn_refused() {
        let (client, mut fake) = pair();
        let (acp, _session, mut events) = started(&mut fake, client).await;
        timeout(WAIT, acp.prompt("hi")).await.expect("prompt timed out").expect("prompt");
        let prompt = fake.recv().await;
        fake.send(json!({"jsonrpc": "2.0", "id": prompt["id"], "error": {"code": -32603, "message": "boom"}})).await;
        assert_eq!(next(&mut events).await, Event::TurnEnded(StopReason::Refused));
    }

    #[tokio::test]
    async fn model_goes_by_set_model_when_config_options_is_null() {
        let (client, mut fake) = pair();
        let (read, write) = client;
        let (started, ()) = timeout(WAIT, async {
            tokio::join!(Acp::start(read, write, Path::new("/work"), None, Some("m")), async {
                fake.handshake(json!({"sessionId": "s1", "configOptions": null,
                    "models": {"currentModelId": "a", "availableModels": [{"modelId": "a"}, {"modelId": "m"}]}}))
                    .await;
                let set = fake.recv().await;
                assert_eq!(set["method"], "session/set_model");
                assert_eq!(set["params"], json!({"sessionId": "s1", "modelId": "m"}));
                fake.reply(&set, json!({})).await;
            })
        })
        .await
        .expect("start timed out");
        let (_acp, session, _events) = started.expect("start");
        assert_eq!(session, "s1");
    }
}
