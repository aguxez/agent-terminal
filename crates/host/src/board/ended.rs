//! The record behind a channel's `ended` lines (decision BM) and the started
//! lines of workers that are gone: one line per ended worker in a file under
//! the host's state folder, `$XDG_STATE_HOME/redil/board-ended.jsonl`. A goal's
//! lead that ended is a line there too, with the name the app gave it, which
//! a goal its lead closed is drawn with once the lead is gone (decision BO).
//!
//! It used to be a label on the lead's terminal. A goal's lead ends with its
//! goal (decision 61), which would take the lines of every worker it had with
//! it, so the record is the host's own and per channel. A file and not the
//! board: the board has no place for a host's notes that the phone and the
//! agents would not read as a message or a task's label, and only this host
//! draws these lines. A file and not git: they are not the repo's history.

use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use anyhow::{Context, Result};
use at_proto::PaneId;
use serde::{Deserialize, Serialize};

use crate::board::channels::End;

/// Ended workers kept per channel. A channel's log draws its ended lines on
/// its newest page of 500 board messages, and every ended worker completed at
/// least one task, which is one message at least, so no more than 500 of them
/// can fall among that page: older ones are never drawn.
pub const KEPT: usize = 500;

/// A goal's lead that ended, and what the app called it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LeadEnd {
    pub at: i64,
    pub channel: String,
    pub goal: String,
    pub lead: PaneId,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Record {
    Worker(End),
    Lead(LeadEnd),
}

impl Record {
    fn channel(&self) -> &str {
        match self {
            Record::Worker(end) => &end.channel,
            Record::Lead(end) => &end.channel,
        }
    }
}

/// The ended workers and goal leads this host recorded, kept in memory and,
/// with a path, on disk as they happen.
#[derive(Debug, Default)]
pub struct Ended {
    path: Option<PathBuf>,
    records: Mutex<Vec<Record>>,
}

/// One record as the file holds it: a worker's has `worker`, a goal lead's
/// has `goal`.
#[derive(Debug, Serialize, Deserialize)]
struct Line {
    channel: String,
    lead: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    worker: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    goal: Option<String>,
    name: String,
    at: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    started: Option<i64>,
}

impl Ended {
    /// A record that lives only as long as the host: for tests.
    pub fn in_memory() -> Self {
        Self::default()
    }

    /// The record at `path`, with what it already holds. A line that does not
    /// read is said and skipped, so one bad write does not lose the rest. The
    /// file is written back with only what is kept, so it grows by at most a
    /// run's ended workers between two starts.
    pub fn open(path: PathBuf) -> Self {
        let records = match std::fs::read_to_string(&path) {
            Ok(text) => {
                use std::os::unix::fs::PermissionsExt as _;
                if let Err(error) = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)) {
                    eprintln!("board: restricting {} failed: {error}", path.display());
                }
                let read = parse(&text, &path);
                let lines = text.lines().filter(|line| !line.trim().is_empty()).count();
                let kept = trimmed(read);
                if kept.len() < lines {
                    if let Err(error) = rewrite(&path, &kept) {
                        eprintln!("board: compacting {} failed: {error:#}", path.display());
                    }
                }
                kept
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Vec::new(),
            Err(error) => {
                eprintln!("board: reading the ended workers in {} failed: {error}", path.display());
                Vec::new()
            }
        };
        Self { path: Some(path), records: Mutex::new(records) }
    }

    /// `$XDG_STATE_HOME/redil/board-ended.jsonl`, else under `~/.local/state`.
    pub fn default_path() -> Result<PathBuf> {
        crate::board::state_file("board-ended.jsonl")
    }

    /// Keep one ended worker, on disk first when there is a file: a record
    /// the file refused is still drawn until the host restarts.
    pub fn record(&self, end: End) -> Result<()> {
        self.keep(Record::Worker(end))
    }

    /// Keep a goal's lead that ended, the same way.
    pub fn record_lead(&self, end: LeadEnd) -> Result<()> {
        self.keep(Record::Lead(end))
    }

    fn keep(&self, record: Record) -> Result<()> {
        let written = match &self.path {
            Some(path) => append(path, &record),
            None => Ok(()),
        };
        if let Ok(mut records) = self.records.lock() {
            records.push(record);
            *records = trimmed(std::mem::take(&mut *records));
        }
        written
    }

    #[cfg(test)]
    pub fn all(&self) -> Vec<End> {
        self.workers(|_| true)
    }

    /// The ended workers of one channel.
    pub fn of(&self, channel: &str) -> Vec<End> {
        self.workers(|end| end.channel == channel)
    }

    fn workers(&self, wanted: impl Fn(&End) -> bool) -> Vec<End> {
        self.records
            .lock()
            .map(|records| {
                records
                    .iter()
                    .filter_map(|record| match record {
                        Record::Worker(end) if wanted(end) => Some(end.clone()),
                        _ => None,
                    })
                    .collect()
            })
            .unwrap_or_default()
    }

    /// The name each ended goal lead of `channel` had, by goal.
    pub fn leads_of(&self, channel: &str) -> std::collections::BTreeMap<String, String> {
        self.records
            .lock()
            .map(|records| {
                records
                    .iter()
                    .filter_map(|record| match record {
                        Record::Lead(end) if end.channel == channel => Some((end.goal.clone(), end.name.clone())),
                        _ => None,
                    })
                    .collect()
            })
            .unwrap_or_default()
    }
}

/// The newest [`KEPT`] workers and goal leads of each channel, in the order
/// they were recorded. Each goal is a message too, so as many leads as
/// workers can fall on the newest page.
fn trimmed(records: Vec<Record>) -> Vec<Record> {
    let mut seen: std::collections::BTreeMap<(String, bool), usize> = std::collections::BTreeMap::new();
    let mut kept: Vec<Record> = records
        .into_iter()
        .rev()
        .filter(|record| {
            let count = seen.entry((record.channel().to_owned(), matches!(record, Record::Lead(_)))).or_default();
            *count += 1;
            *count <= KEPT
        })
        .collect();
    kept.reverse();
    kept
}

/// Replace the file with `records`, through a file beside it so a crash
/// mid-write leaves the old one.
fn rewrite(path: &Path, records: &[Record]) -> Result<()> {
    let mut text = String::new();
    for record in records {
        text.push_str(&serde_json::to_string(&line_of(record)).context("encoding an ended worker")?);
        text.push('\n');
    }
    let fresh = path.with_extension("jsonl.new");
    let mut file = crate::board::private_file().truncate(true).open(&fresh).with_context(|| format!("creating {}", fresh.display()))?;
    file.write_all(text.as_bytes()).with_context(|| format!("writing {}", fresh.display()))?;
    file.sync_data().with_context(|| format!("syncing {}", fresh.display()))?;
    std::fs::rename(&fresh, path).with_context(|| format!("replacing {}", path.display()))
}

fn line_of(record: &Record) -> Line {
    match record {
        Record::Worker(end) => Line {
            channel: end.channel.clone(),
            lead: end.lead.0.clone(),
            worker: Some(end.worker.0.clone()),
            goal: None,
            name: end.name.clone(),
            at: end.at,
            started: end.started,
        },
        Record::Lead(end) => Line {
            channel: end.channel.clone(),
            lead: end.lead.0.clone(),
            worker: None,
            goal: Some(end.goal.clone()),
            name: end.name.clone(),
            at: end.at,
            started: None,
        },
    }
}

fn parse(text: &str, path: &Path) -> Vec<Record> {
    text.lines()
        .filter(|line| !line.trim().is_empty())
        .filter_map(|line| match serde_json::from_str::<Line>(line) {
            Ok(Line { channel, lead, worker: Some(worker), name, at, started, .. }) => Some(Record::Worker(End {
                at,
                channel,
                lead: PaneId(lead),
                worker: PaneId(worker),
                name,
                started,
            })),
            Ok(Line { channel, lead, worker: None, goal: Some(goal), name, at, .. }) => {
                Some(Record::Lead(LeadEnd { at, channel, goal, lead: PaneId(lead), name }))
            }
            Ok(_) => {
                eprintln!("board: a line in {} names neither a worker nor a goal", path.display());
                None
            }
            Err(error) => {
                eprintln!("board: a line in {} does not read as an ended worker: {error}", path.display());
                None
            }
        })
        .collect()
}

fn append(path: &Path, record: &Record) -> Result<()> {
    if let Some(folder) = path.parent() {
        std::fs::create_dir_all(folder).with_context(|| format!("making {}", folder.display()))?;
    }
    let mut text = serde_json::to_string(&line_of(record)).context("encoding an ended worker")?;
    text.push('\n');
    let mut file = crate::board::private_file()
        .append(true)
        .open(path)
        .with_context(|| format!("opening {}", path.display()))?;
    file.write_all(text.as_bytes()).with_context(|| format!("writing {}", path.display()))?;
    file.sync_data().with_context(|| format!("syncing {}", path.display()))
}

/// The ended workers to draw: this host's record, then any a lead's terminal
/// still carries from before the record moved (`ended.<worker>` labels), once
/// each.
pub fn merged(recorded: Vec<End>, labelled: Vec<End>) -> Vec<End> {
    let mut ends = recorded;
    for end in labelled {
        if !ends.iter().any(|known| known.channel == end.channel && known.worker == end.worker && known.at == end.at) {
            ends.push(end);
        }
    }
    ends
}

#[cfg(test)]
mod tests {
    use super::*;

    fn end(worker: &str, at: i64) -> End {
        End {
            at,
            channel: "agent-terminal".into(),
            lead: PaneId("t5".into()),
            worker: PaneId(worker.into()),
            name: "hermes 02".into(),
            started: Some(at - 60),
        }
    }

    #[test]
    fn the_record_survives_a_restart_and_its_lead_ending() {
        let dir = std::env::temp_dir().join(format!("at-board-ended-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let path = dir.join("redil").join("board-ended.jsonl");
        let first = Ended::open(path.clone());
        first.record(end("t7", 1_795_340_000)).expect("written");
        first.record(end("t8", 1_795_340_100)).expect("written");
        drop(first);

        let again = Ended::open(path.clone());
        assert_eq!(again.all(), vec![end("t7", 1_795_340_000), end("t8", 1_795_340_100)], "read back as written, lead pane and all");
        std::fs::write(&path, format!("{}\nnot json\n", std::fs::read_to_string(&path).expect("the file").trim_end())).expect("a bad line");
        assert_eq!(Ended::open(path).all().len(), 2, "a line that does not read is skipped, not the file");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_record_is_readable_by_its_owner_only_even_when_it_was_made_open() {
        use std::os::unix::fs::PermissionsExt as _;
        let mode = |path: &Path| std::fs::metadata(path).expect("the file").permissions().mode() & 0o777;
        let dir = std::env::temp_dir().join(format!("at-board-ended-mode-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let path = dir.join("board-ended.jsonl");
        let ended = Ended::open(path.clone());
        ended.record(end("t7", 1_795_340_000)).expect("written");
        assert_eq!(mode(&path), 0o600, "a new record");
        drop(ended);

        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).expect("a file from before");
        drop(Ended::open(path.clone()));
        assert_eq!(mode(&path), 0o600, "opening a file from before restricts it");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn each_channel_keeps_its_newest_ended_workers_and_the_file_with_them() {
        let dir = std::env::temp_dir().join(format!("at-board-ended-cap-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let path = dir.join("board-ended.jsonl");
        let ended = Ended::open(path.clone());
        for n in 0..502 {
            ended.record(end(&format!("t{n}"), 1_795_340_000 + n)).expect("written");
        }
        ended.record(End { channel: "other".into(), ..end("t9", 1) }).expect("written");
        let kept = |ends: Vec<End>| ends.into_iter().filter(|end| end.channel == "agent-terminal").map(|end| end.worker.0).collect::<Vec<_>>();
        let here = kept(ended.all());
        assert_eq!(here.len(), 500, "the newest page's worth");
        assert_eq!(here.first().map(String::as_str), Some("t2"), "the two oldest went");
        drop(ended);

        let again = Ended::open(path.clone());
        assert_eq!(kept(again.all()).len(), 500);
        assert_eq!(again.all().iter().filter(|end| end.channel == "other").count(), 1, "another channel keeps its own");
        let lines = std::fs::read_to_string(&path).expect("the file").lines().count();
        assert_eq!(lines, 501, "opening it writes back only what is kept");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_goal_leads_name_is_kept_beside_the_workers_and_survives_a_restart() {
        let dir = std::env::temp_dir().join(format!("at-board-ended-lead-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let path = dir.join("board-ended.jsonl");
        std::fs::create_dir_all(&dir).expect("a folder");
        // A file an older host wrote holds worker lines only.
        std::fs::write(&path, "{\"channel\":\"agent-terminal\",\"lead\":\"t5\",\"worker\":\"t7\",\"name\":\"hermes 02\",\"at\":10}\n").expect("an old file");
        let ended = Ended::open(path.clone());
        let lead = LeadEnd { at: 20, channel: "agent-terminal".into(), goal: "19".into(), lead: PaneId("t5".into()), name: "hermes 03".into() };
        ended.record_lead(lead).expect("written");
        ended.record_lead(LeadEnd { at: 21, channel: "other".into(), goal: "4".into(), lead: PaneId("t9".into()), name: "codex 01".into() }).expect("written");
        drop(ended);

        let again = Ended::open(path);
        assert_eq!(again.leads_of("agent-terminal"), [("19".to_owned(), "hermes 03".to_owned())].into());
        assert_eq!(again.all().len(), 1, "a lead is no ended worker: its channel draws no ended line for it");
        assert_eq!(again.of("agent-terminal")[0].worker, PaneId("t7".into()), "the old line still reads");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_leads_old_label_is_drawn_once_beside_the_record() {
        let merged = merged(vec![end("t7", 10)], vec![end("t7", 10), end("t3", 5)]);
        assert_eq!(merged, vec![end("t7", 10), end("t3", 5)]);
    }
}
