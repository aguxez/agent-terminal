use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, SystemTime};

use at_harness::{media, process, tool, transcript, PaneView};
use at_proto::{Media, MediaKind, Turn};
use serde_json::Value;
use rusqlite::{Connection, OpenFlags, OptionalExtension};

const HYDRATED_CACHE_LIMIT: usize = 16;

type HydratedEntry = ((u64, SystemTime), Arc<Vec<Value>>, Arc<Vec<Value>>);

static HYDRATED_CACHE: OnceLock<Mutex<HashMap<PathBuf, HydratedEntry>>> = OnceLock::new();

fn log_path(home: &Path, session: &str) -> Option<PathBuf> {
    if session.len() != 36 || !session.bytes().enumerate().all(|(at, byte)| {
        if [8, 13, 18, 23].contains(&at) { byte == b'-' } else { byte.is_ascii_hexdigit() }
    }) { return None; }
    Some(home.join(".gemini/antigravity-cli/brain").join(session).join(".system_generated/logs/transcript.jsonl"))
}

pub(crate) fn turns(view: &PaneView) -> Option<Vec<Turn>> {
    turns_with_media(view).map(|(turns, _)| turns)
}

pub(crate) fn turns_with_media(view: &PaneView) -> Option<(Vec<Turn>, Vec<media::MediaSource>)> {
    if pane_session(view).is_none() { return Some((Vec::new(), Vec::new())); }
    let path = log_path(&PathBuf::from(std::env::var_os("HOME")?), &session_id(view)?)?;
    let records = match std::fs::metadata(&path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Some((Vec::new(), Vec::new())),
        Err(_) => return None,
        Ok(_) => load_records(&path)?,
    };
    let (mut turns, mut sources) = read_with_media(&records);
    for text in super::composer::queued(view.screen) {
        let (text, media, found) = media::caption_with_sources(&text);
        sources.extend(found);
        turns.push(Turn::You { text, at: None, answered: false, queued: true, media });
    }
    Some((transcript::window(turns), sources))
}

pub(crate) fn session_id(view: &PaneView) -> Option<String> {
    let home = PathBuf::from(std::env::var_os("HOME")?);
    root_session(&home, &pane_session(view)?)
}

/// The conversation herdr names, or, on herdr-core where a terminal names none,
/// the one the pane's own `agy` process holds open.
fn pane_session(view: &PaneView) -> Option<String> {
    if let Some(session) = view.session {
        return Some(session.to_owned());
    }
    let process = process::find(view.herdr_session, view.pane_id, "agy", |processes| {
        processes.iter().position(|process| process.program() == Some("agy"))
    })?;
    let home = PathBuf::from(std::env::var_os("HOME")?);
    held_session(&home, &process::open_files(process.pid))
}

/// `agy` keeps `conversations/<id>.db` and `presence/<id>.lock` open for each
/// conversation it runs, its children's too. Of those, the root whose log was
/// written last is the one the pane is on (a `/clear` starts a new root).
fn held_session(home: &Path, held: &[PathBuf]) -> Option<String> {
    let brain = home.join(".gemini/antigravity-cli");
    let ids: HashSet<String> = held
        .iter()
        .filter(|path| path.parent().is_some_and(|dir| dir == brain.join("conversations") || dir == brain.join("presence")))
        .filter_map(|path| path.file_stem()?.to_str().map(str::to_owned))
        .collect();
    ids.into_iter()
        .filter_map(|id| root_session(home, &id))
        .map(|root| {
            let written = log_path(home, &root).and_then(|path| std::fs::metadata(path).ok()?.modified().ok());
            (written, root)
        })
        .max()
        .map(|(_, root)| root)
}

// PreInvocation also runs in children and herdr reports the last child's id.
// Only the recorded parent chain can identify the conversation this pane owns.
fn root_session(home: &Path, session: &str) -> Option<String> {
    let conn = Connection::open_with_flags(home.join(".gemini/antigravity-cli/conversation_summaries.db"), OpenFlags::SQLITE_OPEN_READ_ONLY).ok()?;
    conn.busy_timeout(Duration::from_millis(200)).ok()?;
    let mut current = session.to_owned();
    let mut seen = HashSet::new();
    for _ in 0..64 {
        log_path(home, &current)?;
        if !seen.insert(current.clone()) { return None; }
        let parent: String = conn.query_row("SELECT parent_conversation_id FROM conversation_summaries WHERE conversation_id = ?1", [&current], |row| row.get(0)).optional().ok()??;
        if parent.is_empty() { return Some(current); }
        current = parent;
    }
    None
}

/// Read `transcript.jsonl` through the shared bounded tail cache, hydrating any
/// rendered records whose fields were truncated from `transcript_full.jsonl`.
/// Falls back to `transcript.jsonl` when `transcript_full.jsonl` is absent or
/// still catching up.
fn load_records(path: &Path) -> Option<Arc<Vec<Value>>> {
    let compact = transcript::records(path)?;
    let needed = truncated_steps(&compact);
    if needed.is_empty() {
        return Some(compact);
    }
    let full_path = path.with_file_name("transcript_full.jsonl");
    let Ok(full_meta) = std::fs::metadata(&full_path) else {
        return Some(compact);
    };
    let Ok(full_mtime) = full_meta.modified() else {
        return Some(compact);
    };
    let full_key = (full_meta.len(), full_mtime);
    let cache = HYDRATED_CACHE.get_or_init(Default::default);
    if let Ok(guard) = cache.lock() {
        if let Some((seen_full, seen_compact, hydrated)) = guard.get(path) {
            if *seen_full == full_key && Arc::ptr_eq(seen_compact, &compact) {
                return Some(Arc::clone(hydrated));
            }
        }
    }
    let hydrated = Arc::new(hydrate_from_full(&compact, &needed, &full_path));
    if let Ok(mut guard) = cache.lock() {
        if guard.len() >= HYDRATED_CACHE_LIMIT && !guard.contains_key(path) {
            guard.clear();
        }
        guard.insert(path.to_owned(), (full_key, Arc::clone(&compact), Arc::clone(&hydrated)));
    }
    Some(hydrated)
}

fn has_truncated_field(record: &Value, names: &[&str]) -> bool {
    record
        .get("truncated_fields")
        .and_then(Value::as_array)
        .is_some_and(|fields| fields.iter().any(|field| field.as_str().is_some_and(|name| names.contains(&name))))
}

fn needs_hydration(record: &Value, kind: Option<&str>, answering: bool) -> bool {
    match kind {
        Some("USER_INPUT") if record.get("source").and_then(Value::as_str) == Some("USER_EXPLICIT") => {
            has_truncated_field(record, &["content"])
        }
        Some("PLANNER_RESPONSE") => has_truncated_field(record, &["content", "tool_calls"]),
        Some("ERROR_MESSAGE") => has_truncated_field(record, &["content"]),
        Some("GENERIC") if answering => has_truncated_field(record, &["content"]),
        _ => false,
    }
}

fn truncated_steps(records: &[Value]) -> HashSet<u64> {
    let mut steps = HashSet::new();
    let mut answering = false;
    for record in records {
        let kind = record.get("type").and_then(Value::as_str);
        if needs_hydration(record, kind, answering) {
            if let Some(step) = record.get("step_index").and_then(Value::as_u64) {
                steps.insert(step);
            }
        }
        match kind {
            Some("PLANNER_RESPONSE") => {
                if let Some(calls) = record.get("tool_calls").and_then(Value::as_array) {
                    for call in calls {
                        if let Some(name) = call.get("name").and_then(Value::as_str) {
                            answering = name == "ask_question";
                        }
                    }
                }
            }
            Some("GENERIC") if answering => answering = false,
            _ => {}
        }
    }
    steps
}

fn hydrate_from_full(compact: &[Value], needed: &HashSet<u64>, full_path: &Path) -> Vec<Value> {
    let Ok(file) = File::open(full_path) else {
        return compact.to_vec();
    };
    let mut reader = BufReader::new(file);
    let mut by_step = HashMap::with_capacity(needed.len());
    let mut line = String::new();
    loop {
        line.clear();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        let Ok(record) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        let Some(step) = record.get("step_index").and_then(Value::as_u64) else {
            continue;
        };
        if needed.contains(&step) {
            by_step.insert(step, record);
            if by_step.len() == needed.len() {
                break;
            }
        }
    }
    compact
        .iter()
        .map(|record| {
            record
                .get("step_index")
                .and_then(Value::as_u64)
                .and_then(|step| by_step.remove(&step))
                .unwrap_or_else(|| record.clone())
        })
        .collect()
}

#[cfg(test)]
fn read(records: &[Value]) -> Vec<Turn> {
    read_with_media(records).0
}

fn read_with_media(records: &[Value]) -> (Vec<Turn>, Vec<media::MediaSource>) {
    let mut turns = Vec::new();
    let mut sources = Vec::new();
    let mut answering = false;
    for record in records {
        let field = |name: &str| record.get(name).and_then(Value::as_str);
        let content = field("content").unwrap_or_default();
        match field("type") {
            Some("USER_INPUT") if field("source") == Some("USER_EXPLICIT") => {
                let text = content.strip_prefix("<USER_REQUEST>\n")
                    .and_then(|text| text.rsplit_once("\n</USER_REQUEST>").map(|(text, _)| text)).unwrap_or(content);
                let (text, mut media, hinted_sources) = media::caption_with_sources(text);
                sources.extend(hinted_sources);
                if let Some(images) = record.get("media").and_then(Value::as_array) {
                    let mut photos = Vec::new();
                    for image in images.iter().filter(|image| image.get("mime_type").and_then(Value::as_str).is_some_and(|mime| mime.starts_with("image/"))) {
                        let raw = image.get("uri").and_then(Value::as_str).map(|uri| uri.strip_prefix("file://").unwrap_or(uri));
                        let id = raw
                            .and_then(|path| media::media_id(path).or_else(|| media::file_id(Path::new(path))))
                            .unwrap_or_default();
                        if !id.is_empty() {
                            if let Some(path) = raw {
                                sources.push(media::MediaSource::File { id: id.clone(), path: PathBuf::from(path) });
                            }
                        }
                        photos.push(Media { id, kind: MediaKind::Photo, file: None });
                    }
                    media.splice(0..0, photos);
                }
                if !text.is_empty() || !media.is_empty() {
                    turns.push(Turn::You { text, at: field("created_at").and_then(transcript::unix_seconds), answered: false, queued: false, media });
                }
            }
            Some("PLANNER_RESPONSE") => {
                if !content.is_empty() {
                    turns.push(Turn::Agent { text: content.to_owned(), complete: field("status") == Some("DONE"), media: Vec::new() });
                }
                if let Some(calls) = record.get("tool_calls").and_then(Value::as_array) {
                    for call in calls {
                        let Some(name) = call.get("name").and_then(Value::as_str) else { continue; };
                        answering = name == "ask_question";
                        let args = call.get("args").cloned().unwrap_or_default();
                        let args = match args {
                            Value::Object(fields) => Value::Object(fields.into_iter().map(|(key, value)| {
                                let decoded = value.as_str().and_then(|text| serde_json::from_str(text).ok()).unwrap_or(value);
                                (key, decoded)
                            }).collect()),
                            other => other,
                        };
                        let title = ["CommandLine", "TargetFile", "AbsolutePath", "Path", "Question", "toolSummary"].iter()
                            .find_map(|key| args.get(*key).and_then(Value::as_str)).map(tool::elide).unwrap_or_else(|| tool::title(&args));
                        turns.push(Turn::Tool { verb: if name == "run_command" { "ran".into() } else { tool::verb(name) }, title });
                    }
                }
            }
            Some("GENERIC") if answering => {
                if let Some((_, answer)) = content.split_once("\nA1: ").or_else(|| content.strip_prefix("A1: ").map(|answer| ("", answer))) {
                    turns.push(Turn::You { text: answer.trim_end().to_owned(), at: field("created_at").and_then(transcript::unix_seconds), answered: true, queued: false, media: vec![] });
                }
                answering = false;
            }
            Some("ERROR_MESSAGE") if !content.is_empty() => turns.push(Turn::Note { text: content.to_owned() }),
            _ => {}
        }
    }
    transcript::mark_answered(&mut turns);
    (turns, sources)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn captured_turns_keep_user_text_replies_tools_and_question_answers_without_scaffolding() {
        let records: Vec<Value> = include_str!("../tests/fixtures/transcript.jsonl").lines().map(|line| serde_json::from_str(line).expect("record")).collect();
        let turns = read(&records);
        assert!(turns.iter().any(|turn| matches!(turn, Turn::You { text, answered: true, .. } if text == "Reply with exactly ANTIGRAVITY_ADAPTER_OK. No tools.")));
        let dir = std::env::temp_dir().join(format!("at-agy-media-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("temp dir");
        let shot = dir.join("uploaded_media_1795127070439.png");
        std::fs::write(&shot, b"fake-png-bytes").expect("write");
        let record = serde_json::json!({
            "type": "USER_INPUT",
            "source": "USER_EXPLICIT",
            "created_at": "2026-11-19T22:24:30Z",
            "content": "<USER_REQUEST>\nlook\n</USER_REQUEST>",
            "media": [{"mime_type": "image/png", "uri": shot.to_str().expect("utf8")}]
        });
        let (media_turns, sources) = read_with_media(&[record]);
        let Turn::You { media, .. } = &media_turns[0] else { panic!("user turn") };
        assert!(at_proto::is_media_id(&media[0].id), "hashed on-disk file: {:?}", media[0].id);
        assert_eq!(sources, vec![media::MediaSource::File { id: media[0].id.clone(), path: shot }]);
        let _ = std::fs::remove_dir_all(&dir);
        assert!(turns.iter().any(|turn| matches!(turn, Turn::Agent { text, complete: true, .. } if text == "ANTIGRAVITY_ADAPTER_OK")));
        assert!(turns.iter().any(|turn| matches!(turn, Turn::Tool { verb, title } if verb == "ran" && title == "printf ANTIGRAVITY_TOOL_OK")));
        assert!(turns.iter().any(|turn| matches!(turn, Turn::You { text, .. } if text == "Purple")));
        assert!(turns.iter().any(|turn| matches!(turn, Turn::You { text, .. } if text == "Purple\nand teal")));
        assert!(turns.iter().any(|turn| matches!(turn, Turn::You { media, .. } if media.iter().any(|item| item.file.as_ref().is_some_and(|file| file.name == "adapter-notes.txt" && file.bytes == 41)))));
        assert!(turns.iter().any(|turn| matches!(turn, Turn::You { text, media, .. } if text == "Reply with only IMAGE_OK. No tools." && media.iter().any(|item| item.kind == MediaKind::Photo))));
        for turn in turns {
            if let Turn::You { text, .. } = turn {
                assert!(!text.contains("ADDITIONAL_METADATA") && !text.contains("USER_SETTINGS_CHANGE"));
            }
        }
    }

    #[test]
    fn a_hook_report_for_a_child_resolves_only_through_its_recorded_parent_chain() {
        let home = std::env::temp_dir().join(format!("at-agy-session-{}", std::process::id()));
        let folder = home.join(".gemini/antigravity-cli");
        std::fs::create_dir_all(&folder).expect("folder");
        let db = folder.join("conversation_summaries.db");
        let conn = Connection::open(&db).expect("db");
        conn.execute_batch("CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, parent_conversation_id TEXT NOT NULL)").expect("schema");
        let parent = "ff8ce920-f2e2-4e83-85ca-5e56b1fde44d";
        let child = "19da7755-7e35-491f-81a5-138fcfdc9164";
        for (id, parent_id) in [(parent, ""), (child, parent)] {
            conn.execute("INSERT INTO conversation_summaries VALUES (?1, ?2)", [id, parent_id]).expect("row");
        }
        assert_eq!(root_session(&home, child).as_deref(), Some(parent));
        assert_eq!(root_session(&home, "../../elsewhere"), None);
        conn.execute("UPDATE conversation_summaries SET parent_conversation_id = ?1 WHERE conversation_id = ?2", [child, parent]).expect("cycle");
        assert_eq!(root_session(&home, child), None, "a corrupt cycle must not select another chat");
        drop(conn);
        std::fs::remove_file(db).expect("remove db");
        for dir in [&folder, &home.join(".gemini"), &home] { std::fs::remove_dir(dir).expect("remove dir"); }
    }

    #[test]
    fn a_process_holding_its_conversation_names_it_through_the_root() {
        let home = std::env::temp_dir().join(format!("at-agy-held-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        let folder = home.join(".gemini/antigravity-cli");
        std::fs::create_dir_all(&folder).expect("folder");
        let conn = Connection::open(folder.join("conversation_summaries.db")).expect("db");
        conn.execute_batch("CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, parent_conversation_id TEXT NOT NULL)").expect("schema");
        let old = "11111111-1111-4111-8111-111111111111";
        let current = "22222222-2222-4222-8222-222222222222";
        let child = "33333333-3333-4333-8333-333333333333";
        for (id, parent) in [(old, ""), (current, ""), (child, current)] {
            conn.execute("INSERT INTO conversation_summaries VALUES (?1, ?2)", [id, parent]).expect("row");
        }
        for (id, body) in [(old, "old"), (current, "current")] {
            let log = log_path(&home, id).expect("log path");
            std::fs::create_dir_all(log.parent().expect("dir")).expect("dir");
            std::fs::write(&log, body).expect("log");
            std::thread::sleep(Duration::from_millis(20));
        }
        let held = |ids: &[&str]| -> Vec<PathBuf> {
            let mut files: Vec<PathBuf> = ids.iter().map(|id| folder.join("conversations").join(format!("{id}.db"))).collect();
            files.push(folder.join("log/cli.log"));
            files
        };
        assert_eq!(held_session(&home, &held(&[child])), Some(current.to_owned()), "a child resolves to its root");
        assert_eq!(held_session(&home, &held(&[old, current, child])), Some(current.to_owned()), "the root written last is the pane's");
        let lock = folder.join("presence").join(format!("{old}.lock"));
        assert_eq!(held_session(&home, &[lock]), Some(old.to_owned()));
        assert_eq!(held_session(&home, &held(&[])), None, "a fresh agy holds no conversation yet");
        drop(conn);
        std::fs::remove_dir_all(&home).expect("clean");
    }

    #[test]
    fn a_reply_that_shows_files_keeps_its_markdown_for_the_host_to_read() {
        let mut records: Vec<Value> = include_str!("../tests/fixtures/transcript.jsonl").lines().map(|line| serde_json::from_str(line).expect("record")).collect();
        records.push(serde_json::json!({"step_index": 99, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Saved it.\n\n![shot](/tmp/shot.png)\nMEDIA:/tmp/clip.mp4"}));
        let turns = read(&records);
        let Some(Turn::Agent { text, .. }) = turns.last() else { panic!("an agent turn") };
        let (shown, found) = at_harness::reply_media::read_reply(text, |target| {
            let at_harness::reply_media::Target::Path(path) = target else { return None };
            Some(at_proto::Media { id: path.bytes().map(|byte| format!("{byte:02x}")).collect::<String>().repeat(3)[..64].to_owned(), kind: at_harness::reply_media::path_kind(path)?, file: None })
        });
        assert_eq!(shown, "Saved it.");
        assert_eq!(found.iter().map(|item| item.kind).collect::<Vec<_>>(), [at_proto::MediaKind::Photo, at_proto::MediaKind::Video]);
    }

    #[test]
    fn image_only_user_input_round_trips_with_empty_text_and_photo() {
        let dir = std::env::temp_dir().join(format!("at-agy-img-only-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("dir");
        let shot = dir.join("uploaded_media_1.jpg");
        std::fs::write(&shot, b"fake-jpeg").expect("write");
        let records = vec![serde_json::json!({
            "step_index": 0,
            "source": "USER_EXPLICIT",
            "type": "USER_INPUT",
            "status": "DONE",
            "created_at": "2026-12-19T08:18:25Z",
            "content": format!("<USER_REQUEST>\n\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe user has uploaded 1 image(s):\n- {}\n</ADDITIONAL_METADATA>", shot.display()),
            "media": [{"mime_type": "image/jpeg", "uri": shot.to_string_lossy()}],
        })];
        let (turns, sources) = read_with_media(&records);
        assert_eq!(turns.len(), 1);
        let Turn::You { text, media, .. } = &turns[0] else { panic!("expected You turn") };
        assert_eq!(text, "");
        assert_eq!(media.len(), 1);
        assert_eq!(media[0].kind, MediaKind::Photo);
        assert!(!media[0].id.is_empty());
        assert_eq!(sources, vec![media::MediaSource::File { id: media[0].id.clone(), path: shot }]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn truncated_planner_and_user_records_hydrate_from_transcript_full() {
        let dir = std::env::temp_dir().join(format!("at-agy-hydrate-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("dir");
        let compact_path = dir.join("transcript.jsonl");
        let full_path = dir.join("transcript_full.jsonl");

        let full_user = "First half of prompt\nMIDDLE_SENTENCE_FROM_FULL\nSecond half of prompt";
        let full_reply = "Start of reply\nMIDDLE_REPLY_FROM_FULL\nEnd of reply";
        let compact_records = [
            serde_json::json!({
                "step_index": 0,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": "2026-12-20T10:00:00Z",
                "content": "<USER_REQUEST>\nFirst half of prompt\n<truncated 100 bytes>\nSecond half of prompt\n</USER_REQUEST>",
                "truncated_fields": ["content"]
            }),
            serde_json::json!({
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "Start of reply\n<truncated 200 bytes>\nEnd of reply",
                "truncated_fields": ["content"]
            }),
        ];
        let full_records = [
            serde_json::json!({
                "step_index": 0,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": "2026-12-20T10:00:00Z",
                "content": format!("<USER_REQUEST>\n{full_user}\n</USER_REQUEST>")
            }),
            serde_json::json!({
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": full_reply
            }),
        ];
        let to_jsonl = |items: &[Value]| items.iter().map(|v| v.to_string()).collect::<Vec<_>>().join("\n") + "\n";
        std::fs::write(&compact_path, to_jsonl(&compact_records)).expect("write compact");
        std::fs::write(&full_path, format!("{}{}", to_jsonl(&full_records), "{\"step_index\":2,\"type\":\"PLANNER_RESPONSE\",\"content\":\"unterminated")).expect("write full");

        let hydrated = load_records(&compact_path).expect("load hydrated");
        let turns = read(&hydrated);
        assert!(matches!(&turns[0], Turn::You { text, .. } if text == full_user));
        assert!(matches!(&turns[1], Turn::Agent { text, complete: true, .. } if text == full_reply));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn missing_transcript_full_falls_back_to_compact_transcript() {
        let dir = std::env::temp_dir().join(format!("at-agy-fallback-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("dir");
        let compact_path = dir.join("transcript.jsonl");
        let compact = serde_json::json!({
            "step_index": 0,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Start\n<truncated 50 bytes>\nEnd",
            "truncated_fields": ["content"]
        });
        std::fs::write(&compact_path, format!("{compact}\n")).expect("write compact");

        let loaded = load_records(&compact_path).expect("fallback load");
        let turns = read(&loaded);
        assert!(matches!(&turns[0], Turn::Agent { text, .. } if text.contains("<truncated 50 bytes>")));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn non_rendered_truncated_fields_do_not_require_hydration() {
        let dir = std::env::temp_dir().join(format!("at-agy-skip-full-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("dir");
        let compact_path = dir.join("transcript.jsonl");
        let full_path = dir.join("transcript_full.jsonl");

        let compact_records = [
            serde_json::json!({
                "step_index": 0,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "Short reply",
                "thinking": "<truncated 500 bytes>",
                "truncated_fields": ["thinking"]
            }),
            serde_json::json!({
                "step_index": 1,
                "source": "SYSTEM",
                "type": "GENERIC",
                "content": "<truncated 1000 bytes>",
                "truncated_fields": ["content"]
            }),
        ];
        assert!(truncated_steps(&compact_records).is_empty());

        let to_jsonl = |items: &[Value]| items.iter().map(|v| v.to_string()).collect::<Vec<_>>().join("\n") + "\n";
        std::fs::write(&compact_path, to_jsonl(&compact_records)).expect("write compact");
        // If transcript_full.jsonl were read and used, step 0 would change to "WRONG_REPLY".
        std::fs::write(&full_path, "{\"step_index\":0,\"type\":\"PLANNER_RESPONSE\",\"content\":\"WRONG_REPLY\"}\n").expect("write full");

        let loaded = load_records(&compact_path).expect("load");
        let turns = read(&loaded);
        assert!(matches!(&turns[0], Turn::Agent { text, .. } if text == "Short reply"));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
