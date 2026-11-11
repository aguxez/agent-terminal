//! Pane → session mapping and transcript loading, against a scratch store.

use std::path::{Path, PathBuf};

use at_hermes::{turns_from_messages, PaneView, Store};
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
                    _compressed_summary INTEGER NOT NULL DEFAULT 0, display_kind TEXT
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
    assert!(store.turns_for(&view(&banner(), Some("hermes-999999"), "/nowhere")).is_empty());
}

#[test]
fn the_last_two_hundred_rows_load_oldest_first() {
    let scratch = Scratch::new("window");
    scratch.add_session(SESSION, "/tmp", 1_794_423_000.0);
    for index in 1..=250 {
        scratch.add_message(SESSION, "user", &format!("m{index}"), 1_794_423_000.0 + f64::from(index));
    }
    let store = Store::open(scratch.path());
    let turns = store.turns_for(&view(&banner(), None, "/tmp"));
    assert_eq!(turns.len(), 200);
    assert_eq!(turns.first(), Some(&Turn::You { text: "m51".to_owned(), at: Some(1_794_423_051), answered: false }));
    assert_eq!(turns.last(), Some(&Turn::You { text: "m250".to_owned(), at: Some(1_794_423_250), answered: false }));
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
    let turns = store.turns_for(&view(&banner(), None, "/tmp"));
    assert_eq!(
        turns,
        turns_from_messages(&store.messages_for(SESSION))
    );
    assert_eq!(turns.len(), 2);
    assert_eq!(turns[0], Turn::You { text: "kept".to_owned(), at: Some(3), answered: true });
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
