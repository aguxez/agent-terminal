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
    /// JSON; `display_text` is the line Hermes itself shows for a notice.
    pub display_metadata: Option<String>,
    /// The summary row a compaction wrote: it marks where the compaction happened.
    pub compressed: bool,
}

pub(crate) fn from_messages(messages: &[StoredMessage]) -> Vec<Turn> {
    let mut turns = Vec::new();
    for (index, message) in messages.iter().enumerate() {
        if message.compressed {
            turns.push(Turn::Compacted { at: Some(message.timestamp as i64) });
            continue;
        }
        match message.role.as_str() {
            "user" => turns.extend(user_turn(message)),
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
            Turn::Note { .. } | Turn::Compacted { .. } => {}
        }
    }
}

/// A user row is your message, a steer you sent mid-turn, or a notice Hermes
/// injected (`display_kind` names which).
fn user_turn(message: &StoredMessage) -> Option<Turn> {
    let you = |text: String| {
        let (text, media) = crate::media::split(&text);
        Turn::You { text, at: Some(message.timestamp as i64), answered: false, queued: false, media }
    };
    match message.display_kind.as_deref() {
        None | Some("") => body(message).map(you),
        Some("hidden") => None,
        Some("steer") => body(message).map(|text| you(unwrap_steer(&text))),
        Some(_) => notice(message).map(|text| Turn::Note { text }),
    }
}

const STEER_OPEN: &str = "[OUT-OF-BAND USER MESSAGE";
const STEER_CLOSE: &str = "[/OUT-OF-BAND USER MESSAGE]";

fn unwrap_steer(text: &str) -> String {
    let mut lines: Vec<&str> = text.lines().collect();
    if lines.first().is_some_and(|line| line.starts_with(STEER_OPEN)) {
        lines.remove(0);
    }
    if lines.last().is_some_and(|line| line.trim() == STEER_CLOSE) {
        lines.pop();
    }
    lines.join("\n").trim().to_owned()
}

fn notice(message: &StoredMessage) -> Option<String> {
    let shown = message
        .display_metadata
        .as_deref()
        .and_then(|raw| serde_json::from_str::<serde_json::Value>(raw).ok())
        .and_then(|meta| meta.get("display_text")?.as_str().map(str::to_owned));
    let text = shown.or_else(|| body(message))?;
    let first = text.lines().find(|line| !line.trim().is_empty())?;
    Some(first.trim().trim_start_matches('[').trim_end_matches(']').trim().to_owned())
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
    } else if has(&["skill"]) {
        "loaded"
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
    } else {
        return name.to_owned();
    };
    verb.to_owned()
}

/// One line from the call's arguments: the command, path, query or url it touched.
fn title(arguments: &serde_json::Value) -> String {
    first_line(arguments).map(elide).unwrap_or_default()
}

/// Known keys first, in order of how well they name the call; then any string, so a
/// tool whose argument names nobody listed still gets a line instead of a blank.
fn first_line(value: &serde_json::Value) -> Option<&str> {
    const KEYS: [&str; 20] = [
        "command",
        "path",
        "file_path",
        "pattern",
        "query",
        "url",
        "urls",
        "image_url",
        "prompt",
        "goal",
        "question",
        "skill",
        "name",
        "names",
        "queries",
        "description",
        "code",
        "calls",
        "tasks",
        "questions",
    ];
    match value {
        serde_json::Value::String(text) => text.lines().map(str::trim).find(|line| !line.is_empty()),
        serde_json::Value::Array(items) => items.iter().find_map(first_line),
        serde_json::Value::Object(fields) => KEYS
            .iter()
            .filter_map(|key| fields.get(*key))
            .chain(fields.values())
            .find_map(first_line),
        _ => None,
    }
}

fn elide(line: &str) -> String {
    if line.chars().count() <= 72 {
        line.to_owned()
    } else {
        let mut short: String = line.chars().take(71).collect();
        short.push('…');
        short
    }
}
