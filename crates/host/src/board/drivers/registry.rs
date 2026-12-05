//! What the host knows about its driver workers and the tasks it sent them,
//! and what each line a driver says means for the board. Pure: the manager
//! runs the actions this returns.

use std::collections::{BTreeMap, HashMap};

use at_a2a::{FromDriver, Message, Part, StopReason, TaskId, TaskState, TaskView};

/// One driver worker the host is connected to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Worker {
    pub profile: String,
    pub pane: String,
    pub channel: String,
    pub goal: Option<String>,
    pub kind: String,
    /// The lead's pane.
    pub lead: String,
    /// The lead's checkout, which the worker's commits are counted against.
    pub lead_cwd: String,
    pub busy: Option<TaskId>,
    /// Which connection to its driver is current: a reader of an older one
    /// acts on nothing.
    pub conn: u64,
    /// When it last became idle, in the registry's own order rather than a
    /// time: only which worker has waited longest matters.
    pub idle_since: u64,
}

/// A task the host sent a worker, as the host last knew it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Record {
    pub task: TaskId,
    pub worker: String,
    pub state: TaskState,
    pub reply: Option<String>,
    /// The leads waiting on it now.
    pub waiters: usize,
    /// Whether a waiter had the task's end, so its feed event rings nobody.
    pub collected: bool,
    /// What the board has not been told yet of how the task ended here.
    pub owed: Option<Owed>,
    /// Whether the reply of an owed completion is in the task's thread.
    pub replied: bool,
    /// Whether a board write of what is owed is under way.
    pub settling: bool,
}

/// How a task ended here, for the board. Kept until a write of it succeeds:
/// a task the board still shows claimed is sent again once its claim runs out.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Owed {
    /// `answer` is the turn's last message, which the task's result is read from.
    Complete { profile: String, reply: String, answer: String, lead_cwd: String },
    /// The guard stopped the turn at hard line `line`: the reply is the ask.
    Hold { profile: String, reply: String, line: String },
    Fail { profile: String, reason: String },
    Cancel { by: String },
}

impl Owed {
    /// The state the board is told: a hold leaves the task waiting on the person.
    pub fn ends_as(&self) -> TaskState {
        match self {
            Self::Complete { .. } => TaskState::Completed,
            Self::Hold { .. } => TaskState::InputRequired,
            Self::Fail { .. } => TaskState::Failed,
            Self::Cancel { .. } => TaskState::Canceled,
        }
    }
}

/// What the manager does with the board after a driver spoke.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    Complete { profile: String, task: TaskId, reply: String },
    Fail { profile: String, task: TaskId, reason: String },
    /// Put the task on hold for the person at a hard line.
    Hold { profile: String, task: TaskId },
    Release { profile: String, task: TaskId },
    /// The task's record changed: whoever waits on it reads it again.
    Woke(TaskId),
}

#[derive(Debug, Default)]
pub struct Registry {
    workers: BTreeMap<String, Worker>,
    records: HashMap<TaskId, Record>,
    clock: u64,
}

pub fn ended(state: TaskState) -> bool {
    matches!(state, TaskState::Completed | TaskState::Failed | TaskState::Canceled)
}

impl Registry {
    fn tick(&mut self) -> u64 {
        self.clock += 1;
        self.clock
    }

    /// A worker that is busy keeps its task; an idle one joins as the most
    /// recently idle.
    pub fn add(&mut self, mut worker: Worker) {
        worker.idle_since = self.tick();
        if let Some(task) = worker.busy.clone() {
            let profile = worker.profile.clone();
            self.records.entry(task.clone()).or_insert_with(|| Record {
                task,
                worker: profile,
                state: TaskState::Working,
                reply: None,
                waiters: 0,
                collected: false,
                owed: None,
                replied: false,
                settling: false,
            });
        }
        self.workers.insert(worker.profile.clone(), worker);
    }

    /// Like [`Registry::add`], with the state the driver said its open task is in.
    pub fn add_open(&mut self, worker: Worker, state: TaskState) {
        let task = worker.busy.clone();
        self.add(worker);
        if let Some(record) = task.and_then(|task| self.records.get_mut(&task)) {
            if !ended(record.state) {
                record.state = state;
            }
        }
    }

    pub fn remove(&mut self, profile: &str) -> Option<Worker> {
        self.workers.remove(profile)
    }

    pub fn worker(&self, profile: &str) -> Option<&Worker> {
        self.workers.get(profile)
    }

    pub fn knows(&self, profile: &str) -> bool {
        self.workers.contains_key(profile)
    }

    /// Whether `conn` is the connection `profile` is reached on now.
    pub fn current(&self, profile: &str, conn: u64) -> bool {
        self.workers.get(profile).is_some_and(|worker| worker.conn == conn)
    }

    /// An idle worker of the channel for a task of `goal`: only a goal's own
    /// workers take its tasks, as only its terminals take its notes. Of
    /// those, the one idle longest.
    pub fn idle_in(&self, channel: &str, goal: Option<&str>, kind: Option<&str>) -> Option<&Worker> {
        self.workers
            .values()
            .filter(|worker| worker.busy.is_none() && worker.channel == channel)
            .filter(|worker| worker.goal.as_deref() == goal)
            .filter(|worker| kind.is_none_or(|kind| worker.kind == kind))
            .min_by_key(|worker| worker.idle_since)
    }

    /// Hold an idle `profile` for `task` while its claim is on its way, so a
    /// second pass cannot pick it for another. `false` when it is busy or unknown.
    pub fn reserve(&mut self, profile: &str, task: &TaskId) -> bool {
        match self.workers.get_mut(profile) {
            Some(worker) if worker.busy.is_none() => {
                worker.busy = Some(task.clone());
                true
            }
            _ => false,
        }
    }

    /// The claim for a reserved `task` was refused: `profile` is idle again.
    pub fn unreserve(&mut self, profile: &str, task: &TaskId) {
        self.idle(profile, task);
    }

    /// `task` went to `profile`: it is busy with it, and the task is working.
    pub fn sent(&mut self, profile: &str, task: &TaskId) {
        if let Some(worker) = self.workers.get_mut(profile) {
            worker.busy = Some(task.clone());
        }
        let record = self.records.entry(task.clone()).or_insert_with(|| Record {
            task: task.clone(),
            worker: profile.to_owned(),
            state: TaskState::Working,
            reply: None,
            waiters: 0,
            collected: false,
            owed: None,
            replied: false,
            settling: false,
        });
        record.worker = profile.to_owned();
        record.state = TaskState::Working;
        record.reply = None;
        record.collected = false;
        record.owed = None;
        record.replied = false;
    }

    pub fn view(&self, task: &TaskId) -> Option<TaskView> {
        self.records.get(task).map(|record| TaskView {
            task: record.task.clone(),
            state: record.state,
            worker: Some(record.worker.clone()),
            reply: record.reply.clone(),
        })
    }

    /// `false` when the task is not one the host sent.
    pub fn watch(&mut self, task: &TaskId) -> bool {
        match self.records.get_mut(task) {
            Some(record) => {
                record.waiters += 1;
                true
            }
            None => false,
        }
    }

    pub fn unwatch(&mut self, task: &TaskId) {
        if let Some(record) = self.records.get_mut(task) {
            record.waiters = record.waiters.saturating_sub(1);
        }
    }

    /// The view a waiter returns, read in the same step that stops it
    /// counting: an end between the two would be collected by nobody.
    pub fn take_view_and_unwatch(&mut self, task: &TaskId) -> Option<TaskView> {
        self.unwatch(task);
        self.view(task)
    }

    /// A waiter left without its answer (its lead hung up). When it was the
    /// last and the task ended meanwhile, nobody collected that end.
    pub fn abandon(&mut self, task: &TaskId) {
        self.unwatch(task);
        if let Some(record) = self.records.get_mut(task) {
            if record.waiters == 0 && ended(record.state) {
                record.collected = false;
            }
        }
    }

    pub fn collected(&self, task: &TaskId) -> bool {
        self.records.get(task).is_some_and(|record| record.collected)
    }

    /// `by` cancelled the task, which the board is owed; `false` when it had
    /// ended already.
    pub fn cancelled(&mut self, task: &TaskId, by: &str) -> bool {
        if !self.end(task, TaskState::Canceled, None) {
            return false;
        }
        self.owe(task, Owed::Cancel { by: by.to_owned() });
        true
    }

    fn owe(&mut self, task: &TaskId, owed: Owed) {
        if let Some(record) = self.records.get_mut(task) {
            record.owed = Some(owed);
            record.replied = false;
        }
    }

    /// Whether the board has not been told yet how the task ended here.
    /// Whether a worker is busy with `task` now: a turn of it runs, or waits
    /// on a question inside that turn. A task held at a hard line ended its
    /// turn, so it is not, though its record still reads input-required.
    pub fn running(&self, task: &TaskId) -> bool {
        self.workers.values().any(|worker| worker.busy.as_ref() == Some(task))
    }

    pub fn owes(&self, task: &TaskId) -> bool {
        self.records.get(task).is_some_and(|record| record.owed.is_some())
    }

    #[cfg(test)]
    pub(crate) fn settling(&self, task: &TaskId) -> bool {
        self.records.get(task).is_some_and(|record| record.settling)
    }

    /// What is owed for `task`, with whether its reply is posted, taken by
    /// one writer at a time: `None` when nothing is, or a write is under way.
    pub fn take_owed(&mut self, task: &TaskId) -> Option<(Owed, bool)> {
        let record = self.records.get_mut(task).filter(|record| !record.settling)?;
        let owed = record.owed.clone()?;
        record.settling = true;
        Some((owed, record.replied))
    }

    /// The owed completion's reply is in the thread: a retry posts no second.
    pub fn replied(&mut self, task: &TaskId) {
        if let Some(record) = self.records.get_mut(task) {
            record.replied = true;
        }
    }

    /// The write that took what is owed is over; when it `paid`, nothing is.
    pub fn settled(&mut self, task: &TaskId, paid: bool) {
        if let Some(record) = self.records.get_mut(task) {
            record.settling = false;
            if paid {
                record.owed = None;
            }
        }
    }

    pub fn on_driver(&mut self, profile: &str, msg: FromDriver) -> Vec<Action> {
        match msg {
            FromDriver::Ready { .. } => Vec::new(),
            FromDriver::Status { task, state } => self.status(&task, state),
            FromDriver::Asked { task, .. } => self.status(&task, TaskState::InputRequired),
            FromDriver::AnswerRefused { task, .. } => {
                if self.records.contains_key(&task) {
                    vec![Action::Woke(task)]
                } else {
                    Vec::new()
                }
            }
            FromDriver::TurnEnded { task, stop, reply } => self.turn_ended(profile, task, stop, &reply),
            FromDriver::Refused { task, .. } => self.refused(profile, task),
            FromDriver::Exited { reason } => self.exited(profile, &reason),
        }
    }

    fn status(&mut self, task: &TaskId, state: TaskState) -> Vec<Action> {
        match self.records.get_mut(task) {
            Some(record) if !ended(record.state) => {
                record.state = state;
                vec![Action::Woke(task.clone())]
            }
            _ => Vec::new(),
        }
    }

    /// Moves a record that has not ended to `state`; a waiter collects it now,
    /// before any board write runs.
    fn end(&mut self, task: &TaskId, state: TaskState, reply: Option<String>) -> bool {
        let Some(record) = self.records.get_mut(task) else { return false };
        if ended(record.state) {
            return false;
        }
        record.state = state;
        if reply.is_some() {
            record.reply = reply;
        }
        if record.waiters > 0 {
            record.collected = true;
        }
        true
    }

    fn idle(&mut self, profile: &str, task: &TaskId) {
        let tick = self.tick();
        if let Some(worker) = self.workers.get_mut(profile).filter(|worker| worker.busy.as_ref() == Some(task)) {
            worker.busy = None;
            worker.idle_since = tick;
        }
    }

    fn turn_ended(&mut self, profile: &str, task: TaskId, stop: StopReason, reply: &Message) -> Vec<Action> {
        self.idle(profile, &task);
        let lead_cwd = self.workers.get(profile).map(|worker| worker.lead_cwd.clone()).unwrap_or_default();
        // A turn whose start this host never saw (a host restarted while it
        // ran, and the driver held its end) is still this worker's to settle.
        self.records.entry(task.clone()).or_insert_with(|| Record {
            task: task.clone(),
            worker: profile.to_owned(),
            state: TaskState::Working,
            reply: None,
            waiters: 0,
            collected: false,
            owed: None,
            replied: false,
            settling: false,
        });
        let text = text_of(reply);
        let (state, action) = match stop {
            StopReason::EndTurn | StopReason::MaxTokens => (
                TaskState::Completed,
                Some(Action::Complete { profile: profile.to_owned(), task: task.clone(), reply: text.clone() }),
            ),
            StopReason::Cancelled => (TaskState::Canceled, None),
            StopReason::Refused | StopReason::Exited => (
                TaskState::Failed,
                Some(Action::Fail { profile: profile.to_owned(), task: task.clone(), reason: format!("the turn stopped: {}", stop_name(stop)) }),
            ),
        };
        if !self.end(&task, state, Some(text.clone())) {
            return Vec::new();
        }
        match &action {
            Some(Action::Complete { profile, .. }) => {
                self.owe(&task, Owed::Complete { profile: profile.clone(), reply: text, answer: answer_of(reply), lead_cwd });
            }
            Some(Action::Fail { profile, reason, .. }) => self.owe(&task, Owed::Fail { profile: profile.clone(), reason: reason.clone() }),
            Some(Action::Release { .. } | Action::Hold { .. } | Action::Woke(_)) | None => {}
        }
        let mut actions: Vec<Action> = action.into_iter().collect();
        actions.push(Action::Woke(task));
        actions
    }

    /// A turn that ended after the guard refused one of its commands: the
    /// task waits on the person, not done, with the reply as the ask. A
    /// waiter returns on it as on any question.
    pub fn held(&mut self, profile: &str, task: TaskId, line: &str, reply: &Message) -> Vec<Action> {
        self.idle(profile, &task);
        let record = self.records.entry(task.clone()).or_insert_with(|| Record {
            task: task.clone(),
            worker: profile.to_owned(),
            state: TaskState::Working,
            reply: None,
            waiters: 0,
            collected: false,
            owed: None,
            replied: false,
            settling: false,
        });
        if ended(record.state) {
            return Vec::new();
        }
        let text = text_of(reply);
        record.state = TaskState::InputRequired;
        record.reply = Some(text.clone());
        self.owe(&task, Owed::Hold { profile: profile.to_owned(), reply: text, line: line.to_owned() });
        vec![Action::Hold { profile: profile.to_owned(), task: task.clone() }, Action::Woke(task)]
    }

    /// The driver would not take the task: it goes back to the board.
    fn refused(&mut self, profile: &str, task: TaskId) -> Vec<Action> {
        self.idle(profile, &task);
        match self.records.get_mut(&task) {
            Some(record) if !ended(record.state) => {
                record.state = TaskState::Submitted;
                vec![Action::Release { profile: profile.to_owned(), task: task.clone() }, Action::Woke(task)]
            }
            _ => Vec::new(),
        }
    }

    fn exited(&mut self, profile: &str, reason: &str) -> Vec<Action> {
        self.end_worker(profile, &format!("the driver exited: {reason}"))
    }

    /// Forget `profile`; the task it was busy with goes back to the board,
    /// failed by nobody.
    pub fn give_back(&mut self, profile: &str) -> Vec<Action> {
        let busy = self.workers.get(profile).and_then(|worker| worker.busy.clone());
        let actions = busy.map(|task| self.refused(profile, task)).unwrap_or_default();
        self.remove(profile);
        actions
    }

    /// Forget `profile`; the task it was busy with fails with `reason`.
    pub fn end_worker(&mut self, profile: &str, reason: &str) -> Vec<Action> {
        let Some(worker) = self.remove(profile) else { return Vec::new() };
        let Some(task) = worker.busy else { return Vec::new() };
        if !self.end(&task, TaskState::Failed, None) {
            return Vec::new();
        }
        self.owe(&task, Owed::Fail { profile: profile.to_owned(), reason: reason.to_owned() });
        vec![Action::Fail { profile: profile.to_owned(), task: task.clone(), reason: reason.to_owned() }, Action::Woke(task)]
    }
}

fn text_of(message: &Message) -> String {
    message
        .parts
        .iter()
        .filter_map(|part| match part {
            Part::Text { text } => Some(text.as_str()),
            Part::Data { .. } => None,
        })
        .collect::<Vec<_>>()
        .join("\n\n")
}

/// A driver puts a turn's last message in the reply's last text part.
fn answer_of(message: &Message) -> String {
    message
        .parts
        .iter()
        .rev()
        .find_map(|part| match part {
            Part::Text { text } => Some(text.clone()),
            Part::Data { .. } => None,
        })
        .unwrap_or_default()
}

fn stop_name(stop: StopReason) -> &'static str {
    match stop {
        StopReason::EndTurn => "end_turn",
        StopReason::Cancelled => "cancelled",
        StopReason::Refused => "refused",
        StopReason::MaxTokens => "max_tokens",
        StopReason::Exited => "exited",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_a2a::Role;

    fn worker(profile: &str, channel: &str, goal: Option<&str>, kind: &str) -> Worker {
        Worker {
            profile: profile.into(),
            pane: format!("p-{profile}"),
            channel: channel.into(),
            goal: goal.map(str::to_owned),
            kind: kind.into(),
            lead: "lead".into(),
            lead_cwd: "/src/a".into(),
            busy: None,
            conn: 0,
            idle_since: 0,
        }
    }

    fn tid(id: &str) -> TaskId {
        TaskId(id.into())
    }

    fn turn_ended(task: &str, stop: StopReason, text: &str) -> FromDriver {
        FromDriver::TurnEnded {
            task: tid(task),
            stop,
            reply: Message {
                message_id: "m".into(),
                task: tid(task),
                role: Role::Agent,
                parts: vec![Part::Text { text: text.into() }],
            },
        }
    }

    fn reply(task: &str, text: &str) -> Message {
        match turn_ended(task, StopReason::EndTurn, text) {
            FromDriver::TurnEnded { reply, .. } => reply,
            _ => unreachable!("turn_ended makes a TurnEnded"),
        }
    }

    #[test]
    fn a_worker_given_back_releases_its_task_and_fails_none() {
        let mut registry = Registry::default();
        registry.add(worker("hermes-2", "greet", Some("40"), "hermes"));
        let task = TaskId("812".into());
        registry.sent("hermes-2", &task);
        assert_eq!(
            registry.give_back("hermes-2"),
            vec![Action::Release { profile: "hermes-2".into(), task: task.clone() }, Action::Woke(task.clone())]
        );
        assert!(!registry.knows("hermes-2") && !registry.owes(&task));
        assert_eq!(registry.view(&task).map(|view| view.state), Some(TaskState::Submitted));
    }

    #[test]
    fn a_turn_the_guard_stopped_holds_the_task_instead_of_completing_it() {
        let mut registry = Registry::default();
        registry.add(worker("w1", "ch", None, "hermes"));
        registry.sent("w1", &tid("53"));
        assert!(registry.watch(&tid("53")));
        let actions = registry.held("w1", tid("53"), "force-push", &reply("53", "I need to force-push"));
        assert_eq!(actions, vec![Action::Hold { profile: "w1".into(), task: tid("53") }, Action::Woke(tid("53"))]);
        let view = registry.view(&tid("53")).expect("known");
        assert_eq!((view.state, view.reply.as_deref()), (TaskState::InputRequired, Some("I need to force-push")));
        assert!(!registry.collected(&tid("53")), "nothing ended, so no Done ring is owed or spared");
        assert_eq!(registry.idle_in("ch", None, None).map(|w| w.profile.as_str()), Some("w1"), "the worker is free for the answer");
        assert!(matches!(registry.take_owed(&tid("53")), Some((Owed::Hold { line, .. }, false)) if line == "force-push"));
    }

    #[test]
    fn a_held_task_is_not_running_but_an_asked_one_is() {
        let mut registry = Registry::default();
        registry.add(worker("w1", "ch", None, "hermes"));
        registry.sent("w1", &tid("53"));
        assert!(registry.running(&tid("53")));
        registry.held("w1", tid("53"), "force-push", &reply("53", "I need to force-push"));
        assert!(!registry.running(&tid("53")), "its turn is over: the answer may go to it again");
        registry.sent("w1", &tid("54"));
        registry.on_driver("w1", FromDriver::Asked { task: tid("54"), question: at_a2a::Question { id: "q1".into(), title: "Run ls?".into(), options: Vec::new() } });
        assert!(registry.running(&tid("54")), "a question inside a turn keeps the turn");
    }

    #[test]
    fn a_hold_for_a_task_that_ended_holds_nothing() {
        let mut registry = Registry::default();
        registry.add(worker("w1", "ch", None, "hermes"));
        registry.sent("w1", &tid("53"));
        registry.on_driver("w1", turn_ended("53", StopReason::EndTurn, "done"));
        assert!(registry.held("w1", tid("53"), "force-push", &reply("53", "again")).is_empty());
    }

    #[test]
    fn end_turn_completes_the_busy_task() {
        let mut registry = Registry::default();
        registry.add(worker("w1", "ch", None, "hermes"));
        registry.sent("w1", &tid("7"));
        assert!(registry.idle_in("ch", None, None).is_none(), "busy");
        assert!(registry.watch(&tid("7")));
        let actions = registry.on_driver("w1", turn_ended("7", StopReason::EndTurn, "pong"));
        assert_eq!(
            actions,
            vec![Action::Complete { profile: "w1".into(), task: tid("7"), reply: "pong".into() }, Action::Woke(tid("7"))]
        );
        let view = registry.view(&tid("7")).expect("known");
        assert_eq!((view.state, view.reply.as_deref(), view.worker.as_deref()), (TaskState::Completed, Some("pong"), Some("w1")));
        assert!(registry.collected(&tid("7")), "a waiter had it before the board did");
        assert_eq!(registry.idle_in("ch", None, None).map(|w| w.profile.as_str()), Some("w1"));

        registry.sent("w1", &tid("8"));
        let actions = registry.on_driver("w1", turn_ended("8", StopReason::MaxTokens, "long"));
        assert!(matches!(actions.first(), Some(Action::Complete { .. })), "{actions:?}");
        assert!(!registry.collected(&tid("8")), "nobody waited");
    }

    #[test]
    fn an_end_is_owed_to_the_board_until_a_write_of_it_succeeds() {
        let mut registry = Registry::default();
        registry.add(Worker { lead_cwd: "/src/a".into(), ..worker("w1", "ch", None, "hermes") });
        registry.sent("w1", &tid("7"));
        assert!(!registry.owes(&tid("7")), "a working task owes nothing");
        registry.on_driver("w1", turn_ended("7", StopReason::EndTurn, "pong"));
        let complete = Owed::Complete { profile: "w1".into(), reply: "pong".into(), answer: "pong".into(), lead_cwd: "/src/a".into() };
        assert_eq!(registry.take_owed(&tid("7")), Some((complete.clone(), false)));
        assert_eq!(registry.take_owed(&tid("7")), None, "one writer at a time");
        registry.replied(&tid("7"));
        registry.settled(&tid("7"), false);
        assert!(registry.owes(&tid("7")), "a failed write leaves it owed");
        assert_eq!(registry.take_owed(&tid("7")), Some((complete, true)), "the reply is not posted twice");
        registry.settled(&tid("7"), true);
        assert!(!registry.owes(&tid("7")));
        assert_eq!(registry.take_owed(&tid("7")), None);

        registry.sent("w1", &tid("8"));
        assert!(registry.cancelled(&tid("8"), "lead-1"));
        assert_eq!(registry.take_owed(&tid("8")), Some((Owed::Cancel { by: "lead-1".into() }, false)));
        registry.settled(&tid("8"), false);
        assert!(!registry.cancelled(&tid("8"), "lead-2"), "cancelled once");
        assert!(registry.owes(&tid("8")), "and still owed to the board");

        registry.sent("w1", &tid("9"));
        registry.end_worker("w1", "worker ended");
        assert_eq!(registry.take_owed(&tid("9")), Some((Owed::Fail { profile: "w1".into(), reason: "worker ended".into() }, false)));
        registry.add(worker("w1", "ch", None, "hermes"));
        registry.sent("w1", &tid("9"));
        assert!(!registry.owes(&tid("9")), "a task sent again owes nothing yet");
    }

    #[test]
    fn exited_fails_the_busy_task_and_drops_the_worker() {
        let mut registry = Registry::default();
        registry.add(worker("w1", "ch", None, "hermes"));
        registry.sent("w1", &tid("7"));
        let actions = registry.on_driver("w1", FromDriver::Exited { reason: "driver socket closed".into() });
        assert_eq!(
            actions,
            vec![
                Action::Fail { profile: "w1".into(), task: tid("7"), reason: "the driver exited: driver socket closed".into() },
                Action::Woke(tid("7")),
            ]
        );
        assert!(!registry.knows("w1"));
        assert_eq!(registry.view(&tid("7")).map(|view| view.state), Some(TaskState::Failed));

        // The turn's own end came first: the task fails once, and the exit only drops the worker.
        registry.add(worker("w2", "ch", None, "hermes"));
        registry.sent("w2", &tid("9"));
        let first = registry.on_driver("w2", turn_ended("9", StopReason::Exited, ""));
        assert_eq!(
            first,
            vec![Action::Fail { profile: "w2".into(), task: tid("9"), reason: "the turn stopped: exited".into() }, Action::Woke(tid("9"))]
        );
        assert!(registry.on_driver("w2", FromDriver::Exited { reason: "gone".into() }).is_empty());
        assert!(!registry.knows("w2"));
        assert!(registry.on_driver("w2", FromDriver::Exited { reason: "again".into() }).is_empty());
    }

    #[test]
    fn refused_send_releases() {
        let mut registry = Registry::default();
        registry.add(worker("w1", "ch", None, "hermes"));
        registry.sent("w1", &tid("7"));
        let actions = registry.on_driver("w1", FromDriver::Refused { task: tid("7"), reason: "busy with task 6".into() });
        assert_eq!(actions, vec![Action::Release { profile: "w1".into(), task: tid("7") }, Action::Woke(tid("7"))]);
        assert_eq!(registry.view(&tid("7")).map(|view| view.state), Some(TaskState::Submitted));
        assert!(registry.worker("w1").is_some_and(|w| w.busy.is_none()));
        assert!(registry.on_driver("w1", FromDriver::Refused { task: tid("unknown"), reason: "r".into() }).is_empty());
    }

    #[test]
    fn a_reserved_worker_is_not_idle_and_a_refused_claim_frees_it() {
        let mut registry = Registry::default();
        registry.add(worker("w1", "ch", None, "hermes"));
        assert!(registry.reserve("w1", &tid("7")));
        assert!(registry.idle_in("ch", None, None).is_none(), "a claim on its way holds it");
        assert!(!registry.reserve("w1", &tid("8")), "one task at a time");
        assert!(!registry.reserve("nobody", &tid("8")));
        assert!(registry.view(&tid("7")).is_none(), "nothing was sent yet");
        registry.unreserve("w1", &tid("7"));
        assert_eq!(registry.idle_in("ch", None, None).map(|w| w.profile.as_str()), Some("w1"));
        registry.unreserve("w1", &tid("8"));
        assert!(registry.reserve("w1", &tid("8")));
        registry.unreserve("w1", &tid("7"));
        assert!(registry.idle_in("ch", None, None).is_none(), "freeing another task's hold frees nothing");
    }

    #[test]
    fn idle_in_prefers_the_goal_then_the_longest_idle() {
        let mut registry = Registry::default();
        registry.add(worker("other-goal", "ch", Some("40"), "hermes"));
        registry.add(worker("no-goal", "ch", None, "hermes"));
        registry.add(worker("goal-a", "ch", Some("41"), "hermes"));
        registry.add(worker("goal-b", "ch", Some("41"), "agy"));
        registry.add(worker("elsewhere", "other", Some("41"), "hermes"));
        let picked = |registry: &Registry, goal, kind| registry.idle_in("ch", goal, kind).map(|w| w.profile.clone());
        assert_eq!(picked(&registry, Some("41"), None).as_deref(), Some("goal-a"), "the goal's own, idle longest");
        assert_eq!(picked(&registry, Some("41"), Some("agy")).as_deref(), Some("goal-b"));
        assert_eq!(picked(&registry, None, None).as_deref(), Some("no-goal"), "another goal's worker is never picked");
        assert_eq!(picked(&registry, Some("42"), None), None);

        // goal-a takes a task and finishes it: goal-b has now waited longer.
        registry.sent("goal-a", &tid("1"));
        assert_eq!(picked(&registry, Some("41"), None).as_deref(), Some("goal-b"));
        registry.on_driver("goal-a", turn_ended("1", StopReason::EndTurn, "ok"));
        assert_eq!(picked(&registry, Some("41"), None).as_deref(), Some("goal-b"));
    }

    #[test]
    fn a_turn_end_for_a_settled_task_settles_nothing() {
        let mut registry = Registry::default();
        registry.add(worker("w1", "ch", None, "hermes"));
        registry.sent("w1", &tid("7"));
        assert_eq!(registry.on_driver("w1", turn_ended("7", StopReason::EndTurn, "pong")).len(), 2);
        assert!(registry.on_driver("w1", turn_ended("7", StopReason::EndTurn, "pong")).is_empty(), "a replay settles nothing");
        assert!(registry.on_driver("w1", turn_ended("7", StopReason::Exited, "")).is_empty());
        assert_eq!(registry.view(&tid("7")).map(|view| view.state), Some(TaskState::Completed));

        // A cancel settled it first: the cancelled turn's end only wakes nobody.
        registry.sent("w1", &tid("8"));
        assert!(registry.cancelled(&tid("8"), "lead"));
        assert!(registry.on_driver("w1", turn_ended("8", StopReason::Cancelled, "")).is_empty());
        assert_eq!(registry.view(&tid("8")).map(|view| view.state), Some(TaskState::Canceled));
        assert!(registry.worker("w1").is_some_and(|w| w.busy.is_none()), "the worker is free again");
        assert!(registry.on_driver("w1", FromDriver::Status { task: tid("8"), state: TaskState::Working }).is_empty());

        // A held turn end for a task this registry never sent is the worker's to settle once.
        let actions = registry.on_driver("w1", turn_ended("9", StopReason::EndTurn, "late"));
        assert!(matches!(actions.first(), Some(Action::Complete { task, .. }) if task == &tid("9")), "{actions:?}");
        assert!(registry.on_driver("w1", turn_ended("9", StopReason::EndTurn, "late")).is_empty());
    }

    #[test]
    fn a_waiter_that_left_before_the_end_collects_nothing() {
        let mut registry = Registry::default();
        registry.add(worker("w1", "ch", None, "hermes"));
        registry.sent("w1", &tid("7"));
        assert!(registry.watch(&tid("7")));
        let view = registry.take_view_and_unwatch(&tid("7")).expect("known");
        assert_eq!(view.state, TaskState::Working);
        registry.on_driver("w1", turn_ended("7", StopReason::EndTurn, "pong"));
        assert!(!registry.collected(&tid("7")), "the waiter returned working: the Done ring still owes the lead");

        // A waiter woken by the end that hung up before reading it delivered nothing.
        registry.sent("w1", &tid("8"));
        assert!(registry.watch(&tid("8")));
        registry.on_driver("w1", turn_ended("8", StopReason::EndTurn, "pong"));
        assert!(registry.collected(&tid("8")));
        registry.abandon(&tid("8"));
        assert!(!registry.collected(&tid("8")));
    }

    #[test]
    fn a_turn_end_after_a_cancel_settles_nothing() {
        let mut registry = Registry::default();
        registry.add(worker("w1", "ch", None, "hermes"));
        registry.sent("w1", &tid("7"));
        assert!(registry.cancelled(&tid("7"), "lead"));
        assert!(!registry.cancelled(&tid("7"), "lead"), "cancelled once");
        assert!(registry.on_driver("w1", turn_ended("7", StopReason::EndTurn, "pong")).is_empty(), "no complete on a canceled task");
        assert_eq!(registry.view(&tid("7")).map(|view| view.state), Some(TaskState::Canceled));
        registry.sent("w1", &tid("8"));
        registry.on_driver("w1", turn_ended("8", StopReason::EndTurn, "pong"));
        assert!(!registry.cancelled(&tid("8"), "lead"), "an ended task is not cancelled");
        assert_eq!(registry.view(&tid("8")).map(|view| view.state), Some(TaskState::Completed));
    }

    #[test]
    fn ending_a_busy_worker_fails_its_task() {
        let mut registry = Registry::default();
        registry.add(worker("w1", "ch", None, "hermes"));
        registry.sent("w1", &tid("7"));
        assert_eq!(
            registry.end_worker("w1", "worker ended"),
            vec![Action::Fail { profile: "w1".into(), task: tid("7"), reason: "worker ended".into() }, Action::Woke(tid("7"))]
        );
        assert!(!registry.knows("w1"));
        registry.add(worker("w2", "ch", None, "hermes"));
        assert!(registry.end_worker("w2", "worker ended").is_empty(), "an idle worker just goes");
        assert!(!registry.current("w2", 0));
    }

    #[test]
    fn only_the_current_connection_is_current() {
        let mut registry = Registry::default();
        registry.add(Worker { conn: 1, ..worker("w1", "ch", None, "hermes") });
        assert!(registry.current("w1", 1));
        registry.add(Worker { conn: 2, ..worker("w1", "ch", None, "hermes") });
        assert!(!registry.current("w1", 1));
        assert!(registry.current("w1", 2));
    }

    #[test]
    fn status_and_questions_change_the_state_only() {
        let mut registry = Registry::default();
        registry.add(worker("w1", "ch", None, "hermes"));
        registry.sent("w1", &tid("7"));
        let question = at_a2a::Question { id: "q1".into(), title: "Run ls?".into(), options: Vec::new() };
        assert_eq!(registry.on_driver("w1", FromDriver::Asked { task: tid("7"), question }), vec![Action::Woke(tid("7"))]);
        assert_eq!(registry.view(&tid("7")).map(|view| view.state), Some(TaskState::InputRequired));
        let refused = FromDriver::AnswerRefused { task: tid("7"), question: "q1".into(), reason: "no".into() };
        assert_eq!(registry.on_driver("w1", refused), vec![Action::Woke(tid("7"))]);
        assert_eq!(registry.view(&tid("7")).map(|view| view.state), Some(TaskState::InputRequired), "unchanged");
        assert_eq!(
            registry.on_driver("w1", FromDriver::Status { task: tid("7"), state: TaskState::Working }),
            vec![Action::Woke(tid("7"))]
        );
        assert!(registry.on_driver("w1", FromDriver::Status { task: tid("x"), state: TaskState::Working }).is_empty());
        assert!(!registry.watch(&tid("x")));
    }
}
