//! Goals: every top-level message the person posts in a channel opens one
//! (goal-threads plan, decision 61). The host makes that message's thread a
//! board task the person owns, labels it `goal=<its own id>`, and starts a lead
//! for it that carries the same `goal` label on its terminal. Tasks that lead
//! creates carry the label too, and so do the workers started for them.
//!
//! This module is the rules and nothing else, so each one is a unit test;
//! `glue` reads the board and the fleet into them and does what they say.
//! Everything here is read from labels and the board, never from what a run
//! of the host remembers, so a restarted host finds every goal and its lead
//! again.

use std::collections::{BTreeMap, BTreeSet};

use crate::board::channels::finished;
use crate::board::client::{Message, TaskThread};
use crate::board::doorbell::Terminal;
use crate::board::workers::is_lead;
use crate::runtime::Status;

/// The label that names a goal: on its root (its own id), on the tasks of
/// that goal, and on the terminals of its lead and workers.
pub const GOAL_LABEL: &str = "goal";

/// The goal a set of labels names, when one does.
pub fn goal_label(labels: &BTreeMap<String, String>) -> Option<String> {
    labels.get(GOAL_LABEL).map(|goal| goal.trim()).filter(|goal| !goal.is_empty()).map(str::to_owned)
}

/// Whether a message is a goal's root: it carries `goal=` its own id.
pub fn is_goal(message: &Message) -> bool {
    message.re.is_none() && goal_label(&message.labels).as_deref() == Some(message.id.as_str())
}

/// The label a goal the host completed by itself carries: the commit its
/// settle checked in `main`, so the log can say so after a restart.
pub const SETTLED_LABEL: &str = "settled";

/// The goal a task belongs to: its `goal` label, else the goal of the terminal
/// that made it a task. A goal itself belongs to none.
pub fn goal_of(message: &Message, terminals: &[Terminal]) -> Option<String> {
    goal_by_maker(message, |actor| terminals.iter().find(|terminal| terminal.actor == actor)?.goal.clone())
}

/// [`goal_of`], with the goal of the terminal writing as an actor looked up
/// by `maker`.
pub fn goal_by_maker(message: &Message, maker: impl Fn(&str) -> Option<String>) -> Option<String> {
    if is_goal(message) {
        return None;
    }
    if let Some(goal) = goal_label(&message.labels) {
        return Some(goal);
    }
    maker(message.task.as_ref()?.by.as_deref()?)
}

/// The commit a goal that settled by itself is shown with: the first one its
/// newest task's result names, which is the one a result leads with.
pub fn settled_commit(goal: &str, tasks: &[TaskThread]) -> Option<String> {
    tasks
        .iter()
        .map(|thread| &thread.message)
        .filter(|message| !is_goal(message) && goal_label(&message.labels).as_deref() == Some(goal))
        .max_by(|left, right| id_rank(&left.id).cmp(&id_rank(&right.id)))
        .and_then(|newest| shas(newest.task.as_ref()?.result.as_deref()?).into_iter().next())
}

/// One goal as its channel's task list shows it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Goal {
    pub id: String,
    pub state: String,
    /// The actor holding its claim, when one does.
    pub claim: Option<String>,
    /// The actor it is kept for, when the host assigned it to its lead.
    pub assigned: Option<String>,
    /// The person put it on the shelf: no agent runs for it.
    pub parked: bool,
}

impl Goal {
    pub fn open(&self) -> bool {
        !finished(&self.state)
    }
}

/// The goals among a channel's tasks, oldest first.
pub fn goals_in(tasks: &[TaskThread]) -> Vec<Goal> {
    let mut goals: Vec<Goal> = tasks
        .iter()
        .filter(|thread| is_goal(&thread.message))
        .filter_map(|thread| {
            let task = thread.message.task.as_ref()?;
            Some(Goal {
                id: thread.message.id.clone(),
                state: task.state.clone(),
                claim: task.claim.as_ref().map(|claim| claim.actor.clone()),
                assigned: task.assigned.clone(),
                parked: crate::board::standing::parked(&thread.message).is_some(),
            })
        })
        .collect();
    goals.sort_by(|left, right| id_rank(&left.id).cmp(&id_rank(&right.id)));
    goals
}

/// Board ids count up; anything else ranks after them by its spelling.
pub(crate) fn id_rank(id: &str) -> (u64, &str) {
    (id.parse().unwrap_or(u64::MAX), id)
}

/// The open goals of `channel` to start a lead for, oldest first: every one
/// that is not parked and has none running, none booting, and did not fail to start this run
/// (`gave_up`, left alone until the host restarts). There is no cap and so no
/// waiting list (goal #4251). `booting` may name other channels' goals, which
/// are no goal here.
pub fn plan(channel: &str, goals: &[Goal], terminals: &[Terminal], booting: &BTreeSet<String>, gave_up: &BTreeSet<String>) -> Vec<String> {
    let led: BTreeSet<&str> = leads_in(channel, terminals).filter_map(|lead| lead.goal.as_deref()).collect();
    goals
        .iter()
        .filter(|goal| goal.open() && !goal.parked)
        .filter(|goal| !led.contains(goal.id.as_str()) && !booting.contains(&goal.id) && !gave_up.contains(&goal.id))
        .map(|goal| goal.id.clone())
        .collect()
}

/// The goal leads bound in `channel`.
fn leads_in<'a>(channel: &'a str, terminals: &'a [Terminal]) -> impl Iterator<Item = &'a Terminal> + 'a {
    terminals.iter().filter(move |terminal| terminal.channel == channel && is_lead(terminal) && terminal.goal.is_some())
}

/// A goal's lead whose goal is over and who is done: its terminal closes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EndLead {
    pub pane: String,
    /// The episode it was idle in when this was decided.
    pub since: u64,
    pub profile: String,
    pub channel: String,
    pub goal: String,
}

/// The goal leads to end: their goal finished (completed, failed or canceled,
/// as the channel's tasks say), and they end the way a worker does: idle,
/// holding no task (`holding`, by actor), owed no ring (`owed`, by profile),
/// and with no worker left under them, since the workers go first.
pub fn ending(goals: &BTreeMap<String, Vec<Goal>>, terminals: &[Terminal], holding: &BTreeSet<String>, owed: &BTreeSet<String>) -> Vec<EndLead> {
    terminals
        .iter()
        .filter(|terminal| is_lead(terminal))
        .filter_map(|lead| {
            let goal = lead.goal.as_deref()?;
            let over = goals.get(&lead.channel)?.iter().find(|known| known.id == goal).is_some_and(|known| !known.open());
            if !over || !lead.ready || !matches!(lead.status, Status::Idle | Status::Done) {
                return None;
            }
            if holding.contains(&lead.actor) || owed.contains(&lead.profile) {
                return None;
            }
            if terminals.iter().any(|terminal| terminal.parent.as_deref() == Some(lead.pane.as_str())) {
                return None;
            }
            Some(EndLead {
                pane: lead.pane.clone(),
                since: lead.since,
                profile: lead.profile.clone(),
                channel: lead.channel.clone(),
                goal: goal.to_owned(),
            })
        })
        .collect()
}

/// The tasks of `goal` still open, the goal's own root aside: a goal that is
/// over leaves nothing of it to work on, and a task left on hold for one
/// would otherwise wait, and notify, for a lead that has ended (decision 62
/// closes a goal's tasks when the person closes it; this is the same rule for
/// every way a goal finishes).
pub fn open_tasks(goal: &str, tasks: &[TaskThread], terminals: &[Terminal]) -> Vec<String> {
    tasks
        .iter()
        .map(|thread| &thread.message)
        .filter(|message| message.task.as_ref().is_some_and(|task| !finished(&task.state)))
        .filter(|message| goal_of(message, terminals).as_deref() == Some(goal))
        .map(|message| message.id.clone())
        .collect()
}

/// When `goal` is done by itself (open question 3): it has tasks, every one
/// completed, and each one's result names the commit its work is in. The
/// commits come back for git to check against the checkout's `main`. A result
/// that names only a pull request has no commit to check, so that goal is its
/// lead's to complete.
pub fn settled(goal: &str, tasks: &[TaskThread]) -> Option<Vec<String>> {
    let members: Vec<&Message> = tasks
        .iter()
        .map(|thread| &thread.message)
        .filter(|message| !is_goal(message) && goal_label(&message.labels).as_deref() == Some(goal))
        .collect();
    if members.is_empty() {
        return None;
    }
    let mut commits = Vec::new();
    for message in members {
        let task = message.task.as_ref()?;
        if task.state != "completed" {
            return None;
        }
        let named = shas(task.result.as_deref().unwrap_or_default());
        if named.is_empty() {
            return None;
        }
        commits.extend(named);
    }
    commits.sort();
    commits.dedup();
    Some(commits)
}

/// Whether `goal` still has a task that is not finished (completed, failed or
/// canceled), besides the goal itself: its lead is waiting on that work.
pub fn unfinished(goal: &str, tasks: &[TaskThread]) -> bool {
    tasks.iter().map(|thread| &thread.message).any(|message| {
        !is_goal(message)
            && goal_label(&message.labels).as_deref() == Some(goal)
            && message.task.as_ref().is_some_and(|task| !finished(&task.state))
    })
}

/// The commit ids a task's result names: words of 7 to 40 hex digits with at
/// least one digit in them, so an all-letter word like `defaced` is not one.
pub fn shas(text: &str) -> Vec<String> {
    text.split(|character: char| !character.is_ascii_alphanumeric())
        .filter(|word| (7..=40).contains(&word.len()))
        .filter(|word| word.chars().all(|character| character.is_ascii_hexdigit()))
        .filter(|word| word.chars().any(|character| character.is_ascii_digit()))
        .map(str::to_ascii_lowercase)
        .collect()
}

/// The goal leads whose claims the host keeps renewing whatever they are
/// doing, by actor: a goal reads `working` for as long as its lead has it.
/// A goal that settled by itself (`settling`) is let go, so its claim runs
/// out and the host can complete it.
pub fn kept_claims(terminals: &[Terminal], settling: &BTreeSet<String>) -> BTreeMap<String, String> {
    terminals
        .iter()
        .filter(|terminal| is_lead(terminal))
        .filter(|terminal| terminal.goal.as_deref().is_some_and(|goal| !settling.contains(goal)))
        .map(|terminal| (terminal.actor.clone(), terminal.profile.clone()))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn terminal(pane: &str, goal: Option<&str>, parent: Option<&str>) -> Terminal {
        Terminal {
            kind: Some("hermes".into()),
            parent: parent.map(str::to_owned),
            cwd: Some("/home/u/src/agent-terminal".into()),
            goal: goal.map(str::to_owned),
            ..Terminal::test(pane, &format!("hermes-{pane}"))
        }
    }

    fn thread(json: &str) -> TaskThread {
        serde_json::from_str(json).expect("a task thread")
    }

    fn goal(id: &str, state: &str) -> Goal {
        Goal { id: id.into(), state: state.into(), claim: None, assigned: None, parked: false }
    }

    fn task(id: &str, goal: &str, state: &str, result: Option<&str>) -> TaskThread {
        let result = result.map_or_else(|| "null".to_owned(), |result| format!("\"{result}\""));
        thread(&format!(
            r#"{{"message":{{"id":"{id}","channel":"agent-terminal","text":"t","labels":{{"goal":"{goal}"}},"task":{{"state":"{state}","by":"local:user:ada+hermes","result":{result}}}}}}}"#
        ))
    }

    #[test]
    fn a_goal_with_an_open_task_is_unfinished_and_its_own_root_does_not_count() {
        let root = thread(r#"{"message":{"id":"40","channel":"agent-terminal","text":"g","labels":{"goal":"40"},"task":{"state":"claimed"}}}"#);
        let tasks = [root.clone(), task("41", "40", "completed", Some("abc1234")), task("42", "40", "blocked", None), task("43", "50", "ready", None)];
        assert!(unfinished("40", &tasks), "a held task is not finished");
        let done = [root, task("41", "40", "completed", Some("abc1234")), task("42", "40", "canceled", None)];
        assert!(!unfinished("40", &done), "completed and canceled are finished; the claimed root is the goal itself");
        assert!(!unfinished("60", &done), "a goal with no tasks waits on nothing");
    }

    #[test]
    fn a_goal_is_a_root_labelled_with_its_own_id() {
        let goals = goals_in(&[
            thread(r#"{"message":{"id":"41","channel":"c","text":"g","labels":{"goal":"41"},"task":{"state":"claimed","claim":{"actor":"a+hermes","until":"x"}}}}"#),
            thread(r#"{"message":{"id":"9","channel":"c","text":"g","labels":{"goal":"9"},"task":{"state":"ready"}}}"#),
            task("50", "41", "ready", None),
            thread(r#"{"message":{"id":"7","channel":"c","text":"old","task":{"state":"ready"}}}"#),
        ]);
        assert_eq!(
            goals,
            vec![goal("9", "ready"), Goal { claim: Some("a+hermes".into()), ..goal("41", "claimed") }],
            "oldest first by number, and a goal's task or an older task is no goal"
        );
    }

    #[test]
    fn a_task_belongs_to_its_label_or_to_the_goal_of_the_lead_that_made_it() {
        let lead = terminal("t5", Some("40"), None);
        let labelled = task("50", "41", "ready", None).message;
        assert_eq!(goal_of(&labelled, std::slice::from_ref(&lead)).as_deref(), Some("41"));
        let made: Message = serde_json::from_str(r#"{"id":"51","task":{"state":"ready","by":"local:user:ada+hermes-t5"}}"#).expect("a message");
        assert_eq!(goal_of(&made, std::slice::from_ref(&lead)).as_deref(), Some("40"), "the host knows who made it");
        let old: Message = serde_json::from_str(r#"{"id":"52","task":{"state":"ready","by":"local:user:ada+hermes"}}"#).expect("a message");
        assert_eq!(goal_of(&old, &[lead]), None, "a task the channel's lead made belongs to no goal");
    }

    #[test]
    fn every_open_goal_without_a_lead_starts_at_once() {
        let goals: Vec<Goal> = (40..50).map(|id| goal(&id.to_string(), "ready")).collect();
        let none = BTreeSet::new();
        let expected: Vec<String> = (40..50).map(|id| id.to_string()).collect();
        assert_eq!(plan("agent-terminal", &goals, &[], &none, &none), expected, "ten goals, ten leads, nobody waits");
    }

    #[test]
    fn a_goal_with_a_lead_or_one_booting_is_not_started_again() {
        let goals = vec![goal("40", "claimed"), goal("41", "ready"), goal("42", "ready"), goal("43", "ready")];
        let booting: BTreeSet<String> = ["42".to_owned()].into();
        let up = vec![terminal("t5", Some("40"), None), terminal("t6", Some("41"), None)];
        assert_eq!(plan("agent-terminal", &goals, &up, &booting, &BTreeSet::new()), ["43"]);
    }

    #[test]
    fn a_finished_goal_gets_no_lead_and_another_channels_leads_are_not_this_ones() {
        let goals = vec![goal("40", "completed"), goal("41", "ready")];
        let leads = vec![terminal("t5", Some("40"), None)];
        let none = BTreeSet::new();
        assert_eq!(plan("agent-terminal", &goals, &leads, &none, &none), ["41"]);
        assert_eq!(plan("other", &goals[1..], &leads, &none, &none), ["41"], "another channel's leads are not this one's");
    }

    #[test]
    fn another_channels_booting_lead_is_no_goal_here() {
        let goals = vec![goal("40", "ready"), goal("41", "ready"), goal("42", "ready")];
        let booting: BTreeSet<String> = ["90".to_owned()].into();
        assert_eq!(plan("agent-terminal", &goals, &[], &booting, &BTreeSet::new()), ["40", "41", "42"]);
    }

    #[test]
    fn a_goal_whose_start_failed_waits_for_a_restart_not_a_retry() {
        let gave_up: BTreeSet<String> = ["40".to_owned()].into();
        let plan = plan("agent-terminal", &[goal("40", "ready"), goal("41", "ready")], &[], &BTreeSet::new(), &gave_up);
        assert_eq!(plan, ["41"]);
    }

    #[test]
    fn a_finished_goals_lead_ends_once_idle_holding_nothing_owed_nothing_and_without_workers() {
        let goals: BTreeMap<String, Vec<Goal>> =
            [("agent-terminal".to_owned(), vec![goal("40", "completed"), goal("41", "canceled"), goal("42", "claimed")])].into();
        let terminals = vec![
            terminal("t5", Some("40"), None),
            terminal("t6", Some("41"), None),
            terminal("t7", Some("42"), None),
            terminal("t8", None, None),
        ];
        let ended: Vec<String> = ending(&goals, &terminals, &BTreeSet::new(), &BTreeSet::new()).into_iter().map(|end| end.pane).collect();
        assert_eq!(ended, ["t5", "t6"], "completed and canceled goals end; an open goal and the channel's lead stay");

        let mut busy = terminals.clone();
        busy[0].status = Status::Working;
        busy.push(terminal("t9", Some("41"), Some("t6")));
        assert_eq!(ending(&goals, &busy, &BTreeSet::new(), &BTreeSet::new()), Vec::new(), "working, or a worker still under it");
        let holding: BTreeSet<String> = ["local:user:ada+hermes-t5".to_owned()].into();
        let owed: BTreeSet<String> = ["hermes-t6".to_owned()].into();
        assert_eq!(ending(&goals, &terminals, &holding, &owed), Vec::new(), "holding a task, or owed a ring");
        assert_eq!(ending(&BTreeMap::new(), &terminals, &BTreeSet::new(), &BTreeSet::new()), Vec::new(), "a goal not read yet is not over");
    }

    #[test]
    fn a_finished_goals_lead_ends_on_the_pass_after_its_last_worker_retires() {
        let goals: BTreeMap<String, Vec<Goal>> = [("agent-terminal".to_owned(), vec![goal("40", "completed")])].into();
        let lead = terminal("t5", Some("40"), None);
        let worker = terminal("t6", Some("40"), Some("t5"));
        let with_worker = vec![lead.clone(), worker];
        assert_eq!(ending(&goals, &with_worker, &BTreeSet::new(), &BTreeSet::new()), Vec::new(), "its worker goes first");
        let ended: Vec<String> = ending(&goals, &[lead], &BTreeSet::new(), &BTreeSet::new()).into_iter().map(|end| end.pane).collect();
        assert_eq!(ended, ["t5"], "then it ends");
    }

    #[test]
    fn an_open_goals_lead_stays_while_its_task_waits_on_the_person() {
        let goals: BTreeMap<String, Vec<Goal>> = [("agent-terminal".to_owned(), vec![goal("41", "blocked")])].into();
        let terminals = vec![terminal("t5", Some("41"), None)];
        let holding: BTreeSet<String> = ["local:user:ada+hermes-t5".to_owned()].into();
        assert_eq!(ending(&goals, &terminals, &holding, &BTreeSet::new()), Vec::new());
    }

    #[test]
    fn a_finished_goal_leaves_only_its_own_root_and_nothing_open() {
        let lead = terminal("t5", Some("40"), None);
        let made: TaskThread = thread(r#"{"message":{"id":"51","channel":"agent-terminal","text":"t","task":{"state":"blocked","by":"local:user:ada+hermes-t5"}}}"#);
        let tasks = vec![
            thread(r#"{"message":{"id":"40","channel":"agent-terminal","text":"g","labels":{"goal":"40"},"task":{"state":"canceled"}}}"#),
            task("50", "40", "blocked", None),
            task("52", "40", "ready", None),
            task("53", "40", "completed", Some("abc1234")),
            task("54", "40", "canceled", None),
            made,
            task("60", "41", "ready", None),
            thread(r#"{"message":{"id":"61","channel":"agent-terminal","text":"no task"}}"#),
        ];
        assert_eq!(
            open_tasks("40", &tasks, std::slice::from_ref(&lead)),
            ["50", "52", "51"],
            "a hold, a ready task and one the goal's lead made without a label; the root, the finished ones and another goal stay"
        );
        assert_eq!(open_tasks("41", &tasks, std::slice::from_ref(&lead)), ["60"]);
    }

    #[test]
    fn a_goal_settles_once_every_task_completed_naming_its_commit() {
        let tasks = vec![
            task("50", "40", "completed", Some("merged cdff1df into main")),
            task("51", "40", "completed", Some("b167312268ded93effcf69d1771a84f83a75a847")),
            task("60", "41", "ready", None),
        ];
        assert_eq!(settled("40", &tasks), Some(vec!["b167312268ded93effcf69d1771a84f83a75a847".to_owned(), "cdff1df".to_owned()]));
        assert_eq!(settled("41", &tasks), None, "a task still open");
        assert_eq!(settled("42", &tasks), None, "a goal with no tasks is not done by itself");
        let pr_only = vec![task("70", "43", "completed", Some("merged as PR 146"))];
        assert_eq!(settled("43", &pr_only), None, "a pull request alone names no commit to check");
    }

    #[test]
    fn a_settled_goal_shows_the_commit_its_newest_task_leads_with() {
        let tasks = vec![
            task("9", "40", "completed", Some("b167312268ded93effcf69d1771a84f83a75a847")),
            task("50", "40", "completed", Some("Final sha 7c75708 on board/hermes-3, base e10531e")),
            task("60", "41", "completed", Some("aaa1111")),
        ];
        assert_eq!(settled_commit("40", &tasks).as_deref(), Some("7c75708"), "#50 is newer than #9 by number, not by spelling");
        assert_eq!(settled_commit("42", &tasks), None);
    }

    #[test]
    fn a_commit_is_hex_with_a_digit_in_it() {
        assert_eq!(shas("landed defaced 8b648b6 (#146), see 0B60FF4."), ["8b648b6", "0b60ff4"]);
        assert_eq!(shas("abc1234567890abc1234567890abc1234567890abc12 is too long"), Vec::<String>::new());
    }

    #[test]
    fn a_goal_lead_keeps_its_claim_until_its_goal_settles() {
        let terminals = vec![terminal("t5", Some("40"), None), terminal("t6", Some("41"), None), terminal("t8", None, None), terminal("t9", Some("40"), Some("t5"))];
        let settling: BTreeSet<String> = ["41".to_owned()].into();
        let kept = kept_claims(&terminals, &settling);
        assert_eq!(kept.keys().collect::<Vec<_>>(), ["local:user:ada+hermes-t5"], "a lead whose goal settled lets its claim run out");
    }
}
