//! A Codex thread's rollout as zen turns. Codex lists its threads in
//! `~/.codex/state_5.sqlite` (`threads`: cwd, name, source, rollout path) and
//! appends each finished item to the rollout as an `event_msg` /
//! `item_completed` record: `UserMessage`, `AgentMessage`, `CommandExecution`,
//! `FileChange`, `McpToolCall`, `Extension` (web search), `ImageView`,
//! `ContextCompaction`. A reply is written once it is complete.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use at_harness::process;
use at_harness::transcript;
use at_harness::{media, tool, PaneView};
use at_proto::{Media, MediaKind, Turn};
use rusqlite::{Connection, OpenFlags};
use serde_json::Value;

const BUSY_MS: u64 = 200;

/// Codex's thread index.
pub(crate) fn threads_db() -> Option<PathBuf> {
    Some(PathBuf::from(std::env::var_os("HOME")?).join(".codex").join("state_5.sqlite"))
}

pub(crate) fn records_for(view: &PaneView) -> Option<Arc<Vec<Value>>> {
    let db = threads_db()?;
    let thread = match process_rollout(&db, view) {
        Some(path) => Thread::Rollout(path),
        None => thread_for(&db, view)?,
    };
    match thread {
        Thread::Rollout(path) => transcript::records(&path),
        Thread::Unnamed => Some(Arc::new(Vec::new())),
    }
}

#[derive(Debug, PartialEq, Eq)]
enum Thread {
    Rollout(PathBuf),
    /// Codex titles its terminal with the bare folder until a thread is named,
    /// which it does after the first message: nothing has been said yet.
    Unnamed,
}

/// A thread's rollout by its id: how a parent finds its children's logs.
pub(crate) fn rollout_of(db: &Path, thread: &str) -> Option<PathBuf> {
    let conn = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_ONLY).ok()?;
    conn.busy_timeout(Duration::from_millis(BUSY_MS)).ok()?;
    conn.query_row("SELECT rollout_path FROM threads WHERE id = ?1", [thread], |row| row.get::<_, String>(0)).ok().map(PathBuf::from)
}

/// The rollout the pane's own `codex` process holds open. A terminal's title is
/// the host's own on herdr-core, so it names no thread there; the process still
/// holds its thread's rollout, which Codex opens when the thread's first
/// message is written (a fresh Codex holds none).
fn process_rollout(db: &Path, view: &PaneView) -> Option<PathBuf> {
    let process = process::find(view.herdr_session, view.pane_id, "codex", |processes| {
        processes.iter().position(|process| process.program() == Some("codex"))
    })?;
    held_thread(db, &process::open_files(process.pid))
}

/// The newest interactive thread among the files a process holds. Subagent
/// threads of the same process hold rollouts too; only `source = 'cli'` is the
/// pane's own conversation. A process started under a linked `CODEX_HOME` holds
/// the rollout by a path that differs from the one the index stores, so a path
/// the index does not know is looked up by the thread id in its name and
/// accepted only when both paths are the same file.
fn held_thread(db: &Path, held: &[PathBuf]) -> Option<PathBuf> {
    let conn = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_ONLY).ok()?;
    conn.busy_timeout(Duration::from_millis(BUSY_MS)).ok()?;
    let mut statement = conn
        .prepare("SELECT updated_at_ms FROM threads WHERE rollout_path = ?1 AND source = 'cli' AND archived = 0")
        .ok()?;
    held.iter()
        .filter_map(|path| {
            let name = path.file_name()?.to_str()?;
            if !(name.starts_with("rollout-") && name.ends_with(".jsonl")) {
                return None;
            }
            let updated = match statement.query_row([path.to_string_lossy()], |row| row.get::<_, i64>(0)) {
                Ok(updated) => updated,
                Err(rusqlite::Error::QueryReturnedNoRows) => linked_thread(&conn, thread_id(name)?, path)?,
                Err(_) => return None,
            };
            Some((updated, path))
        })
        .max_by_key(|(updated, _)| *updated)
        .map(|(_, path)| path.clone())
}

/// The thread id in `rollout-<date>-<id>.jsonl`: the last 36 characters of the
/// stem, which must read as a UUID.
fn thread_id(name: &str) -> Option<&str> {
    let stem = name.strip_prefix("rollout-")?.strip_suffix(".jsonl")?;
    let id = stem.get(stem.len().checked_sub(36)?..)?;
    let shape = [8, 13, 18, 23];
    let uuid = id.char_indices().all(|(at, c)| if shape.contains(&at) { c == '-' } else { c.is_ascii_hexdigit() });
    uuid.then_some(id)
}

/// When the index holds thread `id` as an interactive, unarchived thread whose
/// rollout is the very file at `held` (a different path to it), its update time.
fn linked_thread(conn: &Connection, id: &str, held: &Path) -> Option<i64> {
    let (stored, updated): (String, i64) = conn
        .query_row(
            "SELECT rollout_path, updated_at_ms FROM threads WHERE id = ?1 AND source = 'cli' AND archived = 0",
            [id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .ok()?;
    (std::fs::canonicalize(stored).ok()? == std::fs::canonicalize(held).ok()?).then_some(updated)
}

/// The pane's thread. Codex titles its terminal `<thread name> | <folder>` and
/// draws a spinner in front of it while a turn runs, so the name is read
/// without that mark. A title that names no thread in the pane's folder is one
/// Codex has not written yet: it gets no log at all, never the folder's newest
/// one, which belongs to another pane of the same workspace.
fn thread_for(db: &Path, view: &PaneView) -> Option<Thread> {
    if view.cwd.is_empty() {
        return None;
    }
    let title = at_harness::text::strip_status_glyph(view.title);
    let Some((name, _)) = title.rsplit_once(" | ") else {
        return Some(Thread::Unnamed);
    };
    let name = name.trim();
    let conn = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_ONLY).ok()?;
    conn.busy_timeout(Duration::from_millis(BUSY_MS)).ok()?;
    let mut statement = conn
        .prepare(
            "SELECT name, rollout_path FROM threads
              WHERE cwd = ?1 AND source = 'cli' AND archived = 0
              ORDER BY updated_at_ms DESC",
        )
        .ok()?;
    let rows = statement.query_map([&view.cwd], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))).ok()?;
    let candidates: Vec<(String, String)> = rows.flatten().collect();
    // One thread may claim the title. Two that carry the same name, or two the
    // name could have been shortened from, belong to no pane in particular:
    // guessing one is how a pane showed another pane's chat.
    let exact: Vec<&(String, String)> = candidates.iter().filter(|(thread, _)| thread == name).collect();
    let claimed = match exact.as_slice() {
        [one] => Some(*one),
        [] => {
            let shortened: Vec<&(String, String)> =
                candidates.iter().filter(|(thread, _)| thread.starts_with(name) || name.starts_with(thread.as_str())).collect();
            match shortened.as_slice() {
                [one] => Some(*one),
                _ => None,
            }
        }
        _ => None,
    };
    match claimed {
        Some((_, path)) => Some(Thread::Rollout(PathBuf::from(path))),
        None => Some(Thread::Unnamed),
    }
}

pub fn turns_from_records(records: &[Value]) -> Vec<Turn> {
    turns_and_media(records).0
}

pub fn turns_and_media(records: &[Value]) -> (Vec<Turn>, Vec<media::MediaSource>) {
    let mut turns = Vec::new();
    let mut sources = Vec::new();
    for record in records {
        let Some(payload) = record.get("payload") else { continue };
        if record.get("type").and_then(Value::as_str) != Some("event_msg")
            || payload.get("type").and_then(Value::as_str) != Some("item_completed")
        {
            continue;
        }
        let Some(item) = payload.get("item") else { continue };
        let at = record.get("timestamp").and_then(Value::as_str).and_then(transcript::unix_seconds);
        if let Some((turn, found)) = item_turn(item, at) {
            turns.push(turn);
            sources.extend(found);
        }
    }
    at_harness::transcript::mark_answered(&mut turns);
    (transcript::window(turns), sources)
}

fn item_turn(item: &Value, at: Option<i64>) -> Option<(Turn, Vec<media::MediaSource>)> {
    let field = |name: &str| item.get(name).and_then(Value::as_str);
    let tool_line = |verb: &str, title: String| Some((Turn::Tool { verb: verb.to_owned(), title }, Vec::new()));
    match field("type")? {
        "UserMessage" => {
            let (text, hinted, mut sources) = media::caption_with_sources(&texts(item).unwrap_or_default());
            let (photos, photo_sources) = local_images(item);
            sources.extend(photo_sources);
            if text.is_empty() && photos.is_empty() && hinted.is_empty() {
                return None;
            }
            Some((Turn::You { text, at, answered: false, queued: false, media: photos.into_iter().chain(hinted).collect() }, sources))
        }
        "AgentMessage" => Some((Turn::Agent { text: texts(item)?, complete: true, media: Vec::new() }, Vec::new())),
        "CommandExecution" => tool_line("ran", command(item.get("command")?)),
        "FileChange" => {
            let paths: Vec<&str> = item.get("changes")?.as_object()?.keys().map(String::as_str).collect();
            tool_line("edited", tool::elide(&short_paths(&paths)))
        }
        "McpToolCall" => {
            let name = field("tool")?;
            Some((Turn::Tool { verb: tool::verb(name), title: tool::title(item.get("arguments").unwrap_or(&Value::Null)) }, Vec::new()))
        }
        "Extension" => Some((extension(item), Vec::new())),
        "ImageView" => tool_line("read", tool::elide(field("path")?.trim_start_matches("file://"))),
        "ContextCompaction" => Some((Turn::Compacted { at }, Vec::new())),
        _ => None,
    }
}

/// Codex's built-in tools: `web.search` (a query, or a page it opened), `clock.sleep`, and others by their kind.
fn extension(item: &Value) -> Turn {
    let kind = item.get("kind").and_then(Value::as_str).unwrap_or("tool");
    let text = |value: Option<&Value>| value.and_then(Value::as_str).map(str::trim).filter(|text| !text.is_empty()).map(str::to_owned);
    let action = item.get("action");
    let (verb, title) = match kind {
        "web.search" => {
            let url = text(action.and_then(|action| action.get("url")));
            let verb = if url.is_some() && text(item.get("query")).is_none() { "opened" } else { "searched" };
            (verb.to_owned(), text(item.get("query")).or(url).unwrap_or_else(|| "the web".to_owned()))
        }
        "clock.sleep" => {
            let seconds = item.get("durationMs").and_then(Value::as_u64).map_or(0, |ms| ms / 1_000);
            ("waited".to_owned(), format!("{seconds}s"))
        }
        _ => (kind.to_owned(), tool::title(action.unwrap_or(&Value::Null))),
    };
    Turn::Tool { verb, title: tool::elide(&title) }
}

/// Images Codex attached from a pasted path, named by the upload's id or the
/// file's SHA-256 when it still sits on disk.
fn local_images(item: &Value) -> (Vec<Media>, Vec<media::MediaSource>) {
    let Some(parts) = item.get("content").and_then(Value::as_array) else { return (Vec::new(), Vec::new()) };
    let mut photos = Vec::new();
    let mut sources = Vec::new();
    for part in parts.iter().filter(|part| part.get("type").and_then(Value::as_str) == Some("local_image")) {
        let Some(path) = part.get("path").and_then(Value::as_str) else { continue };
        let Some(id) = media::media_id(path).or_else(|| media::file_id(Path::new(path))) else { continue };
        sources.push(media::MediaSource::File { id: id.clone(), path: PathBuf::from(path) });
        photos.push(Media { id, kind: MediaKind::Photo, file: None });
    }
    (photos, sources)
}

/// The `text` of every content part, joined; None when there is none.
fn texts(item: &Value) -> Option<String> {
    let text = item
        .get("content")?
        .as_array()?
        .iter()
        .filter_map(|part| part.get("text").and_then(Value::as_str))
        .collect::<Vec<_>>()
        .join("\n")
        .trim()
        .to_owned();
    (!text.is_empty()).then_some(text)
}

/// The script of `bash -lc <script>`, else the argv joined.
fn command(argv: &Value) -> String {
    let parts: Vec<&str> = argv.as_array().map(|parts| parts.iter().filter_map(Value::as_str).collect()).unwrap_or_default();
    let line = match parts.as_slice() {
        [shell, flag, script] if shell.ends_with("sh") && flag.starts_with('-') && flag.ends_with('c') => (*script).to_owned(),
        _ => parts.join(" "),
    };
    tool::title(&Value::String(line))
}

fn short_paths(paths: &[&str]) -> String {
    let names: Vec<&str> = paths.iter().map(|path| path.rsplit('/').next().unwrap_or(path)).collect();
    names.join(", ")
}


#[cfg(test)]
mod tests {
    use super::*;
    use at_harness::transcript::TAIL_BYTES;

    fn records() -> Vec<Value> {
        let path = format!("{}/tests/fixtures/rollout.jsonl", env!("CARGO_MANIFEST_DIR"));
        transcript::tail(Path::new(&path), TAIL_BYTES).expect("fixture")
    }

    #[test]
    fn a_process_holding_its_rollout_names_the_thread_whatever_the_title() {
        let dir = std::env::temp_dir().join(format!("at-codex-held-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("temp dir");
        let db = dir.join("state.sqlite");
        let _ = std::fs::remove_file(&db);
        let conn = Connection::open(&db).expect("db");
        conn.execute_batch(
            "CREATE TABLE threads (rollout_path TEXT, cwd TEXT, source TEXT, archived INTEGER, name TEXT, updated_at_ms INTEGER);
             INSERT INTO threads VALUES ('/r/rollout-mine.jsonl', '/p', 'cli', 0, 'Mine', 5);
             INSERT INTO threads VALUES ('/r/rollout-child.jsonl', '/p', 'subagent', 0, 'Child', 9);
             INSERT INTO threads VALUES ('/r/rollout-old.jsonl', '/p', 'cli', 0, 'Old', 1);
             INSERT INTO threads VALUES ('/r/rollout-other.jsonl', '/p', 'cli', 0, 'Other pane', 7);",
        )
        .expect("rows");
        let held = |names: &[&str]| names.iter().map(PathBuf::from).collect::<Vec<_>>();
        assert_eq!(
            held_thread(&db, &held(&["/r/rollout-old.jsonl", "/r/rollout-child.jsonl", "/r/rollout-mine.jsonl", "/h/state_5.sqlite"])),
            Some(PathBuf::from("/r/rollout-mine.jsonl")),
            "a child's rollout is not the pane's thread, and the newest interactive one wins"
        );
        assert_eq!(held_thread(&db, &held(&["/h/state_5.sqlite", "/r/rollout-unknown.jsonl"])), None, "a fresh codex holds no thread yet");
        assert_eq!(held_thread(&db, &[]), None);
        drop(conn);
        std::fs::remove_dir_all(&dir).expect("clean");
    }

    #[test]
    fn a_rollout_held_through_a_linked_codex_home_is_the_threads_own() {
        const MINE: &str = "019a0000-0000-7000-8000-00000000000a";
        const OTHER: &str = "019a0000-0000-7000-8000-00000000000b";
        let dir = std::env::temp_dir().join(format!("at-codex-linked-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let real = dir.join("real/sessions");
        std::fs::create_dir_all(&real).expect("real sessions");
        std::os::unix::fs::symlink(dir.join("real"), dir.join("home")).expect("link");
        let file = |name: String| {
            let path = real.join(name);
            std::fs::write(&path, "").expect("rollout");
            path
        };
        let mine = file(format!("rollout-2026-11-28T10-00-00-{MINE}.jsonl"));
        let other = file(format!("rollout-2026-11-28T10-00-00-{OTHER}.jsonl"));
        // Same thread id, a different file: the index names it by another path.
        let decoy = dir.join(format!("rollout-2026-11-28T10-00-00-{OTHER}.jsonl"));
        std::fs::write(&decoy, "").expect("decoy");
        let db = dir.join("state.sqlite");
        let conn = Connection::open(&db).expect("db");
        conn.execute_batch(
            "CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, source TEXT, archived INTEGER, updated_at_ms INTEGER);",
        )
        .expect("schema");
        let linked = dir.join("home/sessions").join(mine.file_name().expect("name"));
        conn.execute("INSERT INTO threads VALUES (?1, ?2, 'cli', 0, 5)", [MINE, &linked.to_string_lossy()]).expect("mine");
        conn.execute("INSERT INTO threads VALUES (?1, ?2, 'cli', 0, 9)", [OTHER, &decoy.to_string_lossy()]).expect("other");
        assert_eq!(held_thread(&db, std::slice::from_ref(&mine)), Some(mine.clone()), "the indexed link names the held file");
        assert_eq!(held_thread(&db, std::slice::from_ref(&other)), None, "the index names a different file for that id");
        assert_eq!(held_thread(&db, &[other, mine.clone()]), Some(mine.clone()), "a competitor cannot displace it");
        conn.execute("UPDATE threads SET source = 'subagent' WHERE id = ?1", [MINE]).expect("update");
        assert_eq!(held_thread(&db, std::slice::from_ref(&mine)), None, "the cli filter holds on the linked path");
        conn.execute("UPDATE threads SET source = 'cli', archived = 1 WHERE id = ?1", [MINE]).expect("update");
        assert_eq!(held_thread(&db, &[mine]), None, "the archived filter holds on the linked path");
        drop(conn);
        std::fs::remove_dir_all(&dir).expect("clean");
    }

    #[test]
    fn two_threads_with_one_name_are_claimed_by_neither_pane() {
        let dir = std::env::temp_dir().join(format!("at-codex-ambiguous-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("temp dir");
        let db = dir.join("state.sqlite");
        let conn = Connection::open(&db).expect("db");
        conn.execute_batch(
            "CREATE TABLE threads (rollout_path TEXT, cwd TEXT, source TEXT, archived INTEGER, name TEXT, updated_at_ms INTEGER);
             INSERT INTO threads VALUES ('/r/one.jsonl', '/p', 'cli', 0, 'Fix the build', 1);
             INSERT INTO threads VALUES ('/r/two.jsonl', '/p', 'cli', 0, 'Fix the build', 2);",
        )
        .expect("rows");
        let view = |title| PaneView { herdr_session: "at-test", pane_id: "w1:p1", cwd: "/p", agent_name: None, session: None, title, screen: "" };
        assert_eq!(
            thread_for(&db, &view("Fix the build | p")),
            Some(Thread::Unnamed),
            "two threads carry the name, so neither is certainly this pane's"
        );
        assert_eq!(thread_for(&db, &view("Some other work | p")), Some(Thread::Unnamed));
        std::fs::remove_dir_all(&dir).expect("cleanup");
    }

    #[test]
    fn a_reply_that_shows_files_keeps_its_markdown_for_the_host_to_read() {
        let mut records = records();
        records.push(serde_json::json!({"type": "event_msg", "payload": {"type": "item_completed", "item": {"type": "AgentMessage", "content": [{"type": "OutputText", "text": "Saved it.\n\n![shot](/tmp/shot.png)\nMEDIA:/tmp/clip.mp4"}]}}}));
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
    fn a_live_rollout_reads_as_turns() {
        let you = |text: &str, at: i64, answered: bool| Turn::You { text: text.into(), at: Some(at), answered, queued: false, media: vec![] };
        let agent = |text: &str| Turn::Agent { text: text.into(), complete: true, media: Vec::new() };
        let tool = |verb: &str, title: &str| Turn::Tool { verb: verb.into(), title: title.into() };
        assert_eq!(
            turns_from_records(&records()),
            vec![
                you("Run the shell command: sleep 30 && echo done. Then reply with just ok.", 1_794_500_904, true),
                agent("I’ll run the command now."),
                tool("ran", "sleep 30 && echo done"),
                agent("ok"),
                you("Write a 1500-word essay on glaciers. Plain prose, no tools.", 1_794_501_214, true),
                you("after that, one line on fjords", 1_794_501_219, true),
                tool("edited", "README.md, app.ts"),
                tool("searched", "codex rollout format"),
                tool("read", "/home/u/shot.png"),
                Turn::Compacted { at: Some(1_794_501_400) },
                agent("Done."),
            ]
        );
    }

    #[test]
    fn pasted_images_are_named_by_their_upload_id() {
        let id = "ca96adb50da6a5f6cbfe03c9c5eb8ad8f1a6c88f526b8a4b9d9d7d3b9ef90157";
        let item = serde_json::json!({"type": "UserMessage", "content": [
            {"type": "local_image", "path": format!("/home/u/.local/state/redil/uploads/{id}.jpg")},
            {"type": "local_image", "path": "/home/u/Pictures/shot.png"},
            {"type": "text", "text": "[Image #1] [Image #2]  what two colours are these images? one line"}
        ]});
        let (turn, sources) = item_turn(&item, Some(1)).expect("user turn");
        assert_eq!(
            turn,
            Turn::You {
                text: "what two colours are these images? one line".into(),
                at: Some(1),
                answered: false,
                queued: false,
                media: vec![Media { id: id.into(), kind: MediaKind::Photo, file: None }],
            }
        );
        assert_eq!(
            sources,
            vec![media::MediaSource::File {
                id: id.into(),
                path: PathBuf::from(format!("/home/u/.local/state/redil/uploads/{id}.jpg")),
            }]
        );
    }

    #[test]
    fn a_file_hint_in_a_message_is_a_file_named_by_its_upload() {
        let id = "ca96adb50da6a5f6cbfe03c9c5eb8ad8f1a6c88f526b8a4b9d9d7d3b9ef90157";
        let item = serde_json::json!({"type": "UserMessage", "content": [
            {"type": "text", "text": format!("[File \"crash.log\" (48213 bytes) attached at: /home/u/.local/state/redil/uploads/{id}.log]")}
        ]});
        let file = Media { id: id.into(), kind: MediaKind::File, file: Some(at_proto::FileInfo { name: "crash.log".into(), bytes: 48_213 }) };
        assert_eq!(
            item_turn(&item, Some(1)).map(|(turn, _)| turn),
            Some(Turn::You { text: String::new(), at: Some(1), answered: false, queued: false, media: vec![file] })
        );
    }

    #[test]
    fn built_in_tools_always_get_a_title() {
        let item = |value: Value| extension(&value);
        assert_eq!(item(serde_json::json!({"kind": "clock.sleep", "durationMs": 40_000})), Turn::Tool { verb: "waited".into(), title: "40s".into() });
        assert_eq!(
            item(serde_json::json!({"kind": "web.search", "query": "", "action": {"type": "openPage", "url": "https://x.dev/a"}})),
            Turn::Tool { verb: "opened".into(), title: "https://x.dev/a".into() }
        );
        assert_eq!(item(serde_json::json!({"kind": "web.search", "query": "", "action": {"type": "other"}})), Turn::Tool { verb: "searched".into(), title: "the web".into() });
    }

    #[test]
    fn the_pane_finds_its_thread_by_folder_and_name() {
        let dir = std::env::temp_dir().join(format!("at-codex-threads-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("temp dir");
        let db = dir.join("state.sqlite");
        let conn = Connection::open(&db).expect("db");
        conn.execute_batch(
            "CREATE TABLE threads (rollout_path TEXT, cwd TEXT, source TEXT, archived INTEGER, name TEXT, updated_at_ms INTEGER);
             INSERT INTO threads VALUES ('/r/old.jsonl', '/p', 'cli', 0, 'Fix the build', 1);
             INSERT INTO threads VALUES ('/r/new.jsonl', '/p', 'cli', 0, 'Other work', 2);
             INSERT INTO threads VALUES ('/r/guard.jsonl', '/p', '{\"subagent\":{\"other\":\"guardian\"}}', 0, 'Guardian review', 3);
             INSERT INTO threads VALUES ('/r/else.jsonl', '/q', 'cli', 0, 'Fix the build', 4);",
        )
        .expect("rows");
        let view = |title| PaneView { herdr_session: "at-test", pane_id: "w1:p1", cwd: "/p", agent_name: None, session: None, title, screen: "" };
        assert_eq!(thread_for(&db, &view("Fix the build | p")), Some(Thread::Rollout(PathBuf::from("/r/old.jsonl"))));
        assert_eq!(
            thread_for(&db, &view("⠹ Fix the build | p")),
            Some(Thread::Rollout(PathBuf::from("/r/old.jsonl"))),
            "codex spins the title while a turn runs"
        );
        assert_eq!(
            thread_for(&db, &view("Fix the bui | p")),
            Some(Thread::Rollout(PathBuf::from("/r/old.jsonl"))),
            "a name codex shortened still names its own thread"
        );
        assert_eq!(
            thread_for(&db, &view("Renamed since | p")),
            Some(Thread::Unnamed),
            "a thread this pane does not name is another pane's, never the folder's newest"
        );
        assert_eq!(thread_for(&db, &view("p")), Some(Thread::Unnamed), "a fresh codex is not the folder's last thread");
        conn.execute("ALTER TABLE threads ADD COLUMN id TEXT", []).expect("column");
        conn.execute("UPDATE threads SET id = 'child-1' WHERE rollout_path = '/r/guard.jsonl'", []).expect("id");
        assert_eq!(rollout_of(&db, "child-1"), Some(PathBuf::from("/r/guard.jsonl")));
        assert_eq!(rollout_of(&db, "nobody"), None);
        std::fs::remove_dir_all(&dir).expect("cleanup");
    }
}
