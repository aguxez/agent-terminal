//! A message the person types to a worker is never private from its goal
//! (decision CN): the worker gets it at once, the goal's lead is told of it as
//! a notice, and the goal's log records it. Nothing waits on the lead.
//!
//! Here are the rule for who hears, why a notice can no longer arrive, and the
//! host's own record of each one: a line per change in
//! `$XDG_STATE_HOME/redil/board-direct.jsonl`, the newest line of a notice
//! being what it is. A file and not the board: a post there would read as the
//! person writing in the goal's thread, and rings the lead as a message to
//! answer.

use std::collections::BTreeMap;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use at_proto::{ChannelEntry, HostDid, LeadNotice, NoticeState, PaneId, TaskId};
use serde::{Deserialize, Serialize};
use tokio::sync::Notify;

use crate::board::channels::Bound;
use crate::board::client::TaskThread;
use crate::board::doorbell::Terminal;
use crate::board::goals;
use crate::board::workers::pane_rank;

/// Notices kept per channel, as many as the host keeps ended workers: more
/// cannot fall on a channel log's newest page.
pub const KEPT: usize = 500;

/// The task a message to an agent concerns, and who is told of it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Heard {
    pub channel: String,
    pub goal: String,
    pub task: String,
    /// The goal's lead, when one is bound.
    pub lead: Option<PaneId>,
}

/// The rule: the agent in `pane` holds a task of an open goal, claimed or on
/// hold, and does not lead that goal. `tasks` are its channel's, and
/// `blocked_by` names who put a task on hold. A task being worked on comes
/// before one on hold, and then the newest.
pub fn heard(pane: &PaneId, bound: &[Bound], tasks: &[TaskThread], principal: &str, blocked_by: impl Fn(&str) -> Option<String>) -> Option<Heard> {
    let terminal = bound.iter().find(|terminal| &terminal.pane == pane)?;
    let actor = format!("{principal}+{}", terminal.profile);
    let maker = |by: &str| bound.iter().find(|other| format!("{principal}+{}", other.profile) == by)?.goal.clone();
    tasks
        .iter()
        .filter_map(|thread| {
            let task = thread.message.task.as_ref()?;
            let working = match task.state.as_str() {
                "claimed" if task.claim.as_ref().is_some_and(|claim| claim.actor == actor) => true,
                "blocked" if blocked_by(&thread.message.id).is_some_and(|by| by == actor || by == terminal.profile) => false,
                _ => return None,
            };
            let goal = goals::goal_by_maker(&thread.message, maker)?;
            if !open(&goal, tasks) || leads(terminal, &goal) {
                return None;
            }
            Some((working, thread.message.id.as_str(), goal))
        })
        .max_by_key(|(working, id, _)| (*working, goals::id_rank(id)))
        .map(|(_, task, goal)| Heard {
            channel: terminal.channel.clone(),
            lead: lead_of_goal(&terminal.channel, &goal, bound),
            task: task.to_owned(),
            goal,
        })
}

/// The open goal an agent works on, as its pane carries it: the one it leads,
/// else the one whose task it holds, else the one it was started for.
pub fn goal_of_agent(terminal: &Bound, tasks: &[TaskThread], heard: Option<&Heard>) -> Option<String> {
    let own = terminal.goal.clone().filter(|goal| open(goal, tasks));
    match heard {
        Some(heard) if !terminal.goal.as_deref().is_some_and(|goal| leads(terminal, goal)) => Some(heard.goal.clone()),
        _ => own,
    }
}

fn open(goal: &str, tasks: &[TaskThread]) -> bool {
    goals::goals_in(tasks).iter().any(|known| known.id == goal && known.open())
}

fn leads(terminal: &Bound, goal: &str) -> bool {
    terminal.parent.is_none() && terminal.goal.as_deref() == Some(goal)
}

fn lead_of_goal(channel: &str, goal: &str, bound: &[Bound]) -> Option<PaneId> {
    bound
        .iter()
        .filter(|terminal| terminal.channel == channel && leads(terminal, goal))
        .min_by_key(|terminal| pane_rank(&terminal.pane.0))
        .map(|terminal| terminal.pane.clone())
}

/// Why a notice for `goal` can no longer reach a lead; None while it still
/// may, which includes a lead that is busy or still starting. `gave_up` is a
/// lead the host could not start.
pub fn unreachable(goal: &str, finished: bool, lead: Option<&Terminal>, gave_up: bool, drivers: bool) -> Option<String> {
    if finished {
        return Some(format!("goal #{goal} is finished"));
    }
    match lead {
        None if gave_up => Some(format!("goal #{goal} has no lead: it did not start")),
        Some(lead) if lead.exited => Some("its lead's agent has exited".to_owned()),
        // Every goal lead the host starts is a TUI; a driver takes tasks, and
        // a notice is none.
        Some(lead) if drivers && lead.driver => Some("its lead is a headless worker, which takes no notice".to_owned()),
        _ => None,
    }
}

/// One notice, as the record keeps it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Notice {
    pub id: String,
    /// When the host started sending it to the worker, unix seconds.
    pub at: i64,
    pub channel: String,
    pub goal: String,
    pub task: String,
    pub worker: PaneId,
    /// The worker's board profile, which is what its lead knows it by.
    pub profile: String,
    /// What the app called the worker, kept for when its pane is gone.
    pub name: String,
    /// The `Send`'s text.
    pub text: String,
    /// The text with the paths of what was attached, when something was.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub with_files: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lead: Option<PaneId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lead_name: Option<String>,
    pub state: NoticeState,
}

impl Notice {
    pub fn wire(&self) -> LeadNotice {
        LeadNotice {
            id: self.id.clone(),
            pane: self.worker.clone(),
            at: self.at,
            text: self.text.clone(),
            goal: TaskId(self.goal.clone()),
            task: TaskId(self.task.clone()),
            lead: self.lead.clone(),
            lead_name: self.lead_name.clone(),
            state: self.state.clone(),
        }
    }

    /// The goal's line in the channel log.
    pub fn entry(&self) -> ChannelEntry {
        ChannelEntry::Host {
            at: self.at,
            did: HostDid::Wrote {
                goal: TaskId(self.goal.clone()),
                task: TaskId(self.task.clone()),
                worker: self.worker.clone(),
                name: self.name.clone(),
                words: self.text.clone(),
            },
        }
    }

    /// The person's words in full, as the lead is given them.
    pub fn words(&self) -> &str {
        self.with_files.as_deref().unwrap_or(&self.text)
    }
}

/// The doorbell's name for a notice, so each one is told once.
pub fn thread(notice: &str) -> String {
    format!("direct/{notice}")
}

/// `2026-12-02 10:13 UTC`: the lead's clock and zone need not be the phone's,
/// and it may hear well after the words were said.
pub fn when(at: i64) -> String {
    let (days, seconds) = (at.div_euclid(86_400), at.rem_euclid(86_400));
    // Howard Hinnant's civil-from-days.
    let shifted = days + 719_468;
    let era = shifted.div_euclid(146_097);
    let day_of_era = shifted.rem_euclid(146_097);
    let year_of_era = (day_of_era - day_of_era / 1_460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_index = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month_index + 2) / 5 + 1;
    let month = if month_index < 10 { month_index + 3 } else { month_index - 9 };
    let year = year_of_era + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02} {:02}:{:02} UTC", seconds / 3_600, seconds % 3_600 / 60)
}

/// What a new notice is made of.
#[derive(Debug, Clone)]
pub struct Draft {
    pub at: i64,
    pub heard: Heard,
    pub worker: PaneId,
    pub profile: String,
    pub name: String,
    pub text: String,
    pub with_files: Option<String>,
    pub lead_name: Option<String>,
}

#[derive(Debug, Default)]
struct Kept {
    notices: Vec<Notice>,
    /// The notices still to be handed to the doorbell.
    queued: Vec<String>,
}

/// The host's notices, in memory and, with a path, on disk as they change.
#[derive(Debug, Default)]
pub struct Store {
    path: Option<PathBuf>,
    kept: Mutex<Kept>,
    made: AtomicU64,
    /// Rung when a notice is queued, so the glue need not wait for its tick.
    queued: Notify,
}

impl Store {
    pub fn in_memory() -> Self {
        Self::default()
    }

    /// The record at `path`, with what it already holds: a notice not told
    /// when the last run ended is queued again. A line that does not read is
    /// said and skipped.
    pub fn open(path: PathBuf) -> Self {
        let notices = match std::fs::read_to_string(&path) {
            Ok(text) => {
                let notices = trimmed(parse(&text, &path));
                if notices.len() < text.lines().filter(|line| !line.trim().is_empty()).count() {
                    if let Err(error) = rewrite(&path, &notices) {
                        eprintln!("board: compacting {} failed: {error:#}", path.display());
                    }
                }
                notices
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Vec::new(),
            Err(error) => {
                eprintln!("board: reading the direct messages in {} failed: {error}", path.display());
                Vec::new()
            }
        };
        let queued = notices.iter().filter(|notice| notice.state == NoticeState::Telling).map(|notice| notice.id.clone()).collect();
        Self { path: Some(path), kept: Mutex::new(Kept { notices, queued }), ..Self::default() }
    }

    /// `$XDG_STATE_HOME/redil/board-direct.jsonl`, else under `~/.local/state`.
    pub fn default_path() -> Result<PathBuf> {
        crate::board::state_file("board-direct.jsonl")
    }

    fn kept(&self) -> MutexGuard<'_, Kept> {
        self.kept.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub fn add(&self, draft: Draft) -> Notice {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map(|since| since.as_nanos()).unwrap_or_default();
        let Draft { at, heard, worker, profile, name, text, with_files, lead_name } = draft;
        let notice = Notice {
            id: format!("{nanos:x}-{}", self.made.fetch_add(1, Ordering::Relaxed)),
            at,
            channel: heard.channel,
            goal: heard.goal,
            task: heard.task,
            worker,
            profile,
            name,
            text,
            with_files,
            lead: heard.lead,
            lead_name,
            state: NoticeState::Telling,
        };
        {
            let mut kept = self.kept();
            kept.notices.push(notice.clone());
            kept.queued.push(notice.id.clone());
            kept.notices = trimmed(std::mem::take(&mut kept.notices));
            self.write(&notice);
        }
        self.queued.notify_one();
        notice
    }

    #[cfg(test)]
    pub fn get(&self, id: &str) -> Option<Notice> {
        self.kept().notices.iter().find(|notice| notice.id == id).cloned()
    }

    /// One channel's notices, oldest first.
    pub fn of(&self, channel: &str) -> Vec<Notice> {
        self.kept().notices.iter().filter(|notice| notice.channel == channel).cloned().collect()
    }

    /// The newest `limit` notices, oldest first.
    pub fn recent(&self, limit: usize) -> Vec<Notice> {
        let kept = self.kept();
        kept.notices[kept.notices.len().saturating_sub(limit)..].to_vec()
    }

    pub fn telling(&self) -> Vec<Notice> {
        self.kept().notices.iter().filter(|notice| notice.state == NoticeState::Telling).cloned().collect()
    }

    /// The queued notices that are still to be told, each handed out once.
    pub fn take_queued(&self) -> Vec<Notice> {
        let mut kept = self.kept();
        let queued = std::mem::take(&mut kept.queued);
        queued
            .iter()
            .filter_map(|id| kept.notices.iter().find(|notice| &notice.id == id && notice.state == NoticeState::Telling))
            .cloned()
            .collect()
    }

    /// Resolves once a notice has been queued since the last time it did.
    pub async fn queued(&self) {
        self.queued.notified().await;
    }

    /// `lead` has the notice; None when it was not waiting to be told.
    pub fn told(&self, id: &str, lead: PaneId, lead_name: Option<String>) -> Option<Notice> {
        self.change(id, |notice| {
            (notice.state == NoticeState::Telling).then(|| {
                notice.lead = Some(lead);
                notice.lead_name = lead_name.or_else(|| notice.lead_name.take());
                notice.state = NoticeState::Told;
            })
        })
    }

    /// The notice will not arrive; None when it was not waiting to be told.
    pub fn failed(&self, id: &str, reason: &str) -> Option<Notice> {
        self.change(id, |notice| (notice.state == NoticeState::Telling).then(|| notice.state = NoticeState::Failed { reason: reason.to_owned() }))
    }

    /// Queue a failed notice again; None when it did not fail.
    pub fn again(&self, id: &str) -> Option<Notice> {
        let notice = self.change(id, |notice| matches!(notice.state, NoticeState::Failed { .. }).then(|| notice.state = NoticeState::Telling))?;
        self.kept().queued.push(notice.id.clone());
        self.queued.notify_one();
        Some(notice)
    }

    fn change(&self, id: &str, change: impl FnOnce(&mut Notice) -> Option<()>) -> Option<Notice> {
        let mut kept = self.kept();
        let notice = kept.notices.iter_mut().find(|notice| notice.id == id)?;
        change(notice)?;
        let changed = notice.clone();
        self.write(&changed);
        Some(changed)
    }

    /// Called with the lock held, so the file's lines are in the order of the
    /// changes. A line the file refused is still held until the host restarts.
    fn write(&self, notice: &Notice) {
        if let Some(path) = &self.path {
            if let Err(error) = append(path, notice) {
                eprintln!("board: keeping a direct message to {} failed: {error:#}", notice.profile);
            }
        }
    }
}

fn parse(text: &str, path: &Path) -> Vec<Notice> {
    let mut notices: Vec<Notice> = Vec::new();
    let mut at: BTreeMap<String, usize> = BTreeMap::new();
    for line in text.lines().filter(|line| !line.trim().is_empty()) {
        match serde_json::from_str::<Notice>(line) {
            Ok(notice) => match at.get(&notice.id) {
                Some(index) => notices[*index] = notice,
                None => {
                    at.insert(notice.id.clone(), notices.len());
                    notices.push(notice);
                }
            },
            // Not the line itself: it carries the person's words.
            Err(error) => eprintln!("board: a line of {} does not read: {error}", path.display()),
        }
    }
    notices
}

/// The newest [`KEPT`] notices of each channel, in the order they were made.
fn trimmed(notices: Vec<Notice>) -> Vec<Notice> {
    let mut seen: BTreeMap<String, usize> = BTreeMap::new();
    let mut kept: Vec<Notice> = notices
        .into_iter()
        .rev()
        .filter(|notice| {
            let count = seen.entry(notice.channel.clone()).or_default();
            *count += 1;
            *count <= KEPT
        })
        .collect();
    kept.reverse();
    kept
}

fn line(notice: &Notice) -> Result<String> {
    let mut line = serde_json::to_string(notice).context("encoding a direct message")?;
    line.push('\n');
    Ok(line)
}

fn append(path: &Path, notice: &Notice) -> Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).with_context(|| format!("making {}", parent.display()))?;
    }
    let mut file = crate::board::private_file().append(true).open(path).with_context(|| format!("opening {}", path.display()))?;
    file.write_all(line(notice)?.as_bytes()).with_context(|| format!("writing {}", path.display()))
}

fn rewrite(path: &Path, notices: &[Notice]) -> Result<()> {
    let text = notices.iter().map(line).collect::<Result<String>>()?;
    let staged = path.with_extension("jsonl.new");
    let mut file = crate::board::private_file().truncate(true).open(&staged).with_context(|| format!("opening {}", staged.display()))?;
    file.write_all(text.as_bytes()).with_context(|| format!("writing {}", staged.display()))?;
    std::fs::rename(&staged, path).with_context(|| format!("replacing {}", path.display()))
}

#[cfg(test)]
mod tests {
    use super::*;

    const PRINCIPAL: &str = "local:user:ada";

    fn bound(pane: &str, profile: &str, parent: Option<&str>, goal: Option<&str>) -> Bound {
        Bound {
            pane: PaneId(pane.into()),
            profile: profile.into(),
            channel: "nails".into(),
            parent: parent.map(|parent| PaneId(parent.into())),
            lead: None,
            goal: goal.map(str::to_owned),
        }
    }

    fn task(id: &str, goal: &str, state: &str, holder: Option<&str>) -> TaskThread {
        let claim = holder.map(|profile| format!(r#","claim":{{"actor":"{PRINCIPAL}+{profile}","until":"2026-12-02T11:00:00.000Z"}}"#)).unwrap_or_default();
        let json = format!(r#"{{"message":{{"id":"{id}","channel":"nails","text":"t","labels":{{"goal":"{goal}"}},"task":{{"state":"{state}"{claim}}}}},"replies":0,"last":null}}"#);
        serde_json::from_str(&json).expect("a task")
    }

    fn team() -> Vec<Bound> {
        vec![
            bound("t1", "hermes-7", None, Some("23")),
            bound("t2", "codex-2", Some("t1"), Some("23")),
            bound("t3", "claude", None, None),
        ]
    }

    fn asked(pane: &str, tasks: &[TaskThread], blocked: &[(&str, &str)]) -> Option<Heard> {
        heard(&PaneId(pane.into()), &team(), tasks, PRINCIPAL, |id| {
            blocked.iter().find(|(task, _)| *task == id).map(|(_, by)| format!("{PRINCIPAL}+{by}"))
        })
    }

    fn told_of(task: &str) -> Heard {
        Heard { channel: "nails".into(), goal: "23".into(), task: task.into(), lead: Some(PaneId("t1".into())) }
    }

    #[test]
    fn a_worker_holding_a_task_of_an_open_goal_is_heard_by_that_goals_lead() {
        let tasks = [task("23", "23", "claimed", Some("hermes-7")), task("25", "23", "claimed", Some("codex-2"))];
        assert_eq!(asked("t2", &tasks, &[]), Some(told_of("25")));
        let held = [task("23", "23", "claimed", Some("hermes-7")), task("25", "23", "blocked", None)];
        assert_eq!(asked("t2", &held, &[("25", "codex-2")]), Some(told_of("25")), "a task it put on hold is still its own");
        assert_eq!(asked("t2", &held, &[("25", "claude")]), None, "someone else's hold");
        let both = [task("23", "23", "claimed", None), task("29", "23", "blocked", None), task("25", "23", "claimed", Some("codex-2"))];
        assert_eq!(asked("t2", &both, &[("29", "codex-2")]), Some(told_of("25")), "the one being worked on");
    }

    #[test]
    fn nobody_is_told_for_a_lead_an_agent_on_no_goal_a_shell_or_a_finished_goal() {
        let tasks = [task("23", "23", "claimed", Some("hermes-7")), task("25", "23", "claimed", Some("hermes-7"))];
        assert_eq!(asked("t1", &tasks, &[]), None, "the goal's own lead");
        assert_eq!(asked("t2", &tasks, &[]), None, "a worker that holds nothing");
        assert_eq!(asked("t3", &tasks, &[]), None, "an agent on no goal");
        assert_eq!(asked("t9", &tasks, &[]), None, "a shell is bound to nothing");
        let done = [task("23", "23", "completed", None), task("25", "23", "claimed", Some("codex-2"))];
        assert_eq!(asked("t2", &done, &[]), None, "the goal is over");
        let finished = [task("23", "23", "claimed", None), task("25", "23", "completed", Some("codex-2"))];
        assert_eq!(asked("t2", &finished, &[]), None, "its task is over");
    }

    #[test]
    fn a_goal_with_no_lead_running_still_hears_of_it() {
        let alone = [bound("t2", "codex-2", Some("t1"), Some("23"))];
        let tasks = [task("23", "23", "claimed", None), task("25", "23", "claimed", Some("codex-2"))];
        let found = heard(&PaneId("t2".into()), &alone, &tasks, PRINCIPAL, |_| None);
        assert_eq!(found, Some(Heard { lead: None, ..told_of("25") }));
    }

    #[test]
    fn an_agents_goal_is_the_one_it_leads_or_holds_a_task_of() {
        let tasks = [task("23", "23", "claimed", None), task("25", "23", "claimed", Some("codex-2"))];
        let team = team();
        assert_eq!(goal_of_agent(&team[0], &tasks, None).as_deref(), Some("23"), "a lead's own");
        assert_eq!(goal_of_agent(&team[1], &tasks, Some(&told_of("25"))).as_deref(), Some("23"));
        assert_eq!(goal_of_agent(&team[1], &tasks, None).as_deref(), Some("23"), "started for it, between tasks");
        assert_eq!(goal_of_agent(&team[2], &tasks, None), None);
        let over = [task("23", "23", "completed", None)];
        assert_eq!(goal_of_agent(&team[0], &over, None), None);
    }

    #[test]
    fn a_notice_fails_only_when_no_lead_can_come_to_hear_it() {
        let lead = Terminal { goal: Some("23".into()), ..Terminal::test("t1", "hermes-7") };
        assert_eq!(unreachable("23", false, Some(&lead), false, true), None);
        assert_eq!(unreachable("23", false, None, false, true), None, "one is still starting");
        assert!(unreachable("23", true, Some(&lead), false, true).is_some());
        assert!(unreachable("23", false, None, true, true).is_some());
        assert!(unreachable("23", false, Some(&Terminal { exited: true, ..lead.clone() }), false, true).is_some());
        assert!(unreachable("23", false, Some(&Terminal { driver: true, ..lead.clone() }), false, true).is_some());
    }

    #[test]
    fn the_time_reads_in_utc() {
        assert_eq!(when(0), "1970-01-01 00:00 UTC");
        assert_eq!(when(1_796_206_380), "2026-12-02 10:13 UTC");
        assert_eq!(when(1_709_251_199), "2024-02-29 23:59 UTC");
    }

    fn draft(text: &str) -> Draft {
        Draft {
            at: 100,
            heard: told_of("25"),
            worker: PaneId("t2".into()),
            profile: "codex-2".into(),
            name: "codex 01".into(),
            text: text.into(),
            with_files: None,
            lead_name: Some("hermes 01".into()),
        }
    }

    #[test]
    fn a_notice_is_told_once_or_fails_and_can_be_tried_again() {
        let store = Store::in_memory();
        let first = store.add(draft("use sqlite"));
        assert_eq!(store.take_queued(), vec![first.clone()]);
        assert_eq!(store.take_queued(), vec![]);
        assert_eq!(store.again(&first.id), None, "nothing failed yet");
        let failed = store.failed(&first.id, "no lead").expect("it was waiting");
        assert_eq!(failed.state, NoticeState::Failed { reason: "no lead".into() });
        assert_eq!(store.told(&first.id, PaneId("t1".into()), None), None, "a failed one is not told until tried again");
        assert!(store.again(&first.id).is_some());
        assert_eq!(store.take_queued().len(), 1);
        let told = store.told(&first.id, PaneId("t9".into()), None).expect("told");
        assert_eq!((told.state, told.lead_name.as_deref()), (NoticeState::Told, Some("hermes 01")));
        assert_eq!(store.failed(&first.id, "late"), None);
    }

    #[test]
    fn the_record_outlives_the_host_in_a_private_file_and_untold_notices_queue_again() {
        use std::os::unix::fs::PermissionsExt as _;
        let dir = std::env::temp_dir().join(format!("redil-direct-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let path = dir.join("board-direct.jsonl");
        let store = Store::open(path.clone());
        let told = store.add(draft("one\ntwo"));
        let waiting = store.add(draft("three"));
        store.told(&told.id, PaneId("t1".into()), None);
        assert_eq!(std::fs::metadata(&path).expect("the file").permissions().mode() & 0o777, 0o600);

        let again = Store::open(path.clone());
        assert_eq!(again.take_queued().iter().map(|notice| notice.id.clone()).collect::<Vec<_>>(), vec![waiting.id]);
        assert_eq!(again.of("nails").len(), 2);
        assert_eq!(again.get(&told.id).map(|notice| notice.state), Some(NoticeState::Told));
        assert_eq!(std::fs::read_to_string(&path).expect("the file").lines().count(), 2, "one line each once compacted");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
