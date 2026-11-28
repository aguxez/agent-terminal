//! A stored Hermes transcript as zen turns. Pure: the store hands over the rows.

use at_harness::media::MediaSource;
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
    from_messages_with_media(messages).0
}

pub(crate) fn from_messages_with_media(messages: &[StoredMessage]) -> (Vec<Turn>, Vec<MediaSource>) {
    let mut turns = Vec::new();
    let mut sources = Vec::new();
    for (index, message) in messages.iter().enumerate() {
        if message.compressed {
            turns.push(Turn::Compacted { at: Some(message.timestamp as i64) });
            continue;
        }
        match message.role.as_str() {
            "user" => {
                if let Some((turn, found)) = user_turn(message) {
                    turns.push(turn);
                    sources.extend(found);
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
                    turns.push(Turn::Agent { text, complete, media: Vec::new() });
                }
                turns.extend(tool_turns(message));
            }
            _ => {}
        }
    }
    at_harness::transcript::mark_answered(&mut turns);
    (turns, sources)
}


/// A user row is your message, a steer you sent mid-turn, or a notice Hermes
/// injected (`display_kind` names which).
fn user_turn(message: &StoredMessage) -> Option<(Turn, Vec<MediaSource>)> {
    let you = |text: String| {
        let (text, media, sources) = crate::media::split_with_sources(&text);
        (Turn::You { text, at: Some(message.timestamp as i64), answered: false, queued: false, media }, sources)
    };
    match message.display_kind.as_deref() {
        None | Some("") => body(message).map(you),
        Some("hidden") => None,
        Some("steer") => body(message).map(|text| you(unwrap_steer(&text))),
        Some(_) => notice(message).map(|text| (Turn::Note { text }, Vec::new())),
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
        verb: at_harness::tool::verb(name),
        title: at_harness::tool::title(&arguments),
    })
}
