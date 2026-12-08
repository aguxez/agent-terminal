//! What leads asked over `redil a2a` and what the driver workers did, one JSON
//! line each in `$XDG_STATE_HOME/redil/a2a.jsonl`, so use of the A2A path can
//! be read back with `redil a2a log`.

use std::fmt;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use at_a2a::{FromDriver, LeadReply, LeadRequest, StopReason, TaskId, TaskState};
use serde::{Deserialize, Serialize};

pub const FILE: &str = "a2a.jsonl";

/// `$XDG_STATE_HOME/redil/a2a.jsonl`, else under `~/.local/state`.
pub fn default_path() -> Result<PathBuf> {
    crate::board::state_file(FILE)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Op {
    Send,
    Get,
    Wait,
    Cancel,
    Goals,
    Link,
    Unlink,
}

impl Op {
    fn word(self) -> &'static str {
        match self {
            Self::Send => "send",
            Self::Get => "get",
            Self::Wait => "wait",
            Self::Cancel => "cancel",
            Self::Goals => "goals",
            Self::Link => "link",
            Self::Unlink => "unlink",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum Event {
    LeadRequest {
        op: Op,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        from: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        to: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        task: Option<TaskId>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        wait_s: Option<u64>,
    },
    LeadReply {
        op: Op,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        from: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        task: Option<TaskId>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        state: Option<TaskState>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        worker: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
        ms: u64,
    },
    WorkerStarted {
        worker: String,
        kind: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        goal: Option<String>,
        channel: String,
    },
    WorkerGone {
        worker: String,
        why: String,
    },
    Dispatched {
        worker: String,
        kind: String,
        task: TaskId,
    },
    /// What a driver said of its task; `submitted` is a task that went back
    /// to the board.
    TaskState {
        worker: String,
        task: TaskId,
        state: TaskState,
    },
    /// The board was told how a task ended here; `input-required` is a hold.
    Settled {
        task: TaskId,
        state: TaskState,
        /// Absent when another host process sent the task.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        ms_since_dispatch: Option<u64>,
    },
}

/// One line of the log.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Logged {
    /// Unix milliseconds.
    pub at: u64,
    #[serde(flatten)]
    pub event: Event,
}

/// A lead's request as the log names it, kept to name its reply the same way.
/// The text of a send is not kept.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Asked {
    pub op: Op,
    pub from: Option<String>,
    pub to: Option<String>,
    pub task: Option<TaskId>,
    pub wait_s: Option<u64>,
}

impl Asked {
    pub fn of(req: &LeadRequest) -> Self {
        let bare = |op| Self { op, from: None, to: None, task: None, wait_s: None };
        match req {
            LeadRequest::Send { from, to, wait_s, .. } => Self { from: Some(from.clone()), to: Some(to.clone()), wait_s: *wait_s, ..bare(Op::Send) },
            LeadRequest::Get { task } => Self { task: Some(task.clone()), ..bare(Op::Get) },
            LeadRequest::Wait { task, timeout_s } => Self { task: Some(task.clone()), wait_s: Some(*timeout_s), ..bare(Op::Wait) },
            LeadRequest::Cancel { from, task } => Self { from: Some(from.clone()), task: Some(task.clone()), ..bare(Op::Cancel) },
            LeadRequest::Goals { from, .. } => Self { from: Some(from.clone()), ..bare(Op::Goals) },
            LeadRequest::Link { from, goal, .. } => Self { from: Some(from.clone()), task: Some(goal.clone()), ..bare(Op::Link) },
            LeadRequest::Unlink { from, goal } => Self { from: Some(from.clone()), task: Some(goal.clone()), ..bare(Op::Unlink) },
        }
    }

    pub fn request(&self) -> Event {
        Event::LeadRequest { op: self.op, from: self.from.clone(), to: self.to.clone(), task: self.task.clone(), wait_s: self.wait_s }
    }

    /// The answer, or why there was none, `took` after the request. `made` is
    /// the task a send created before it was answered.
    pub fn reply(&self, answer: Result<&LeadReply, &str>, made: Option<&TaskId>, took: Duration) -> Event {
        let mut task = made.or(self.task.as_ref()).cloned();
        let (mut state, mut worker, mut error) = (None, None, None);
        match answer {
            Ok(LeadReply::Task(view)) => {
                task = Some(view.task.clone());
                state = Some(view.state);
                worker = view.worker.clone();
            }
            Ok(LeadReply::Created { task: created }) => task = Some(created.clone()),
            Ok(LeadReply::Goals { .. }) => {}
            Ok(LeadReply::Linked { goal, .. }) => task = Some(goal.clone()),
            Ok(LeadReply::Error { reason }) => error = Some(reason.clone()),
            Err(why) => error = Some(why.to_owned()),
        }
        Event::LeadReply { op: self.op, from: self.from.clone(), task, state, worker, error, ms: millis(took) }
    }
}

/// The task and state a driver's line reports, when it reports one.
pub fn reported(msg: &FromDriver) -> Option<(TaskId, TaskState)> {
    match msg {
        FromDriver::Status { task, state } => Some((task.clone(), *state)),
        FromDriver::Asked { task, .. } => Some((task.clone(), TaskState::InputRequired)),
        FromDriver::TurnEnded { task, stop, .. } => {
            let state = match stop {
                StopReason::EndTurn | StopReason::MaxTokens => TaskState::Completed,
                StopReason::Cancelled => TaskState::Canceled,
                StopReason::Refused | StopReason::Exited => TaskState::Failed,
            };
            Some((task.clone(), state))
        }
        FromDriver::Ready { .. } | FromDriver::Refused { .. } | FromDriver::AnswerRefused { .. } | FromDriver::Exited { .. } => None,
    }
}

pub fn state_word(state: TaskState) -> &'static str {
    match state {
        TaskState::Submitted => "submitted",
        TaskState::Working => "working",
        TaskState::InputRequired => "input-required",
        TaskState::Completed => "completed",
        TaskState::Failed => "failed",
        TaskState::Canceled => "canceled",
    }
}

pub fn millis(duration: Duration) -> u64 {
    u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
}

pub fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(millis).unwrap_or_default()
}

/// Free text on one line.
fn flat(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn field(f: &mut fmt::Formatter<'_>, name: &str, value: Option<&str>) -> fmt::Result {
    match value {
        Some(value) => write!(f, " {name}={value}"),
        None => Ok(()),
    }
}

/// `<event> <name>=<value> …`: the journal's line, and `redil a2a log`'s.
impl fmt::Display for Event {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::LeadRequest { op, from, to, task, wait_s } => {
                write!(f, "lead_request {}", op.word())?;
                field(f, "from", from.as_deref())?;
                field(f, "to", to.as_deref())?;
                field(f, "task", task.as_ref().map(|task| task.0.as_str()))?;
                field(f, "wait", wait_s.map(|seconds| format!("{seconds}s")).as_deref())
            }
            Self::LeadReply { op, from, task, state, worker, error, ms } => {
                write!(f, "lead_reply {}", op.word())?;
                field(f, "from", from.as_deref())?;
                field(f, "task", task.as_ref().map(|task| task.0.as_str()))?;
                field(f, "state", state.map(state_word))?;
                field(f, "worker", worker.as_deref())?;
                write!(f, " ms={ms}")?;
                match error {
                    Some(error) => write!(f, " error=\"{}\"", flat(error)),
                    None => Ok(()),
                }
            }
            Self::WorkerStarted { worker, kind, goal, channel } => {
                write!(f, "worker_started {worker} kind={kind} channel={channel}")?;
                field(f, "goal", goal.as_deref())
            }
            Self::WorkerGone { worker, why } => write!(f, "worker_gone {worker} why=\"{}\"", flat(why)),
            Self::Dispatched { worker, kind, task } => write!(f, "dispatched task={} worker={worker} kind={kind}", task.0),
            Self::TaskState { worker, task, state } => write!(f, "task_state task={} worker={worker} state={}", task.0, state_word(*state)),
            Self::Settled { task, state, ms_since_dispatch } => {
                write!(f, "settled task={} state={}", task.0, state_word(*state))?;
                field(f, "ms_since_dispatch", ms_since_dispatch.map(|ms| ms.to_string()).as_deref())
            }
        }
    }
}

/// Where events go: a file and the journal, or nowhere (the default).
#[derive(Debug, Clone, Default)]
pub struct Sink(Option<Arc<Target>>);

#[derive(Debug)]
struct Target {
    path: PathBuf,
    writing: Mutex<()>,
    failed: AtomicBool,
}

impl Sink {
    pub fn file(path: PathBuf) -> Self {
        Self(Some(Arc::new(Target { path, writing: Mutex::new(()), failed: AtomicBool::new(false) })))
    }

    /// The host's own log; nowhere when there is no state folder to name.
    pub fn at_default() -> Self {
        match default_path() {
            Ok(path) => Self::file(path),
            Err(error) => {
                eprintln!("a2a: no event log: {error:#}");
                Self::default()
            }
        }
    }

    /// Never fails what it reports on: the first write that fails is said, and
    /// the rest go on unsaid.
    pub fn record(&self, event: Event) {
        let Some(target) = &self.0 else { return };
        eprintln!("a2a: {event}");
        let _writing = target.writing.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Err(error) = append(&target.path, &Logged { at: now_ms(), event }) {
            if !target.failed.swap(true, Ordering::Relaxed) {
                eprintln!("a2a: writing the event log {} failed, later failures are not repeated: {error:#}", target.path.display());
            }
        }
    }
}

fn append(path: &Path, logged: &Logged) -> Result<()> {
    if let Some(parent) = path.parent().filter(|parent| !parent.as_os_str().is_empty()) {
        std::fs::create_dir_all(parent).with_context(|| format!("making {}", parent.display()))?;
    }
    let mut line = serde_json::to_string(logged)?;
    line.push('\n');
    let mut file = crate::board::private_file().append(true).open(path)?;
    file.write_all(line.as_bytes())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use at_a2a::{Message, Role, TaskView};

    use super::*;

    fn tid(id: &str) -> TaskId {
        TaskId(id.into())
    }

    fn round_trip(event: Event, line: &str) {
        let logged = Logged { at: 5, event };
        assert_eq!(serde_json::to_string(&logged).expect("encodes"), line);
        assert_eq!(serde_json::from_str::<Logged>(line).expect("decodes"), logged);
    }

    #[test]
    fn each_event_is_one_tagged_line_without_its_absent_fields() {
        round_trip(
            Event::LeadRequest { op: Op::Send, from: Some("lead-1".into()), to: Some("new".into()), task: None, wait_s: Some(540) },
            r#"{"at":5,"event":"lead_request","op":"send","from":"lead-1","to":"new","wait_s":540}"#,
        );
        round_trip(
            Event::LeadReply {
                op: Op::Get,
                from: None,
                task: Some(tid("812")),
                state: Some(TaskState::InputRequired),
                worker: Some("codex-2".into()),
                error: None,
                ms: 12,
            },
            r#"{"at":5,"event":"lead_reply","op":"get","task":"812","state":"input-required","worker":"codex-2","ms":12}"#,
        );
        round_trip(
            Event::WorkerStarted { worker: "codex-2".into(), kind: "codex".into(), goal: None, channel: "ch".into() },
            r#"{"at":5,"event":"worker_started","worker":"codex-2","kind":"codex","channel":"ch"}"#,
        );
        round_trip(
            Event::WorkerGone { worker: "codex-2".into(), why: "ended by the host".into() },
            r#"{"at":5,"event":"worker_gone","worker":"codex-2","why":"ended by the host"}"#,
        );
        round_trip(
            Event::Dispatched { worker: "codex-2".into(), kind: "codex".into(), task: tid("812") },
            r#"{"at":5,"event":"dispatched","worker":"codex-2","kind":"codex","task":"812"}"#,
        );
        round_trip(
            Event::TaskState { worker: "codex-2".into(), task: tid("812"), state: TaskState::Working },
            r#"{"at":5,"event":"task_state","worker":"codex-2","task":"812","state":"working"}"#,
        );
        round_trip(
            Event::Settled { task: tid("812"), state: TaskState::Completed, ms_since_dispatch: Some(900) },
            r#"{"at":5,"event":"settled","task":"812","state":"completed","ms_since_dispatch":900}"#,
        );
        round_trip(
            Event::Settled { task: tid("812"), state: TaskState::Failed, ms_since_dispatch: None },
            r#"{"at":5,"event":"settled","task":"812","state":"failed"}"#,
        );
    }

    #[test]
    fn a_requests_reply_is_named_like_it_and_keeps_no_text() {
        let send = Asked::of(&LeadRequest::Send { from: "lead-1".into(), to: "new".into(), text: "secret plan".into(), wait_s: None });
        assert_eq!(send.request().to_string(), "lead_request send from=lead-1 to=new");
        let refused = LeadReply::Error { reason: "lead-1 is not\na lead here".into() };
        assert_eq!(
            send.reply(Ok(&refused), None, Duration::from_millis(3)).to_string(),
            "lead_reply send from=lead-1 ms=3 error=\"lead-1 is not a lead here\""
        );
        assert_eq!(
            send.reply(Err("the lead hung up"), Some(&tid("812")), Duration::from_secs(1)).to_string(),
            "lead_reply send from=lead-1 task=812 ms=1000 error=\"the lead hung up\""
        );
        let wait = Asked::of(&LeadRequest::Wait { task: tid("812"), timeout_s: 30 });
        assert_eq!(wait.request().to_string(), "lead_request wait task=812 wait=30s");
        let done = LeadReply::Task(TaskView { task: tid("812"), state: TaskState::Completed, worker: Some("codex-2".into()), reply: Some("done".into()) });
        assert_eq!(wait.reply(Ok(&done), None, Duration::ZERO).to_string(), "lead_reply wait task=812 state=completed worker=codex-2 ms=0");
    }

    #[test]
    fn a_drivers_lines_report_the_states_they_mean() {
        let turn = |stop| FromDriver::TurnEnded {
            task: tid("7"),
            stop,
            reply: Message { message_id: "m".into(), task: tid("7"), role: Role::Agent, parts: Vec::new() },
        };
        let state = |msg: FromDriver| reported(&msg).map(|(_, state)| state);
        assert_eq!(state(turn(StopReason::EndTurn)), Some(TaskState::Completed));
        assert_eq!(state(turn(StopReason::MaxTokens)), Some(TaskState::Completed));
        assert_eq!(state(turn(StopReason::Cancelled)), Some(TaskState::Canceled));
        assert_eq!(state(turn(StopReason::Refused)), Some(TaskState::Failed));
        assert_eq!(state(turn(StopReason::Exited)), Some(TaskState::Failed));
        assert_eq!(state(FromDriver::Status { task: tid("7"), state: TaskState::Working }), Some(TaskState::Working));
        let question = at_a2a::Question { id: "q".into(), title: "Run?".into(), options: Vec::new() };
        assert_eq!(state(FromDriver::Asked { task: tid("7"), question }), Some(TaskState::InputRequired));
        assert_eq!(state(FromDriver::Exited { reason: "gone".into() }), None);
    }

    #[test]
    fn a_file_sink_appends_private_lines_and_a_broken_one_fails_nothing() {
        let dir = std::env::temp_dir().join(format!("a2a-events-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let path = dir.join("state").join(FILE);
        let sink = Sink::file(path.clone());
        sink.record(Event::WorkerGone { worker: "w1".into(), why: "a".into() });
        sink.clone().record(Event::WorkerGone { worker: "w2".into(), why: "b".into() });
        let written = std::fs::read_to_string(&path).expect("written");
        let workers: Vec<Event> = written.lines().map(|line| serde_json::from_str::<Logged>(line).expect("a line").event).collect();
        assert_eq!(workers.len(), 2, "{written}");
        assert!(matches!(&workers[1], Event::WorkerGone { worker, .. } if worker == "w2"));
        {
            use std::os::unix::fs::PermissionsExt as _;
            assert_eq!(std::fs::metadata(&path).expect("the log").permissions().mode() & 0o077, 0);
        }
        let blocked = Sink::file(path.join("under-a-file"));
        blocked.record(Event::WorkerGone { worker: "w3".into(), why: "c".into() });
        blocked.record(Event::WorkerGone { worker: "w3".into(), why: "c".into() });
        Sink::default().record(Event::WorkerGone { worker: "w4".into(), why: "d".into() });
        let _ = std::fs::remove_dir_all(&dir);
    }
}
