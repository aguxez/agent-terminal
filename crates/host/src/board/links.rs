//! Links between related goals in a channel (goal #15707): stored as symmetric
//! labels `goal.link.<other>=<unix_s>` on each goal's root, with
//! `goal.link_told.<other>=<unix_s>` once a goal's lead has been told.
//!
//! Pure rules only; `glue::canvas`, `serve::canvas`, and `a2a` perform I/O.

use std::collections::{BTreeMap, BTreeSet};

use crate::board::channels::finished;
use crate::board::client::{Message, TaskThread};
use crate::board::{goals, standing};

/// Prefix of the label on a goal's root naming a linked goal:
/// `goal.link.<other_id>=<unix_s>`.
pub const LINK_PREFIX: &str = "goal.link.";

/// Prefix of the label on a goal's root recording that its lead has been told
/// about a linked goal: `goal.link_told.<other_id>=<unix_s>`.
pub const LINK_TOLD_PREFIX: &str = "goal.link_told.";

pub fn link_label(other: &str) -> String {
    format!("{LINK_PREFIX}{other}")
}

pub fn told_label(other: &str) -> String {
    format!("{LINK_TOLD_PREFIX}{other}")
}

/// The goal ids named by `goal.link.*` labels on `root`, oldest first.
pub fn direct_links(root: &Message) -> Vec<String> {
    let mut ids: Vec<String> = root
        .labels
        .keys()
        .filter_map(|key| key.strip_prefix(LINK_PREFIX))
        .map(str::trim)
        .filter(|other| !other.is_empty() && *other != root.id)
        .map(str::to_owned)
        .collect();
    ids.sort_by(|left, right| goals::id_rank(left).cmp(&goals::id_rank(right)));
    ids.dedup();
    ids
}

/// Symmetric map of linked goals among `tasks`, oldest first per goal.
/// Only goals present in `tasks` are included.
pub fn links_by_goal(tasks: &[TaskThread]) -> BTreeMap<String, Vec<String>> {
    let known: BTreeSet<&str> = tasks
        .iter()
        .map(|thread| &thread.message)
        .filter(|message| goals::is_goal(message) && message.task.is_some())
        .map(|message| message.id.as_str())
        .collect();
    let mut edges: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    for thread in tasks {
        let root = &thread.message;
        if !known.contains(root.id.as_str()) {
            continue;
        }
        for other in direct_links(root) {
            if !known.contains(other.as_str()) {
                continue;
            }
            edges.entry(root.id.clone()).or_default().insert(other.clone());
            edges.entry(other).or_default().insert(root.id.clone());
        }
    }
    edges
        .into_iter()
        .map(|(goal, others)| {
            let mut list: Vec<String> = others.into_iter().collect();
            list.sort_by(|left, right| goals::id_rank(left).cmp(&goals::id_rank(right)));
            (goal, list)
        })
        .collect()
}

fn state_of(root: &Message) -> &str {
    root.task.as_ref().map_or("", |task| task.state.as_str())
}

/// Whether `a` and `b` may be linked (or unlinked). Linking requires two
/// distinct open goals in the same channel; unlinking works even after one
/// finishes.
pub fn validate(a: &Message, b: &Message, unlink: bool) -> Result<(), String> {
    if a.id == b.id {
        return Err(format!("goal #{} cannot be linked to itself", a.id));
    }
    if !goals::is_goal(a) {
        return Err(format!("#{} is not a goal", a.id));
    }
    if !goals::is_goal(b) {
        return Err(format!("#{} is not a goal", b.id));
    }
    if a.channel != b.channel {
        return Err(format!("goals #{} and #{} are in different channels", a.id, b.id));
    }
    if !unlink {
        if finished(state_of(a)) {
            return Err(format!("goal #{} is already finished", a.id));
        }
        if finished(state_of(b)) {
            return Err(format!("goal #{} is already finished", b.id));
        }
    }
    Ok(())
}

/// For each open, unparked, non-restarting goal in `tasks`, the linked open
/// goals that its lead has not yet been told about.
pub fn untold(tasks: &[TaskThread]) -> Vec<(String, Vec<String>)> {
    let by_goal = links_by_goal(tasks);
    let roots: BTreeMap<&str, &Message> = tasks
        .iter()
        .map(|thread| &thread.message)
        .filter(|message| goals::is_goal(message) && message.task.is_some())
        .map(|message| (message.id.as_str(), message))
        .collect();
    let is_active = |root: &Message| {
        !finished(state_of(root))
            && standing::parked(root).is_none()
            && !root.labels.contains_key(standing::RESTART_LABEL)
    };
    let mut owed = Vec::new();
    for (goal, linked) in by_goal {
        let Some(root) = roots.get(goal.as_str()).copied() else { continue };
        if !is_active(root) {
            continue;
        }
        let missing: Vec<String> = linked
            .into_iter()
            .filter(|other| roots.get(other.as_str()).is_some_and(|other_root| !finished(state_of(other_root))))
            .filter(|other| !root.labels.contains_key(&told_label(other)))
            .collect();
        if !missing.is_empty() {
            owed.push((goal, missing));
        }
    }
    owed.sort_by(|left, right| goals::id_rank(&left.0).cmp(&goals::id_rank(&right.0)));
    owed
}

/// All `goal.link_told.*` label keys currently set on `root`, to clear when a
/// fresh lead takes over a goal.
pub fn told_labels(root: &Message) -> Vec<String> {
    root.labels.keys().filter(|key| key.starts_with(LINK_TOLD_PREFIX)).cloned().collect()
}

/// Key in `Owed` for one `(goal, other)` link notice.
pub fn owed_key(goal: &str, other: &str) -> String {
    format!("link:{goal}:{other}")
}

/// One line typed to `goal`'s idle lead naming each newly linked goal
/// `(id, title, lead_profile)`.
pub fn told_line(goal: &str, linked: &[(String, String, Option<String>)]) -> String {
    let describe = |(id, title, lead): &(String, String, Option<String>)| match lead {
        Some(profile) if !title.is_empty() => format!("#{id} (\"{title}\", lead {profile})"),
        Some(profile) => format!("#{id} (lead {profile})"),
        None if !title.is_empty() => format!("#{id} (\"{title}\")"),
        None => format!("#{id}"),
    };
    if let [only] = linked {
        format!(
            "board: goal #{goal} is linked with goal {}. Coordinate so you do not step on each other's toes; inspect it with `vb read {}`.",
            describe(only),
            only.0
        )
    } else {
        let items: Vec<String> = linked.iter().map(describe).collect();
        format!(
            "board: goal #{goal} is linked with goals {}. Coordinate so you do not step on each other's toes; inspect them with `vb read <id>`.",
            items.join(", ")
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn goal(id: &str, state: &str, labels: &[(&str, &str)]) -> TaskThread {
        let mut map = BTreeMap::from([(goals::GOAL_LABEL.to_owned(), id.to_owned())]);
        for (key, value) in labels {
            map.insert((*key).to_owned(), (*value).to_owned());
        }
        serde_json::from_value(json!({
            "message": {
                "id": id,
                "channel": "redil",
                "text": format!("Goal {id}"),
                "labels": map,
                "task": { "state": state }
            },
            "replies": 0,
            "last": null
        }))
        .expect("goal thread")
    }

    #[test]
    fn links_are_symmetric_and_ignore_unknown_or_self() {
        let tasks = vec![
            goal("10", "working", &[("goal.link.20", "100"), ("goal.link.10", "100"), ("goal.link.999", "100")]),
            goal("20", "ready", &[]),
            goal("30", "working", &[("goal.link.10", "101")]),
        ];
        let map = links_by_goal(&tasks);
        assert_eq!(map.get("10").map(Vec::as_slice), Some(["20".to_owned(), "30".to_owned()].as_slice()));
        assert_eq!(map.get("20").map(Vec::as_slice), Some(["10".to_owned()].as_slice()));
        assert_eq!(map.get("30").map(Vec::as_slice), Some(["10".to_owned()].as_slice()));
    }

    #[test]
    fn validate_rejects_self_and_finished_links_but_allows_unlinking_finished() {
        let a = goal("10", "working", &[]).message;
        let b = goal("20", "working", &[]).message;
        let done = goal("30", "completed", &[]).message;
        assert!(validate(&a, &b, false).is_ok());
        assert!(validate(&a, &a, false).is_err());
        assert!(validate(&a, &done, false).is_err());
        assert!(validate(&a, &done, true).is_ok());
    }

    #[test]
    fn untold_skips_told_parked_and_finished_goals() {
        let tasks = vec![
            goal("10", "working", &[("goal.link.20", "100"), ("goal.link_told.20", "100")]),
            goal("20", "working", &[("goal.link.10", "100")]),
            goal("30", "working", &[("goal.link.20", "101"), (standing::PARKED_LABEL, "102")]),
        ];
        let owed = untold(&tasks);
        assert_eq!(owed, vec![("20".to_owned(), vec!["10".to_owned(), "30".to_owned()])]);
    }

    #[test]
    fn told_line_mentions_linked_goal_and_vb_read() {
        let line = told_line("10", &[("20".into(), "Fix layout".into(), Some("codex-4".into()))]);
        assert!(line.contains("goal #10 is linked with goal #20"));
        assert!(line.contains("Fix layout"));
        assert!(line.contains("lead codex-4"));
        assert!(line.contains("vb read 20"));
    }
}
