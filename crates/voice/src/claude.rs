//! The conductor's brain on Claude Code: one long-lived headless `claude` per
//! voice session, fed one user message per turn over stream-json.
//!
//! Its only tools are the fleet MCP server's (this binary's `mcp` subcommand);
//! built-in tools, hooks, CLAUDE.md files and session files are all off, so
//! nothing Miguel says is written to disk by Claude.

use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;

use anyhow::{Context, Result};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::sync::mpsc;
use tokio::process::{Child, ChildStdout, Command};

use crate::brain::{Brain, BrainEvent};
use crate::session::SessionDir;

const PROMPT: &str = include_str!("conductor.md");

#[derive(Debug, Clone)]
pub struct ClaudeConfig {
    pub session: SessionDir,
    pub gateway: String,
    pub claude: PathBuf,
    pub model: String,
    pub effort: String,
}

struct Running {
    child: Child,
    /// Lines for claude's stdin, written in order by a task that owns the pipe,
    /// so `send` and `interrupt` never wait on it.
    stdin: mpsc::UnboundedSender<Vec<u8>>,
    out: Lines<BufReader<ChildStdout>>,
}

pub struct ClaudeBrain {
    cfg: ClaudeConfig,
    run: Option<Running>,
    /// User messages written and `result`s read. Claude answers every message
    /// with exactly one result, an interrupted one too, so while `results` is
    /// behind by more than one, what arrives belongs to a turn already cut off.
    sent: u64,
    results: u64,
    /// Tool results only carry the call's id.
    tools: HashMap<String, String>,
    interrupts: u64,
}

impl ClaudeBrain {
    pub fn new(cfg: ClaudeConfig) -> Self {
        Self { cfg, run: None, sent: 0, results: 0, tools: HashMap::new(), interrupts: 0 }
    }

    fn spawn(&mut self) -> Result<&mut Running> {
        if self.run.is_none() {
            let dir = self.cfg.session.path();
            let exe = std::env::current_exe().context("finding redil-voice's own path for the fleet tools")?;
            let mcp = json!({"mcpServers": {"fleet": {"type": "stdio", "command": exe, "args": ["mcp", "--gateway", self.cfg.gateway, "--session-dir", dir]}}});
            let config = dir.join("mcp.json");
            std::fs::write(&config, mcp.to_string()).with_context(|| format!("writing {}", config.display()))?;
            let mut child = Command::new(&self.cfg.claude)
                .args(["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages"])
                .args(["--model", &self.cfg.model, "--effort", &self.cfg.effort])
                .arg("--mcp-config")
                .arg(&config)
                .args(["--strict-mcp-config", "--tools", "", "--allowedTools", "mcp__fleet__*", "--no-session-persistence"])
                .args(["--settings", r#"{"disableAllHooks":true}"#, "--system-prompt", PROMPT])
                .env("CLAUDE_CODE_DISABLE_CLAUDE_MDS", "1")
                .env("CLAUDE_CODE_DISABLE_AUTO_MEMORY", "1")
                .current_dir(dir)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .kill_on_drop(true)
                .spawn()
                .with_context(|| format!("starting {}", self.cfg.claude.display()))?;
            let mut pipe = child.stdin.take().context("claude has no stdin")?;
            let (stdin, mut lines) = mpsc::unbounded_channel::<Vec<u8>>();
            tokio::spawn(async move {
                while let Some(line) = lines.recv().await {
                    if pipe.write_all(&line).await.is_err() || pipe.flush().await.is_err() {
                        break;
                    }
                }
            });
            let out = BufReader::new(child.stdout.take().context("claude has no stdout")?).lines();
            self.run = Some(Running { child, stdin, out });
            self.sent = 0;
            self.results = 0;
        }
        self.run.as_mut().context("claude is not running")
    }

    fn stop(&mut self) {
        if let Some(mut run) = self.run.take() {
            let _ = run.child.start_kill();
        }
        self.tools.clear();
    }
}

impl Brain for ClaudeBrain {
    fn warm(&mut self) -> Result<()> {
        // A cold claude takes about two seconds to load before it reads stdin.
        self.spawn().map(|_| ())
    }

    fn send(&mut self, message: &str) -> Result<()> {
        self.spawn()?;
        let line = json!({"type": "user", "message": {"role": "user", "content": message}});
        let run = self.run.as_mut().context("claude is not running")?;
        let mut text = line.to_string().into_bytes();
        text.push(b'\n');
        run.stdin.send(text).context("claude's stdin is closed")?;
        self.sent += 1;
        Ok(())
    }

    fn interrupt(&mut self) -> Result<()> {
        if self.run.is_none() || self.results >= self.sent {
            return Ok(());
        }
        self.interrupts += 1;
        let line = json!({"type": "control_request", "request_id": format!("interrupt-{}", self.interrupts), "request": {"subtype": "interrupt"}});
        let run = self.run.as_mut().context("claude is not running")?;
        let mut text = line.to_string().into_bytes();
        text.push(b'\n');
        run.stdin.send(text).context("claude's stdin is closed")
    }

    fn reset(&mut self) -> Result<()> {
        self.stop();
        Ok(())
    }

    async fn next(&mut self) -> Option<BrainEvent> {
        loop {
            if self.results >= self.sent {
                return None;
            }
            let line = match self.run.as_mut()?.out.next_line().await {
                Ok(Some(line)) => line,
                Ok(None) | Err(_) => {
                    self.stop();
                    self.results = self.sent;
                    return Some(BrainEvent::TurnEnd { ok: false, error: Some("claude exited".to_owned()) });
                }
            };
            let current = self.results + 1 == self.sent;
            let event = match parse(&line) {
                Parsed::Ignore => continue,
                Parsed::Result { ok, error } => {
                    self.results += 1;
                    self.tools.clear();
                    BrainEvent::TurnEnd { ok, error }
                }
                Parsed::Text(text) => BrainEvent::Text(text),
                Parsed::ToolUses(uses) => {
                    let mut first = None;
                    for (id, name, input) in uses {
                        self.tools.insert(id, name.clone());
                        first.get_or_insert(BrainEvent::ToolUse { name, input: Some(input) });
                    }
                    match first {
                        Some(event) => event,
                        None => continue,
                    }
                }
                Parsed::ToolResult { id, is_error, output } => {
                    let name = self.tools.get(&id).cloned().unwrap_or_else(|| "unknown".to_owned());
                    BrainEvent::ToolResult { name, is_error, output }
                }
            };
            if current {
                return Some(event);
            }
        }
    }

    async fn close(&mut self) {
        if let Some(mut run) = self.run.take() {
            drop(run.stdin);
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), run.child.wait()).await;
            let _ = run.child.start_kill();
        }
    }
}

/// One stdout line of `claude -p --output-format stream-json`, reduced to what
/// the conductor uses. Shapes are taken from a captured run of Claude Code 2.1.
#[derive(Debug, PartialEq)]
enum Parsed {
    Text(String),
    /// id, tool name, input.
    ToolUses(Vec<(String, String, Value)>),
    ToolResult { id: String, is_error: bool, output: String },
    Result { ok: bool, error: Option<String> },
    Ignore,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Line {
    StreamEvent { event: StreamEvent },
    Assistant { message: Message },
    User { message: Message },
    Result {
        #[serde(default)]
        subtype: String,
        #[serde(default)]
        is_error: bool,
        #[serde(default)]
        result: Option<String>,
    },
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum StreamEvent {
    ContentBlockDelta { delta: Delta },
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Delta {
    TextDelta { text: String },
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
struct Message {
    #[serde(default)]
    content: Content,
}

#[derive(Deserialize, Default)]
#[serde(untagged)]
enum Content {
    Blocks(Vec<Block>),
    Text(String),
    #[default]
    None,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Block {
    ToolUse { id: String, name: String, #[serde(default)] input: Value },
    ToolResult {
        tool_use_id: String,
        #[serde(default)]
        is_error: bool,
        #[serde(default)]
        content: Content,
    },
    Text { text: String },
    #[serde(other)]
    Other,
}

fn text_of(content: Content) -> String {
    match content {
        Content::Text(text) => text,
        Content::Blocks(blocks) => blocks
            .into_iter()
            .filter_map(|b| match b {
                Block::Text { text } => Some(text),
                _ => None,
            })
            .collect::<Vec<_>>()
            .join("\n"),
        Content::None => String::new(),
    }
}

fn parse(line: &str) -> Parsed {
    let line: Line = match serde_json::from_str(line.trim()) {
        Ok(line) => line,
        Err(error) => {
            eprintln!("redil-voice: skipped a brain line: {error}");
            return Parsed::Ignore;
        }
    };
    match line {
        Line::StreamEvent { event: StreamEvent::ContentBlockDelta { delta: Delta::TextDelta { text } } } => Parsed::Text(text),
        Line::Assistant { message: Message { content: Content::Blocks(blocks) } } => Parsed::ToolUses(
            blocks
                .into_iter()
                .filter_map(|b| match b {
                    Block::ToolUse { id, name, input } => Some((id, name, input)),
                    _ => None,
                })
                .collect(),
        ),
        Line::User { message: Message { content: Content::Blocks(blocks) } } => blocks
            .into_iter()
            .find_map(|b| match b {
                Block::ToolResult { tool_use_id, is_error, content } => Some(Parsed::ToolResult { id: tool_use_id, is_error, output: text_of(content) }),
                _ => None,
            })
            .unwrap_or(Parsed::Ignore),
        Line::Result { subtype, is_error, result } => {
            let ok = subtype == "success" && !is_error;
            Parsed::Result { ok, error: (!ok).then(|| result.filter(|r| !r.is_empty()).unwrap_or(subtype)) }
        }
        _ => Parsed::Ignore,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Lines from a real `claude -p` stream-json run (Claude Code 2.1.325),
    /// trimmed to the fields the parser reads plus a few it must ignore.
    const CAPTURED: &[&str] = &[
        r#"{"type":"system","subtype":"init","cwd":"/tmp/s","session_id":"3fceb36a","tools":["mcp__fleet__fleet"],"mcp_servers":[{"name":"fleet","status":"connected"}],"model":"claude-sonnet-5-5"}"#,
        r#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":""}},"session_id":"3fceb36a"}"#,
        r#"{"type":"assistant","message":{"model":"claude-sonnet-5-5","id":"msg_1","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"mcp__fleet__fleet","input":{},"caller":{"type":"direct"}}]},"session_id":"3fceb36a"}"#,
        r#"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed"}}"#,
        r#"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":[{"type":"text","text":"workspace w1 \"notes\""}]}]},"session_id":"3fceb36a"}"#,
        r#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hay un solo worksp"}},"session_id":"3fceb36a"}"#,
        r#"{"type":"assistant","message":{"content":[{"type":"text","text":"Hay un solo workspace: \"notes\"."}]}}"#,
        r#"{"type":"result","subtype":"success","is_error":false,"duration_ms":4200,"result":"Hay un solo workspace: \"notes\".","session_id":"3fceb36a"}"#,
    ];

    #[test]
    fn a_captured_turn_reads_as_tool_call_result_text_and_end() {
        let parsed: Vec<Parsed> = CAPTURED.iter().map(|l| parse(l)).filter(|p| *p != Parsed::Ignore).collect();
        assert_eq!(
            parsed,
            [
                Parsed::ToolUses(vec![("toolu_1".into(), "mcp__fleet__fleet".into(), json!({}))]),
                Parsed::ToolResult { id: "toolu_1".into(), is_error: false, output: "workspace w1 \"notes\"".into() },
                Parsed::Text("Hay un solo worksp".into()),
                Parsed::ToolUses(vec![]),
                Parsed::Result { ok: true, error: None },
            ]
        );
    }

    #[test]
    fn a_failed_result_carries_its_reason() {
        let line = r#"{"type":"result","subtype":"error_during_execution","is_error":true,"session_id":"x"}"#;
        assert_eq!(parse(line), Parsed::Result { ok: false, error: Some("error_during_execution".into()) });
        assert_eq!(parse("not json"), Parsed::Ignore);
    }
}
