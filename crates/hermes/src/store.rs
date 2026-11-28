//! Zen turns out of Hermes's session store (`~/.hermes/state.db`).
//!
//! Read-only by construction: the connection opens with `SQLITE_OPEN_READ_ONLY`,
//! so nothing here can touch a live session while Hermes is writing. The file is
//! in WAL mode and shared by every running Hermes, so the busy timeout is short
//! and a locked read gives no turns instead of a stall.
//!
//! Pane → store: each Hermes profile keeps its own `state.db`, so the store is
//! the one the pane's Hermes process writes to (`process`).
//!
//! Pane → session: the TUI's active-session file names it. Without one, a
//! classic CLI's `--resume`, then the pane's banner prints `Session: <label>`,
//! and Hermes names its own sessions `local-<label><56 hex>`. When the banner
//! has scrolled away, the session title in the terminal title, then the
//! process's cwd and start time (the session that pane opened), then the newest
//! session in the folder. The CLI's `/new` writes no file and no title and its
//! session records no cwd, so a session found by `--resume`, banner or start
//! time is followed through each `/new` to the one the pane is on now.

use std::collections::HashMap;
use std::ffi::OsStr;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use at_proto::Turn;
use rusqlite::{Connection, Error as Sqlite, OpenFlags};

use at_harness::PaneView;

use crate::process::{self, Agent};
use crate::{screen, turns};

/// How many transcript rows the zen view carries.
const WINDOW: u32 = 200;
const BUSY_MS: u64 = 250;
/// Characters kept from each end of a row's text. One pasted conversation or
/// tool result can hold megabytes in a single row, and 200 of those in the
/// client's copy stalled every zen refresh and pinned about a gigabyte.
const ROW_CHARS: i64 = 32 * 1024;
const TRUNCATED: &str = "\n\n[message truncated]\n\n";
/// A store that keeps failing the same way is not news every tick.
const REPEAT_AFTER: Duration = Duration::from_secs(30);

/// A read that could not happen. Carries the reason so the host can say it
/// once instead of dropping the error five times a second.
#[derive(Debug)]
struct Fault(String);

impl std::fmt::Display for Fault {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}

pub struct Store {
    path: PathBuf,
    /// The pane this store was resolved for, so the host's log can name it.
    pane: Option<String>,
    agent: Option<Agent>,
}

pub type TurnsWithMedia = (Vec<Turn>, Vec<at_harness::media::MediaSource>);

impl Store {
    pub fn open(path: impl Into<PathBuf>) -> Self {
        Store { path: path.into(), pane: None, agent: None }
    }

    /// The store the pane's Hermes writes to (its profile's), or nothing when
    /// there is none. `HERMES_STATE_DB` overrides the path for every pane.
    pub fn for_pane(view: &PaneView) -> Option<Self> {
        let agent = process::find(view.herdr_session, view.pane_id);
        let over = std::env::var_os("HERMES_STATE_DB");
        let path = store_path(agent.as_ref(), over.as_deref(), process::default_root().as_deref())?;
        let over_set = over.as_deref().is_some_and(|path| !path.is_empty());
        let store = Store { path, pane: Some(view.pane_id.to_owned()), agent };
        if !store.path.is_file() {
            // A path something named — the pane's own Hermes, or an override —
            // that is not there is worth one line; a box with no Hermes at all is not.
            if store.agent.is_some() || over_set {
                store.report(&Fault("no such store".to_owned()));
            }
            return None;
        }
        Some(store)
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The session a pane is running (see the module notes for the order).
    pub fn session_id(&self, view: &PaneView) -> Option<String> {
        self.with_store(|conn| session_for(conn, view, self.agent.as_ref()))
            .ok()
            .flatten()
    }

    /// The newest 200 user and assistant rows of a session, oldest first.
    pub fn messages_for(&self, session: &str) -> Vec<turns::StoredMessage> {
        self.with_store(|conn| messages(conn, session)).unwrap_or_default()
    }

    /// None when the store could not say: locked, unreadable, or no session
    /// for this pane. An empty list is a session with nothing in it yet, e.g.
    /// right after `/clear`.
    pub fn turns_for(&self, view: &PaneView) -> Option<Vec<Turn>> {
        self.turns_with_media_for(view).map(|(turns, _)| turns)
    }

    pub fn turns_with_media_for(&self, view: &PaneView) -> Option<TurnsWithMedia> {
        match self.read_turns(view) {
            Ok(turns) => {
                self.settle();
                turns
            }
            Err(fault) => {
                self.report(&fault);
                None
            }
        }
    }

    fn read_turns(&self, view: &PaneView) -> Result<Option<TurnsWithMedia>, Fault> {
        self.with_store(|conn| {
            let Some(session) = session_for(conn, view, self.agent.as_ref())? else {
                return Ok(Some((Vec::new(), Vec::new())));
            };
            Ok(Some(turns::from_messages_with_media(&messages(conn, &session)?)))
        })
    }

    /// Runs `read` against the open connection for this store, reopening only
    /// when the file was replaced: Hermes writes to it constantly, so the
    /// connection is reused across ticks instead of opened per query.
    fn with_store<T>(&self, read: impl FnOnce(&Connection) -> Result<T, Fault>) -> Result<T, Fault> {
        let id = file_id(&self.path).ok_or_else(|| Fault(format!("cannot identify: {}", self.path.display())))?;
        // Taken out of the pool for the read, so one slow store never holds up
        // another pane's.
        let pooled = connections().remove(&self.path).filter(|pooled| pooled.id == id);
        let conn = match pooled {
            Some(pooled) => pooled.conn,
            None => open(&self.path)?,
        };
        let result = read(&conn);
        if result.is_ok() {
            connections().insert(self.path.clone(), Pooled { conn, id });
        }
        result
    }

    fn report(&self, fault: &Fault) {
        let who = self.pane.as_ref().map_or_else(|| "no pane".to_owned(), |pane| format!("pane {pane}"));
        let message = format!("zen: {who} cannot read {}: {fault}", self.path.display());
        let key = self.pane.clone().unwrap_or_default();
        let mut reported = reported();
        if let Some((last, at)) = reported.get(&key) {
            if *last == message && at.elapsed() < REPEAT_AFTER {
                return;
            }
        }
        eprintln!("{message}");
        reported.insert(key, (message, Instant::now()));
        #[cfg(test)]
        REPORTS.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    }

    /// A read that worked ends the streak, so the next failure is news again.
    fn settle(&self) {
        reported().remove(self.pane.as_deref().unwrap_or_default());
    }
}

/// `HERMES_STATE_DB` overrides every pane's store; an empty value is a shell
/// accident (`HERMES_STATE_DB= cmd`), not a path, and is treated as unset.
fn store_path(agent: Option<&Agent>, over: Option<&OsStr>, root: Option<&Path>) -> Option<PathBuf> {
    if let Some(path) = over.filter(|path| !path.is_empty()) {
        return Some(PathBuf::from(path));
    }
    match agent {
        Some(agent) => Some(agent.home.join("state.db")),
        None => Some(root?.join("state.db")),
    }
}

struct Pooled {
    conn: Connection,
    /// Device and inode the connection was opened on; a store restored from a
    /// backup or recreated with the profile is a different file.
    id: (u64, u64),
}

fn file_id(path: &Path) -> Option<(u64, u64)> {
    let meta = std::fs::metadata(path).ok()?;
    Some((meta.dev(), meta.ino()))
}

static CONNECTIONS: LazyLock<Mutex<HashMap<PathBuf, Pooled>>> = LazyLock::new(|| Mutex::new(HashMap::new()));

fn connections() -> MutexGuard<'static, HashMap<PathBuf, Pooled>> {
    CONNECTIONS.lock().unwrap_or_else(|error| error.into_inner())
}

/// Errors already told for each pane, so a store that stays unreadable is said
/// once instead of every tick.
static REPORTED: LazyLock<Mutex<HashMap<String, (String, Instant)>>> = LazyLock::new(|| Mutex::new(HashMap::new()));

fn reported() -> MutexGuard<'static, HashMap<String, (String, Instant)>> {
    REPORTED.lock().unwrap_or_else(|error| error.into_inner())
}

#[cfg(test)]
static REPORTS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

fn open(path: &Path) -> Result<Connection, Fault> {
    let conn = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)
        .map_err(|error| Fault(format!("cannot open: {error}")))?;
    conn.busy_timeout(Duration::from_millis(BUSY_MS))
        .map_err(|error| Fault(format!("cannot set the busy timeout: {error}")))?;
    Ok(conn)
}

fn fault(error: Sqlite) -> Fault {
    Fault(error.to_string())
}

fn session_for(conn: &Connection, view: &PaneView, agent: Option<&Agent>) -> Result<Option<String>, Fault> {
    if let Some(session) = agent.and_then(|agent| agent.session.as_deref()) {
        if let Some(session) = by_id(conn, session)? {
            return Ok(Some(session));
        }
    }
    if let Some(resumed) = agent.and_then(|agent| agent.resumed.as_deref()) {
        if let Some(session) = by_id_or_title(conn, resumed)? {
            return current(conn, session).map(Some);
        }
    }
    let lines = screen::lines(view.screen);
    if let Some(label) = banner_label(&lines) {
        if let Some(session) = by_label(conn, &label)? {
            return current(conn, session).map(Some);
        }
    }
    if let Some(session) = by_title(conn, view)? {
        return Ok(Some(session));
    }
    if let Some(session) = agent.map(|agent| by_process(conn, agent, view.cwd)).transpose()?.flatten() {
        return current(conn, session).map(Some);
    }
    // No identity from the pane: an empty chat, never the folder's newest
    // session, which belongs to another pane of the same workspace.
    Ok(None)
}

/// Each `/new` hop is one row; more than this is a loop, not a pane's history.
const MAX_HOPS: usize = 64;

/// Follows `session` through every `/new` to the pane's current session. Hermes
/// ends the old session with `new_session` and opens the next one a few
/// milliseconds later, with no other link between them.
fn current(conn: &Connection, mut session: String) -> Result<String, Fault> {
    for _ in 0..MAX_HOPS {
        let next = query_id(
            conn,
            "SELECT next.id FROM sessions AS ended JOIN sessions AS next
                ON next.started_at BETWEEN ended.ended_at - 1 AND ended.ended_at + 5
             WHERE ended.id = ?1 AND ended.end_reason = 'new_session'
               AND next.id <> ended.id AND next.source IN ('cli', 'local', 'tui')
             ORDER BY abs(next.started_at - ended.ended_at) LIMIT 1",
            [&session],
        )?;
        match next {
            Some(next) => session = next,
            None => break,
        }
    }
    Ok(session)
}

/// `--resume` takes an id or a title; a title names the newest session that has it.
fn by_id_or_title(conn: &Connection, resumed: &str) -> Result<Option<String>, Fault> {
    if let Some(session) = by_id(conn, resumed)? {
        return Ok(Some(session));
    }
    query_id(conn, "SELECT id FROM sessions WHERE title = ?1 ORDER BY started_at DESC LIMIT 1", [resumed])
}

/// One id from a session query: `None` when no row matched.
fn query_id(conn: &Connection, sql: &str, params: impl rusqlite::Params) -> Result<Option<String>, Fault> {
    match conn.query_row(sql, params, |row| row.get(0)) {
        Ok(id) => Ok(Some(id)),
        Err(Sqlite::QueryReturnedNoRows) => Ok(None),
        Err(error) => Err(fault(error)),
    }
}

/// The session title Hermes puts in the terminal title (`✓ <title…> · <model> · <cwd>`)
/// follows the session the pane is on now, unlike the process's start.
fn by_title(conn: &Connection, view: &PaneView) -> Result<Option<String>, Fault> {
    let prefix = title_prefix(view.title);
    if view.cwd.is_empty() || prefix.is_empty() {
        return Ok(None);
    }
    query_id(
        conn,
        "SELECT id FROM sessions
          WHERE cwd = ?1 AND source IN ('cli', 'local', 'tui') AND title LIKE ?2 || '%'
          ORDER BY started_at DESC LIMIT 1",
        rusqlite::params![view.cwd, prefix],
    )
}


fn title_prefix(title: &str) -> String {
    let first = title.split(" · ").next().unwrap_or("");
    let text = first.trim_start_matches(|c: char| !c.is_alphanumeric()).trim();
    let text = text.trim_end_matches('…').trim_end();
    // A shell prompt title (`user@host: ~/dir`) is not a Hermes session title.
    if text.contains('@') && text.contains(':') {
        return String::new();
    }
    text.to_owned()
}

/// `Session: cfe62b46` from the pane's banner.
fn banner_label(lines: &[String]) -> Option<String> {
    for line in lines {
        let at = match line.find("Session: ") {
            Some(at) => at + "Session: ".len(),
            None => continue,
        };
        let label: String = line[at..]
            .trim_start()
            .chars()
            .take_while(|c| c.is_ascii_alphanumeric() || *c == '_')
            .collect();
        if label.len() >= 6 {
            return Some(label);
        }
    }
    None
}

fn by_label(conn: &Connection, label: &str) -> Result<Option<String>, Fault> {
    if label.len() == 8 && label.chars().all(|c| c.is_ascii_hexdigit()) {
        query_id(
            conn,
            "SELECT id FROM sessions WHERE id LIKE 'local-' || ?1 || '%' ORDER BY started_at DESC LIMIT 1",
            [label],
        )
    } else {
        by_id(conn, label)
    }
}

fn by_id(conn: &Connection, id: &str) -> Result<Option<String>, Fault> {
    query_id(conn, "SELECT id FROM sessions WHERE id = ?1 LIMIT 1", [id])
}

fn by_process(conn: &Connection, agent: &Agent, pane_cwd: &str) -> Result<Option<String>, Fault> {
    let cwd = agent.cwd.as_deref().unwrap_or(pane_cwd);
    if cwd.is_empty() {
        return Ok(None);
    }
    let until = agent.started.map_or(f64::MAX, |start| start + 120.0);
    query_id(
        conn,
        "SELECT id FROM sessions
          WHERE cwd = ?1 AND started_at <= ?2 AND source IN ('cli', 'local', 'tui')
          ORDER BY started_at DESC LIMIT 1",
        rusqlite::params![cwd, until],
    )
}

/// Hermes's display projection (`get_messages(include_compacted=True)`): one row
/// per `display_order`, the live copy over its compacted original, rows a
/// compaction archived included and model-only rows left out. Each row's text
/// keeps its head and its tail (media hints live at the end) under the cap.
fn messages(conn: &Connection, session: &str) -> Result<Vec<turns::StoredMessage>, Fault> {
    let sql = "SELECT role,
                      CASE WHEN length(content) > ?3 * 2
                           THEN substr(content, 1, ?3) || ?4 || substr(content, ?5)
                           ELSE content END,
                      CASE WHEN length(tool_calls) > ?3 * 2
                           THEN substr(tool_calls, 1, ?3) || ?4 || substr(tool_calls, ?5)
                           ELSE tool_calls END,
                      timestamp, finish_reason, display_kind, display_metadata, _compressed_summary
         FROM (SELECT m.*, COALESCE(display_order, id) AS slot,
                      ROW_NUMBER() OVER (PARTITION BY COALESCE(display_order, id)
                                         ORDER BY active DESC, id DESC) AS pick
                 FROM messages AS m
                WHERE session_id = ?1 AND (active = 1 OR compacted = 1)
                  AND role IN ('user', 'assistant'))
        WHERE pick = 1
          AND COALESCE(CASE WHEN json_valid(display_metadata)
                            THEN json_extract(display_metadata, '$.model_only') END, 0) = 0
        ORDER BY slot DESC LIMIT ?2";
    let mut statement = conn.prepare(sql).map_err(fault)?;
    let rows = statement
        .query_map(
            rusqlite::params![session, WINDOW, ROW_CHARS, TRUNCATED, -ROW_CHARS],
            |row| {
                Ok(turns::StoredMessage {
                    role: row.get(0)?,
                    content: row.get(1)?,
                    tool_calls: row.get(2)?,
                    timestamp: row.get(3)?,
                    finish_reason: row.get(4)?,
                    display_kind: row.get(5)?,
                    display_metadata: row.get(6)?,
                    compressed: row.get::<_, i64>(7)? != 0,
                })
            },
        )
        .map_err(fault)?;
    let mut messages: Vec<turns::StoredMessage> = rows.collect::<Result<_, _>>().map_err(fault)?;
    messages.reverse();
    Ok(messages)
}

#[cfg(test)]
mod tests {
    use super::{store_path, title_prefix, Store, REPORTS};
    use crate::process::Agent;
    use at_harness::PaneView;
    use std::ffi::OsStr;
    use std::path::{Path, PathBuf};

    fn agent(home: &str) -> Agent {
        Agent {
            home: PathBuf::from(home),
            started: None,
            cwd: None,
            session: None,
            resumed: None,
            pid: 1,
            start_ticks: 1,
            active_file: None,
        }
    }

    #[test]
    fn title_prefix_keeps_the_session_title_only() {
        assert_eq!(title_prefix("✓ Two-way content creation ap… · claude-opus-5-5 · …space/nails"), "Two-way content creation ap");
        assert_eq!(title_prefix("⏳ Agent-terminal tech archite… · claude · ~/workspace"), "Agent-terminal tech archite");
        assert_eq!(title_prefix("aguxez@devbox: ~/workspace/nails"), "");
    }

    #[test]
    fn an_empty_state_db_override_is_not_a_path() {
        let root = Path::new("/home/u/.hermes");
        let agent = agent("/home/u/.hermes/profiles/nails");
        assert_eq!(
            store_path(Some(&agent), Some(OsStr::new("")), Some(root)),
            Some(PathBuf::from("/home/u/.hermes/profiles/nails/state.db")),
            "an empty override leaves the profile's own store"
        );
        assert_eq!(
            store_path(None, Some(OsStr::new("")), Some(root)),
            Some(PathBuf::from("/home/u/.hermes/state.db"))
        );
        assert_eq!(
            store_path(Some(&agent), Some(OsStr::new("/tmp/one.db")), Some(root)),
            Some(PathBuf::from("/tmp/one.db"))
        );
        assert_eq!(store_path(None, None, Some(root)), Some(PathBuf::from("/home/u/.hermes/state.db")));
        assert_eq!(store_path(None, None, None), None);
    }

    fn view<'a>(pane: &'a str, screen: &'a str) -> PaneView<'a> {
        PaneView {
            herdr_session: "at-store-unit",
            pane_id: pane,
            cwd: "/tmp",
            agent_name: None,
            session: None,
            title: "hermes",
            screen,
        }
    }

    /// A store that stays unreadable is said once, not on every tick.
    #[test]
    fn an_unreadable_store_is_reported_once_per_streak() {
        let path = std::env::temp_dir().join(format!("at-store-report-{}.db", std::process::id()));
        std::fs::write(&path, b"not a store").expect("garbage store");
        let store = Store::open(&path);
        let view = view("w9:p1", "no banner here\n❯\n");
        let before = REPORTS.load(std::sync::atomic::Ordering::SeqCst);
        assert!(store.turns_for(&view).is_none());
        assert!(store.turns_for(&view).is_none());
        assert_eq!(REPORTS.load(std::sync::atomic::Ordering::SeqCst) - before, 1, "one line per streak");
        store.settle();
        assert!(store.turns_for(&view).is_none());
        assert_eq!(REPORTS.load(std::sync::atomic::Ordering::SeqCst) - before, 2, "a new streak is news again");
        let _ = std::fs::remove_file(&path);
    }
}
