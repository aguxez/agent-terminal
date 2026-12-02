//! A channel's open goals as Home draws them (decisions CH, CI), from the
//! glue's cache alone: the fleet carries them, so no log is read for a row.

use std::collections::{BTreeMap, BTreeSet};

use at_proto::{GoalQuestion, GoalSummary, TaskId};

use crate::board::channels::{finished, Hold};
use crate::board::client::{Message, TaskThread};
use crate::board::goals;
use crate::board::log::{self, Faces};

/// What the cache knows beside a channel's task list.
pub struct Facts<'a> {
    /// Who put each held task on hold, and when.
    pub holds: &'a BTreeMap<String, Hold>,
    /// The goals whose lead failed to start.
    pub unstarted: &'a BTreeMap<String, String>,
    /// The tasks whose hard-line question is parked until the check-back.
    pub parked: &'a BTreeSet<String>,
    pub faces: &'a Faces,
    /// The goal of each bound terminal, by the actor it writes as.
    pub makers: &'a BTreeMap<String, String>,
}

/// The open goals among a channel's `tasks`, oldest first.
pub fn goals(tasks: &[TaskThread], facts: &Facts) -> Vec<GoalSummary> {
    let mut members: BTreeMap<String, Vec<&Message>> = BTreeMap::new();
    for message in tasks.iter().map(|thread| &thread.message) {
        if let Some(goal) = goals::goal_by_maker(message, |actor| facts.makers.get(actor).cloned()) {
            members.entry(goal).or_default().push(message);
        }
    }
    let mut roots: Vec<&Message> = tasks
        .iter()
        .map(|thread| &thread.message)
        .filter(|message| goals::is_goal(message) && message.task.as_ref().is_some_and(|task| !finished(&task.state)))
        .collect();
    roots.sort_by(|left, right| goals::id_rank(&left.id).cmp(&goals::id_rank(&right.id)));
    roots.into_iter().map(|root| summary(root, members.get(&root.id).map_or(&[], Vec::as_slice), facts)).collect()
}

fn summary(root: &Message, members: &[&Message], facts: &Facts) -> GoalSummary {
    let all = || std::iter::once(root).chain(members.iter().copied());
    let parked = all().find(|message| facts.parked.contains(&message.id)).map(|message| message.id.as_str());
    let task = root.task.as_ref();
    let lead = task
        .and_then(|task| task.claim.as_ref().map(|claim| claim.actor.as_str()))
        // A lead's own hold ends its claim, and it is still the goal's lead.
        .or_else(|| task.and_then(|task| task.assigned.as_deref()))
        .or_else(|| task.filter(|task| task.blocked.is_some()).and_then(|_| facts.holds.get(&root.id)).map(|hold| hold.actor.as_str()));
    let mut questions: Vec<GoalQuestion> = all().filter(|message| log::asks(message, parked)).filter_map(|message| question(message, facts)).collect();
    questions.sort_by(|left, right| (left.at, goals::id_rank(&left.task.0)).cmp(&(right.at, goals::id_rank(&right.task.0))));
    let done = members.iter().filter(|member| member.task.as_ref().is_some_and(|task| task.state == "completed")).count();
    GoalSummary {
        id: TaskId(root.id.clone()),
        title: first_line(&root.text, facts.faces),
        state: log::goal_state(root, members, parked, facts.unstarted.contains_key(&root.id)),
        lead: lead.map(|actor| facts.faces.author(actor)),
        done: u32::try_from(done).unwrap_or(u32::MAX),
        tasks: u32::try_from(members.len()).unwrap_or(u32::MAX),
        questions,
    }
}

fn question(message: &Message, facts: &Facts) -> Option<GoalQuestion> {
    let task = message.task.as_ref()?;
    let blocked = task.blocked.as_ref()?;
    let hold = facts.holds.get(&message.id);
    let by = match hold.map(|hold| hold.actor.as_str()).or_else(|| task.claim.as_ref().map(|claim| claim.actor.as_str())).or(task.assigned.as_deref()) {
        Some(actor) => facts.faces.author(actor),
        None => facts.faces.message_author(message),
    };
    Some(GoalQuestion { task: TaskId(message.id.clone()), by, text: first_line(&blocked.reason, facts.faces), at: hold.and_then(|hold| hold.at) })
}

/// A goal's or a question's first line, as a task's title reads.
pub(crate) fn first_line(text: &str, faces: &Faces) -> String {
    log::title_and_detail(&log::mentions_to_app(text, faces)).0
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::{Author, PaneId, TaskState};
    use serde_json::json;

    const ME: &str = "local:user:ada";

    fn thread(id: &str, text: &str, labels: serde_json::Value, task: serde_json::Value) -> TaskThread {
        serde_json::from_value(json!({"message": {"id": id, "channel": "nails", "text": text, "labels": labels, "task": task}})).expect("a task thread")
    }

    fn root(id: &str, text: &str, task: serde_json::Value) -> TaskThread {
        thread(id, text, json!({"goal": id}), task)
    }

    fn member(id: &str, goal: &str, task: serde_json::Value) -> TaskThread {
        thread(id, "a task", json!({"goal": goal}), task)
    }

    fn held(reason: &str) -> serde_json::Value {
        json!({"state": "blocked", "blocked": {"reason": reason}})
    }

    struct Known {
        holds: BTreeMap<String, Hold>,
        unstarted: BTreeMap<String, String>,
        parked: BTreeSet<String>,
        faces: Faces,
        makers: BTreeMap<String, String>,
    }

    impl Default for Known {
        fn default() -> Self {
            let panes = [("hermes", "t2"), ("codex-2", "t4")].into_iter().map(|(profile, pane)| (profile.to_owned(), PaneId(pane.to_owned()))).collect();
            Self {
                holds: BTreeMap::new(),
                unstarted: BTreeMap::new(),
                parked: BTreeSet::new(),
                faces: Faces { principal: ME.into(), handle: "ada".into(), panes },
                makers: BTreeMap::new(),
            }
        }
    }

    impl Known {
        fn held(mut self, task: &str, profile: &str, at: Option<i64>) -> Self {
            self.holds.insert(task.into(), Hold { actor: format!("{ME}+{profile}"), at });
            self
        }

        fn goals(&self, tasks: &[TaskThread]) -> Vec<GoalSummary> {
            goals(tasks, &Facts { holds: &self.holds, unstarted: &self.unstarted, parked: &self.parked, faces: &self.faces, makers: &self.makers })
        }
    }

    fn agent(profile: &str, pane: Option<&str>) -> Author {
        Author::Agent { pane: pane.map(|pane| PaneId(pane.into())), profile: profile.into() }
    }

    #[test]
    fn only_open_goals_oldest_first_with_their_lead_and_tasks_done() {
        let claimed = |profile: &str| json!({"state": "claimed", "claim": {"actor": format!("{ME}+{profile}"), "until": "2026-12-02T10:00:00Z"}});
        let tasks = [
            root("40", "Send reminders to @[local:user:ada+codex-2]\nand more", claimed("hermes")),
            root("9", "Cut the first load", json!({"state": "ready"})),
            root("12", "Old and over", json!({"state": "completed"})),
            root("13", "Closed", json!({"state": "canceled"})),
            member("41", "40", json!({"state": "completed"})),
            member("42", "40", claimed("codex-2")),
            member("43", "40", json!({"state": "canceled"})),
            member("44", "12", json!({"state": "ready"})),
            thread("45", "no goal", json!({}), held("commit it?")),
        ];
        let read = Known::default().goals(&tasks);
        assert_eq!(read.iter().map(|goal| goal.id.0.as_str()).collect::<Vec<_>>(), ["9", "40"]);
        assert_eq!((read[0].state, read[0].lead.clone(), read[0].done, read[0].tasks), (TaskState::Ready, None, 0, 0));
        assert_eq!(read[1].title, "Send reminders to @[t4]");
        assert_eq!((read[1].state, read[1].done, read[1].tasks), (TaskState::Working, 1, 3));
        assert_eq!(read[1].lead, Some(agent("hermes", Some("t2"))));
        assert!(read.iter().all(|goal| goal.questions.is_empty()), "a hold of no goal is no goal's question");
    }

    #[test]
    fn several_questions_of_a_goal_come_oldest_first_with_who_asked() {
        let tasks = [
            root("23", "Reminders", json!({"state": "blocked", "for": format!("{ME}+hermes"), "blocked": {"reason": "Which provider?\nSES or Postmark."}})),
            member("6", "23", held("Can I apply the migrations?")),
            member("7", "23", held("May I send a test email?")),
        ];
        let known = Known::default().held("23", "hermes", Some(300)).held("6", "codex-2", Some(100)).held("7", "claude", Some(200));
        let goal = known.goals(&tasks).remove(0);
        assert_eq!(goal.state, TaskState::Blocked);
        assert_eq!(goal.lead, Some(agent("hermes", Some("t2"))), "the lead's own hold ended its claim");
        assert_eq!(
            goal.questions,
            vec![
                GoalQuestion { task: TaskId("6".into()), by: agent("codex-2", Some("t4")), text: "Can I apply the migrations?".into(), at: Some(100) },
                GoalQuestion { task: TaskId("7".into()), by: agent("claude", None), text: "May I send a test email?".into(), at: Some(200) },
                GoalQuestion { task: TaskId("23".into()), by: agent("hermes", Some("t2")), text: "Which provider?".into(), at: Some(300) },
            ]
        );
    }

    #[test]
    fn a_hold_nobody_recorded_still_asks_without_a_time() {
        let tasks = [root("23", "Reminders", json!({"state": "claimed"})), member("6", "23", held("ok?"))];
        let goal = Known::default().goals(&tasks).remove(0);
        assert_eq!(goal.questions.len(), 1);
        assert_eq!(goal.questions[0].at, None);
        assert_eq!(goal.questions[0].by, Author::Someone { handle: String::new() });
    }

    #[test]
    fn a_parked_question_is_none_yet_and_the_goal_reads_working() {
        let hardline = thread("23", "Reminders", json!({"goal": "23", "hardline": "merge-to-main"}), held("merge it?"));
        let mut known = Known::default().held("23", "hermes", Some(100));
        assert_eq!(known.goals(std::slice::from_ref(&hardline))[0].state, TaskState::Blocked);
        known.parked.insert("23".into());
        let goal = known.goals(&[hardline]).remove(0);
        assert_eq!(goal.state, TaskState::Working);
        assert!(goal.questions.is_empty());
    }

    #[test]
    fn a_goal_whose_lead_did_not_start_reads_failed_and_a_label_less_task_is_its_makers() {
        let mut known = Known::default();
        known.unstarted.insert("23".into(), "no workspace serves nails".into());
        known.makers.insert(format!("{ME}+hermes"), "40".into());
        let tasks = [
            root("23", "Reminders", json!({"state": "ready"})),
            root("40", "Gallery", json!({"state": "claimed"})),
            thread("41", "made by its lead", json!({}), json!({"state": "completed", "by": format!("{ME}+hermes")})),
        ];
        let read = known.goals(&tasks);
        assert_eq!(read[0].state, TaskState::Failed);
        assert_eq!((read[1].done, read[1].tasks), (1, 1));
    }
}
