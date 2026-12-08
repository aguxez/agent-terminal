//! `redil a2a log`: what the event log says the A2A path was used for. The
//! reading of the file is at the edge; the rest is pure over its events.

use std::collections::{BTreeMap, HashMap};
use std::fmt::Write as _;
use std::path::Path;
use std::time::Duration;

use anyhow::{Context, Result};
use at_a2a::{TaskId, TaskState};
use serde::Serialize;

use crate::a2a_events::{millis, state_word, Event, Logged, Op};
use crate::board::direct::when;
use crate::board::drivers::KNOWN_DRIVER_KINDS;

/// How many of the newest events a summary lists.
const LAST: usize = 20;

/// The events of a log's text, and how many of its lines were none.
pub fn parse(text: &str) -> (Vec<Logged>, usize) {
    let mut skipped = 0;
    let events = text
        .lines()
        .filter(|line| !line.trim().is_empty())
        .filter_map(|line| serde_json::from_str(line).map_err(|_| skipped += 1).ok())
        .collect();
    (events, skipped)
}

#[derive(Debug, Default, PartialEq, Eq, Serialize)]
pub struct Summary {
    /// Events since the time asked for.
    pub events: usize,
    pub skipped_lines: usize,
    pub leads: Vec<LeadUse>,
    pub gets: usize,
    pub waits: usize,
    pub kinds: Vec<KindUse>,
    /// Tasks open now, however long ago they were sent.
    pub open: Vec<OpenTask>,
    pub workers_started: usize,
    pub workers_gone: usize,
    pub last: Vec<Logged>,
}

#[derive(Debug, Default, PartialEq, Eq, Serialize)]
pub struct LeadUse {
    pub lead: String,
    pub sends: usize,
    /// Sends answered with an error before any task was made.
    pub sends_without_task: usize,
    pub cancels: usize,
}

/// The dispatches to one kind of worker. Each ends one way, or is still open:
/// `returned` went back to the board without an end.
#[derive(Debug, Default, PartialEq, Eq, Serialize)]
pub struct KindUse {
    pub kind: String,
    pub dispatched: usize,
    pub completed: usize,
    pub failed: usize,
    pub canceled: usize,
    pub held: usize,
    pub returned: usize,
    pub open: usize,
    /// Dispatch to the board hearing the end, holds among them.
    pub median_ms: Option<u64>,
    pub max_ms: Option<u64>,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct OpenTask {
    pub task: TaskId,
    pub worker: String,
    pub kind: String,
    pub state: TaskState,
    pub dispatched_at: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Outcome {
    Completed,
    Failed,
    Canceled,
    Held,
    Returned,
    Open,
}

/// One dispatch of a task and what the log says came of it.
struct Attempt {
    task: TaskId,
    worker: String,
    kind: String,
    at: u64,
    reported: TaskState,
    /// What the board was told, and how long after the dispatch.
    settled: Option<(TaskState, u64)>,
    superseded: bool,
}

impl Attempt {
    fn outcome(&self) -> Outcome {
        match self.settled {
            Some((TaskState::Completed, _)) => Outcome::Completed,
            Some((TaskState::Failed, _)) => Outcome::Failed,
            Some((TaskState::Canceled, _)) => Outcome::Canceled,
            Some((TaskState::InputRequired, _)) => Outcome::Held,
            // A turn the driver cancelled itself owes the board nothing.
            _ if self.reported == TaskState::Canceled => Outcome::Canceled,
            _ if self.reported == TaskState::Submitted || self.superseded => Outcome::Returned,
            _ => Outcome::Open,
        }
    }
}

fn attempts(events: &[Logged]) -> Vec<Attempt> {
    let mut attempts: Vec<Attempt> = Vec::new();
    let mut latest: HashMap<&TaskId, usize> = HashMap::new();
    for logged in events {
        match &logged.event {
            Event::Dispatched { worker, kind, task } => {
                if let Some(before) = latest.insert(task, attempts.len()).and_then(|index| attempts.get_mut(index)) {
                    before.superseded = true;
                }
                attempts.push(Attempt {
                    task: task.clone(),
                    worker: worker.clone(),
                    kind: kind.clone(),
                    at: logged.at,
                    reported: TaskState::Working,
                    settled: None,
                    superseded: false,
                });
            }
            Event::TaskState { task, state, .. } => {
                if let Some(attempt) = latest.get(task).and_then(|index| attempts.get_mut(*index)) {
                    attempt.reported = *state;
                }
            }
            Event::Settled { task, state, ms_since_dispatch } => {
                if let Some(attempt) = latest.get(task).and_then(|index| attempts.get_mut(*index)) {
                    let took = ms_since_dispatch.unwrap_or_else(|| logged.at.saturating_sub(attempt.at));
                    attempt.settled.get_or_insert((*state, took));
                }
            }
            Event::LeadRequest { .. } | Event::LeadReply { .. } | Event::WorkerStarted { .. } | Event::WorkerGone { .. } => {}
        }
    }
    attempts
}

fn median(sorted: &[u64]) -> Option<u64> {
    let upper = *sorted.get(sorted.len() / 2)?;
    if sorted.len() % 2 == 1 {
        return Some(upper);
    }
    let lower = *sorted.get(sorted.len() / 2 - 1)?;
    Some(lower + (upper - lower) / 2)
}

fn kind_use(kind: &str, attempts: &[&Attempt]) -> KindUse {
    let mut used = KindUse { kind: kind.to_owned(), ..KindUse::default() };
    let mut took = Vec::new();
    for attempt in attempts.iter().filter(|attempt| attempt.kind == kind) {
        used.dispatched += 1;
        let count = match attempt.outcome() {
            Outcome::Completed => &mut used.completed,
            Outcome::Failed => &mut used.failed,
            Outcome::Canceled => &mut used.canceled,
            Outcome::Held => &mut used.held,
            Outcome::Returned => &mut used.returned,
            Outcome::Open => &mut used.open,
        };
        *count += 1;
        took.extend(attempt.settled.map(|(_, took)| took));
    }
    took.sort_unstable();
    used.median_ms = median(&took);
    used.max_ms = took.last().copied();
    used
}

/// What `events`, in the order written, say happened at or after `since`
/// (unix ms; 0 for all). A dispatch counts when it was made since then.
pub fn summarize(events: &[Logged], since: u64) -> Summary {
    let recent: Vec<&Logged> = events.iter().filter(|logged| logged.at >= since).collect();
    let mut leads: BTreeMap<&str, LeadUse> = BTreeMap::new();
    let mut summary = Summary { events: recent.len(), ..Summary::default() };
    for logged in &recent {
        match &logged.event {
            Event::LeadRequest { op, from, .. } => {
                let lead = from.as_deref().map(|from| leads.entry(from).or_insert_with(|| LeadUse { lead: from.to_owned(), ..LeadUse::default() }));
                match (op, lead) {
                    (Op::Send, Some(lead)) => lead.sends += 1,
                    (Op::Cancel, Some(lead)) => lead.cancels += 1,
                    (Op::Get, _) => summary.gets += 1,
                    (Op::Wait, _) => summary.waits += 1,
                    (Op::Send | Op::Cancel, None) | (Op::Goals | Op::Link | Op::Unlink, _) => {}
                }
            }
            Event::LeadReply { op: Op::Send, from: Some(from), task: None, error: Some(_), .. } => {
                leads.entry(from).or_insert_with(|| LeadUse { lead: from.clone(), ..LeadUse::default() }).sends_without_task += 1;
            }
            Event::WorkerStarted { .. } => summary.workers_started += 1,
            Event::WorkerGone { .. } => summary.workers_gone += 1,
            Event::LeadReply { .. } | Event::Dispatched { .. } | Event::TaskState { .. } | Event::Settled { .. } => {}
        }
    }
    summary.leads = leads.into_values().collect();

    let all = attempts(events);
    let counted: Vec<&Attempt> = all.iter().filter(|attempt| attempt.at >= since).collect();
    let mut kinds: Vec<&str> = KNOWN_DRIVER_KINDS.to_vec();
    for attempt in &counted {
        if !kinds.contains(&attempt.kind.as_str()) {
            kinds.push(&attempt.kind);
        }
    }
    summary.kinds = kinds.into_iter().map(|kind| kind_use(kind, &counted)).collect();
    summary.open = all
        .iter()
        .filter(|attempt| attempt.outcome() == Outcome::Open)
        .map(|attempt| OpenTask {
            task: attempt.task.clone(),
            worker: attempt.worker.clone(),
            kind: attempt.kind.clone(),
            state: attempt.reported,
            dispatched_at: attempt.at,
        })
        .collect();
    summary.last = recent[recent.len().saturating_sub(LAST)..].iter().map(|logged| (*logged).clone()).collect();
    summary
}

/// `850ms`, `12s`, `3m05s`, `2h04m`, `3d02h`.
fn span(ms: u64) -> String {
    let seconds = ms / 1000;
    match seconds {
        0 => format!("{ms}ms"),
        1..60 => format!("{seconds}s"),
        60..3_600 => format!("{}m{:02}s", seconds / 60, seconds % 60),
        3_600..172_800 => format!("{}h{:02}m", seconds / 3_600, seconds % 3_600 / 60),
        _ => format!("{}d{:02}h", seconds / 86_400, seconds % 86_400 / 3_600),
    }
}

/// The summary in plain text, as of `now` (unix ms).
pub fn render(summary: &Summary, now: u64) -> String {
    let mut out = format!("{} events", summary.events);
    if summary.skipped_lines > 0 {
        let _ = write!(out, ", {} lines unreadable", summary.skipped_lines);
    }

    out.push_str("\n\nlead sends\n");
    if summary.leads.is_empty() {
        out.push_str("  none\n");
    }
    for lead in &summary.leads {
        let _ = writeln!(out, "  {}: {} sent, {} made no task, {} cancels", lead.lead, lead.sends, lead.sends_without_task, lead.cancels);
    }
    let _ = writeln!(out, "  reads: {} get, {} wait", summary.gets, summary.waits);

    out.push_str("\ntasks dispatched to drivers\n");
    let _ = writeln!(
        out,
        "  {:<8}{:>11}{:>11}{:>8}{:>10}{:>6}{:>10}{:>6}{:>8}{:>8}",
        "kind", "dispatched", "completed", "failed", "canceled", "held", "returned", "open", "median", "max"
    );
    for used in &summary.kinds {
        let took = |ms: Option<u64>| ms.map_or_else(|| "-".to_owned(), span);
        let _ = writeln!(
            out,
            "  {:<8}{:>11}{:>11}{:>8}{:>10}{:>6}{:>10}{:>6}{:>8}{:>8}",
            used.kind,
            used.dispatched,
            used.completed,
            used.failed,
            used.canceled,
            used.held,
            used.returned,
            used.open,
            took(used.median_ms),
            took(used.max_ms)
        );
    }

    out.push_str("\nopen tasks\n");
    if summary.open.is_empty() {
        out.push_str("  none\n");
    }
    for task in &summary.open {
        let _ = writeln!(
            out,
            "  task {} on {} ({}), {} for {}",
            task.task.0,
            task.worker,
            task.kind,
            state_word(task.state),
            span(now.saturating_sub(task.dispatched_at))
        );
    }

    let _ = writeln!(out, "\nworkers: {} started, {} gone", summary.workers_started, summary.workers_gone);

    let _ = writeln!(out, "\nlast {} events", summary.last.len());
    for logged in &summary.last {
        let _ = writeln!(out, "  {}  {}", when(i64::try_from(logged.at / 1000).unwrap_or(i64::MAX)), logged.event);
    }
    out
}

/// `90s`, `30m`, `24h` or `7d`.
pub fn parse_since(text: &str) -> Result<Duration, String> {
    let wrong = || format!("{text:?} is not a time back like 90s, 30m, 24h or 7d");
    let unit = text.chars().next_back().ok_or_else(wrong)?;
    let each: u64 = match unit {
        's' => 1,
        'm' => 60,
        'h' => 3_600,
        'd' => 86_400,
        _ => return Err(wrong()),
    };
    let count: u64 = text[..text.len() - 1].parse().map_err(|_| wrong())?;
    count.checked_mul(each).map(Duration::from_secs).ok_or_else(wrong)
}

/// What to print for the log at `path`; a log not written yet has no events.
pub fn report(path: &Path, since: Option<Duration>, json: bool, now: u64) -> Result<String> {
    let text = match std::fs::read(path) {
        Ok(bytes) => String::from_utf8_lossy(&bytes).into_owned(),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            eprintln!("redil a2a log: {} is not there yet: no host has logged an event", path.display());
            String::new()
        }
        Err(error) => return Err(error).with_context(|| format!("reading {}", path.display())),
    };
    let (events, skipped_lines) = parse(&text);
    let since = since.map_or(0, |back| now.saturating_sub(millis(back)));
    let summary = Summary { skipped_lines, ..summarize(&events, since) };
    if json {
        let mut out = serde_json::to_string_pretty(&summary)?;
        out.push('\n');
        return Ok(out);
    }
    Ok(format!("{}\n{}", path.display(), render(&summary, now)))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(at: u64, event: Event) -> Logged {
        Logged { at, event }
    }

    fn tid(id: &str) -> TaskId {
        TaskId(id.into())
    }

    fn dispatched(task: &str, worker: &str, kind: &str) -> Event {
        Event::Dispatched { worker: worker.into(), kind: kind.into(), task: tid(task) }
    }

    fn reported(task: &str, state: TaskState) -> Event {
        Event::TaskState { worker: "w".into(), task: tid(task), state }
    }

    fn settled(task: &str, state: TaskState, ms: u64) -> Event {
        Event::Settled { task: tid(task), state, ms_since_dispatch: Some(ms) }
    }

    fn asked(op: Op, from: Option<&str>) -> Event {
        Event::LeadRequest { op, from: from.map(str::to_owned), to: None, task: None, wait_s: None }
    }

    fn answered(from: &str, task: Option<&str>, error: Option<&str>) -> Event {
        Event::LeadReply { op: Op::Send, from: Some(from.into()), task: task.map(tid), state: None, worker: None, error: error.map(str::to_owned), ms: 1 }
    }

    fn of<'a>(summary: &'a Summary, kind: &str) -> &'a KindUse {
        summary.kinds.iter().find(|used| used.kind == kind).expect("the kind is listed")
    }

    #[test]
    fn leads_are_counted_by_what_they_asked() {
        let events = [
            at(1, asked(Op::Send, Some("lead-1"))),
            at(2, answered("lead-1", Some("7"), None)),
            at(3, asked(Op::Send, Some("lead-1"))),
            at(4, answered("lead-1", None, Some("lead-1 is not a lead here"))),
            at(5, asked(Op::Send, Some("lead-1"))),
            // Made its task, then the lead hung up: not a send that made none.
            at(6, answered("lead-1", Some("8"), Some("the lead hung up before its answer"))),
            at(7, asked(Op::Cancel, Some("lead-2"))),
            at(8, asked(Op::Get, None)),
            at(9, asked(Op::Wait, None)),
            at(10, asked(Op::Wait, None)),
        ];
        let summary = summarize(&events, 0);
        assert_eq!(
            summary.leads,
            [
                LeadUse { lead: "lead-1".into(), sends: 3, sends_without_task: 1, cancels: 0 },
                LeadUse { lead: "lead-2".into(), sends: 0, sends_without_task: 0, cancels: 1 },
            ]
        );
        assert_eq!((summary.gets, summary.waits, summary.events), (1, 2, 10));
    }

    #[test]
    fn each_dispatch_ends_one_way_or_stays_open() {
        let events = [
            at(100, Event::WorkerStarted { worker: "codex-1".into(), kind: "codex".into(), goal: None, channel: "ch".into() }),
            at(100, dispatched("1", "codex-1", "codex")),
            at(101, reported("1", TaskState::Completed)),
            at(102, settled("1", TaskState::Completed, 1_000)),
            at(200, dispatched("2", "codex-1", "codex")),
            at(201, settled("2", TaskState::Failed, 5_000)),
            at(300, dispatched("3", "codex-1", "codex")),
            at(301, reported("3", TaskState::Completed)),
            at(302, settled("3", TaskState::InputRequired, 3_000)),
            // The person's answer sends the held task out again.
            at(400, dispatched("3", "codex-1", "codex")),
            at(401, settled("3", TaskState::Canceled, 9_000)),
            // The host cancelled it: the board's word counts over the turn's.
            at(402, reported("3", TaskState::Completed)),
            at(500, dispatched("4", "hermes-1", "hermes")),
            at(501, reported("4", TaskState::Submitted)),
            at(600, dispatched("4", "hermes-2", "hermes")),
            at(601, reported("4", TaskState::Canceled)),
            at(700, dispatched("5", "hermes-1", "hermes")),
            at(701, reported("5", TaskState::Working)),
            at(800, dispatched("5", "hermes-2", "hermes")),
            at(801, reported("5", TaskState::InputRequired)),
            at(900, dispatched("6", "pi-1", "pi")),
            // Told by a later host, which did not see the dispatch.
            at(2_900, Event::Settled { task: tid("6"), state: TaskState::Completed, ms_since_dispatch: None }),
            at(3_000, settled("99", TaskState::Completed, 1)),
            at(3_001, Event::WorkerGone { worker: "codex-1".into(), why: "ended by the host".into() }),
        ];
        let summary = summarize(&events, 0);
        assert_eq!(
            *of(&summary, "codex"),
            KindUse { kind: "codex".into(), dispatched: 4, completed: 1, failed: 1, canceled: 1, held: 1, returned: 0, open: 0, median_ms: Some(4_000), max_ms: Some(9_000) }
        );
        assert_eq!(
            *of(&summary, "hermes"),
            KindUse { kind: "hermes".into(), dispatched: 4, canceled: 1, returned: 2, open: 1, ..KindUse::default() }
        );
        assert_eq!((of(&summary, "pi").completed, of(&summary, "pi").median_ms), (1, Some(2_000)));
        assert_eq!(of(&summary, "claude").dispatched, 0, "an unused kind is still listed");
        assert_eq!(summary.kinds.len(), 5);
        assert_eq!(
            summary.open,
            [OpenTask { task: tid("5"), worker: "hermes-2".into(), kind: "hermes".into(), state: TaskState::InputRequired, dispatched_at: 800 }]
        );
        assert_eq!((summary.workers_started, summary.workers_gone), (1, 1));
        assert_eq!(summary.last.len(), LAST);
        assert_eq!(summary.last.last(), events.last());
    }

    #[test]
    fn since_leaves_out_older_counts_but_not_a_task_still_open() {
        let events = [
            at(10, asked(Op::Send, Some("lead-1"))),
            at(11, dispatched("1", "codex-1", "codex")),
            at(12, dispatched("2", "codex-2", "codex")),
            at(50, settled("2", TaskState::Completed, 38)),
            at(60, asked(Op::Wait, None)),
        ];
        let summary = summarize(&events, 20);
        assert!(summary.leads.is_empty());
        assert_eq!((summary.events, summary.waits, of(&summary, "codex").dispatched), (2, 1, 0));
        assert_eq!(summary.open.iter().map(|task| task.task.0.as_str()).collect::<Vec<_>>(), ["1"]);
    }

    #[test]
    fn a_report_reads_a_file_skipping_what_is_no_event_and_takes_a_missing_one_as_empty() {
        let dir = std::env::temp_dir().join(format!("a2a-log-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("a scratch dir");
        let path = dir.join("a2a.jsonl");
        let empty = report(&path, None, false, 0).expect("no file yet");
        assert!(empty.contains("0 events") && empty.contains("lead sends\n  none"), "{empty}");

        let lines = [
            serde_json::to_string(&at(1_000, asked(Op::Send, Some("lead-1")))).expect("encodes"),
            "half a li".to_owned(),
            serde_json::to_string(&at(2_000, dispatched("7", "codex-1", "codex"))).expect("encodes"),
        ];
        std::fs::write(&path, lines.join("\n")).expect("written");
        let text = report(&path, None, false, 187_000).expect("read");
        assert!(text.contains("2 events, 1 lines unreadable"), "{text}");
        assert!(text.contains("lead-1: 1 sent, 0 made no task, 0 cancels"), "{text}");
        assert!(text.contains("task 7 on codex-1 (codex), working for 3m05s"), "{text}");
        assert!(text.contains("1970-01-01 00:00 UTC  dispatched task=7 worker=codex-1 kind=codex"), "{text}");

        let json: serde_json::Value = serde_json::from_str(&report(&path, Some(Duration::from_secs(1)), true, 2_500).expect("read")).expect("json");
        assert_eq!((json["events"].as_u64(), json["skipped_lines"].as_u64()), (Some(1), Some(1)), "{json}");
        assert_eq!(json["open"][0]["task"], "7");
        assert_eq!(json["last"][0]["event"], "dispatched");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_time_back_and_a_span_are_written_in_one_unit_or_two() {
        assert_eq!(parse_since("24h"), Ok(Duration::from_secs(86_400)));
        assert_eq!(parse_since("90s"), Ok(Duration::from_secs(90)));
        assert_eq!(parse_since("30m"), Ok(Duration::from_secs(1_800)));
        assert_eq!(parse_since("7d"), Ok(Duration::from_secs(604_800)));
        for wrong in ["", "h", "24", "1w", "-1h", "1.5h", "2é", "99999999999999999999d", "999999999999999999d"] {
            assert!(parse_since(wrong).is_err(), "{wrong:?}");
        }
        assert_eq!(
            [850, 12_999, 185_000, 7_440_000, 266_400_000].map(span),
            ["850ms", "12s", "3m05s", "2h04m", "3d02h"].map(str::to_owned)
        );
    }
}
