//! Zen turns out of Hermes's session store (`~/.hermes/state.db`).
//!
//! Read-only by construction: the connection opens with `SQLITE_OPEN_READ_ONLY`,
//! so nothing here can touch a live session while Hermes is writing. The file is
//! in WAL mode and shared by every running Hermes, so the busy timeout is short
//! and a locked read gives no turns instead of a stall.
//!
//! Pane → session: the pane's banner prints `Session: <label>`, and Hermes names
//! its own sessions `local-<label><56 hex>`. When the banner has scrolled away,
//! the fallback is herdr's agent name (`hermes-<pid>`): the process's cwd and
//! start time pick the session that pane opened.

use std::path::{Path, PathBuf};
use std::time::Duration;

use at_proto::Turn;
use rusqlite::{Connection, OpenFlags};

use crate::{screen, turns, PaneView};

/// How many transcript rows the zen view carries.
const WINDOW: u32 = 200;
const BUSY_MS: u64 = 250;
/// Linux reports `/proc/<pid>/stat` starttime in clock ticks; devbox is 100 Hz.
const TICKS_PER_SECOND: f64 = 100.0;

pub struct Store {
    path: PathBuf,
}

impl Store {
    pub fn open(path: impl Into<PathBuf>) -> Self {
        Store { path: path.into() }
    }

    /// The store beside Hermes's own state, or nothing when this host has no Hermes.
    pub fn open_default() -> Option<Self> {
        let path = match std::env::var_os("HERMES_STATE_DB") {
            Some(path) => Some(PathBuf::from(path)),
            None => default_path(),
        }?;
        path.is_file().then_some(Store { path })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The session a pane is running, by banner label then by agent process.
    pub fn session_id(&self, view: &PaneView) -> Option<String> {
        self.connect()
            .and_then(|conn| session_for(&conn, view))
    }

    /// The newest 200 user and assistant rows of a session, oldest first.
    pub fn messages_for(&self, session: &str) -> Vec<turns::StoredMessage> {
        let conn = match self.connect() {
            Some(conn) => conn,
            None => return Vec::new(),
        };
        messages(&conn, session)
    }

    pub fn turns_for(&self, view: &PaneView) -> Vec<Turn> {
        let conn = match self.connect() {
            Some(conn) => conn,
            None => return Vec::new(),
        };
        let session = match session_for(&conn, view) {
            Some(session) => session,
            None => return Vec::new(),
        };
        turns::from_messages(&messages(&conn, &session))
    }

    fn connect(&self) -> Option<Connection> {
        let conn = Connection::open_with_flags(&self.path, OpenFlags::SQLITE_OPEN_READ_ONLY).ok()?;
        conn.busy_timeout(Duration::from_millis(BUSY_MS)).ok()?;
        Some(conn)
    }
}

fn default_path() -> Option<PathBuf> {
    let home = std::env::var_os("HOME")?;
    Some(PathBuf::from(home).join(".hermes").join("state.db"))
}

fn session_for(conn: &Connection, view: &PaneView) -> Option<String> {
    let lines = screen::lines(view.screen);
    if let Some(label) = banner_label(&lines) {
        if let Some(session) = by_label(conn, &label) {
            return Some(session);
        }
    }
    by_process(conn, view).or_else(|| by_cwd_title(conn, view))
}

/// herdr often names the agent just `hermes`, and the banner scrolls away, so
/// the last resort is the pane's folder plus the session title Hermes puts in
/// the terminal title (`✓ <title…> · <model> · <cwd>`).
fn by_cwd_title(conn: &Connection, view: &PaneView) -> Option<String> {
    if view.cwd.is_empty() {
        return None;
    }
    let prefix = title_prefix(view.title);
    if !prefix.is_empty() {
        let hit = conn
            .query_row(
                "SELECT id FROM sessions
                  WHERE cwd = ?1 AND source IN ('cli', 'local', 'tui') AND title LIKE ?2 || '%'
                  ORDER BY started_at DESC LIMIT 1",
                rusqlite::params![view.cwd, prefix],
                |row| row.get(0),
            )
            .ok();
        if hit.is_some() {
            return hit;
        }
    }
    conn.query_row(
        "SELECT id FROM sessions
          WHERE cwd = ?1 AND source IN ('cli', 'local', 'tui')
          ORDER BY started_at DESC LIMIT 1",
        [view.cwd],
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
        conn.query_row("SELECT id FROM sessions WHERE id = ?1 LIMIT 1", [label], |row| row.get(0))
            .ok()
    }
}

fn by_process(conn: &Connection, view: &PaneView) -> Option<String> {
    let pid = agent_pid(view.agent_name?)?;
    let cwd = std::fs::read_link(format!("/proc/{pid}/cwd"))
        .map(|path| path.to_string_lossy().into_owned())
        .unwrap_or_else(|_| view.cwd.to_owned());
    if cwd.is_empty() {
        return None;
    }
    let until = process_start(pid).map_or(f64::MAX, |start| start + 120.0);
    conn.query_row(
        "SELECT id FROM sessions
          WHERE cwd = ?1 AND started_at <= ?2 AND source IN ('cli', 'local', 'tui')
          ORDER BY started_at DESC LIMIT 1",
        rusqlite::params![cwd, until],
        |row| row.get(0),
    )
    .ok()
}

/// herdr names a Hermes pane `hermes-<pid>`.
fn agent_pid(name: &str) -> Option<u32> {
    name.rsplit_once('-')?.1.trim().parse().ok()
}

fn process_start(pid: u32) -> Option<f64> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // Field 2 (comm) is parenthesized and may hold spaces, so count from after it.
    let after_comm = stat.rsplit_once(')')?.1;
    let ticks: f64 = after_comm.split_whitespace().nth(19)?.parse().ok()?;
    let boot: f64 = std::fs::read_to_string("/proc/stat")
        .ok()?
        .lines()
        .find_map(|line| line.strip_prefix("btime "))?
        .trim()
        .parse()
        .ok()?;
    Some(boot + ticks / TICKS_PER_SECOND)
}

/// Hermes's display projection (`get_messages(include_compacted=True)`): one row
/// per `display_order`, the live copy over its compacted original, rows a
/// compaction archived included and model-only rows left out.
fn messages(conn: &Connection, session: &str) -> Vec<turns::StoredMessage> {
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
    let mut statement = match conn.prepare(sql) {
        Ok(statement) => statement,
        Err(_) => return Vec::new(),
    };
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
    let mut messages: Vec<turns::StoredMessage> = match rows {
        Ok(rows) => rows.filter_map(Result::ok).collect(),
        Err(_) => return Vec::new(),
    };
    messages.reverse();
    messages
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
