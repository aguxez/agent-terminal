//! A Claude Code session log as zen turns. Claude Code appends one JSON record
//! per event to `~/.claude/projects/<cwd with every non-alphanumeric as ->/
//! <session>.jsonl`: `user` and `assistant` messages (one record per content
//! block), `system` records (`compact_boundary` where `/compact` ran), and
//! `queue-operation` records for prompts sent while a turn ran, and an
//! `attachment` of type `queued_command` for each one Claude absorbed into the
//! running turn instead. Records with `isSidechain` belong to subagents and
//! stay out of the chat.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use at_harness::process::{self, Process};
use at_harness::transcript;
use at_harness::{media, tool, PaneView};
use at_proto::{Media, MediaKind, Turn};
use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine;
use sha2::{Digest, Sha256};
use serde_json::Value;

/// The folder Claude Code logs a working directory's sessions to.
pub fn project_dir(home: &Path, cwd: &str) -> PathBuf {
    let slug: String = cwd.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
    home.join(".claude").join("projects").join(slug)
}

pub(crate) fn records_for(view: &PaneView) -> Option<Arc<Vec<Value>>> {
    if view.cwd.is_empty() {
        return None;
    }
    let dir = project_dir(Path::new(&std::env::var_os("HOME")?), view.cwd);
    let session = pane_session(view).map(|session| continued(&dir, session));
    match log_for(&dir, session.as_deref())? {
        Log::File(path) => transcript::records(&path),
        Log::Fresh => Some(Arc::new(Vec::new())),
    }
}

/// The session the pane's conversation lives in now (see [`continued`]).
pub(crate) fn current_session(view: &PaneView) -> Option<String> {
    let dir = project_dir(Path::new(&std::env::var_os("HOME")?), view.cwd);
    Some(continued(&dir, pane_session(view)?))
}

/// The session herdr names, or, on herdr-core where a terminal names none, the
/// one the pane's own `claude` process says it is on.
fn pane_session(view: &PaneView) -> Option<String> {
    if let Some(session) = view.session {
        return Some(session.to_owned());
    }
    let process = process::find(view.herdr_session, view.pane_id, "claude", |processes| {
        processes.iter().position(|process| process.program() == Some("claude"))
    })?;
    let dir = Path::new(&std::env::var_os("HOME")?).join(".claude").join("sessions");
    session_of(&dir, &process)
}

/// `~/.claude/sessions/<pid>.json` names the session its process is on, and
/// moves to the next one on `/clear` and `/resume`. The file is trusted only
/// when its `procStart` is this process's own starttime: a reused pid leaves
/// the dead process's file behind.
fn session_of(dir: &Path, process: &Process) -> Option<String> {
    let text = std::fs::read_to_string(dir.join(format!("{}.json", process.pid))).ok()?;
    let record: Value = serde_json::from_str(&text).ok()?;
    let start = record.get("procStart")?.as_str()?;
    if start != process.start_ticks.to_string() {
        return None;
    }
    let session = record.get("sessionId")?.as_str()?;
    (!session.is_empty() && session.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')).then(|| session.to_owned())
}

/// How many `continued-in` links are followed: a loop must not spin the reader.
const CONTINUATIONS: usize = 16;

/// Claude Code can move a conversation to a new session (its log copies the
/// history) and end the old log with a `continued-in` record naming it, while
/// herdr keeps reporting the first id.
fn continued(dir: &Path, mut session: String) -> String {
    for _ in 0..CONTINUATIONS {
        let next = transcript::records(&dir.join(format!("{session}.jsonl"))).and_then(|records| continued_in(&records));
        match next {
            Some(next) if dir.join(format!("{next}.jsonl")).is_file() => session = next,
            _ => break,
        }
    }
    session
}

fn continued_in(records: &[Value]) -> Option<String> {
    let record = records.iter().rev().find(|record| record.get("type").and_then(Value::as_str) == Some("continued-in"))?;
    let session = record.get("continuedInSessionId")?.as_str()?;
    (!session.is_empty() && session.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')).then(|| session.to_owned())
}

#[derive(Debug, PartialEq, Eq)]
enum Log {
    File(PathBuf),
    /// herdr names a session that has no log yet: a fresh Claude with nothing said.
    Fresh,
}

/// The pane's session log: the one herdr or the harness names, else none. A
/// pane that cannot name its own session shows an empty chat: standing in the
/// folder's newest log is how one pane came to show another pane's
/// conversation (DECISIONS 18).
fn log_for(dir: &Path, session: Option<&str>) -> Option<Log> {
    let Some(session) = session else { return Some(Log::Fresh) };
    let path = dir.join(format!("{session}.jsonl"));
    Some(if path.is_file() { Log::File(path) } else { Log::Fresh })
}

/// Your messages, Claude's replies, one line per tool call, notices and compactions.
pub fn turns_from_records(records: &[Value]) -> Vec<Turn> {
    turns_and_media(records).0
}

/// Like [`turns_from_records`], also returning the embedded image bytes and
/// hinted video paths from user turns so previews survive host restarts.
pub fn turns_and_media(records: &[Value]) -> (Vec<Turn>, Vec<media::MediaSource>) {
    let mut turns = Vec::new();
    let mut sources = Vec::new();
    for record in records {
        if record.get("isSidechain").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let at = record.get("timestamp").and_then(Value::as_str).and_then(transcript::unix_seconds);
        match record.get("type").and_then(Value::as_str) {
            Some("user") => {
                if let Some((turn, found)) = user_turn_with_media(record, at) {
                    turns.push(turn);
                    sources.extend(found);
                }
            }
            Some("assistant") => turns.extend(assistant_turns(record)),
            Some("attachment") => {
                if let Some((turn, found)) = absorbed_prompt(record, at) {
                    turns.push(turn);
                    sources.extend(found);
                }
            }
            Some("system") if record.get("subtype").and_then(Value::as_str) == Some("compact_boundary") => {
                turns.push(Turn::Compacted { at });
            }
            _ => {}
        }
    }
    at_harness::transcript::mark_answered(&mut turns);
    (transcript::window(turns), sources)
}

/// Prompts sent while a turn ran and not yet taken: Claude Code logs each
/// `enqueue` with its text, `dequeue` when the oldest starts, `remove` when one
/// is taken back. Its own background-task notices queue the same way.
pub(crate) fn queued(records: &[Value]) -> Vec<Turn> {
    let mut queue: Vec<String> = Vec::new();
    for record in records.iter().filter(|record| record.get("type").and_then(Value::as_str) == Some("queue-operation")) {
        let content = record.get("content").and_then(Value::as_str);
        match (record.get("operation").and_then(Value::as_str), content) {
            (Some("enqueue"), Some(text)) => queue.push(text.to_owned()),
            (Some("dequeue"), _) if !queue.is_empty() => {
                queue.remove(0);
            }
            (Some("remove"), Some(text)) => {
                if let Some(at) = queue.iter().position(|queued| queued == text) {
                    queue.remove(at);
                }
            }
            _ => {}
        }
    }
    queue
        .into_iter()
        .map(|text| unwrap_pasted(&text))
        .filter(|text| !bookkeeping(text))
        .map(|text| Turn::You { text, at: None, answered: false, queued: true, media: Vec::new() })
        .collect()
}

#[cfg(test)]
fn user_turn(record: &Value, at: Option<i64>) -> Option<Turn> {
    user_turn_with_media(record, at).map(|(turn, _)| turn)
}

fn user_turn_with_media(record: &Value, at: Option<i64>) -> Option<(Turn, Vec<media::MediaSource>)> {
    if record.get("isMeta").and_then(Value::as_bool) == Some(true)
        || record.get("isCompactSummary").and_then(Value::as_bool) == Some(true)
    {
        return None;
    }
    prompt_turn(record.get("message")?.get("content")?, at)
}

/// A prompt you sent mid-turn that Claude took into the running turn: its log
/// has no `user` record, only this attachment (the queue logs it as removed).
/// Task notices and subagent hand-backs arrive the same way, not from a human.
fn absorbed_prompt(record: &Value, at: Option<i64>) -> Option<(Turn, Vec<media::MediaSource>)> {
    let attachment = record.get("attachment")?;
    let field = |name: &str| attachment.get(name).and_then(Value::as_str);
    if field("type") != Some("queued_command")
        || field("commandMode") != Some("prompt")
        || attachment.get("origin")?.get("kind").and_then(Value::as_str) != Some("human")
    {
        return None;
    }
    prompt_turn(attachment.get("prompt")?, at)
}

/// The tags Claude Code wraps its own user records in, as found across every
/// log on devbox.
const BOOKKEEPING: [&str; 11] = [
    "task-notification",
    "command-name",
    "command-message",
    "local-command-stdout",
    "local-command-stderr",
    "local-command-caveat",
    "bash-input",
    "bash-stdout",
    "bash-stderr",
    "system-reminder",
    "agent-message",
];

fn bookkeeping(text: &str) -> bool {
    BOOKKEEPING
        .iter()
        .any(|tag| text.strip_prefix('<').and_then(|rest| rest.strip_prefix(tag)).is_some_and(|rest| rest.starts_with(['>', ' '])))
}

fn prompt_turn(content: &Value, at: Option<i64>) -> Option<(Turn, Vec<media::MediaSource>)> {
    let (text, photos, mut sources) = match content {
        Value::String(text) => (text.trim().to_owned(), Vec::new(), Vec::new()),
        Value::Array(blocks) => {
            let text = blocks
                .iter()
                .filter(|block| block.get("type").and_then(Value::as_str) == Some("text"))
                .filter_map(|block| block.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join("\n")
                .trim()
                .to_owned();
            let mut photos = Vec::new();
            let mut sources = Vec::new();
            for (media, source) in blocks.iter().filter_map(photo) {
                photos.push(media);
                sources.push(source);
            }
            (text, photos, sources)
        }
        _ => return None,
    };
    let text = unwrap_pasted(&text);
    if text.starts_with("[Request interrupted") {
        return None;
    }
    if text.starts_with("<task-notification>") {
        return Some((Turn::Note { text: tag(&text, "summary").unwrap_or("Background task finished").to_owned() }, Vec::new()));
    }
    if let Some(command) = slash_command(&text) {
        return Some((Turn::You { text: command, at, answered: false, queued: false, media: photos }, sources));
    }
    // Built-in slash commands, their output, `!` shell lines, reminders and
    // subagent hand-backs are Claude Code's own bookkeeping. Anything else
    // that starts with a tag is yours (pasted HTML, a prompt from a tool): an
    // unknown wrapper must show, not vanish and leave the phone "sending".
    if bookkeeping(&text) {
        return None;
    }
    let (text, hinted, hinted_sources) = media::caption_with_sources(&text);
    sources.extend(hinted_sources);
    if text.is_empty() && photos.is_empty() && hinted.is_empty() {
        return None;
    }
    let media = photos.into_iter().chain(hinted).collect();
    Some((Turn::You { text, at, answered: false, queued: false, media }, sources))
}

/// An image block as a photo plus its embedded bytes so the host can still
/// render it after a restart or when it was sent from desktop.
fn photo(block: &Value) -> Option<(Media, media::MediaSource)> {
    if block.get("type").and_then(Value::as_str) != Some("image") {
        return None;
    }
    let source = block.get("source")?;
    let data = source.get("data")?.as_str()?;
    let bytes = BASE64.decode(data).ok()?;
    let id: String = Sha256::digest(&bytes).iter().map(|byte| format!("{byte:02x}")).collect();
    let ext = source
        .get("media_type")
        .and_then(Value::as_str)
        .and_then(media::image_ext_for_mime)
        .unwrap_or("png")
        .to_owned();
    Some((
        Media { id: id.clone(), kind: MediaKind::Photo, file: None },
        media::MediaSource::Bytes { id, ext, bytes },
    ))
}

fn assistant_turns(record: &Value) -> Vec<Turn> {
    let Some(Value::Array(blocks)) = record.get("message").and_then(|message| message.get("content")) else {
        return Vec::new();
    };
    blocks
        .iter()
        .filter_map(|block| match block.get("type").and_then(Value::as_str)? {
            "text" => {
                let text = block.get("text")?.as_str()?.trim();
                (!text.is_empty()).then(|| Turn::Agent { text: text.to_owned(), complete: true, media: Vec::new() })
            }
            "tool_use" => {
                let name = block.get("name")?.as_str()?;
                Some(tool_turn(name, block.get("input").unwrap_or(&Value::Null)))
            }
            _ => None,
        })
        .collect()
}

/// Claude Code's own tool names where the shared verbs miss them, and MCP
/// tools (`mcp__<server>__<tool>`) by their tool, titled by the server when
/// called without arguments.
fn tool_turn(name: &str, input: &Value) -> Turn {
    let title = tool::title(input);
    if let Some((server, call)) = name.strip_prefix("mcp__").and_then(|rest| rest.rsplit_once("__")) {
        let server = server.strip_prefix("plugin_").unwrap_or(server);
        let title = if title.is_empty() { server.replace('_', " ") } else { title };
        return Turn::Tool { verb: tool::verb(call), title };
    }
    let verb = match name {
        "Agent" => "delegated".to_owned(),
        "AskUserQuestion" => "asked".to_owned(),
        _ => tool::verb(name),
    };
    Turn::Tool { verb, title }
}

/// A skill or prompt command as you typed it. Claude Code logs `/animate do x`
/// as `<command-message>animate</command-message><command-name>/animate</command-name>
/// <command-args>do x</command-args>`; built-ins like `/clear` or `/compact`
/// put `<command-name>` first and stay out of the chat.
fn slash_command(text: &str) -> Option<String> {
    let name = tag(text, "command-name")?;
    if text.starts_with("<command-name>") && text.contains("<command-message>") {
        return None;
    }
    let name = if name.starts_with('/') { name.to_owned() } else { format!("/{name}") };
    Some(match tag(text, "command-args").filter(|args| !args.is_empty()) {
        Some(args) => format!("{name} {args}"),
        None => name,
    })
}

/// A long paste is logged between `<pasted_content id="db36">` and
/// `</pasted_content id="db36">` lines, with whatever was typed around it;
/// the tags are Claude's, the text inside is yours.
fn unwrap_pasted(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = ["<pasted_content", "</pasted_content"].iter().filter_map(|open| rest.find(open)).min() {
        let Some(end) = rest[start..].find('>') else { break };
        out.push_str(&rest[..start]);
        rest = &rest[start + end + 1..];
    }
    out.push_str(rest);
    out.trim().to_owned()
}

fn tag<'a>(text: &'a str, name: &str) -> Option<&'a str> {
    let open = format!("<{name}>");
    let start = text.find(&open)? + open.len();
    let end = text[start..].find(&format!("</{name}>"))? + start;
    Some(text[start..end].trim())
}


#[cfg(test)]
mod tests {
    use super::*;
    use at_harness::transcript::TAIL_BYTES;

    fn records() -> Vec<Value> {
        let path = format!("{}/tests/fixtures/session.jsonl", env!("CARGO_MANIFEST_DIR"));
        transcript::tail(Path::new(&path), TAIL_BYTES).expect("fixture")
    }

    #[test]
    fn the_folder_is_the_cwd_with_every_other_character_as_a_dash() {
        assert_eq!(
            project_dir(Path::new("/h"), "/home/aguxez/.hermes/cache/scratch/at-agents/proj"),
            PathBuf::from("/h/.claude/projects/-home-aguxez--hermes-cache-scratch-at-agents-proj")
        );
    }

    #[test]
    fn the_log_is_the_named_session_or_empty() {
        let dir = std::env::temp_dir().join(format!("at-claude-logs-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("temp dir");
        std::fs::write(dir.join("old.jsonl"), "").expect("write");
        std::thread::sleep(std::time::Duration::from_millis(20));
        std::fs::write(dir.join("new.jsonl"), "").expect("write");
        assert_eq!(log_for(&dir, Some("old")), Some(Log::File(dir.join("old.jsonl"))));
        assert_eq!(log_for(&dir, Some("not-written-yet")), Some(Log::Fresh));
        assert_eq!(
            log_for(&dir, None),
            Some(Log::Fresh),
            "a pane that names no session shows an empty chat, not the folder's newest log"
        );
        assert_eq!(log_for(&dir.join("missing"), None), Some(Log::Fresh));
        std::fs::remove_dir_all(&dir).expect("cleanup");
    }

    #[test]
    fn a_live_session_reads_as_turns() {
        let turns = turns_from_records(&records());
        let you = |text: &str, at: i64| Turn::You { text: text.into(), at: Some(at), answered: true, queued: false, media: vec![] };
        let agent = |text: &str| Turn::Agent { text: text.into(), complete: true, media: Vec::new() };
        assert_eq!(
            turns,
            vec![
                you("Run the shell command: sleep 30 && echo done. Then reply with just ok.", 1_794_500_902),
                Turn::Tool { verb: "ran".into(), title: "sleep 30 && echo done".into() },
                agent("The command is running in the background. I'll reply once it finishes."),
                Turn::Note { text: "Background command \"Wait 30 seconds then print done\" completed (exit code 0)".into() },
                agent("ok"),
                you("Use the AskUserQuestion tool to ask me which fruit I prefer, options apple, pear. Then repeat my answer.", 1_794_501_183),
                Turn::Tool { verb: "asked".into(), title: "Which fruit do you prefer?".into() },
                agent("Mango."),
                Turn::Compacted { at: Some(1_794_501_300) },
                Turn::You { text: "after that, one line on fjords".into(), at: Some(1_794_501_310), answered: false, queued: false, media: vec![] },
            ]
        );
    }

    #[test]
    fn a_reply_that_shows_files_keeps_its_markdown_for_the_host_to_read() {
        let mut records = records();
        records.push(serde_json::json!({"type": "assistant", "message": {"content": [{"type": "text", "text": "Saved it.\n\n![shot](/tmp/shot.png)\nMEDIA:/tmp/clip.mp4"}]}}));
        let turns = turns_from_records(&records);
        let Some(Turn::Agent { text, .. }) = turns.last() else { panic!("an agent turn") };
        let (shown, found) = at_harness::reply_media::read_reply(text, |target| {
            let at_harness::reply_media::Target::Path(path) = target else { return None };
            Some(at_proto::Media { id: path.bytes().map(|byte| format!("{byte:02x}")).collect::<String>().repeat(3)[..64].to_owned(), kind: at_harness::reply_media::path_kind(path)?, file: None })
        });
        assert_eq!(shown, "Saved it.");
        assert_eq!(found.iter().map(|item| item.kind).collect::<Vec<_>>(), [at_proto::MediaKind::Photo, at_proto::MediaKind::Video]);
    }

    #[test]
    fn mcp_tools_read_as_their_call_and_server() {
        assert_eq!(
            tool_turn("mcp__plugin_openseo_openseo__whoami", &serde_json::json!({})),
            Turn::Tool { verb: "whoami".into(), title: "openseo openseo".into() }
        );
        assert_eq!(
            tool_turn("mcp__open-design__get_file", &serde_json::json!({"path": "app/terminal.html"})),
            Turn::Tool { verb: "get_file".into(), title: "app/terminal.html".into() }
        );
        assert_eq!(tool_turn("Agent", &serde_json::json!({"description": "Review the diff"})), Turn::Tool { verb: "delegated".into(), title: "Review the diff".into() });
    }

    #[test]
    fn a_message_with_images_is_its_caption_and_one_photo_per_image() {
        // A 1x1 PNG, stored by Claude as it was pasted.
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC";
        let record = serde_json::json!({
            "type": "user", "timestamp": "2026-11-12T17:42:30.000Z", "imagePasteIds": [1, 2],
            "message": {"role": "user", "content": [
                {"type": "text", "text": "[Image #1][Image #2] what two colours are these images? one line"},
                {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": png}},
                {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": png}}
            ]}
        });
        let photo = Media { id: "b1ff9c8ea3a780bad09b346c423d2d0e46815926879b18e841d928376a946640".to_owned(), kind: MediaKind::Photo, file: None };
        assert_eq!(
            user_turn(&record, Some(1)),
            Some(Turn::You { text: "what two colours are these images? one line".into(), at: Some(1), answered: false, queued: false, media: vec![photo.clone(), photo] })
        );
        let (_, sources) = turns_and_media(&[record]);
        assert_eq!(sources.len(), 2);
        assert!(matches!(
            &sources[0],
            media::MediaSource::Bytes { id, ext, bytes }
                if id == "b1ff9c8ea3a780bad09b346c423d2d0e46815926879b18e841d928376a946640"
                    && ext == "png"
                    && bytes.starts_with(b"\x89PNG")
        ));
    }

    #[test]
    fn a_file_hint_is_a_file_named_by_its_upload_with_its_name_and_size() {
        let id = "ca96adb50da6a5f6cbfe03c9c5eb8ad8f1a6c88f526b8a4b9d9d7d3b9ef90157";
        let record = serde_json::json!({
            "type": "user", "timestamp": "2026-11-12T17:42:30.000Z",
            "message": {"role": "user", "content": format!("send the log\n[File \"crash-2026-11-17.log\" (48213 bytes) attached at: /home/u/.local/state/redil/uploads/{id}.log]")}
        });
        let file = Media { id: id.into(), kind: MediaKind::File, file: Some(at_proto::FileInfo { name: "crash-2026-11-17.log".into(), bytes: 48_213 }) };
        assert_eq!(
            user_turn(&record, Some(1)),
            Some(Turn::You { text: "send the log".into(), at: Some(1), answered: false, queued: false, media: vec![file] })
        );
    }

    #[test]
    fn a_prompt_absorbed_mid_turn_is_yours_and_task_notices_are_not() {
        let absorbed = |kind: &str, mode: &str, prompt: &str| {
            serde_json::json!({
                "type": "attachment", "timestamp": "2026-11-12T18:04:18.013Z", "isSidechain": false,
                "attachment": {"type": "queued_command", "prompt": prompt, "commandMode": mode, "origin": {"kind": kind}}
            })
        };
        let records = [
            serde_json::json!({"type": "user", "timestamp": "2026-11-12T18:04:00.000Z", "message": {"role": "user", "content": "add the drawer"}}),
            serde_json::json!({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "tool_use", "name": "Bash", "input": {"command": "ls"}}]}}),
            serde_json::json!({"type": "queue-operation", "operation": "enqueue", "content": "send me the design"}),
            serde_json::json!({"type": "queue-operation", "operation": "remove", "content": "send me the design", "reason": "absorbed_mid_turn"}),
            absorbed("human", "prompt", "send me the design"),
            absorbed("task-notification", "task-notification", "<task-notification>\n<summary>x</summary>\n</task-notification>"),
            absorbed("peer", "prompt", "<agent-message from=\"a1\">done</agent-message>"),
        ];
        let at = transcript::unix_seconds("2026-11-12T18:04:18.013Z");
        assert_eq!(
            turns_from_records(&records)[2..],
            [Turn::You { text: "send me the design".into(), at, answered: false, queued: false, media: vec![] }]
        );
        assert_eq!(queued(&records), vec![]);
    }

    #[test]
    fn a_skill_command_reads_as_you_typed_it_and_built_ins_stay_out() {
        let said = |content: &str| serde_json::json!({"type": "user", "message": {"role": "user", "content": content}});
        let records = [
            said("<command-message>animate</command-message>\n<command-name>/animate</command-name>\n<command-args>when sending a message</command-args>"),
            said("<command-message>simplify</command-message>\n<command-name>/simplify</command-name>\n<command-args></command-args>"),
            said("<command-name>/effort</command-name>\n            <command-message>effort</command-message>\n            <command-args>high</command-args>"),
            said("<local-command-stdout>Set effort level to high</local-command-stdout>"),
        ];
        let texts: Vec<String> = turns_from_records(&records)
            .into_iter()
            .filter_map(|turn| match turn {
                Turn::You { text, .. } => Some(text),
                _ => None,
            })
            .collect();
        assert_eq!(texts, ["/animate when sending a message", "/simplify"]);
    }

    #[test]
    fn only_claudes_own_tags_are_left_out() {
        let said = |content: &str| serde_json::json!({"type": "user", "message": {"role": "user", "content": content}});
        let records = [
            said("<local-command-caveat>The command below was run directly in Claude Code</local-command-caveat>"),
            said("<bash-input>git status</bash-input>"),
            said("<bash-stdout>clean</bash-stdout><bash-stderr></bash-stderr>"),
            said("<system-reminder>\nTools used before\n</system-reminder>"),
            said("<agent-message from=\"a1\">\n[Subagent hand-back] done\n</agent-message>"),
            said("<!-- Cloudflare Web Analytics --><script src='x.js'></script> is this snippet right?"),
            said("<div>why is this centred?</div>"),
            said("<bash-inputs>not Claude's</bash-inputs>"),
        ];
        let texts: Vec<String> = turns_from_records(&records)
            .into_iter()
            .filter_map(|turn| match turn {
                Turn::You { text, .. } => Some(text),
                _ => None,
            })
            .collect();
        assert_eq!(
            texts,
            [
                "<!-- Cloudflare Web Analytics --><script src='x.js'></script> is this snippet right?",
                "<div>why is this centred?</div>",
                "<bash-inputs>not Claude's</bash-inputs>",
            ]
        );
    }

    #[test]
    fn prompts_waiting_in_the_queue_are_the_ones_not_yet_taken() {
        assert_eq!(
            queued(&records()),
            vec![Turn::You { text: "and one on icebergs".into(), at: None, answered: false, queued: true, media: vec![] }]
        );
    }

    fn pasted() -> Vec<Value> {
        let path = format!("{}/tests/fixtures/pasted.jsonl", env!("CARGO_MANIFEST_DIR"));
        transcript::tail(Path::new(&path), TAIL_BYTES).expect("fixture")
    }

    #[test]
    fn a_long_paste_is_yours_without_claudes_tags() {
        let texts: Vec<String> = turns_from_records(&pasted())
            .into_iter()
            .filter_map(|turn| match turn {
                Turn::You { text, .. } => Some(text),
                _ => None,
            })
            .collect();
        assert_eq!(
            texts,
            [
                "Find out why some speech segments reach the host with no words.\nDo not propose fixes until each failure has a stage.",
                "re the script:\n\n\nHTTP 400 on /subscriptions\n\n\n\nwhy does it fail?",
            ]
        );
        let enqueued = serde_json::json!({"type": "queue-operation", "operation": "enqueue", "content": "<pasted_content id=\"ab12\">\nnext\n</pasted_content id=\"ab12\">"});
        assert_eq!(queued(&[enqueued]), vec![Turn::You { text: "next".into(), at: None, answered: false, queued: true, media: vec![] }]);
    }

    fn claude(pid: u32, start_ticks: u64) -> Process {
        Process { pid, start_ticks, argv: vec!["claude".into()], env: Default::default() }
    }

    fn sessions_dir(name: &str, files: &[(&str, &str)]) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-claude-sessions-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("dir");
        for (file, text) in files {
            std::fs::write(dir.join(file), text).expect("write");
        }
        dir
    }

    #[test]
    fn a_process_names_its_own_session() {
        let dir = sessions_dir(
            "own",
            &[
                ("11.json", r#"{"pid":11,"sessionId":"aaaa-1111","procStart":"500"}"#),
                ("12.json", r#"{"pid":12,"sessionId":"bbbb-2222","procStart":"600"}"#),
            ],
        );
        assert_eq!(session_of(&dir, &claude(11, 500)), Some("aaaa-1111".into()));
        assert_eq!(session_of(&dir, &claude(12, 600)), Some("bbbb-2222".into()), "three panes in one folder keep their own");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_reused_pid_does_not_borrow_the_dead_ones_session() {
        let dir = sessions_dir("reuse", &[("11.json", r#"{"pid":11,"sessionId":"aaaa-1111","procStart":"500"}"#)]);
        assert_eq!(session_of(&dir, &claude(11, 900)), None);
        assert_eq!(session_of(&dir, &claude(13, 500)), None, "no file, no session");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_unreadable_session_file_names_nothing() {
        let dir = sessions_dir(
            "bad",
            &[
                ("1.json", "not json"),
                ("2.json", r#"{"procStart":"5"}"#),
                ("3.json", r#"{"sessionId":"../x","procStart":"5"}"#),
                ("4.json", r#"{"sessionId":"","procStart":"5"}"#),
            ],
        );
        for pid in 1..=4 {
            assert_eq!(session_of(&dir, &claude(pid, 5)), None, "pid {pid}");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_session_continued_in_another_log_is_read_from_the_newest() {
        let dir = std::env::temp_dir().join(format!("at-claude-continued-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("temp dir");
        let fixture = std::fs::read_to_string(format!("{}/tests/fixtures/pasted.jsonl", env!("CARGO_MANIFEST_DIR"))).expect("fixture");
        std::fs::write(dir.join("old-session.jsonl"), &fixture).expect("write");
        assert_eq!(continued(&dir, "old-session".into()), "old-session", "the next log is not written yet");
        std::fs::write(dir.join("new-session.jsonl"), "{\"type\":\"continued-in\",\"continuedInSessionId\":\"old-session\"}\n").expect("write");
        assert_eq!(continued(&dir, "old-session".into()), "old-session", "a loop stops where it started after the cap");
        std::fs::write(dir.join("new-session.jsonl"), "{\"type\":\"user\",\"message\":{\"content\":\"hi\"}}\n").expect("write");
        assert_eq!(continued(&dir, "old-session".into()), "new-session");
        assert_eq!(log_for(&dir, Some(&continued(&dir, "old-session".into()))), Some(Log::File(dir.join("new-session.jsonl"))));
        assert_eq!(continued_in(&[serde_json::json!({"type": "continued-in", "continuedInSessionId": "../x"})]), None);
        std::fs::remove_dir_all(&dir).expect("cleanup");
    }
}
