//! The fleet tools as an MCP server over stdio: one JSON-RPC 2.0 object per
//! line, which is what `claude --mcp-config` and Hermes speak to their child.
//! Only JSON-RPC goes to stdout; anything worth a human's eye goes to stderr.

use std::io;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::io::{AsyncBufRead, AsyncBufReadExt, AsyncWrite, AsyncWriteExt, BufReader};

use crate::tools::{specs, Fleet, Spec, Tool};

/// Answered when the client names no version of its own.
const PROTOCOL_VERSION: &str = "2025-06-18";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum RequestId {
    Number(i64),
    Text(String),
}

#[derive(Debug, Deserialize)]
struct Request {
    #[serde(default)]
    id: Option<RequestId>,
    method: String,
    #[serde(default)]
    params: Option<Value>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct InitializeParams {
    #[serde(default)]
    protocol_version: Option<String>,
}

#[derive(Debug, Deserialize)]
struct CallToolParams {
    name: String,
    #[serde(default)]
    arguments: Option<Value>,
}

#[derive(Debug, Serialize)]
struct Response {
    jsonrpc: &'static str,
    id: RequestId,
    result: Value,
}

#[derive(Debug, Serialize)]
struct Failure {
    jsonrpc: &'static str,
    id: Option<RequestId>,
    error: RpcError,
}

#[derive(Debug, Serialize)]
struct RpcError {
    code: i64,
    message: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct InitializeResult {
    protocol_version: String,
    capabilities: Capabilities,
    server_info: ServerInfo,
}

#[derive(Debug, Serialize)]
struct Capabilities {
    tools: ToolsCapability,
}

#[derive(Debug, Serialize)]
struct ToolsCapability {}

#[derive(Debug, Serialize)]
struct ServerInfo {
    name: &'static str,
    version: &'static str,
}

#[derive(Debug, Serialize)]
struct ListTools {
    tools: Vec<Spec>,
}

#[derive(Debug, Serialize)]
struct CallToolResult {
    content: Vec<Content>,
    #[serde(rename = "isError")]
    is_error: bool,
}

#[derive(Debug, Serialize)]
struct Content {
    #[serde(rename = "type")]
    kind: &'static str,
    text: String,
}

enum Reply {
    /// A notification gets no answer.
    Silent,
    Result(Value),
    Refused(RpcError),
}

impl Reply {
    fn of<T: Serialize>(value: &T) -> Self {
        match serde_json::to_value(value) {
            Ok(value) => Reply::Result(value),
            Err(error) => Reply::Refused(RpcError { code: -32603, message: format!("cannot encode the reply: {error}") }),
        }
    }
}

/// Serves the fleet tools on one stdio pair until the client closes its end.
pub async fn serve<R, W>(reader: R, mut writer: W, fleet: Fleet) -> io::Result<()>
where
    R: AsyncBufRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut reader = reader;
    let mut line = String::new();
    loop {
        line.clear();
        if reader.read_line(&mut line).await? == 0 {
            return Ok(());
        }
        if line.trim().is_empty() {
            continue;
        }
        let request: Request = match serde_json::from_str(line.trim_end()) {
            Ok(request) => request,
            Err(error) => {
                let failure = Failure { jsonrpc: "2.0", id: None, error: RpcError { code: -32700, message: format!("parse error: {error}") } };
                write(&mut writer, &failure).await?;
                continue;
            }
        };
        match (handle(&request, &fleet).await, request.id) {
            (Reply::Silent, _) | (_, None) => {}
            (Reply::Result(result), Some(id)) => write(&mut writer, &Response { jsonrpc: "2.0", id, result }).await?,
            (Reply::Refused(error), Some(id)) => write(&mut writer, &Failure { jsonrpc: "2.0", id: Some(id), error }).await?,
        }
    }
}

/// The fleet tools on this process's stdin and stdout.
pub async fn serve_stdio(fleet: Fleet) -> io::Result<()> {
    serve(BufReader::new(tokio::io::stdin()), tokio::io::stdout(), fleet).await
}

async fn handle(request: &Request, fleet: &Fleet) -> Reply {
    match request.method.as_str() {
        "initialize" => {
            let protocol_version = request
                .params
                .as_ref()
                .and_then(|params| serde_json::from_value::<InitializeParams>(params.clone()).ok())
                .and_then(|params| params.protocol_version)
                .unwrap_or_else(|| PROTOCOL_VERSION.to_owned());
            Reply::of(&InitializeResult {
                protocol_version,
                capabilities: Capabilities { tools: ToolsCapability {} },
                server_info: ServerInfo { name: "fleet", version: env!("CARGO_PKG_VERSION") },
            })
        }
        "notifications/initialized" => Reply::Silent,
        "ping" => Reply::of(&json!({})),
        "tools/list" => Reply::of(&ListTools { tools: specs() }),
        "tools/call" => {
            let params = match request.params.clone().map(serde_json::from_value::<CallToolParams>) {
                Some(Ok(params)) => params,
                Some(Err(error)) => return Reply::Refused(RpcError { code: -32602, message: format!("invalid params: {error}") }),
                None => return Reply::Refused(RpcError { code: -32602, message: "tools/call needs params".to_owned() }),
            };
            let result = match Tool::parse(&params.name, params.arguments.as_ref()) {
                Ok(tool) => fleet.run(tool).await,
                Err(error) => Err(error),
            };
            let (text, is_error) = match result {
                Ok(text) => (text, false),
                Err(error) => (error.message().to_owned(), true),
            };
            Reply::of(&CallToolResult { content: vec![Content { kind: "text", text }], is_error })
        }
        other => Reply::Refused(RpcError { code: -32601, message: format!("unknown method {other}") }),
    }
}

async fn write<W: AsyncWrite + Unpin, T: Serialize>(writer: &mut W, value: &T) -> io::Result<()> {
    let mut line = serde_json::to_string(value).map_err(io::Error::other)?;
    line.push('\n');
    writer.write_all(line.as_bytes()).await?;
    writer.flush().await
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::{encode_line, AgentStatus, Fleet as ProtoFleet, Harness, Pane, PaneId, PaneKind, Revision, ServerMsg, Workspace, WorkspaceId};
    use std::time::Duration;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream};
    use tokio::net::TcpListener;
    use tokio::time::timeout;

    /// A host that answers Hello with one workspace and then holds the link open.
    async fn fake_fleet(name: &str) -> Fleet {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr").to_string();
        tokio::spawn(async move {
            let Ok((stream, _)) = listener.accept().await else { return };
            let (read, mut write) = stream.into_split();
            let mut reader = BufReader::new(read);
            let mut line = String::new();
            if reader.read_line(&mut line).await.is_err() {
                return;
            }
            let fleet = ServerMsg::Fleet(ProtoFleet {
                revision: Revision(1),
                workspaces: vec![Workspace {
                    id: WorkspaceId("w1".into()),
                    label: "lab".into(),
                    repo: Some("agent-terminal".into()),
                    linked_worktree: false,
                    path: Some("/tmp/lab".into()),
                    panes: vec![Pane {
                        id: PaneId("w1:p1".into()),
                        tab: 1,
                        kind: PaneKind::Agent { harness: Harness::Hermes, status: AgentStatus::Working, completion_seq: 0, state_change_seq: 1 },
                        title: "notes".into(),
                        size: None,
                        seen: true,
                        subagents: 0,
                        member: None,
                    }],
                    channel: None,
                }],
            });
            let _ = write.write_all(encode_line(&fleet).expect("encode").as_bytes()).await;
            while reader.read_line(&mut line).await.is_ok_and(|n| n > 0) {
                line.clear();
            }
        });
        let dir = std::env::temp_dir().join(format!("redil-voice-mcp-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("mkdir");
        Fleet::connect(&addr, crate::session::SessionDir::new(dir)).await.expect("connect")
    }

    fn start(fleet: Fleet) -> (tokio::io::ReadHalf<DuplexStream>, tokio::io::WriteHalf<DuplexStream>, tokio::task::JoinHandle<io::Result<()>>) {
        let (client, server) = tokio::io::duplex(64 * 1024);
        let (read, write) = tokio::io::split(server);
        let task = tokio::spawn(async move { serve(BufReader::new(read), write, fleet).await });
        let (client_read, client_write) = tokio::io::split(client);
        (client_read, client_write, task)
    }

    async fn send(writer: &mut tokio::io::WriteHalf<DuplexStream>, value: Value) {
        let mut line = serde_json::to_string(&value).expect("encode");
        line.push('\n');
        writer.write_all(line.as_bytes()).await.expect("write");
        writer.flush().await.expect("flush");
    }

    async fn receive(reader: &mut BufReader<tokio::io::ReadHalf<DuplexStream>>) -> Value {
        let mut line = String::new();
        timeout(Duration::from_secs(5), reader.read_line(&mut line)).await.expect("no reply").expect("read");
        serde_json::from_str(&line).expect("json")
    }

    #[tokio::test]
    async fn an_mcp_session_initializes_lists_every_tool_and_calls_one() {
        let (read, mut write, server) = start(fake_fleet("session").await);
        let mut reader = BufReader::new(read);

        send(&mut write, json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "test", "version": "0"}}})).await;
        let init = receive(&mut reader).await;
        assert_eq!(init["result"]["protocolVersion"], "2025-03-26");
        assert_eq!(init["result"]["serverInfo"]["name"], "fleet");
        assert_eq!(init["result"]["capabilities"]["tools"], json!({}));

        send(&mut write, json!({"jsonrpc": "2.0", "method": "notifications/initialized"})).await;
        send(&mut write, json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})).await;
        let listed = receive(&mut reader).await;
        let names: Vec<&str> = listed["result"]["tools"].as_array().expect("tools").iter().filter_map(|tool| tool["name"].as_str()).collect();
        assert_eq!(
            names,
            [
                "fleet", "read", "tell", "start", "new_workspace", "new_worktree", "answer", "stop", "terminate", "close_workspace", "confirm",
                "canvas", "add_note", "note_act", "start_goal", "reply_goal", "goal_act", "think", "close_goal"
            ]
        );
        assert_eq!(listed["result"]["tools"][0]["inputSchema"]["type"], "object");

        send(&mut write, json!({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "fleet", "arguments": {}}})).await;
        let called = receive(&mut reader).await;
        assert_eq!(called["result"]["isError"], false);
        let text = called["result"]["content"][0]["text"].as_str().expect("text");
        assert!(text.contains("workspace w1 \"lab\""), "{text}");

        send(&mut write, json!({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "tell", "arguments": {"pane": "w1:p1", "text": "hola"}}})).await;
        let refused = receive(&mut reader).await;
        assert_eq!(refused["result"]["isError"], true, "no turn mark, no prompt");
        assert!(refused["result"]["content"][0]["text"].as_str().expect("text").contains("No voice turn is marked"));

        drop(write);
        drop(reader);
        timeout(Duration::from_secs(5), server).await.expect("server exits").expect("join").expect("serve");
    }

    #[tokio::test]
    async fn unknown_methods_and_bad_json_are_rpc_errors() {
        let (read, mut write, _server) = start(fake_fleet("errors").await);
        let mut reader = BufReader::new(read);

        write.write_all(b"{not json\n").await.expect("write");
        let bad = receive(&mut reader).await;
        assert_eq!(bad["error"]["code"], -32700);
        assert!(bad["id"].is_null());

        send(&mut write, json!({"jsonrpc": "2.0", "id": 9, "method": "tools/nope"})).await;
        let unknown = receive(&mut reader).await;
        assert_eq!(unknown["error"]["code"], -32601);
        assert_eq!(unknown["id"], 9);
    }
}
