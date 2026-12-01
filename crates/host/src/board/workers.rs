//! Which waiting tasks need a worker the host starts, and under what.
//!
//! A ready task nobody can take sits in the doorbell's channel queue until a
//! terminal of its kind goes idle there. When the channel's lead cannot take
//! it — every terminal of that kind is working, or there is none — the host
//! starts one worker for it in a tree of its own. This module is the decision
//! and nothing else, so every rule is a unit test; `glue` is the I/O.
//!
//! The rules:
//!
//! - a task's lead is its goal's lead (the bound terminal without a parent
//!   whose `goal` label names that goal), or for a task of no goal the
//!   channel's lead (one without a parent or a goal); a worker hangs under its
//!   lead as a child, so a child never leads, and carries its lead's goal;
//! - no worker starts for a task with no lead, or whose lead's kind is
//!   unknown (nothing says what harness to start);
//! - the kind is the task's `agent=` label when `launch` knows that harness,
//!   else the lead's;
//! - no cap on workers: every ready task nobody can take gets its own at once
//!   (the cap of three was removed for throughput, goal #4251);
//! - one start per waiting task, ever: a task claimed meanwhile cancels no
//!   start already made and starts no second one. A driver start that
//!   failed is the exception: its task may start one again after a wait.
//!
//! And when a worker ends ([`retirable`]): its program is gone and it holds no
//! task, or it is idle, holds no task, is owed
//! no ring, has finished at least one task as its actor, and a lead is there
//! to have its branch: the one that started it, else its goal's lead, else the
//! channel's (every lead works in the channel's checkout, which shares the
//! repo). Whether its tree is clean is git's to say, and so is whether the
//! lead's checkout has all its work (`worktree::absorbed`): that only decides
//! whether its tree and branch go with it, so neither is decided here.

use std::collections::BTreeSet;

use crate::board::doorbell::{Note, Terminal};
use crate::runtime::Status;

/// One worker to start: its channel, harness and model, the lead it hangs
/// under, the task whose note it will take, and the goal it works for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Start {
    pub channel: String,
    pub kind: String,
    pub lead: String,
    pub task: String,
    pub goal: Option<String>,
    /// The model and effort chosen with `kind`, in the same read of the settings.
    pub model: Option<at_harness::models::Model>,
    pub effort: Option<String>,
}

/// The starts this run already made: what must never be started twice while
/// its note keeps waiting, booted or not.
#[derive(Debug, Default, Clone)]
pub struct Ledger {
    made: Vec<(String, String)>,
    /// Starts that failed and may be made again once their time comes.
    retry_at: Vec<((String, String), std::time::Instant)>,
}

impl Ledger {
    /// A driver start that failed: its task may start a worker again once
    /// `after` has passed, rather than wait for a host restart. Waiting at
    /// all keeps a start that fails at once from making a tree every tick.
    pub fn failed(&mut self, start: &Start, after: std::time::Duration) {
        let key = (start.channel.clone(), start.task.clone());
        self.made.retain(|made| made != &key);
        self.retry_at.retain(|(retried, _)| retried != &key);
        self.retry_at.push((key, std::time::Instant::now() + after));
    }

    /// A start made, or one that will never boot: remembered so the task is
    /// not retried on every tick, which would make one stderr line a stream
    /// of them.
    pub fn record(&mut self, start: &Start) {
        let key = (start.channel.clone(), start.task.clone());
        if !self.made.contains(&key) {
            self.made.push(key);
        }
    }

    #[cfg(test)]
    pub(crate) fn knows(&self, channel: &str, task: &str) -> bool {
        self.knew(channel, task)
    }

    fn knew(&self, channel: &str, task: &str) -> bool {
        let now = std::time::Instant::now();
        self.made.iter().any(|(made_channel, made_task)| made_channel == channel && made_task == task)
            || self.retry_at.iter().any(|((retried_channel, retried_task), at)| retried_channel == channel && retried_task == task && now < *at)
    }
}

/// One start per waiting unassigned ready task, as far as the channel's lead
/// allows, in the order the notes came. With a chosen worker
/// harness per channel and goal, every worker of that goal runs it, whatever
/// the task's label or the lead's kind (Decided 4).
pub fn plan_with(
    waiting: &[Note],
    terminals: &[Terminal],
    ledger: &Ledger,
    configured: &dyn Fn(&str, Option<&str>) -> Option<crate::agents::Role>,
) -> Vec<Start> {
    let mut starts: Vec<Start> = Vec::new();
    for note in waiting {
        let Note::Ready { id, channel, assigned: None, wanted, goal } = note else { continue };
        if ledger.knew(channel, id) || starts.iter().any(|start| &start.channel == channel && &start.task == id) {
            continue;
        }
        let Some(lead) = lead_for(channel, goal.as_deref(), terminals) else { continue };
        let configured = configured(channel, goal.as_deref());
        let Some(lead_kind) = configured.as_ref().map(|role| role.harness.clone()).or_else(|| lead.kind.clone()) else { continue };
        let (kind, model, effort) = match configured {
            Some(role) => (role.harness, role.model, role.effort),
            None => (wanted.clone().filter(|kind| crate::launch::find(kind).is_some()).unwrap_or(lead_kind), None, None),
        };
        starts.push(Start { channel: channel.clone(), kind, lead: lead.pane.clone(), task: id.clone(), goal: goal.clone(), model, effort });
    }
    starts
}

/// A worker whose end is git's call: its terminal, its tree, and the checkout
/// of the lead whose branch its work has to be in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Retire {
    pub pane: String,
    /// The episode it was idle in when this was decided.
    pub since: u64,
    pub profile: String,
    pub channel: String,
    pub tree: String,
    pub lead: String,
    pub lead_cwd: String,
}

/// The idle workers that hold no task and are owed no ring: `holding` are
/// actors with a claimed or blocked task (a worker still asking the person
/// stays), `owed` are profiles the doorbell rang this idle stretch or holds a
/// note for, since a worker about to start its next task must not be closed.
/// `finished` are the actors that finished a task (completed, failed or
/// canceled), or whose task someone else finished, or whose goal is over
/// ([`of_over_goals`]): a worker that never did has not done its task yet, or
/// has not been given one.
pub fn retirable(
    terminals: &[Terminal],
    holding: &BTreeSet<String>,
    owed: &BTreeSet<String>,
    finished: &BTreeSet<String>,
) -> Vec<Retire> {
    terminals
        .iter()
        .filter(|terminal| terminal.parent.as_deref().is_some_and(|parent| !parent.is_empty()))
        .filter(|terminal| matches!(terminal.status, Status::Idle | Status::Done))
        .filter(|terminal| !holding.contains(&terminal.actor) && !owed.contains(&terminal.profile))
        .filter(|terminal| terminal.exited || (terminal.ready && finished.contains(&terminal.actor)))
        .filter_map(|terminal| {
            let parent = terminal.parent.as_deref()?;
            let lead = terminals
                .iter()
                .find(|candidate| candidate.pane == parent)
                .or_else(|| lead_for(&terminal.channel, terminal.goal.as_deref(), terminals))
                .or_else(|| lead_of(&terminal.channel, terminals))?;
            Some(Retire {
                pane: terminal.pane.clone(),
                since: terminal.since,
                profile: terminal.profile.clone(),
                channel: terminal.channel.clone(),
                tree: terminal.cwd.clone()?,
                lead: lead.pane.clone(),
                lead_cwd: lead.cwd.clone()?,
            })
        })
        .collect()
}

/// A worker the host watches for having finished its task: its actor, when its
/// terminal started (unix seconds), and the task it was started for when its
/// terminal says so.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Watched {
    pub actor: String,
    pub since: i64,
    pub task: Option<String>,
}

/// The watched actors that `task` finishing at `at` finishes: its closer when
/// it closed it, and the worker it was started for whoever closed it (a lead
/// that completes or cancels the wrapper task its worker was started for).
/// A finish before a terminal started is an earlier holder of the name's.
pub fn finished_by(task: &str, closer: Option<&str>, at: i64, watched: &[Watched]) -> Vec<String> {
    watched
        .iter()
        .filter(|watch| at >= watch.since)
        .filter(|watch| closer == Some(watch.actor.as_str()) || watch.task.as_deref() == Some(task))
        .map(|watch| watch.actor.clone())
        .collect()
}

/// The actors of the terminals working for a goal that is over (`over` says,
/// by channel and goal): nothing is left for them to do, so they count as
/// finished whether or not they closed a task themselves.
pub fn of_over_goals(terminals: &[Terminal], over: &dyn Fn(&str, &str) -> bool) -> BTreeSet<String> {
    terminals
        .iter()
        .filter(|terminal| terminal.goal.as_deref().is_some_and(|goal| over(&terminal.channel, goal)))
        .map(|terminal| terminal.actor.clone())
        .collect()
}

/// The channel's lead for threads of no goal: its bound terminal that no
/// other terminal started, that leads no goal, and that a join did not mark as
/// not the lead, lowest pane so two hosts reading one board pick the same one.
pub(crate) fn lead_of<'a>(channel: &str, terminals: &'a [Terminal]) -> Option<&'a Terminal> {
    terminals
        .iter()
        .filter(|terminal| terminal.channel == channel && is_lead(terminal) && terminal.goal.is_none())
        .filter(|terminal| terminal.lead != Some(false))
        .min_by_key(|terminal| pane_rank(&terminal.pane))
}

/// The lead a note of `goal` goes to: the goal's own lead, or with no goal
/// the channel's (decision 61).
pub(crate) fn lead_for<'a>(channel: &str, goal: Option<&str>, terminals: &'a [Terminal]) -> Option<&'a Terminal> {
    match goal {
        Some(goal) => terminals
            .iter()
            .filter(|terminal| terminal.channel == channel && is_lead(terminal) && terminal.goal.as_deref() == Some(goal))
            .min_by_key(|terminal| pane_rank(&terminal.pane)),
        None => lead_of(channel, terminals),
    }
}

/// A bound terminal no other terminal started.
pub(crate) fn is_lead(terminal: &Terminal) -> bool {
    terminal.parent.as_deref().is_none_or(str::is_empty)
}

/// Core's pane ids are `t7`, and their number is the order they were made in;
/// anything else ranks after them by its id.
pub(crate) fn pane_rank(pane: &str) -> (u64, &str) {
    let number = pane.strip_prefix('t').and_then(|rest| rest.parse().ok()).unwrap_or(u64::MAX);
    (number, pane)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plan(waiting: &[Note], terminals: &[Terminal], ledger: &Ledger) -> Vec<Start> {
        plan_with(waiting, terminals, ledger, &|_, _| None)
    }

    fn terminal(pane: &str, kind: &str, parent: Option<&str>) -> Terminal {
        Terminal {
            kind: Some(kind.into()),
            parent: parent.map(str::to_owned),
            cwd: Some("/home/u/src/agent-terminal".into()),
            ..Terminal::test(pane, pane)
        }
    }

    fn lead() -> Terminal {
        terminal("t2", "codex", None)
    }

    fn ready(id: &str, wanted: Option<&str>) -> Note {
        Note::Ready { id: id.into(), channel: "agent-terminal".into(), assigned: None, wanted: wanted.map(str::to_owned), goal: None }
    }

    fn ready_in(id: &str, goal: &str) -> Note {
        Note::Ready { id: id.into(), channel: "agent-terminal".into(), assigned: None, wanted: None, goal: Some(goal.into()) }
    }

    fn goal_lead(pane: &str, goal: &str) -> Terminal {
        Terminal { goal: Some(goal.into()), ..terminal(pane, "hermes", None) }
    }

    #[test]
    fn a_goals_task_starts_its_worker_under_that_goals_lead() {
        let terminals = vec![lead(), goal_lead("t5", "40"), goal_lead("t6", "41")];
        let starts = plan(&[ready_in("50", "41"), ready_in("51", "40"), ready("52", None)], &terminals, &Ledger::default());
        assert_eq!(
            starts.iter().map(|start| (&start.task[..], &start.lead[..], start.goal.as_deref())).collect::<Vec<_>>(),
            [("50", "t6", Some("41")), ("51", "t5", Some("40")), ("52", "t2", None)],
            "each under its own goal's lead, and a task of no goal under the channel's"
        );
        assert_eq!(plan(&[ready_in("53", "42")], &terminals, &Ledger::default()), Vec::new(), "a goal with no lead here starts nobody");
    }

    #[test]
    fn workers_of_two_goals_all_start_however_many_are_there() {
        let terminals = vec![
            goal_lead("t5", "40"),
            goal_lead("t6", "41"),
            terminal("t7", "hermes", Some("t5")),
            terminal("t8", "hermes", Some("t6")),
            terminal("t9", "hermes", Some("t6")),
        ];
        let starts = plan(&[ready_in("50", "40"), ready_in("51", "41")], &terminals, &Ledger::default());
        assert_eq!(starts.len(), 2, "three workers are there and both tasks still get one");
    }

    fn exited_worker(pane: &str, parent: &str) -> Terminal {
        Terminal { exited: true, ready: false, ..terminal(pane, "hermes", Some(parent)) }
    }

    #[test]
    fn a_worker_whose_harness_exited_retires_without_a_finished_task() {
        let mut gone = exited_worker("t3", "t2");
        gone.cwd = Some("/home/u/src/agent-terminal-t3".into());
        let terminals = vec![lead(), gone];
        let retired = retirable(&terminals, &BTreeSet::new(), &BTreeSet::new(), &BTreeSet::new());
        assert_eq!(retired.iter().map(|retire| (&retire.pane[..], &retire.lead[..])).collect::<Vec<_>>(), [("t3", "t2")]);
        assert_eq!(retirable(&terminals, &actors(&["t3"]), &BTreeSet::new(), &BTreeSet::new()), Vec::new(), "unless it holds a task");
        assert_eq!(retirable(&terminals, &BTreeSet::new(), &profiles(&["t3"]), &BTreeSet::new()), Vec::new(), "or is owed a ring");
    }

    #[test]
    fn a_goal_lead_is_never_the_channels_lead() {
        let terminals = vec![goal_lead("t1", "40"), terminal("t9", "codex", None)];
        assert_eq!(lead_of("agent-terminal", &terminals).map(|lead| lead.pane.as_str()), Some("t9"));
        assert_eq!(lead_for("agent-terminal", Some("40"), &terminals).map(|lead| lead.pane.as_str()), Some("t1"));
        assert_eq!(lead_of("agent-terminal", &terminals[..1]), None, "a channel of goal leads has no lead for old threads");
    }

    #[test]
    fn a_worker_retires_under_the_lead_that_started_it() {
        let mut worker = finished_worker("t7");
        worker.parent = Some("t5".into());
        let mut goal = goal_lead("t5", "40");
        goal.cwd = Some("/home/u/src/agent-terminal".into());
        let retired = retirable(&[lead(), goal, worker], &BTreeSet::new(), &BTreeSet::new(), &everyone());
        assert_eq!(retired.iter().map(|retire| &retire.lead[..]).collect::<Vec<_>>(), ["t5"], "its goal's lead, not the channel's");
    }

    #[test]
    fn a_ready_task_nobody_can_take_starts_one_worker_under_the_lead() {
        let terminals = vec![lead()];
        let starts = plan(&[ready("12", None)], &terminals, &Ledger::default());
        assert_eq!(
            starts,
            vec![Start { channel: "agent-terminal".into(), kind: "codex".into(), lead: "t2".into(), task: "12".into(), goal: None, model: None, effort: None }]
        );
    }

    #[test]
    fn a_channel_without_a_lead_starts_nobody() {
        let workers_only = vec![terminal("t3", "codex", Some("t2"))];
        assert_eq!(plan(&[ready("12", None)], &workers_only, &Ledger::default()), Vec::new());
        assert_eq!(plan(&[ready("12", None)], &[], &Ledger::default()), Vec::new(), "an empty channel has no lead");
    }

    #[test]
    fn a_parented_terminal_is_a_worker_not_a_lead() {
        let terminals = vec![terminal("t2", "codex", Some("t1")), terminal("t1", "codex", None)];
        let starts = plan(&[ready("12", None)], &terminals, &Ledger::default());
        assert_eq!(starts[0].lead, "t1", "the worker is not the lead");
    }

    #[test]
    fn the_lowest_pane_leads_when_a_channel_has_several() {
        let terminals = vec![terminal("t10", "codex", None), terminal("t9", "claude", None)];
        let starts = plan(&[ready("12", Some("claude"))], &terminals, &Ledger::default());
        assert_eq!(starts[0].lead, "t9", "the pane that has been up longest, by number");
    }

    #[test]
    fn a_task_that_names_a_known_harness_starts_that_harness() {
        let terminals = vec![lead()];
        let starts = plan(&[ready("12", Some("claude"))], &terminals, &Ledger::default());
        assert_eq!(starts[0].kind, "claude");
    }

    #[test]
    fn an_unknown_harness_falls_back_to_the_leads_kind() {
        let terminals = vec![lead()];
        let starts = plan(&[ready("12", Some("opencode"))], &terminals, &Ledger::default());
        assert_eq!(starts[0].kind, "codex", "the host cannot start a harness it has no launcher for");
    }

    #[test]
    fn a_lead_of_no_known_kind_starts_nobody() {
        let mut unknown = lead();
        unknown.kind = None;
        assert_eq!(plan(&[ready("12", None)], &[unknown], &Ledger::default()), Vec::new());
    }

    #[test]
    fn an_assigned_task_never_starts_a_worker() {
        let terminals = vec![lead()];
        let assigned = Note::Ready {
            id: "12".into(),
            channel: "agent-terminal".into(),
            assigned: Some("local:user:ada+claude-2".into()),
            wanted: None,
            goal: None,
        };
        assert_eq!(plan(&[assigned], &terminals, &Ledger::default()), Vec::new());
    }

    #[test]
    fn a_mention_never_starts_a_worker() {
        let terminals = vec![lead()];
        let mention = Note::Mention {
            id: "40".into(),
            root: "40".into(),
            channel: "agent-terminal".into(),
            actor: "local:user:ada+codex".into(),
        };
        assert_eq!(plan(&[mention], &terminals, &Ledger::default()), Vec::new());
    }

    #[test]
    fn many_waiting_tasks_all_start_in_one_plan() {
        let terminals = vec![lead(), terminal("t3", "codex", Some("t2")), terminal("t4", "codex", Some("t2"))];
        let mut ledger = Ledger::default();
        ledger.record(&start("11"));
        let notes: Vec<Note> = (12..22).map(|id| ready(&id.to_string(), None)).collect();
        assert_eq!(plan(&notes, &terminals, &ledger).len(), 10, "two live workers and one booting are no cap");
    }

    #[test]
    fn a_worker_does_not_take_another_channels_room() {
        let mut elsewhere = terminal("t5", "codex", Some("t4"));
        elsewhere.channel = "other".into();
        let terminals = vec![lead(), elsewhere];
        assert_eq!(plan(&[ready("12", None)], &terminals, &Ledger::default()).len(), 1);
    }

    #[test]
    fn one_waiting_task_never_starts_twice() {
        let terminals = vec![lead()];
        let mut ledger = Ledger::default();
        assert_eq!(plan(&[ready("12", None)], &terminals, &ledger).len(), 1);

        ledger.record(&start("12"));
        assert_eq!(plan(&[ready("12", None)], &terminals, &ledger), Vec::new(), "still booting");

        assert_eq!(plan(&[ready("12", None)], &terminals, &ledger), Vec::new(), "booted, and its note still waits");
        ledger.record(&start("13"));
        assert_eq!(plan(&[ready("13", None)], &terminals, &ledger), Vec::new(), "a start that failed is not retried");
    }

    #[test]
    fn a_failed_driver_start_is_tried_again_once_its_wait_is_over() {
        let terminals = vec![lead()];
        let start = Start { channel: "agent-terminal".into(), kind: "hermes".into(), lead: "t2".into(), task: "12".into(), goal: None, model: None, effort: None };
        let mut ledger = Ledger::default();
        ledger.record(&start);
        ledger.failed(&start, std::time::Duration::from_secs(600));
        assert_eq!(plan(&[ready("12", None)], &terminals, &ledger), Vec::new(), "not on the next tick");
        ledger.failed(&start, std::time::Duration::ZERO);
        assert_eq!(plan(&[ready("12", None)], &terminals, &ledger).len(), 1, "once the wait is over, a later pass starts it again");
        ledger.record(&start);
        assert_eq!(plan(&[ready("12", None)], &terminals, &ledger), Vec::new(), "and remembers that start");
    }

    #[test]
    fn each_waiting_task_gets_its_own_worker() {
        let terminals = vec![lead()];
        let starts = plan(&[ready("12", None), ready("13", None)], &terminals, &Ledger::default());
        let tasks: Vec<&str> = starts.iter().map(|start| start.task.as_str()).collect();
        assert_eq!(tasks, vec!["12", "13"]);
    }

    #[test]
    fn a_note_is_planned_against_its_own_channels_lead() {
        let mut other = lead();
        other.pane = "t9".into();
        other.channel = "other".into();
        let terminals = vec![lead(), other];
        let starts = plan(&[ready("12", None)], &terminals, &Ledger::default());
        assert_eq!(starts.len(), 1);
        assert_eq!(starts[0].lead, "t2", "the note's own channel's lead");
    }

    #[test]
    fn a_lead_that_is_working_still_gets_its_worker() {
        let mut busy = lead();
        busy.status = Status::Working;
        let starts = plan(&[ready("12", None)], &[busy], &Ledger::default());
        assert_eq!(starts.len(), 1, "a worker is the help a working lead does not have to ask for");
    }

    #[test]
    fn a_joined_agent_marked_not_the_lead_never_displaces_the_lead() {
        let mut joined = terminal("t5", "claude", None);
        joined.lead = Some(false);
        let terminals = vec![joined, terminal("t9", "codex", None)];
        assert_eq!(lead_of("agent-terminal", &terminals).map(|lead| lead.pane.as_str()), Some("t9"));
    }

    #[test]
    fn the_first_joiner_leads_a_channel_that_had_no_lead() {
        let mut joined_before = terminal("t5", "claude", None);
        joined_before.lead = Some(false);
        let mut joined_now = terminal("t7", "codex", None);
        joined_now.lead = Some(true);
        assert_eq!(
            lead_of("agent-terminal", &[joined_before, joined_now]).map(|lead| lead.pane.as_str()),
            Some("t7"),
            "an agent marked not the lead stays one when the lead that made it so is gone"
        );
    }

    #[test]
    fn pane_numbers_order_panes_not_their_spelling() {
        assert!(pane_rank("t9") < pane_rank("t10"), "t9 is older than t10");
        assert!(pane_rank("t10") < pane_rank("w1:p2"), "an unnumbered pane ranks last");
        assert_eq!(pane_rank("t3"), pane_rank("t3"), "the same pane is the same rank");
    }

    fn start(task: &str) -> Start {
        Start { channel: "agent-terminal".into(), kind: "codex".into(), lead: "t2".into(), task: task.into(), goal: None, model: None, effort: None }
    }

    fn finished_worker(pane: &str) -> Terminal {
        let mut worker = terminal(pane, "codex", Some("t2"));
        worker.cwd = Some(format!("/home/u/src/agent-terminal-{pane}"));
        worker
    }

    fn actors(names: &[&str]) -> BTreeSet<String> {
        names.iter().map(|name| format!("local:user:ada+{name}")).collect()
    }

    /// Every pane the tests make, as having finished a task.
    fn everyone() -> BTreeSet<String> {
        actors(&["t3", "t4", "t5", "t6", "t7", "t8"])
    }

    fn profiles(names: &[&str]) -> BTreeSet<String> {
        names.iter().map(|name| (*name).to_owned()).collect()
    }

    #[test]
    fn an_idle_worker_that_holds_nothing_and_is_owed_nothing_is_retirable() {
        let terminals = vec![lead(), finished_worker("t3")];
        assert_eq!(
            retirable(&terminals, &BTreeSet::new(), &BTreeSet::new(), &everyone()),
            vec![Retire {
                pane: "t3".into(),
                since: 1,
                profile: "t3".into(),
                channel: "agent-terminal".into(),
                tree: "/home/u/src/agent-terminal-t3".into(),
                lead: "t2".into(),
                lead_cwd: "/home/u/src/agent-terminal".into(),
            }]
        );
    }

    #[test]
    fn a_worker_that_never_finished_a_task_stays() {
        let terminals = vec![lead(), finished_worker("t3"), finished_worker("t4")];
        let retired = retirable(&terminals, &BTreeSet::new(), &BTreeSet::new(), &actors(&["t4"]));
        assert_eq!(retired.iter().map(|retire| &retire.pane[..]).collect::<Vec<_>>(), ["t4"], "t3 was never given a task, or has not done it");
        assert_eq!(retirable(&terminals, &BTreeSet::new(), &BTreeSet::new(), &BTreeSet::new()), Vec::new());
    }

    #[test]
    fn a_worker_that_is_busy_holding_or_owed_a_ring_stays() {
        let mut working = finished_worker("t3");
        working.status = Status::Working;
        let mut asking = finished_worker("t4");
        asking.status = Status::Blocked;
        let holding = finished_worker("t5");
        let rung = finished_worker("t6");
        let mut booting = finished_worker("t7");
        booting.ready = false;
        let terminals = vec![lead(), working, asking, holding, rung, booting];
        assert_eq!(retirable(&terminals, &actors(&["t5"]), &profiles(&["t6"]), &everyone()), Vec::new());
    }

    #[test]
    fn a_lead_and_a_worker_with_no_lead_are_never_retired() {
        let lone = vec![finished_worker("t3")];
        assert_eq!(retirable(&lone, &BTreeSet::new(), &BTreeSet::new(), &everyone()), Vec::new(), "no lead to have its work");
        assert_eq!(retirable(&[lead()], &BTreeSet::new(), &BTreeSet::new(), &everyone()), Vec::new(), "a lead is not a worker");
    }

    #[test]
    fn a_worker_whose_lead_is_gone_retires_under_the_channels_lead() {
        let mut orphan = finished_worker("t7");
        orphan.parent = Some("t9".into());
        let retired = retirable(&[lead(), orphan], &BTreeSet::new(), &BTreeSet::new(), &everyone());
        assert_eq!(retired.iter().map(|retire| (&retire.pane[..], &retire.lead[..])).collect::<Vec<_>>(), [("t7", "t2")]);
    }

    #[test]
    fn a_configured_worker_harness_wins_over_the_label_and_the_leads_kind() {
        let mut unknown = lead();
        unknown.kind = None;
        let starts = plan_with(&[ready("12", Some("codex")), ready("14", None)], &[unknown], &Ledger::default(), &|_, _| Some(crate::agents::Role { harness: "hermes".into(), model: None, effort: None }));
        assert_eq!(starts.iter().map(|start| (&start.task[..], &start.kind[..])).collect::<Vec<_>>(), [("12", "hermes"), ("14", "hermes")]);
        assert_eq!(
            plan(&[ready("12", Some("claude"))], &[lead()], &Ledger::default())[0].kind,
            "claude",
            "without a config the label still picks"
        );
    }
    #[test]
    fn a_start_carries_the_harness_model_and_effort_of_one_read() {
        use at_harness::models::Model;
        use crate::agents::Role;

        let reads = std::cell::Cell::new(0_u32);
        let configured = |_: &str, _: Option<&str>| {
            reads.set(reads.get() + 1);
            let model = |id: &str| Some(Model { provider: None, id: id.into() });
            Some(if reads.get() % 2 == 1 {
                Role { harness: "codex".into(), model: model("gpt-6.2-sol"), effort: Some("xhigh".into()) }
            } else {
                Role { harness: "claude".into(), model: model("opus"), effort: Some("high".into()) }
            })
        };
        let starts = plan_with(&[ready("12", None), ready("14", None)], &[lead()], &Ledger::default(), &configured);
        let triples: Vec<(&str, Option<&str>, Option<&str>)> = starts
            .iter()
            .map(|start| (start.kind.as_str(), start.model.as_ref().map(|model| model.id.as_str()), start.effort.as_deref()))
            .collect();
        assert_eq!(
            triples,
            [("codex", Some("gpt-6.2-sol"), Some("xhigh")), ("claude", Some("opus"), Some("high"))],
            "never one setting's harness with another's model or effort"
        );
        assert_eq!(reads.get(), 2, "one read per start");
    }

    fn goal_worker(pane: &str, goal: &str) -> Terminal {
        Terminal { goal: Some(goal.into()), ..finished_worker(pane) }
    }

    #[test]
    fn a_worker_of_a_finished_goal_retires_though_it_never_closed_a_task() {
        let terminals = vec![goal_lead("t2", "40"), goal_worker("t3", "40"), goal_worker("t4", "41")];
        let over = |_: &str, goal: &str| goal == "40";
        let finished = of_over_goals(&terminals, &over);
        assert_eq!(finished, actors(&["t2", "t3"]), "by goal alone: the lead is no worker, and goal 41 is open");
        let retired = retirable(&terminals, &BTreeSet::new(), &BTreeSet::new(), &finished);
        assert_eq!(retired.iter().map(|retire| (&retire.pane[..], &retire.lead[..])).collect::<Vec<_>>(), [("t3", "t2")]);
    }

    #[test]
    fn a_worker_of_a_finished_goal_still_stays_while_it_holds_a_task_or_is_owed_a_ring() {
        let terminals = vec![goal_lead("t2", "40"), goal_worker("t3", "40"), goal_worker("t4", "40")];
        let finished = of_over_goals(&terminals, &|_: &str, _: &str| true);
        assert_eq!(retirable(&terminals, &actors(&["t3"]), &profiles(&["t4"]), &finished), Vec::new());
    }

    #[test]
    fn a_worker_of_an_open_goal_that_closed_nothing_stays() {
        let terminals = vec![goal_lead("t2", "40"), goal_worker("t3", "40")];
        let finished = of_over_goals(&terminals, &|_: &str, _: &str| false);
        assert_eq!(finished, BTreeSet::new());
        assert_eq!(retirable(&terminals, &BTreeSet::new(), &BTreeSet::new(), &finished), Vec::new());
    }

    #[test]
    fn a_task_a_lead_canceled_finishes_the_worker_it_was_started_for() {
        let watched = vec![
            Watched { actor: "local:user:ada+t3".into(), since: 100, task: Some("5295".into()) },
            Watched { actor: "local:user:ada+t4".into(), since: 100, task: None },
        ];
        let lead = "local:user:ada+t2";
        assert_eq!(finished_by("5295", Some(lead), 150, &watched), ["local:user:ada+t3"], "whoever closed it; a worker with no label is not named by it");
        assert_eq!(finished_by("5295", None, 150, &watched), ["local:user:ada+t3"], "even when no event says who");
        assert_eq!(finished_by("5295", Some(lead), 99, &watched), Vec::<String>::new(), "an earlier holder of the name's task does not count");
        assert_eq!(finished_by("5296", Some(lead), 150, &watched), Vec::<String>::new(), "another task");
    }

    #[test]
    fn a_worker_without_the_task_label_finishes_only_what_it_closed() {
        let watched = vec![Watched { actor: "local:user:ada+t4".into(), since: 100, task: None }];
        assert_eq!(finished_by("7", Some("local:user:ada+t4"), 100, &watched), ["local:user:ada+t4"]);
        assert_eq!(finished_by("7", Some("local:user:ada+t2"), 150, &watched), Vec::<String>::new());
    }

    #[test]
    fn a_worker_of_an_open_goal_whose_task_is_blocked_stays() {
        let terminals = vec![goal_lead("t2", "40"), goal_worker("t3", "40")];
        let finished = of_over_goals(&terminals, &|_: &str, _: &str| false);
        let blocked = actors(&["t3"]);
        assert_eq!(retirable(&terminals, &blocked, &BTreeSet::new(), &finished), Vec::new(), "still asking the person");
    }
}
