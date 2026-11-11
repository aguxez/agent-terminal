//! A stored Hermes transcript as zen turns. Pure: the store hands over the rows.

use at_proto::Turn;

/// One `messages` row from `~/.hermes/state.db`, as much of it as the zen view needs.
#[derive(Debug, Clone)]
pub struct StoredMessage {
    pub role: String,
    pub content: Option<String>,
    /// The raw `tool_calls` JSON, one object per call.
    pub tool_calls: Option<String>,
    /// Unix seconds, as the store writes it.
    pub timestamp: f64,
    /// `stop` or `tool_calls` once the turn finished; absent while it is still arriving.
    pub finish_reason: Option<String>,
    pub display_kind: Option<String>,
    /// A folded compaction summary rather than a message the user saw.
    pub compressed: bool,
}

pub(crate) fn from_messages(messages: &[StoredMessage]) -> Vec<Turn> {
    let mut turns = Vec::new();
    for (index, message) in messages.iter().enumerate() {
        if message.compressed {
            continue;
        }
        match message.role.as_str() {
            "user" => {
                if let Some(text) = body(message) {
                    turns.push(Turn::You {
                        text,
                        at: Some(message.timestamp as i64),
                        answered: false,
                    });
                }
            }
            "assistant" => {
                if message.display_kind.as_deref() == Some("hidden") {
                    continue;
                }
                if let Some(text) = body(message) {
                    let last = index + 1 == messages.len();
                    // A turn still streaming has no finish reason yet; anything
                    // followed by another row already finished.
                    let complete = !last || message.finish_reason.is_some();
                    turns.push(Turn::Agent { text, complete });
                }
                turns.extend(tool_turns(message));
            }
            _ => {}
        }
    }
    mark_answered(&mut turns);
    turns
}

/// A `You` turn counts as answered once the agent has produced anything after it.
fn mark_answered(turns: &mut [Turn]) {
    let mut answered = false;
    for turn in turns.iter_mut().rev() {
        match turn {
            Turn::You { answered: mark, .. } => *mark = answered,
            Turn::Agent { .. } | Turn::Tool { .. } => answered = true,
        }
    }
}

fn body(message: &StoredMessage) -> Option<String> {
    let text = message.content.as_deref()?.trim();
    if text.is_empty() {
        None
    } else {
        Some(text.to_owned())
    }
}

fn tool_turns(message: &StoredMessage) -> Vec<Turn> {
    let raw = match message.tool_calls.as_deref() {
        Some(raw) => raw,
        None => return Vec::new(),
    };
    let parsed: serde_json::Value = match serde_json::from_str(raw) {
        Ok(value) => value,
        Err(_) => return Vec::new(),
    };
    let calls = match parsed.as_array() {
        Some(calls) => calls,
        None => return Vec::new(),
    };
    calls.iter().filter_map(tool_turn).collect()
}

fn tool_turn(call: &serde_json::Value) -> Option<Turn> {
    let function = call.get("function").unwrap_or(call);
    let name = function.get("name")?.as_str()?;
    let arguments = match function.get("arguments") {
        Some(serde_json::Value::String(raw)) => {
            serde_json::from_str::<serde_json::Value>(raw).unwrap_or(serde_json::Value::Null)
        }
        Some(value) => value.clone(),
        None => serde_json::Value::Null,
    };
    Some(Turn::Tool {
        verb: verb(name),
        title: title(&arguments),
    })
}

/// A short verb for the transcript line: what the call did, not what it is called.
fn verb(name: &str) -> String {
    let lowered = name.to_lowercase();
    let lower = lowered.as_str();
    let has = |terms: &[&str]| terms.iter().any(|term| lower.contains(term));
    let verb = if has(&["terminal", "shell", "bash", "zsh", "exec"]) {
        "ran"
    } else if has(&["write", "create"]) {
        "wrote"
    } else if has(&["edit", "patch", "replace", "insert"]) {
        "edited"
    } else if has(&["read", "cat_file", "view"]) {
        "read"
    } else if has(&["search", "grep", "glob", "find"]) {
        "searched"
    } else if has(&["fetch", "browse", "extract", "web", "http"]) {
        "opened"
    } else if has(&["delegate", "spawn", "task", "subagent"]) {
        "delegated"
    } else if has(&["todo", "plan"]) {
        "planned"
    } else if has(&["memory", "remember"]) {
        "remembered"
    } else if has(&["skill"]) {
        "loaded"
    } else {
        return name.to_owned();
    };
    verb.to_owned()
}

/// One line from the call's arguments: the command, path, query or url it touched.
fn title(arguments: &serde_json::Value) -> String {
    const KEYS: [&str; 9] = [
        "command",
        "path",
        "file_path",
        "pattern",
        "query",
        "url",
        "prompt",
        "skill",
        "description",
    ];
    for key in KEYS {
        if let Some(text) = arguments.get(key).and_then(serde_json::Value::as_str) {
            return elide(text);
        }
    }
    String::new()
}

fn elide(text: &str) -> String {
    let line = text.lines().next().unwrap_or("").trim();
    if line.chars().count() <= 72 {
        line.to_owned()
    } else {
        let mut short: String = line.chars().take(71).collect();
        short.push('…');
        short
    }
}
