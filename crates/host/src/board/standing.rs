//! Where each goal stands with the person (goal #8283): what the canvas draws
//! beside the log, and what an act on a goal changes. Everything is kept in
//! labels on the goal's root, so a restarted host reads it back.

use std::collections::{BTreeMap, BTreeSet};

use at_proto::{DoneMeans, GoalAct, GoalStanding, Move, Moved, PullState, TaskId, TaskState, Waits};

use crate::board::channels::{finished, History};
use crate::board::client::{Message, TaskThread};
use crate::board::leases::at_seconds;
use crate::board::log::{self, Faces, GoalFacts};
use crate::board::{goals, links, receipt, summary, terms};

/// On a goal's root, the unix second the person parked it.
pub const PARKED_LABEL: &str = "goal.parked";
/// The unix second the person marked a finished goal reviewed or read.
pub const REVIEWED_LABEL: &str = "goal.reviewed";
/// The unix second the person put its news away.
pub const PUT_AWAY_LABEL: &str = "goal.put_away";
/// The person asked for a fresh lead and the host has not ended the old one.
pub const RESTART_LABEL: &str = "goal.restart";
/// The goal had a lead before this one, which the next one is told.
pub const RESTARTED_LABEL: &str = "goal.restarted";

const DAY: i64 = 24 * 60 * 60;
const NEWS_FOR: i64 = 7 * DAY;
const SHELVED_FOR: i64 = 30 * DAY;
const SHELF: usize = 100;
const MOVES: usize = 12;

pub fn parked(root: &Message) -> Option<i64> {
    root.labels.get(PARKED_LABEL)?.parse().ok()
}

/// The open parked goals among `tasks` and every task of them, by id: nothing
/// of theirs asks about itself or counts as in play.
pub fn resting(tasks: &[TaskThread], goal_of: impl Fn(&Message) -> Option<String>) -> BTreeSet<String> {
    let parked: BTreeSet<&str> = tasks
        .iter()
        .map(|thread| &thread.message)
        .filter(|message| goals::is_goal(message) && parked(message).is_some() && !finished(state_of(message)))
        .map(|message| message.id.as_str())
        .collect();
    tasks
        .iter()
        .map(|thread| &thread.message)
        .filter(|message| parked.contains(message.id.as_str()) || goal_of(message).is_some_and(|goal| parked.contains(goal.as_str())))
        .map(|message| message.id.clone())
        .collect()
}

fn stamp(root: &Message, key: &str) -> Option<i64> {
    root.labels.get(key)?.parse().ok()
}

fn state_of(root: &Message) -> &str {
    root.task.as_ref().map_or("", |task| task.state.as_str())
}

/// What a finished goal still asks of the person: a goal sent to end in a pull
/// request or a draft waits until they mark it, unless the work is merged.
pub fn waits(root: &Message) -> Option<Waits> {
    if state_of(root) != "completed" || root.labels.contains_key(REVIEWED_LABEL) {
        return None;
    }
    let merged = receipt::from_labels(&root.labels).and_then(|receipt| receipt.pr).is_some_and(|pr| pr.state == PullState::Merged);
    match terms::from_labels(&root.labels)?.done {
        _ if merged => None,
        DoneMeans::Pr => Some(Waits::Review),
        DoneMeans::Draft => Some(Waits::Read),
        DoneMeans::Merge | DoneMeans::Report => None,
    }
}

/// Whether a finished goal is still news. One the person closed is not.
fn fresh(root: &Message, finished_at: Option<i64>, now: i64) -> bool {
    matches!(state_of(root), "completed" | "failed")
        && waits(root).is_none()
        && !root.labels.contains_key(REVIEWED_LABEL)
        && !root.labels.contains_key(PUT_AWAY_LABEL)
        && finished_at.is_some_and(|at| now - at <= NEWS_FOR)
}

/// What the board says about a channel's goals beside its task list.
pub struct Facts<'a> {
    pub goals: &'a GoalFacts,
    /// What each task's history said, by task.
    pub histories: &'a BTreeMap<String, History>,
    /// The tasks whose hard-line question is parked until the check-back.
    pub quiet: &'a BTreeSet<String>,
    pub faces: &'a Faces,
    pub now: i64,
}

/// Every open goal of a channel and every finished one still on the shelf,
/// oldest first.
pub fn standings(tasks: &[TaskThread], facts: &Facts) -> Vec<GoalStanding> {
    let mut members: BTreeMap<String, Vec<&TaskThread>> = BTreeMap::new();
    for thread in tasks {
        if let Some(goal) = facts.goals.goal_of(&thread.message) {
            members.entry(goal).or_default().push(thread);
        }
    }
    let (open, over): (Vec<&TaskThread>, Vec<&TaskThread>) = tasks
        .iter()
        .filter(|thread| goals::is_goal(&thread.message) && thread.message.task.is_some())
        .partition(|thread| !finished(state_of(&thread.message)));
    let by_goal = links::links_by_goal(tasks);
    let read = |root: &&TaskThread| {
        standing(
            root,
            members.get(&root.message.id).map_or(&[], Vec::as_slice),
            by_goal.get(&root.message.id).map_or(&[], Vec::as_slice),
            facts,
        )
    };
    let mut over: Vec<GoalStanding> = over.iter().map(read).collect();
    over.retain(|goal| goal.waits.is_some() || goal.fresh || goal.finished_at.is_some_and(|at| facts.now - at <= SHELVED_FOR));
    over.sort_by_key(|goal| std::cmp::Reverse((goal.waits.is_some(), goal.finished_at)));
    let waiting = over.iter().filter(|goal| goal.waits.is_some()).count();
    over.truncate(SHELF.max(waiting));
    let mut all: Vec<GoalStanding> = open.iter().map(read).chain(over).collect();
    all.sort_by(|left, right| goals::id_rank(&left.id.0).cmp(&goals::id_rank(&right.id.0)));
    all
}

fn standing(thread: &TaskThread, members: &[&TaskThread], linked: &[String], facts: &Facts) -> GoalStanding {
    let root = &thread.message;
    let id = root.id.as_str();
    let open = !finished(state_of(root));
    let messages: Vec<&Message> = members.iter().map(|member| &member.message).collect();
    let parked = parked(root).filter(|_| open);
    let quiet = std::iter::once(root)
        .chain(messages.iter().copied())
        .find(|message| facts.quiet.contains(&message.id))
        .map(|message| message.id.as_str())
        .filter(|_| parked.is_none());
    let unstarted = facts.goals.unstarted.get(id).filter(|_| open && parked.is_none());
    let state = log::goal_state(root, &messages, quiet, unstarted.is_some());
    let finished_at = (!open).then(|| finished_time(thread, facts)).flatten();
    let pr = receipt::from_labels(&root.labels).and_then(|receipt| receipt.pr);
    let (moves, moved_at) = moves(thread, members, quiet, finished_at, facts);
    GoalStanding {
        id: TaskId(id.to_owned()),
        title: summary::first_line(&root.text, facts.faces),
        state,
        at: at_of(root),
        stalled: state == TaskState::Working && parked.is_none() && facts.goals.stalled.contains(id),
        parked,
        waits: waits(root),
        reviewed: stamp(root, REVIEWED_LABEL),
        fresh: fresh(root, finished_at, facts.now),
        finished_at,
        result: unstarted
            .map(|why| format!("its lead didn't start · {why}"))
            .or_else(|| (!open).then(|| root.task.as_ref().and_then(|task| task.result.clone().or_else(|| task.reason.clone()))).flatten()),
        pr,
        moved_at,
        moves,
        links: linked.iter().cloned().map(TaskId).collect(),
    }
}

fn at_of(message: &Message) -> i64 {
    message.created_at.as_deref().and_then(at_seconds).unwrap_or_default()
}

fn finished_time(thread: &TaskThread, facts: &Facts) -> Option<i64> {
    facts
        .histories
        .get(&thread.message.id)
        .and_then(|history| history.finished)
        .or_else(|| thread.last.as_ref().and_then(|last| last.created_at.as_deref()).and_then(at_seconds))
}

/// What happened in a goal, the newest [`MOVES`] oldest first, and when
/// anything last did: a reply moves a goal without being a move of its own.
fn moves(root: &TaskThread, members: &[&TaskThread], quiet: Option<&str>, finished_at: Option<i64>, facts: &Facts) -> (Vec<Move>, i64) {
    let mut moves = Vec::new();
    let mut latest = at_of(&root.message);
    let mut see = |thread: &TaskThread, task: Option<TaskId>| {
        let message = &thread.message;
        latest = latest.max(thread.last.as_ref().map_or(0, at_of));
        let history = facts.histories.get(&message.id);
        let mut add = |at: Option<i64>, what| {
            if let Some(at) = at {
                moves.push(Move { at, what, task: task.clone() });
            }
        };
        if task.is_some() {
            add(history.and_then(|history| history.started), Moved::Started);
            match state_of(message) {
                "completed" => add(finished_time(thread, facts), Moved::Done),
                "failed" => add(finished_time(thread, facts), Moved::Failed),
                _ => {}
            }
        }
        if log::asks(message, quiet) {
            add(history.and_then(|history| history.ask.as_ref()).and_then(|ask| ask.at), Moved::Asked);
        }
    };
    see(root, None);
    for member in members {
        see(member, Some(TaskId(member.message.id.clone())));
    }
    if let Some(at) = finished_at {
        moves.push(Move { at, what: Moved::Finished, task: None });
    }
    moves.sort_by_key(|moved| moved.at);
    let latest = moves.last().map_or(latest, |moved| latest.max(moved.at));
    moves.drain(..moves.len().saturating_sub(MOVES));
    (moves, latest)
}

/// What an act writes on a goal's root.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Change {
    pub set: BTreeMap<String, String>,
    pub unset: Vec<&'static str>,
}

/// What `act` changes on the goal `root`, or why it cannot be done to it. A
/// nudge changes nothing on the board.
pub fn change(root: &Message, act: GoalAct, now: i64) -> Result<Change, String> {
    let id = &root.id;
    let open = !finished(state_of(root));
    let parked = parked(root).is_some();
    let stamped = |key: &str| BTreeMap::from([(key.to_owned(), now.to_string())]);
    let running = || match (open, parked) {
        (false, _) => Err(format!("goal #{id} is over")),
        (_, true) => Err(format!("goal #{id} is parked")),
        _ => Ok(()),
    };
    match act {
        GoalAct::Nudge => running().map(|()| Change::default()),
        GoalAct::Restart => running().map(|()| Change { set: stamped(RESTART_LABEL), unset: Vec::new() }),
        GoalAct::Park => running().map(|()| Change { set: stamped(PARKED_LABEL), unset: vec![RESTART_LABEL] }),
        GoalAct::Unpark if open && parked => Ok(Change { set: stamped(RESTARTED_LABEL), unset: vec![PARKED_LABEL] }),
        GoalAct::Unpark => Err(format!("goal #{id} is not parked")),
        GoalAct::Reviewed if waits(root).is_some() => Ok(Change { set: stamped(REVIEWED_LABEL), unset: Vec::new() }),
        GoalAct::Reviewed => Err(format!("goal #{id} waits on no review")),
        GoalAct::PutAway if !open && waits(root).is_none() => Ok(Change { set: stamped(PUT_AWAY_LABEL), unset: Vec::new() }),
        GoalAct::PutAway => Err(format!("goal #{id} is not news to put away")),
    }
}

/// What a lead that takes a goal over is told after its terms.
pub fn restart_words(goal: &str) -> String {
    format!(
        "Goal #{goal} had a lead before you. Read its whole thread (vb read {goal}) and its tasks, then carry on from there: \
         the work so far is in this folder, and a read-back already agreed is not said again."
    )
}

/// Compact restart note for a lead that has the `redil-lead` skill installed.
pub fn restart_words_compact() -> &'static str {
    "Restarted: previous lead exited; carry on from its thread, tasks and folder."
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    const NOW: i64 = 1_800_000_000;

    fn thread(id: &str, labels: Value, task: Value) -> TaskThread {
        serde_json::from_value(json!({"message": {"id": id, "channel": "nails", "text": format!("Goal {id}\nmore"), "labels": labels, "task": task}}))
            .expect("a task thread")
    }

    fn goal(id: &str, extra: &[(&str, &str)], state: &str) -> TaskThread {
        let mut labels = json!({"goal": id});
        for (key, value) in extra {
            labels[*key] = json!(value);
        }
        thread(id, labels, json!({"state": state}))
    }

    const PR: [(&str, &str); 3] = [(terms::DONE_LABEL, "pr"), (terms::ACCESS_LABEL, "branch"), (terms::ASK_LABEL, "at_back")];

    fn finished_at(ids: &[(&str, i64)]) -> BTreeMap<String, History> {
        ids.iter().map(|(id, at)| ((*id).to_owned(), History { finished: Some(*at), ..History::default() })).collect()
    }

    fn read(tasks: &[TaskThread], histories: &BTreeMap<String, History>, goals: &GoalFacts) -> Vec<GoalStanding> {
        let faces = Faces { principal: "local:user:ada".into(), handle: "ada".into(), panes: BTreeMap::new() };
        standings(tasks, &Facts { goals, histories, quiet: &BTreeSet::new(), faces: &faces, now: NOW })
    }

    #[test]
    fn a_finished_pull_request_waits_until_marked_and_merged_work_is_news_until_put_away() {
        let mut reviewed = PR.to_vec();
        reviewed.push((REVIEWED_LABEL, "5"));
        let merged = r#"{"pr":{"number":3,"url":"https://f/a/b/pulls/3","state":"merged"}}"#;
        let mut landed = PR.to_vec();
        landed.push((receipt::RECEIPT_LABEL, merged));
        let tasks = [
            goal("1", &PR, "completed"),
            goal("2", &reviewed, "completed"),
            goal("3", &landed, "completed"),
            goal("4", &[(PUT_AWAY_LABEL, "5")], "completed"),
            goal("5", &[], "canceled"),
            goal("6", &[], "completed"),
        ];
        let histories = finished_at(&[("1", NOW - 40 * DAY), ("2", NOW - 10), ("3", NOW - 10), ("4", NOW - 10), ("5", NOW - 10), ("6", NOW - 40 * DAY)]);
        let goals = read(&tasks, &histories, &GoalFacts::default());
        let seen: Vec<(&str, Option<Waits>, bool)> = goals.iter().map(|goal| (goal.id.0.as_str(), goal.waits, goal.fresh)).collect();
        assert_eq!(
            seen,
            [("1", Some(Waits::Review), false), ("2", None, false), ("3", None, true), ("4", None, false), ("5", None, false)],
            "an old review stays, old news leaves the shelf"
        );
    }

    #[test]
    fn a_goal_lists_what_its_tasks_did_and_when_it_last_moved() {
        let tasks = [
            goal("1", &[], "claimed"),
            thread("2", json!({"goal": "1"}), json!({"state": "completed"})),
            thread("3", json!({"goal": "1"}), json!({"state": "blocked", "blocked": {"reason": "ship it?"}})),
        ];
        let mut histories = finished_at(&[("2", NOW - 300)]);
        histories.get_mut("2").expect("task 2").started = Some(NOW - 600);
        histories.insert(
            "3".into(),
            History { ask: Some(log::Ask { actor: "a".into(), text: "ship it?".into(), at: Some(NOW - 100) }), started: Some(NOW - 500), ..History::default() },
        );
        let goals = read(&tasks, &histories, &GoalFacts::default());
        let moves: Vec<(i64, Moved, &str)> = goals[0].moves.iter().map(|moved| (NOW - moved.at, moved.what, moved.task.as_ref().map_or("", |task| &task.0))).collect();
        assert_eq!(moves, [(600, Moved::Started, "2"), (500, Moved::Started, "3"), (300, Moved::Done, "2"), (100, Moved::Asked, "3")]);
        assert_eq!((goals[0].moved_at, goals[0].state, goals[0].title.as_str()), (NOW - 100, TaskState::Blocked, "Goal 1"));
    }

    #[test]
    fn a_parked_goal_is_neither_stalled_nor_unstarted() {
        let facts = GoalFacts { stalled: ["1".to_owned(), "2".to_owned()].into(), ..GoalFacts::default() };
        let goals = read(&[goal("1", &[(PARKED_LABEL, "9")], "ready"), goal("2", &[], "claimed")], &BTreeMap::new(), &facts);
        assert_eq!(goals.iter().map(|goal| (goal.parked, goal.stalled)).collect::<Vec<_>>(), [(Some(9), false), (None, true)]);
    }

    #[test]
    fn each_act_says_what_it_writes_or_why_it_cannot() {
        let open = goal("1", &[], "claimed").message;
        let parked = goal("2", &[(PARKED_LABEL, "9")], "ready").message;
        let waiting = goal("3", &PR, "completed").message;
        let news = goal("4", &[], "completed").message;
        assert_eq!(change(&open, GoalAct::Nudge, 7), Ok(Change::default()));
        assert_eq!(change(&open, GoalAct::Park, 7).expect("park").set.get(PARKED_LABEL).map(String::as_str), Some("7"));
        assert_eq!(change(&parked, GoalAct::Unpark, 7).expect("unpark").unset, [PARKED_LABEL]);
        assert_eq!(change(&waiting, GoalAct::Reviewed, 7).expect("reviewed").set.len(), 1);
        assert_eq!(change(&news, GoalAct::PutAway, 7).expect("put away").set.len(), 1);
        for (root, act) in [
            (&parked, GoalAct::Nudge),
            (&news, GoalAct::Restart),
            (&open, GoalAct::Unpark),
            (&news, GoalAct::Reviewed),
            (&waiting, GoalAct::PutAway),
            (&open, GoalAct::PutAway),
        ] {
            assert!(change(root, act, 7).is_err(), "{act:?} on #{}", root.id);
        }
    }
}
