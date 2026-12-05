//! Pane → session mapping and transcript loading, against a scratch store.

// Helpers outside `#[test]` fns, which clippy.toml's test allowance does not reach.
#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::path::{Path, PathBuf};

use at_harness::PaneView;
use at_hermes::Store;
use at_proto::Turn;
use rusqlite::Connection;

const LABEL: &str = "cfe62b46";
const SESSION: &str = "local-cfe62b46ed78c46bb32b3ccfc7a8e8beb3138c2a780099b1b8949316319e3cdd";

struct Scratch {
    path: PathBuf,
}

impl Scratch {
    fn new(name: &str) -> Self {
        Self::at(std::env::temp_dir().join(format!("at-hermes-{name}-{}.db", std::process::id())))
    }

    fn at(path: PathBuf) -> Self {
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
                    cwd TEXT, title TEXT, message_count INTEGER DEFAULT 0,
                    ended_at REAL, end_reason TEXT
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

    /// `/new` in the classic CLI: the old session ends, the next opens a few
    /// milliseconds later as `cli`, with no cwd and no link back.
    fn new_session(&self, ended: &str, next: &str, at: f64) {
        let conn = self.connect();
        conn.execute(
            "UPDATE sessions SET ended_at = ?2, end_reason = 'new_session' WHERE id = ?1",
            rusqlite::params![ended, at],
        )
        .expect("end the old session");
        conn.execute(
            "INSERT INTO sessions (id, source, started_at, cwd) VALUES (?1, 'cli', ?2, NULL)",
            rusqlite::params![next, at + 0.03],
        )
        .expect("open the next session");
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
        herdr_session: "at-test",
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
fn a_pane_that_names_no_session_reads_empty_rather_than_the_folders_newest() {
    let scratch = Scratch::new("unnamed");
    scratch.add_session(SESSION, "/tmp", 1_794_423_000.0);
    scratch.add_message(SESSION, "user", "another pane's turn", 1_794_423_001.0);
    scratch.add_session("local-98526faa2c0f39dbf7f27a67cd9df6d0b7f64e3a24d7753fc18790aba27ed175", "/tmp", 1_794_423_100.0);
    let store = Store::open(scratch.path());
    let unbound = view("no banner here\n❯\n", Some("hermes-999999"), "/tmp");
    assert_eq!(store.session_id(&unbound), None);
    assert_eq!(
        store.turns_for(&unbound),
        Some(Vec::new()),
        "another pane's session in the same folder is never stood in"
    );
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
    assert_eq!(turns.len(), 2);
    assert_eq!(turns[0], Turn::You { text: "kept".to_owned(), at: Some(3), answered: true, queued: false, media: Vec::new() });
    assert_eq!(turns[1], Turn::Agent { text: "answer".to_owned(), complete: true, media: Vec::new() });
}

/// A row of a couple of megabytes (a pasted conversation, a tool result)
/// reaches the phone capped, with its head, its tail and a marker.
#[test]
fn a_huge_row_arrives_capped_with_a_marker() {
    let scratch = Scratch::new("huge");
    scratch.add_session(SESSION, "/tmp", 1_794_423_000.0);
    let huge = format!("{}{}{}", "a".repeat(64 * 1024), "MIDDLE", "z".repeat(200 * 1024));
    scratch.add_message(SESSION, "user", &huge, 1_794_423_001.0);
    let store = Store::open(scratch.path());
    let turns = store.turns_for(&view(&banner(), None, "/tmp")).expect("readable");
    let [Turn::You { text, .. }] = turns.as_slice() else { panic!("one turn: {turns:?}") };
    assert!(text.len() < 80 * 1024, "capped: {}", text.len());
    assert!(text.contains("[message truncated]"));
    assert!(text.starts_with("aaa"));
    assert!(text.ends_with("zzz"), "the tail (media hints) survives");
    assert!(!text.contains("MIDDLE"), "the middle is what went");
}

/// A truncated or corrupt store is "could not read", never an empty chat.
#[test]
fn a_corrupt_store_gives_no_turns_instead_of_an_empty_chat() {
    let scratch = Scratch::new("corrupt");
    std::fs::write(scratch.path(), b"not a sqlite store at all").expect("garbage");
    let store = Store::open(scratch.path());
    assert_eq!(store.turns_for(&view(&banner(), None, "/tmp")), None);
    assert_eq!(store.turns_for(&view(&banner(), None, "/tmp")), None, "and it stays that way");
}

fn up(herdr_session: &str, child: &std::process::Child) {
    let within = std::time::Duration::from_secs(10);
    assert!(at_harness::process::appears_in_pane(herdr_session, "w1:p1", child.id(), within), "the stand-in is up");
}

/// A stand-in for a TUI Hermes running a named profile in a herdr pane: a
/// process with the environment herdr and Hermes give the TUI's node child.
struct ProfilePane {
    dir: PathBuf,
    herdr_session: String,
    child: std::process::Child,
}

impl ProfilePane {
    fn start(name: &str, active_session: Option<&str>) -> Self {
        let dir = std::env::temp_dir().join(format!("at-hermes-pane-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let home = dir.join("profiles").join("work");
        std::fs::create_dir_all(&home).expect("profile home");
        // `/proc/<pid>/cwd` is canonical; the sessions' cwd has to match it.
        let dir = dir.canonicalize().expect("canonical dir");
        let home = dir.join("profiles").join("work");
        let active = dir.join("active.json");
        if let Some(session) = active_session {
            std::fs::write(&active, format!(r#"{{"session_id":"{session}"}}"#)).expect("active session file");
        }
        let herdr_session = format!("at-test-{name}-{}", std::process::id());
        let child = std::process::Command::new("sleep")
            .arg("30")
            // Like the TUI's node child: run elsewhere, name the pane's folder.
            .current_dir(&home)
            .env("HERMES_CWD", &dir)
            .env("HERDR_SESSION", &herdr_session)
            .env("HERDR_PANE_ID", "w1:p1")
            .env("HERMES_HOME", &home)
            .env("HERMES_TUI_ACTIVE_SESSION_FILE", &active)
            .spawn()
            .expect("stand-in hermes");
        up(&herdr_session, &child);
        ProfilePane { dir, herdr_session, child }
    }

    fn store_path(&self) -> PathBuf {
        self.dir.join("profiles").join("work").join("state.db")
    }

    fn cwd(&self) -> String {
        self.dir.to_str().expect("utf-8 dir").to_owned()
    }

    fn view<'a>(&'a self, screen: &'a str, cwd: &'a str) -> PaneView<'a> {
        PaneView { herdr_session: &self.herdr_session, ..view(screen, None, cwd) }
    }

    fn titled<'a>(&'a self, title: &'a str, cwd: &'a str) -> PaneView<'a> {
        PaneView { title, ..self.view("no banner here\n❯\n", cwd) }
    }
}

impl Drop for ProfilePane {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn now() -> f64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).expect("clock").as_secs_f64()
}

/// Several agents in one folder each show their own chat: the TUI's
/// active-session file wins over the newest session there.
#[test]
fn a_profile_pane_reads_its_own_store_and_active_session() {
    let pane = ProfilePane::start("active", Some(SESSION));
    let scratch = Scratch::at(pane.store_path());
    let cwd = pane.cwd();
    scratch.add_session(SESSION, &cwd, now() - 30.0);
    scratch.add_message(SESSION, "user", "mine", now() - 20.0);
    scratch.add_session("local-newer", &cwd, now() - 10.0);
    let view = pane.view("no banner here\n❯\n", &cwd);
    let store = Store::for_pane(&view).expect("the profile's store");
    assert_eq!(store.path(), pane.store_path());
    assert_eq!(store.session_id(&view), Some(SESSION.to_owned()));
    let turns = store.turns_for(&view).expect("readable");
    assert!(matches!(turns.as_slice(), [Turn::You { text, .. }] if text == "mine"));
}

#[test]
fn without_an_active_session_the_process_start_picks_the_session() {
    let pane = ProfilePane::start("started", None);
    let scratch = Scratch::at(pane.store_path());
    let cwd = pane.cwd();
    scratch.add_session(SESSION, &cwd, now() - 60.0);
    scratch.add_session("local-later", &cwd, now() + 600.0);
    let view = pane.view("no banner here\n❯\n", "/elsewhere");
    let store = Store::for_pane(&view).expect("the profile's store");
    assert_eq!(store.session_id(&view), Some(SESSION.to_owned()));
}

/// A pane that moved on from the session it opened (`/new`, a rollover)
/// shows the one its terminal title names.
#[test]
fn the_terminal_title_beats_the_session_the_process_opened() {
    let pane = ProfilePane::start("titled", None);
    let scratch = Scratch::at(pane.store_path());
    let cwd = pane.cwd();
    scratch.add_session(SESSION, &cwd, now() - 60.0);
    scratch.add_session("local-current", &cwd, now() + 600.0);
    scratch
        .connect()
        .execute("UPDATE sessions SET title = 'Two-way content creation app concept' WHERE id = 'local-current'", [])
        .expect("title");
    let view = pane.titled("✓ Two-way content creation ap… · claude-opus-5-5 · …space/x", &cwd);
    let store = Store::for_pane(&view).expect("the profile's store");
    assert_eq!(store.session_id(&view), Some("local-current".to_owned()));
}

/// A banner that names the session a pane opened still leads to the one it
/// moved to with `/new`.
#[test]
fn the_banner_session_is_followed_through_new() {
    let scratch = Scratch::new("banner-new");
    scratch.add_session(SESSION, "/tmp", 1_794_423_000.0);
    scratch.new_session(SESSION, "local-after-new", 1_794_424_000.0);
    scratch.add_session("local-unrelated", "/tmp", 1_794_424_030.0);
    let store = Store::open(scratch.path());
    assert_eq!(store.session_id(&view(&banner(), None, "/tmp")), Some("local-after-new".to_owned()));
}

/// A classic CLI started with `--resume`: no active-session file, a shell's
/// terminal title, and an unrelated empty session that started just before it.
struct ResumedPane {
    dir: PathBuf,
    herdr_session: String,
    child: std::process::Child,
}

impl ResumedPane {
    fn start(name: &str, resumed: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("at-hermes-cli-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("profiles").join("work")).expect("profile home");
        let dir = dir.canonicalize().expect("canonical dir");
        let herdr_session = format!("at-test-cli-{name}-{}", std::process::id());
        // `; :` keeps bash from exec-ing sleep, so the argv stays the launcher's.
        let child = std::process::Command::new("bash")
            .args(["-c", "sleep 30; :", "/x/hermes-agent", "--resume", resumed])
            .current_dir(&dir)
            .env("HERDR_SESSION", &herdr_session)
            .env("HERDR_PANE_ID", "w1:p1")
            .env("HERMES_HOME", dir.join("profiles").join("work"))
            .env_remove("HERMES_TUI_ACTIVE_SESSION_FILE")
            .spawn()
            .expect("stand-in hermes");
        up(&herdr_session, &child);
        ResumedPane { dir, herdr_session, child }
    }

    fn store_path(&self) -> PathBuf {
        self.dir.join("profiles").join("work").join("state.db")
    }

    fn cwd(&self) -> String {
        self.dir.to_str().expect("utf-8 dir").to_owned()
    }
}

impl Drop for ResumedPane {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

#[test]
fn a_resumed_classic_cli_shows_the_session_it_moved_to() {
    let pane = ResumedPane::start("resumed", SESSION);
    let scratch = Scratch::at(pane.store_path());
    let cwd = pane.cwd();
    scratch.add_session(SESSION, &cwd, now() - 3600.0);
    scratch.add_session("local-empty-tui", &cwd, now() - 60.0);
    scratch.new_session(SESSION, "local-first-new", now() - 30.0);
    scratch.new_session("local-first-new", "local-second-new", now() - 10.0);
    scratch.add_message("local-second-new", "user", "the reel plan", now() - 5.0);
    let view = PaneView {
        herdr_session: &pane.herdr_session,
        title: "aguxez@devbox: ~/workspace/nails-development",
        ..view("no banner here\n❯\n", None, &cwd)
    };
    let store = Store::for_pane(&view).expect("the profile's store");
    assert_eq!(store.path(), pane.store_path());
    assert_eq!(store.session_id(&view), Some("local-second-new".to_owned()));
    let turns = store.turns_for(&view).expect("readable");
    assert!(matches!(turns.as_slice(), [Turn::You { text, .. }] if text == "the reel plan"));
}

/// Pane ids repeat across herdr sessions; another session's pane is not ours.
#[test]
fn a_pane_in_another_herdr_session_is_not_matched() {
    let pane = ProfilePane::start("other", Some(SESSION));
    let _scratch = Scratch::at(pane.store_path());
    let cwd = pane.cwd();
    let view = view("no banner here\n❯\n", None, &cwd);
    let store = Store::for_pane(&view);
    assert!(store.is_none_or(|store| store.path() != pane.store_path()));
}

/// id, role, content, timestamp, active, compacted, summary, display_order, display_kind, display_metadata
type StoredRow<'a> = (i64, &'a str, &'a str, f64, i64, i64, i64, Option<i64>, Option<&'a str>, Option<&'a str>);

/// The shape an in-place compaction leaves: the old rows archived (inactive,
/// compacted), the first message re-inserted live under its old display slot,
/// then the summary row, then new turns.
#[test]
fn compacted_history_stays_readable_with_a_marker() {
    let scratch = Scratch::new("compacted");
    scratch.add_session(SESSION, "/tmp/c", 1.0);
    let sql = format!(
        "INSERT INTO messages (id, session_id, role, content, timestamp, active, compacted,
                                     _compressed_summary, display_order, display_kind, display_metadata)
               VALUES (?1, '{SESSION}', ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)"
    );
    let sql = sql.as_str();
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
    let turns = store.turns_for(&view("Session: cfe62b46\n\u{276f}\n", None, "/tmp/c")).expect("readable");
    assert_eq!(
        turns,
        vec![
            Turn::You { text: "first ask".to_owned(), at: Some(13), answered: true, queued: false, media: Vec::new() },
            Turn::Agent { text: "first answer".to_owned(), complete: true, media: Vec::new() },
            Turn::Note { text: "Background Process Finished: ls".to_owned() },
            Turn::Compacted { at: Some(14) },
            Turn::You { text: "keep going".to_owned(), at: Some(15), answered: false, queued: false, media: Vec::new() },
        ]
    );
}

