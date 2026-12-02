//! What a board says about the workspaces on this host, and who is in them.
//!
//! The glue keeps one [`Directory`] of the tasks in each channel, refreshed
//! from the board's event feed. A fleet is built from it, never from an HTTP
//! call of its own: the counts the workspace menu shows are read from the
//! cache, and every task's hold is looked up in it.
//!
//! [`View`] is the piece the fleet needs: what each channel holds, and where
//! each bound terminal sits in its channel. It is pure data, so the mapping is
//! a unit test.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};

use at_proto::{ChannelEntry, ChannelId, ChannelSummary, GoalSummary, HostDid, Member, PaneId, TaskId};
use tokio::sync::watch;

use crate::board::client::TaskThread;
use crate::board::log::Faces;
use crate::board::{binding_of, direct, summary};
#[cfg(test)]
use crate::board::{CHANNEL_LABEL, PROFILE_LABEL};
use crate::runtime::RuntimeFleet;

/// How long a channel's tasks are trusted before the glue reads them again.
/// Events keep them current while the board is talking; this is the floor for
/// a feed that went quiet.
pub const REFRESH_EVERY: Duration = Duration::from_secs(30);

/// The board's task states that are finished.
pub fn finished(state: &str) -> bool {
    matches!(state, "completed" | "failed" | "canceled")
}

/// What the workspace menu's Channel row says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Counts {
    pub on_hold: u32,
    pub in_play: u32,
}

impl Counts {
    /// `parked` tasks are in play but not on hold: nothing asks about them yet.
    pub fn of(tasks: &[TaskThread], parked: &BTreeSet<String>) -> Self {
        let mut counts = Counts::default();
        for thread in tasks {
            let Some(task) = thread.message.task.as_ref() else { continue };
            if finished(&task.state) {
                continue;
            }
            counts.in_play += 1;
            if task.state == "blocked" && !parked.contains(&thread.message.id) {
                counts.on_hold += 1;
            }
        }
        counts
    }

    pub fn summary(self, channel: &str, goals: Vec<GoalSummary>) -> ChannelSummary {
        ChannelSummary {
            id: ChannelId(channel.to_owned()),
            on_hold: self.on_hold,
            in_play: self.in_play,
            goals,
        }
    }
}

/// One channel's tasks, and when they were read.
#[derive(Debug, Clone)]
struct Cached {
    tasks: Vec<TaskThread>,
    read_at: Instant,
}

/// A task on hold: who put it there, and the unix second the board recorded
/// it, when its history says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Hold {
    pub actor: String,
    pub at: Option<i64>,
}

/// The tasks of every channel this host serves, who put a task on hold, and
/// what each task's history said.
#[derive(Debug, Default)]
pub struct Directory {
    channels: BTreeMap<String, Cached>,
    blocks: BTreeMap<String, Hold>,
    histories: BTreeMap<String, (Seen, History)>,
    files: BTreeMap<String, at_proto::Media>,
    /// The goals whose lead failed to start this run, with why (decision BR).
    unstarted: BTreeMap<String, String>,
    /// Per channel, the goals whose lead reads stalled (decision BY).
    stalled: BTreeMap<String, BTreeSet<String>>,
    /// Per channel, the tasks whose hard-line question is parked until the
    /// check-back (decision BY): on hold, but nothing asks the person yet.
    parked: BTreeMap<String, BTreeSet<String>>,
    /// Per channel, the roots of its notes and thoughts, once read.
    asides: BTreeMap<String, BTreeSet<String>>,
}

/// What a task's history says that no view of it does: the newest question
/// asked on it (actor, text and when), and when it finished.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct History {
    pub ask: Option<crate::board::log::Ask>,
    /// When somebody last claimed it.
    pub started: Option<i64>,
    pub finished: Option<i64>,
    /// The actor that finished it, which says who closed a goal.
    pub closer: Option<String>,
}

impl History {
    pub fn of(events: &[crate::board::client::Event], task: &str) -> Self {
        Self {
            ask: crate::board::log::last_ask(events, task),
            started: crate::board::log::started_at(events, task),
            finished: crate::board::log::finished_at(events, task),
            closer: crate::board::log::closer(events, task),
        }
    }
}

/// What a task looked like when its history was read: its claim count, its
/// state and its newest message. A hold or a lift changes one of them, so an
/// unchanged task needs no second read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Seen {
    pub epoch: u64,
    pub state: String,
    pub last: Option<String>,
}

impl Seen {
    pub fn of(thread: &TaskThread) -> Option<Self> {
        let task = thread.message.task.as_ref()?;
        Some(Self { epoch: task.epoch, state: task.state.clone(), last: thread.last.as_ref().map(|last| last.id.clone()) })
    }
}

impl Directory {
    pub fn tasks(&self, channel: &str) -> Vec<TaskThread> {
        self.channels.get(channel).map(|cached| cached.tasks.clone()).unwrap_or_default()
    }

    /// A channel nobody has read yet, or one the floor says to read again.
    pub fn stale(&self, channel: &str) -> bool {
        match self.channels.get(channel) {
            Some(cached) => cached.read_at.elapsed() >= REFRESH_EVERY,
            None => true,
        }
    }

    /// The state `goal` finished in, when the cache holds it finished.
    pub fn finished_goal(&self, channel: &str, goal: &str) -> Option<String> {
        let cached = self.channels.get(channel)?;
        let thread = cached.tasks.iter().find(|thread| thread.message.id == goal)?;
        thread.message.task.as_ref().map(|task| task.state.clone()).filter(|state| finished(state))
    }

    /// The actor that put `task` on hold, when an event or a read said.
    pub fn blocked_by(&self, task: &str) -> Option<&str> {
        self.blocks.get(task).map(|hold| hold.actor.as_str())
    }

    /// The hold on `task`: its actor and when it was recorded.
    pub fn hold_of(&self, task: &str) -> Option<&Hold> {
        self.blocks.get(task)
    }
}

/// The directory as the glue and every connection share it: one cache, and a
/// generation the board's event feed bumps so a watching connection re-reads.
#[derive(Clone)]
pub struct Shared {
    inner: Arc<RwLock<Directory>>,
    feed: Arc<watch::Sender<u64>>,
    due: Arc<tokio::sync::Notify>,
}

impl Default for Shared {
    fn default() -> Self {
        Self::new()
    }
}

impl Shared {
    pub fn new() -> Self {
        let (feed, _) = watch::channel(0_u64);
        Self { inner: Arc::new(RwLock::new(Directory::default())), feed: Arc::new(feed), due: Arc::default() }
    }

    fn read(&self) -> std::sync::RwLockReadGuard<'_, Directory> {
        self.inner.read().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn write(&self) -> std::sync::RwLockWriteGuard<'_, Directory> {
        self.inner.write().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub fn tasks(&self, channel: &str) -> Vec<TaskThread> {
        self.read().tasks(channel)
    }

    /// Every channel the cache holds.
    pub fn channels(&self) -> Vec<String> {
        self.read().channels.keys().cloned().collect()
    }

    /// The channels the glue has read, so a reader of every channel's tasks
    /// (the notifier) asks for no channel the host does not serve.
    pub fn channel_names(&self) -> Vec<String> {
        self.read().channels.keys().cloned().collect()
    }

    pub fn stale(&self, channel: &str) -> bool {
        self.read().stale(channel)
    }

    pub fn blocked_by(&self, task: &str) -> Option<String> {
        self.read().blocked_by(task).map(str::to_owned)
    }

    pub fn hold_of(&self, task: &str) -> Option<Hold> {
        self.read().hold_of(task).cloned()
    }

    pub fn finished_goal(&self, channel: &str, goal: &str) -> Option<String> {
        self.read().finished_goal(channel, goal)
    }

    /// Whether the cache holds `goal` parked.
    pub fn parked_goal(&self, channel: &str, goal: &str) -> bool {
        self.read().channels.get(channel).is_some_and(|cached| {
            cached.tasks.iter().any(|thread| thread.message.id == goal && crate::board::standing::parked(&thread.message).is_some())
        })
    }

    /// One channel's tasks as the board listed them, now.
    pub fn put(&self, channel: &str, tasks: Vec<TaskThread>) {
        self.write().channels.insert(channel.to_owned(), Cached { tasks, read_at: Instant::now() });
        self.bump();
    }

    /// `task`'s history as read while it looked like `seen`; `None` when it
    /// was not read then.
    pub fn history(&self, task: &str, seen: &Seen) -> Option<History> {
        self.read().histories.get(task).filter(|(at, _)| at == seen).map(|(_, history)| history.clone())
    }

    /// An attachment as the phone draws it, once it has been read: a board
    /// file never changes under its id.
    pub fn file(&self, attachment: &str) -> Option<at_proto::Media> {
        self.read().files.get(attachment).cloned()
    }

    pub fn remember_file(&self, attachment: &str, media: at_proto::Media) {
        self.write().files.insert(attachment.to_owned(), media);
    }

    pub fn remember_history(&self, task: &str, seen: Seen, history: History) {
        self.write().histories.insert(task.to_owned(), (seen, history));
    }

    pub fn remember_blocked(&self, task: &str, actor: &str, at: impl Into<Option<i64>>) {
        self.write().blocks.insert(task.to_owned(), Hold { actor: actor.to_owned(), at: at.into() });
        self.bump();
    }

    pub fn forget_blocked(&self, task: &str) {
        self.write().blocks.remove(task);
        self.bump();
    }

    /// The goals whose lead failed to start, by goal, with the reason.
    pub fn unstarted(&self) -> BTreeMap<String, String> {
        self.read().unstarted.clone()
    }

    /// `goal`'s lead failed to start, `reason` being what the host said.
    pub fn set_unstarted(&self, goal: &str, reason: &str) {
        self.write().unstarted.insert(goal.to_owned(), reason.to_owned());
        self.bump();
    }

    /// Forget that `goal`'s lead failed, so the next pass tries it again.
    /// Answers whether it was remembered.
    pub fn clear_unstarted(&self, goal: &str) -> bool {
        let known = self.write().unstarted.remove(goal).is_some();
        if known {
            self.bump();
        }
        known
    }

    /// Something in the board's log moved, so a watching channel reads again.
    pub fn stalled(&self, channel: &str) -> BTreeSet<String> {
        self.read().stalled.get(channel).cloned().unwrap_or_default()
    }

    /// The goals of `channel` that read stalled now; the log is sent again
    /// only when that changed.
    pub fn set_stalled(&self, channel: &str, goals: BTreeSet<String>) {
        let changed = {
            let mut directory = self.write();
            let known = directory.stalled.get(channel);
            if known.map_or(goals.is_empty(), |known| *known == goals) {
                false
            } else {
                directory.stalled.insert(channel.to_owned(), goals);
                true
            }
        };
        if changed {
            self.bump();
        }
    }

    pub fn parked(&self, channel: &str) -> BTreeSet<String> {
        self.read().parked.get(channel).cloned().unwrap_or_default()
    }

    /// The tasks of `channel` whose question is parked now; the log is sent
    /// again only when that changed, which is how a question that the
    /// check-back time unparks reaches the phone with nothing new on the board.
    /// Answers whether it changed, since the fleet's holds read it too.
    pub fn set_parked(&self, channel: &str, tasks: BTreeSet<String>) -> bool {
        let changed = {
            let mut directory = self.write();
            let known = directory.parked.get(channel);
            if known.map_or(tasks.is_empty(), |known| *known == tasks) {
                false
            } else {
                directory.parked.insert(channel.to_owned(), tasks);
                true
            }
        };
        if changed {
            self.bump();
        }
        changed
    }

    /// The roots of `channel`'s notes and thoughts, once somebody read them.
    pub fn asides(&self, channel: &str) -> Option<BTreeSet<String>> {
        self.read().asides.get(channel).cloned()
    }

    pub fn set_asides(&self, channel: &str, roots: BTreeSet<String>) {
        self.write().asides.insert(channel.to_owned(), roots);
    }

    /// A note or thought the host just posted, before the next read.
    pub fn add_aside(&self, channel: &str, root: &str) {
        if let Some(roots) = self.write().asides.get_mut(channel) {
            roots.insert(root.to_owned());
        }
    }

    /// Something the person did waits on the glue: a note to tell a lead of, a
    /// thought to answer, a goal to park.
    pub fn wake(&self) {
        self.due.notify_one();
    }

    pub async fn woken(&self) {
        self.due.notified().await;
    }

    pub fn bump(&self) {
        self.feed.send_modify(|generation| *generation = generation.wrapping_add(1));
    }

    pub fn subscribe(&self) -> watch::Receiver<u64> {
        self.feed.subscribe()
    }

    /// What the fleet needs to show this board, from the cache now.
    pub fn view(&self, principal: &str, handle: &str, bound: &[Bound]) -> View {
        view(&self.read(), principal, handle, bound)
    }
}

/// A terminal bound to a board profile.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Bound {
    pub pane: PaneId,
    pub profile: String,
    pub channel: String,
    /// The terminal that started it, when one did.
    pub parent: Option<PaneId>,
    /// The join's own lead mark (`Some(false)` for an agent that joined after
    /// the channel had a lead), read from the terminal's labels.
    pub lead: Option<bool>,
    /// The goal it works for, from its `goal` label.
    pub goal: Option<String>,
}

/// The bound terminals of a runtime fleet, read back from their labels.
pub fn bound(runtime: &RuntimeFleet, url: &str) -> Vec<Bound> {
    runtime
        .panes
        .iter()
        .filter(|pane| runtime.agents.iter().any(|agent| agent.pane_id == pane.id))
        .filter_map(|pane| {
            let binding = binding_of(&pane.labels, url)?;
            Some(Bound {
                pane: PaneId(pane.id.clone()),
                profile: binding.profile,
                channel: binding.channel,
                parent: pane.parent.clone().filter(|parent| !parent.is_empty()).map(PaneId),
                lead: crate::board::lead_of_labels(&pane.labels),
                goal: crate::board::goals::goal_label(&pane.labels),
            })
        })
        .collect()
}

/// The channel's lead for threads of no goal among bound terminals: one no
/// other terminal started, that leads no goal, and that a join did not mark
/// as not the lead, lowest pane so two hosts reading one board agree. A
/// joined agent that arrived after a lead existed carries `lead=0`, so it
/// never displaces it.
pub fn lead_of<'a>(channel: &str, terminals: &'a [Bound]) -> Option<&'a Bound> {
    terminals
        .iter()
        .filter(|terminal| terminal.channel == channel && terminal.parent.is_none() && terminal.goal.is_none())
        .filter(|terminal| terminal.lead != Some(false))
        .min_by_key(|terminal| crate::board::workers::pane_rank(&terminal.pane.0))
}

/// What a fleet needs from the board: each channel's counts and open goals,
/// and each bound terminal's place in its channel.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct View {
    pub counts: BTreeMap<String, Counts>,
    pub goals: BTreeMap<String, Vec<GoalSummary>>,
    pub members: BTreeMap<PaneId, Member>,
}

/// The fleet's view of the board, from the cache and the bound terminals.
pub fn view(directory: &Directory, principal: &str, handle: &str, bound: &[Bound]) -> View {
    let mut view = View::default();
    let faces = Faces {
        principal: principal.to_owned(),
        handle: handle.to_owned(),
        panes: bound.iter().map(|terminal| (terminal.profile.clone(), terminal.pane.clone())).collect(),
    };
    let makers: BTreeMap<String, String> = bound
        .iter()
        .filter_map(|terminal| Some((format!("{principal}+{}", terminal.profile), terminal.goal.clone()?)))
        .collect();
    for (channel, cached) in &directory.channels {
        let parked = directory.parked.get(channel).cloned().unwrap_or_default();
        let resting = crate::board::standing::resting(&cached.tasks, |message| {
            crate::board::goals::goal_by_maker(message, |actor| makers.get(actor).cloned())
        });
        let awake: Vec<TaskThread> = cached.tasks.iter().filter(|thread| !resting.contains(&thread.message.id)).cloned().collect();
        view.counts.insert(channel.clone(), Counts::of(&awake, &parked));
        let facts = summary::Facts { holds: &directory.blocks, unstarted: &directory.unstarted, parked: &parked, faces: &faces, makers: &makers };
        view.goals.insert(channel.clone(), summary::goals(&awake, &facts));
    }
    for terminal in bound {
        view.counts.entry(terminal.channel.clone()).or_default();
        let leader = lead_of(&terminal.channel, bound).map(|lead| &lead.pane);
        let held = directory
            .channels
            .get(&terminal.channel)
            .into_iter()
            .flat_map(|cached| cached.tasks.iter())
            .find(|thread| {
                thread.message.task.as_ref().is_some_and(|task| task.state == "blocked")
                    && !directory.parked.get(&terminal.channel).is_some_and(|parked| parked.contains(&thread.message.id))
                    && directory.blocks.get(&thread.message.id).is_some_and(|hold| {
                        hold.actor == terminal.profile || hold.actor == format!("{principal}+{}", terminal.profile)
                    })
            })
            .map(|thread| TaskId(thread.message.id.clone()));
        let tasks = directory.channels.get(&terminal.channel).map(|cached| cached.tasks.as_slice()).unwrap_or_default();
        let heard = direct::heard(&terminal.pane, bound, tasks, principal, |id| directory.blocks.get(id).map(|hold| hold.actor.clone()));
        view.members.insert(
            terminal.pane.clone(),
            Member {
                goal: direct::goal_of_agent(terminal, tasks, heard.as_ref()).map(TaskId),
                tells: heard.and_then(|heard| heard.lead),
                // Every goal's lead leads, beside the channel's own lead.
                lead: leader == Some(&terminal.pane) || (terminal.parent.is_none() && terminal.goal.is_some()),
                worker_of: terminal.parent.clone(),
                hold: held,
            },
        );
    }
    view
}

/// One worker the host started, in the order it came up.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Start {
    pub at: i64,
    pub channel: String,
    pub lead: PaneId,
    pub worker: PaneId,
}

/// The workers a fleet says the host started: each carries its start time,
/// its channel and its lead as labels and parent, so a restarted host still
/// draws the line that started them.
pub fn starts_of(runtime: &RuntimeFleet) -> Vec<Start> {
    runtime
        .panes
        .iter()
        .filter_map(|pane| {
            Some(Start {
                at: pane.labels.get(crate::board::STARTED_LABEL)?.parse().ok()?,
                channel: pane.labels.get(crate::board::CHANNEL_LABEL)?.clone(),
                lead: PaneId(pane.parent.clone().filter(|parent| !parent.is_empty())?),
                worker: PaneId(pane.id.clone()),
            })
        })
        .collect()
}

/// The starts this host saw, joined with those its fleet still carries, in
/// the order they happened.
pub fn all_starts(seen: Vec<Start>, carried: Vec<Start>) -> Vec<Start> {
    let mut starts = seen;
    for start in carried {
        if !starts.iter().any(|known| known.worker == start.worker) {
            starts.push(start);
        }
    }
    starts.sort_by_key(|start| start.at);
    starts
}

/// One worker the host ended once its lead's checkout had its work (decision
/// BM). Its own terminal is gone, so the record lives on the lead's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct End {
    pub at: i64,
    pub channel: String,
    pub lead: PaneId,
    pub worker: PaneId,
    /// What the strip called the worker when it ended.
    pub name: String,
    /// When the host started it, so its started line outlives its terminal.
    pub started: Option<i64>,
}

const ENDED_PREFIX: &str = "ended.";

/// The workers a fleet's leads say the host ended, each in its lead's channel.
pub fn ends_of(runtime: &RuntimeFleet) -> Vec<End> {
    let mut ends = Vec::new();
    for pane in &runtime.panes {
        let Some(channel) = pane.labels.get(crate::board::CHANNEL_LABEL) else { continue };
        for (key, value) in &pane.labels {
            let Some(worker) = key.strip_prefix(ENDED_PREFIX).filter(|worker| !worker.is_empty()) else { continue };
            let mut parts = value.splitn(3, ' ');
            let (Some(started), Some(at), Some(name)) = (parts.next(), parts.next(), parts.next()) else { continue };
            let (Ok(at), name) = (at.parse(), name.trim()) else { continue };
            if name.is_empty() {
                continue;
            }
            ends.push(End {
                at,
                channel: channel.clone(),
                lead: PaneId(pane.id.clone()),
                worker: PaneId(worker.to_owned()),
                name: name.to_owned(),
                started: started.parse().ok(),
            });
        }
    }
    ends
}

/// The starts the ended workers' records still carry, for workers whose own
/// terminal, and with it the `started` label, is gone.
pub fn starts_of_ends(ends: &[End]) -> Vec<Start> {
    ends.iter()
        .filter_map(|end| {
            Some(Start { at: end.started?, channel: end.channel.clone(), lead: end.lead.clone(), worker: end.worker.clone() })
        })
        .collect()
}

/// Workers started for one lead within this many seconds are one line: a plan
/// of tasks makes several at once, and the log says that as one thing.
pub const START_GROUP: i64 = 5;

/// What the host did in `channel`, as the channel log's quiet lines: the
/// started lines, then each ended worker's line. `log::entries` puts them in
/// time order among the messages.
pub fn host_entries(starts: &[Start], ends: &[End], channel: &str) -> Vec<ChannelEntry> {
    let mut entries = started_entries(starts, channel);
    entries.extend(ends.iter().filter(|end| end.channel == channel).map(|end| ChannelEntry::Host {
        at: end.at,
        did: HostDid::Ended { lead: end.lead.clone(), worker: end.worker.clone(), name: end.name.clone() },
    }));
    entries
}

fn started_entries(starts: &[Start], channel: &str) -> Vec<ChannelEntry> {
    let mut entries: Vec<ChannelEntry> = Vec::new();
    for start in starts.iter().filter(|start| start.channel == channel) {
        match entries.last_mut() {
            Some(ChannelEntry::Host { at, did: HostDid::Started { lead, workers } })
                if *lead == start.lead && start.at.saturating_sub(*at) <= START_GROUP =>
            {
                workers.push(start.worker.clone());
            }
            _ => entries.push(ChannelEntry::Host {
                at: start.at,
                did: HostDid::Started { lead: start.lead.clone(), workers: vec![start.worker.clone()] },
            }),
        }
    }
    entries
}

/// A bound terminal's labels, for a test that builds one by hand.
#[cfg(test)]
pub fn labels(profile: &str, channel: &str) -> BTreeMap<String, String> {
    [(PROFILE_LABEL.to_owned(), profile.to_owned()), (CHANNEL_LABEL.to_owned(), channel.to_owned())]
        .into_iter()
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The lead's label for one ended worker: `ended.<worker pane>`.
    fn ended_label(worker: &str) -> String {
        format!("{ENDED_PREFIX}{worker}")
    }

    /// An ended worker's label value: `<started or -> <ended> <name>`, the name
    /// last since it holds a space.
    fn ended_value(started: Option<i64>, at: i64, name: &str) -> String {
        let started = started.map_or_else(|| "-".to_owned(), |started| started.to_string());
        format!("{started} {at} {name}")
    }
    use crate::runtime::fake::{fleet_with, pane as fake_pane, workspace as fake_workspace};
    use crate::runtime::{Episode, RuntimeAgent, RuntimeWorkspace, RuntimeWorktree, Status};

    fn agent(pane: &str) -> RuntimeAgent {
        RuntimeAgent {
            pane_id: pane.into(),
            kind: Some("codex".into()),
            name: None,
            status: Status::Idle,
            completion_seq: None,
            episode: Episode(1),
            interactive_ready: true,
            session: None,
        }
    }

    fn task(id: &str, state: &str, channel: &str) -> TaskThread {
        let json = format!(
            r#"{{"message":{{"id":"{id}","channel":"{channel}","text":"line one\nmore","task":{{"state":"{state}"}}}},"replies":0,"last":null}}"#
        );
        serde_json::from_str(&json).expect("a task")
    }

    #[test]
    fn the_menu_counts_hold_tasks_and_everything_still_in_play() {
        let tasks = vec![
            task("2", "ready", "nails"),
            task("4", "waiting", "nails"),
            task("6", "blocked", "nails"),
            task("8", "claimed", "nails"),
            task("10", "completed", "nails"),
            task("12", "failed", "nails"),
            task("14", "canceled", "nails"),
        ];
        assert_eq!(Counts::of(&tasks, &BTreeSet::new()), Counts { on_hold: 1, in_play: 4 });
        assert_eq!(Counts::of(&[], &BTreeSet::new()), Counts::default());
        let blocked: Vec<String> = tasks.iter().filter(|thread| thread.message.task.as_ref().is_some_and(|task| task.state == "blocked")).map(|thread| thread.message.id.clone()).collect();
        assert_eq!(Counts::of(&tasks, &blocked.into_iter().collect()), Counts { on_hold: 0, in_play: 4 }, "a parked question is in play, not on hold");
    }

    #[test]
    fn a_bound_terminal_is_a_lead_with_no_parent_and_a_worker_with_one() {
        let mut lead = fake_pane("t2", "w1", Some("/home/u/src/nails"));
        lead.labels = labels("codex", "nails");
        let mut worker = fake_pane("t4", "w1", Some("/home/u/src/nails-codex-2"));
        worker.labels = labels("codex-2", "nails");
        worker.parent = Some("t2".into());
        let fleet = fleet_with(
            vec![fake_workspace("w1", "nails", None)],
            vec![lead, worker],
            vec![agent("t2"), agent("t4")],
        );
        let bound = bound(&fleet, "http://127.0.0.1:4100/api/board");
        assert_eq!(
            bound,
            vec![
                Bound { pane: PaneId("t2".into()), profile: "codex".into(), channel: "nails".into(), parent: None, lead: None, goal: None },
                Bound {
                    pane: PaneId("t4".into()),
                    profile: "codex-2".into(),
                    channel: "nails".into(),
                    parent: Some(PaneId("t2".into())),
                    lead: None,
                    goal: None,
                },
            ]
        );
    }

    #[test]
    fn every_goals_lead_leads_beside_the_channels_own() {
        let bound = vec![
            Bound { pane: PaneId("t2".into()), profile: "codex".into(), channel: "nails".into(), parent: None, lead: None, goal: None },
            Bound { pane: PaneId("t1".into()), profile: "hermes".into(), channel: "nails".into(), parent: None, lead: None, goal: Some("40".into()) },
            Bound {
                pane: PaneId("t3".into()),
                profile: "hermes-2".into(),
                channel: "nails".into(),
                parent: Some(PaneId("t1".into())),
                lead: None,
                goal: Some("40".into()),
            },
        ];
        assert_eq!(lead_of("nails", &bound).map(|lead| lead.pane.0.as_str()), Some("t2"), "a goal's lead is not the channel's");
        let view = view(&Directory::default(), "local:user:ada", "ada", &bound);
        let leads: Vec<&str> = view.members.iter().filter(|(_, member)| member.lead).map(|(pane, _)| pane.0.as_str()).collect();
        assert_eq!(leads, ["t1", "t2"], "the worker under the goal's lead is a worker");
    }

    #[test]
    fn a_goal_whose_lead_failed_is_kept_until_it_is_cleared_and_each_change_is_news() {
        let shared = Shared::new();
        let mut feed = shared.subscribe();
        shared.set_unstarted("30", "no workspace serves nails");
        assert_eq!(shared.unstarted().get("30").map(String::as_str), Some("no workspace serves nails"));
        assert!(feed.has_changed().expect("the feed"));
        feed.mark_unchanged();
        assert!(!shared.clear_unstarted("31"), "nothing to clear");
        assert!(!feed.has_changed().expect("the feed"));
        assert!(shared.clear_unstarted("30"));
        assert!(shared.unstarted().is_empty());
        assert!(feed.has_changed().expect("the feed"));
    }

    #[test]
    fn a_hold_belongs_to_the_profile_that_asked() {
        let mut directory = Directory::default();
        directory.channels.insert(
            "nails".into(),
            Cached {
                tasks: vec![task("6", "blocked", "nails"), task("8", "blocked", "nails")],
                read_at: Instant::now(),
            },
        );
        directory.blocks.insert("6".into(), Hold { actor: "local:user:ada+codex-2".into(), at: None });
        directory.blocks.insert("8".into(), Hold { actor: "local:user:ada+claude".into(), at: None });
        let bound = vec![
            Bound { pane: PaneId("t4".into()), profile: "codex-2".into(), channel: "nails".into(), parent: Some(PaneId("t2".into())), lead: None, goal: None },
            Bound { pane: PaneId("t6".into()), profile: "hermes".into(), channel: "nails".into(), parent: None, lead: None, goal: None },
        ];
        let view = view(&directory, "local:user:ada", "ada", &bound);
        assert_eq!(view.members[&PaneId("t4".into())].hold, Some(TaskId("6".into())));
        assert_eq!(view.members[&PaneId("t6".into())].hold, None, "hermes holds nothing");
        assert_eq!(view.counts["nails"], Counts { on_hold: 2, in_play: 2 });

        directory.parked.insert("nails".into(), BTreeSet::from(["6".to_owned()]));
        let parked = super::view(&directory, "local:user:ada", "ada", &bound);
        assert_eq!(parked.members[&PaneId("t4".into())].hold, None, "a parked hard-line question is not in Next before the check-back");
        assert_eq!(parked.counts["nails"], Counts { on_hold: 1, in_play: 2 });
    }

    #[test]
    fn parked_questions_send_the_log_again_only_when_they_change() {
        let shared = Shared::new();
        let mut feed = shared.subscribe();
        assert!(!shared.set_parked("nails", BTreeSet::new()), "nothing parked, nothing known: no change");
        assert!(shared.set_parked("nails", BTreeSet::from(["6".to_owned()])));
        assert!(feed.has_changed().unwrap_or(false), "the log is sent again");
        feed.mark_unchanged();
        assert!(!shared.set_parked("nails", BTreeSet::from(["6".to_owned()])));
        assert!(!feed.has_changed().unwrap_or(true));
        assert!(shared.set_parked("nails", BTreeSet::new()), "the check-back unparked it");
        assert_eq!(shared.parked("nails"), BTreeSet::new());
    }

    #[test]
    fn a_start_this_host_saw_and_the_fleet_carries_is_one_line() {
        let start = |at, worker: &str| Start { at, channel: "nails".into(), lead: PaneId("t2".into()), worker: PaneId(worker.into()) };
        let all = all_starts(vec![start(100, "t4")], vec![start(100, "t4"), start(90, "t3")]);
        assert_eq!(all, vec![start(90, "t3"), start(100, "t4")], "after a restart the fleet's own record fills in, oldest first");
    }

    #[test]
    fn workers_started_together_are_one_quiet_line() {
        let starts = vec![
            Start { at: 100, channel: "nails".into(), lead: PaneId("t2".into()), worker: PaneId("t4".into()) },
            Start { at: 102, channel: "nails".into(), lead: PaneId("t2".into()), worker: PaneId("t6".into()) },
            Start { at: 140, channel: "nails".into(), lead: PaneId("t2".into()), worker: PaneId("t8".into()) },
            Start { at: 141, channel: "other".into(), lead: PaneId("t2".into()), worker: PaneId("t9".into()) },
        ];
        assert_eq!(
            host_entries(&starts, &[], "nails"),
            vec![
                ChannelEntry::Host {
                    at: 100,
                    did: HostDid::Started { lead: PaneId("t2".into()), workers: vec![PaneId("t4".into()), PaneId("t6".into())] },
                },
                ChannelEntry::Host {
                    at: 140,
                    did: HostDid::Started { lead: PaneId("t2".into()), workers: vec![PaneId("t8".into())] },
                },
            ]
        );
    }

    #[test]
    fn an_ended_worker_is_kept_on_its_lead_and_read_back_with_its_start() {
        let mut lead = fake_pane("t2", "w1", None);
        lead.labels = labels("hermes", "nails");
        lead.labels.insert(ended_label("t4"), ended_value(Some(100), 160, "codex 01"));
        lead.labels.insert(ended_label("t6"), ended_value(None, 170, "codex 02"));
        lead.labels.insert(ended_label(""), "1 2 nobody".into());
        lead.labels.insert(ended_label("t8"), "garbled".into());
        let mut unbound = fake_pane("t3", "w1", None);
        unbound.labels.insert(ended_label("t9"), ended_value(Some(1), 2, "codex 03"));
        let fleet = fleet_with(vec![fake_workspace("w1", "nails", None)], vec![lead, unbound], Vec::new());
        let ends = ends_of(&fleet);
        assert_eq!(
            ends,
            vec![
                End { at: 160, channel: "nails".into(), lead: PaneId("t2".into()), worker: PaneId("t4".into()), name: "codex 01".into(), started: Some(100) },
                End { at: 170, channel: "nails".into(), lead: PaneId("t2".into()), worker: PaneId("t6".into()), name: "codex 02".into(), started: None },
            ],
            "only a bound lead's well-formed records count"
        );
        assert_eq!(
            starts_of_ends(&ends),
            vec![Start { at: 100, channel: "nails".into(), lead: PaneId("t2".into()), worker: PaneId("t4".into()) }],
            "a worker whose terminal is gone still has its started line"
        );
    }

    #[test]
    fn an_ended_worker_is_one_quiet_line_in_its_channel() {
        let starts = vec![Start { at: 100, channel: "nails".into(), lead: PaneId("t2".into()), worker: PaneId("t4".into()) }];
        let end = |channel: &str| End {
            at: 160,
            channel: channel.into(),
            lead: PaneId("t2".into()),
            worker: PaneId("t4".into()),
            name: "codex 01".into(),
            started: Some(100),
        };
        assert_eq!(
            host_entries(&starts, &[end("nails"), end("other")], "nails"),
            vec![
                ChannelEntry::Host { at: 100, did: HostDid::Started { lead: PaneId("t2".into()), workers: vec![PaneId("t4".into())] } },
                ChannelEntry::Host {
                    at: 160,
                    did: HostDid::Ended { lead: PaneId("t2".into()), worker: PaneId("t4".into()), name: "codex 01".into() },
                },
            ]
        );
    }

    #[test]
    fn a_joined_agent_that_joined_after_a_lead_is_not_drawn_as_one() {
        let bound = vec![
            Bound { pane: PaneId("t9".into()), profile: "hermes".into(), channel: "nails".into(), parent: None, lead: None, goal: None },
            Bound { pane: PaneId("t5".into()), profile: "codex".into(), channel: "nails".into(), parent: None, lead: Some(false), goal: None },
        ];
        let view = view(&Directory::default(), "local:user:ada", "ada", &bound);
        assert!(view.members[&PaneId("t9".into())].lead, "the older agent keeps the lead");
        assert!(!view.members[&PaneId("t5".into())].lead, "the joiner is a member, not the lead");
    }

    #[test]
    fn a_joiner_is_the_lead_when_the_channel_had_none() {
        let bound = vec![
            Bound { pane: PaneId("t5".into()), profile: "codex".into(), channel: "nails".into(), parent: None, lead: Some(false), goal: None },
            Bound { pane: PaneId("t7".into()), profile: "hermes".into(), channel: "nails".into(), parent: None, lead: Some(true), goal: None },
        ];
        let view = view(&Directory::default(), "local:user:ada", "ada", &bound);
        assert!(view.members[&PaneId("t7".into())].lead);
        assert!(!view.members[&PaneId("t5".into())].lead, "a mark left from a lead that is gone still means not the lead");
    }

    #[test]
    fn a_workspace_channel_comes_from_its_checkout_or_folder_even_with_nobody_bound() {
        let fleet = fleet_with(
            vec![
                RuntimeWorkspace {
                    id: "w1".into(),
                    label: "Agent Terminal".into(),
                    worktree: Some(RuntimeWorktree {
                        repo_key: "/home/u/src/agent-terminal/.git".into(),
                        checkout_path: "/home/u/src/agent-terminal".into(),
                        linked: false,
                    }),
                },
                fake_workspace("w2", "Notes", None),
            ],
            vec![fake_pane("w2:p1", "w2", Some("/home/u/scratch"))],
            Vec::new(),
        );
        let built = crate::fleet::build(&fleet, &crate::fleet::Seen::default(), at_proto::Revision(1));
        assert_eq!(
            crate::board::channel::served(&built.workspaces).into_iter().collect::<Vec<_>>(),
            ["agent-terminal", "scratch"],
            "a workspace herdr names no repo for takes its folder, as the phone is told"
        );
    }

    #[test]
    fn a_channel_read_goes_stale_after_the_floor() {
        let shared = Shared::new();
        assert!(shared.stale("nails"));
        shared.put("nails", Vec::new());
        assert!(!shared.stale("nails"));
    }
}
