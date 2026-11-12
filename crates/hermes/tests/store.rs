//! Pane → session mapping and transcript loading, against a scratch store.

use std::path::{Path, PathBuf};

use at_harness::PaneView;
use at_hermes::{turns_from_messages, Store};
use at_proto::Turn;
use rusqlite::Connection;

const LABEL: &str = "cfe62b46";
const SESSION: &str = "local-cfe62b46ed78c46bb32b3ccfc7a8e8beb3138c2a780099b1b8949316319e3cdd";

struct Scratch {
    path: PathBuf,
}

impl Scratch {
    fn new(name: &str) -> Self {
        let path = std::env::temp_dir().join(format!("at-hermes-{name}-{}.db", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let scratch = Scratch { path };
        scratch.create_schema();
        scratch
    }

    fn connect(&self) -> Connection {
        Connection::open(&self.path).expect("scratch store")
    }

    fn create_schema(&self) {
        self.connect()
            .execute_batch(
                "CREATE TABLE sessions (
                    id TEXT PRIMARY KEY, source TEXT NOT NULL, started_at REAL NOT NULL,
                    cwd TEXT, title TEXT, message_count INTEGER DEFAULT 0
                 );
                 CREATE TABLE messages (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL,
                    role TEXT NOT NULL, content TEXT, tool_calls TEXT, timestamp REAL NOT NULL,
                    finish_reason TEXT, active INTEGER NOT NULL DEFAULT 1,
                    _compressed_summary INTEGER NOT NULL DEFAULT 0, display_kind TEXT,
                    compacted INTEGER NOT NULL DEFAULT 0, display_order INTEGER,
                    display_metadata TEXT
                 );",
            )
            .expect("schema");
    }

    fn add_session(&self, id: &str, cwd: &str, started_at: f64) {
        self.connect()
            .execute(
                "INSERT INTO sessions (id, source, started_at, cwd) VALUES (?1, 'local', ?2, ?3)",
                rusqlite::params![id, started_at, cwd],
            )
            .expect("session row");
    }

    fn add_message(&self, session: &str, role: &str, content: &str, ts: f64) {
        self.connect()
            .execute(
                "INSERT INTO messages (session_id, role, content, timestamp) VALUES (?1, ?2, ?3, ?4)",
                rusqlite::params![session, role, content, ts],
            )
            .expect("message row");
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

fn view<'a>(screen: &'a str, agent: Option<&'a str>, cwd: &'a str) -> PaneView<'a> {
    PaneView {
        session: None,
        pane_id: "w1:p1",
        cwd,
        agent_name: agent,
        title: "hermes",
        screen,
    }
}

fn banner() -> String {
    format!("  Session: {LABEL}   ~/.hermes/cache/scratch\n\n─ ─ ─\n❯\n")
}

#[test]
fn the_banner_label_finds_the_session() {
    let scratch = Scratch::new("banner");
    scratch.add_session(SESSION, "/tmp", 1_794_423_000.0);
    let store = Store::open(scratch.path());
    assert_eq!(store.session_id(&view(&banner(), None, "/tmp")), Some(SESSION.to_owned()));
}

#[test]
fn a_full_session_id_matches_as_printed() {
    let scratch = Scratch::new("full");
    scratch.add_session("20261111_184234_8f3fc1", "/tmp", 1_794_423_000.0);
    let store = Store::open(scratch.path());
    let screen = "  Session: 20261111_184234_8f3fc1\n❯\n";
    assert_eq!(
        store.session_id(&view(screen, None, "/tmp")),
        Some("20261111_184234_8f3fc1".to_owned())
    );
}

#[test]
fn an_unknown_pane_loads_no_turns() {
    let scratch = Scratch::new("unknown");
    scratch.add_session(SESSION, "/tmp", 1_794_423_000.0);
    let store = Store::open(scratch.path());
    assert_eq!(store.turns_for(&view("no banner here\n❯\n", Some("hermes-999999"), "/nowhere")), None);
}

/// `/clear` prints a new banner whose session has no rows yet; that is an
/// empty chat, not an unreadable one.
#[test]
fn a_cleared_session_reads_as_empty() {
    let scratch = Scratch::new("cleared");
    scratch.add_session(SESSION, "/tmp", 1_794_423_000.0);
    scratch.add_message(SESSION, "user", "before the clear", 1_794_423_001.0);
    let fresh = "local-98526faa2c0f39dbf7f27a67cd9df6d0b7f64e3a24d7753fc18790aba27ed175";
    scratch.add_session(fresh, "/tmp", 1_794_423_100.0);
    let store = Store::open(scratch.path());
    assert_eq!(store.turns_for(&view("  Session: 98526faa\n❯\n", None, "/tmp")), Some(Vec::new()));
}

#[test]
fn the_last_two_hundred_rows_load_oldest_first() {
    let scratch = Scratch::new("window");
    scratch.add_session(SESSION, "/tmp", 1_794_423_000.0);
    for index in 1..=250 {
        scratch.add_message(SESSION, "user", &format!("m{index}"), 1_794_423_000.0 + f64::from(index));
    }
    let store = Store::open(scratch.path());
    let turns = store.turns_for(&view(&banner(), None, "/tmp")).expect("readable");
    assert_eq!(turns.len(), 200);
    assert_eq!(turns.first(), Some(&Turn::You { text: "m51".to_owned(), at: Some(1_794_423_051), answered: false, queued: false, media: Vec::new() }));
    assert_eq!(turns.last(), Some(&Turn::You { text: "m250".to_owned(), at: Some(1_794_423_250), answered: false, queued: false, media: Vec::new() }));
}

#[test]
fn tool_output_and_rewound_rows_stay_out() {
    let scratch = Scratch::new("rows");
    scratch.add_session(SESSION, "/tmp", 1_794_423_000.0);
    scratch.add_message(SESSION, "tool", "output", 1.0);
    scratch.add_message(SESSION, "system", "prompt", 2.0);
    scratch.add_message(SESSION, "user", "kept", 3.0);
    scratch
        .connect()
        .execute("UPDATE messages SET active = 0 WHERE role = 'system'", [])
        .expect("rewind");
    scratch.add_message(SESSION, "assistant", "answer", 4.0);
    scratch
        .connect()
        .execute("UPDATE messages SET finish_reason = 'stop' WHERE role = 'assistant'", [])
        .expect("finish reason");
    let store = Store::open(scratch.path());
    let turns = store.turns_for(&view(&banner(), None, "/tmp")).expect("readable");
    assert_eq!(
        turns,
        turns_from_messages(&store.messages_for(SESSION))
    );
    assert_eq!(turns.len(), 2);
    assert_eq!(turns[0], Turn::You { text: "kept".to_owned(), at: Some(3), answered: true, queued: false, media: Vec::new() });
    assert_eq!(turns[1], Turn::Agent { text: "answer".to_owned(), complete: true });
}

#[test]
fn the_agent_pid_fallback_uses_the_process_cwd() {
    let scratch = Scratch::new("pid");
    let cwd = std::env::current_dir().expect("cwd");
    let cwd = cwd.to_str().expect("utf-8 cwd");
    let started = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .expect("clock")
        .as_secs_f64();
    scratch.add_session(SESSION, cwd, started - 60.0);
    let agent = format!("hermes-{}", std::process::id());
    let store = Store::open(scratch.path());
    assert_eq!(
        store.session_id(&view("no banner here\n❯\n", Some(&agent), cwd)),
        Some(SESSION.to_owned())
    );
}

/// id, role, content, timestamp, active, compacted, summary, display_order, display_kind, display_metadata
type StoredRow<'a> = (i64, &'a str, &'a str, f64, i64, i64, i64, Option<i64>, Option<&'a str>, Option<&'a str>);

/// The shape an in-place compaction leaves: the old rows archived (inactive,
/// compacted), the first message re-inserted live under its old display slot,
/// then the summary row, then new turns.
#[test]
fn compacted_history_stays_readable_with_a_marker() {
    let scratch = Scratch::new("compacted");
    scratch.add_session("local-c", "/tmp/c", 1.0);
    let sql = "INSERT INTO messages (id, session_id, role, content, timestamp, active, compacted,
                                     _compressed_summary, display_order, display_kind, display_metadata)
               VALUES (?1, 'local-c', ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)";
    let conn = scratch.connect();
    let rows: [StoredRow; 7] = [
        (1, "user", "first ask", 10.0, 0, 1, 0, Some(1), None, None),
        (2, "assistant", "first answer", 11.0, 0, 1, 0, Some(2), None, None),
        (3, "user", "[IMPORTANT: Background process p1 completed]\nCommand: ls", 12.0, 0, 1, 0, Some(3),
         Some("process_complete"), Some(r#"{"display_text": "Background Process Finished: ls"}"#)),
        (4, "user", "first ask", 13.0, 1, 0, 0, Some(1), None, None),
        (5, "assistant", "[CONTEXT COMPACTION] summary", 14.0, 1, 0, 1, Some(5), None, None),
        (6, "user", "[OUT-OF-BAND USER MESSAGE — direct]\nkeep going\n[/OUT-OF-BAND USER MESSAGE]", 15.0, 1, 0, 0,
         Some(6), Some("steer"), None),
        (7, "assistant", "internal", 16.0, 1, 0, 0, Some(7), None, Some(r#"{"model_only": true}"#)),
    ];
    for (id, role, content, ts, active, compacted, summary, order, kind, meta) in rows {
        conn.execute(sql, rusqlite::params![id, role, content, ts, active, compacted, summary, order, kind, meta])
            .expect("row");
    }
    let store = Store::open(scratch.path());
    let turns = store.turns_for(&view("Session: c", None, "/tmp/c")).expect("readable");
    assert_eq!(
        turns,
        vec![
            Turn::You { text: "first ask".to_owned(), at: Some(13), answered: true, queued: false, media: Vec::new() },
            Turn::Agent { text: "first answer".to_owned(), complete: true },
            Turn::Note { text: "Background Process Finished: ls".to_owned() },
            Turn::Compacted { at: Some(14) },
            Turn::You { text: "keep going".to_owned(), at: Some(15), answered: false, queued: false, media: Vec::new() },
        ]
    );
}

