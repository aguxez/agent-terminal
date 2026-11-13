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
//! Pane → session: the TUI's active-session file names it. Without one, the
//! pane's banner prints `Session: <label>`, and Hermes names its own sessions
//! `local-<label><56 hex>`. When the banner has scrolled away, the session
//! title in the terminal title, then the process's cwd and start time (the
//! session that pane opened), then the newest session in the folder.

use std::path::{Path, PathBuf};
use std::time::Duration;

use at_proto::Turn;
use rusqlite::{Connection, OpenFlags};

use at_harness::PaneView;

use crate::process::{self, Agent};
use crate::{screen, turns};

/// How many transcript rows the zen view carries.
const WINDOW: u32 = 200;
const BUSY_MS: u64 = 250;

pub struct Store {
    path: PathBuf,
    agent: Option<Agent>,
}

impl Store {
    pub fn open(path: impl Into<PathBuf>) -> Self {
        Store { path: path.into(), agent: None }
    }

    /// The store the pane's Hermes writes to (its profile's), or nothing when
    /// there is none. `HERMES_STATE_DB` overrides the path for every pane.
    pub fn for_pane(view: &PaneView) -> Option<Self> {
        let agent = process::find(view.herdr_session, view.pane_id);
        let path = match std::env::var_os("HERMES_STATE_DB") {
            Some(path) => PathBuf::from(path),
            None => match &agent {
                Some(agent) => agent.home.join("state.db"),
                None => process::default_root()?.join("state.db"),
            },
        };
        path.is_file().then_some(Store { path, agent })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The session a pane is running (see the module notes for the order).
    pub fn session_id(&self, view: &PaneView) -> Option<String> {
        self.connect()
            .and_then(|conn| session_for(&conn, view, self.agent.as_ref()))
    }

    /// The newest 200 user and assistant rows of a session, oldest first.
    pub fn messages_for(&self, session: &str) -> Vec<turns::StoredMessage> {
        self.connect()
            .and_then(|conn| messages(&conn, session))
            .unwrap_or_default()
    }

    /// None when the store could not say: locked, unreadable, or no session
    /// for this pane. An empty list is a session with nothing in it yet, e.g.
    /// right after `/clear`.
    pub fn turns_for(&self, view: &PaneView) -> Option<Vec<Turn>> {
        let conn = self.connect()?;
        let session = session_for(&conn, view, self.agent.as_ref())?;
        Some(turns::from_messages(&messages(&conn, &session)?))
    }

    fn connect(&self) -> Option<Connection> {
        let conn = Connection::open_with_flags(&self.path, OpenFlags::SQLITE_OPEN_READ_ONLY).ok()?;
        conn.busy_timeout(Duration::from_millis(BUSY_MS)).ok()?;
        Some(conn)
    }
}

fn session_for(conn: &Connection, view: &PaneView, agent: Option<&Agent>) -> Option<String> {
    if let Some(session) = agent.and_then(|agent| agent.session.as_deref()) {
        if let Some(session) = by_id(conn, session) {
            return Some(session);
        }
    }
    let lines = screen::lines(view.screen);
    if let Some(label) = banner_label(&lines) {
        if let Some(session) = by_label(conn, &label) {
            return Some(session);
        }
    }
    by_title(conn, view)
        .or_else(|| agent.and_then(|agent| by_process(conn, agent, view.cwd)))
        .or_else(|| newest_in(conn, view.cwd))
}

/// The session title Hermes puts in the terminal title (`✓ <title…> · <model> · <cwd>`)
/// follows the session the pane is on now, unlike the process's start.
fn by_title(conn: &Connection, view: &PaneView) -> Option<String> {
    let prefix = title_prefix(view.title);
    if view.cwd.is_empty() || prefix.is_empty() {
        return None;
    }
    conn.query_row(
        "SELECT id FROM sessions
          WHERE cwd = ?1 AND source IN ('cli', 'local', 'tui') AND title LIKE ?2 || '%'
          ORDER BY started_at DESC LIMIT 1",
        rusqlite::params![view.cwd, prefix],
        |row| row.get(0),
    )
    .ok()
}

fn newest_in(conn: &Connection, cwd: &str) -> Option<String> {
    if cwd.is_empty() {
        return None;
    }
    conn.query_row(
        "SELECT id FROM sessions
          WHERE cwd = ?1 AND source IN ('cli', 'local', 'tui')
          ORDER BY started_at DESC LIMIT 1",
        [cwd],
        |row| row.get(0),
    )
    .ok()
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

fn by_label(conn: &Connection, label: &str) -> Option<String> {
    if label.len() == 8 && label.chars().all(|c| c.is_ascii_hexdigit()) {
        conn.query_row(
            "SELECT id FROM sessions WHERE id LIKE 'local-' || ?1 || '%' ORDER BY started_at DESC LIMIT 1",
            [label],
            |row| row.get(0),
        )
        .ok()
    } else {
        by_id(conn, label)
    }
}

fn by_id(conn: &Connection, id: &str) -> Option<String> {
    conn.query_row("SELECT id FROM sessions WHERE id = ?1 LIMIT 1", [id], |row| row.get(0))
        .ok()
}

fn by_process(conn: &Connection, agent: &Agent, pane_cwd: &str) -> Option<String> {
    let cwd = agent.cwd.as_deref().unwrap_or(pane_cwd);
    if cwd.is_empty() {
        return None;
    }
    let until = agent.started.map_or(f64::MAX, |start| start + 120.0);
    conn.query_row(
        "SELECT id FROM sessions
          WHERE cwd = ?1 AND started_at <= ?2 AND source IN ('cli', 'local', 'tui')
          ORDER BY started_at DESC LIMIT 1",
        rusqlite::params![cwd, until],
        |row| row.get(0),
    )
    .ok()
}

/// Hermes's display projection (`get_messages(include_compacted=True)`): one row
/// per `display_order`, the live copy over its compacted original, rows a
/// compaction archived included and model-only rows left out.
fn messages(conn: &Connection, session: &str) -> Option<Vec<turns::StoredMessage>> {
    let sql = "SELECT role, content, tool_calls, timestamp, finish_reason, display_kind,
                      display_metadata, _compressed_summary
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
    let mut statement = conn.prepare(sql).ok()?;
    let rows = statement.query_map(rusqlite::params![session, WINDOW], |row| {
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
    });
    let mut messages: Vec<turns::StoredMessage> = rows.ok()?.filter_map(Result::ok).collect();
    messages.reverse();
    Some(messages)
}

#[cfg(test)]
mod tests {
    use super::title_prefix;

    #[test]
    fn title_prefix_keeps_the_session_title_only() {
        assert_eq!(title_prefix("✓ Two-way content creation ap… · claude-opus-5-5 · …space/nails"), "Two-way content creation ap");
        assert_eq!(title_prefix("⏳ Agent-terminal tech archite… · claude · ~/workspace"), "Agent-terminal tech archite");
        assert_eq!(title_prefix("aguxez@devbox: ~/workspace/nails"), "");
    }
}
