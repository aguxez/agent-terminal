//! When a lead starts a goal in a clean conversation, and what it is told.
//!
//! A lead lives as long as its channel, so every ring would otherwise land in
//! one conversation that only grows. The board keeps what a lead needs, so a
//! new goal starts in a new conversation (the harness's own `/new` or
//! `/clear`) with one line that says where the channel stands. This module is
//! the rule and the line; `glue` sends them.
//!
//! A new goal is the person speaking to the lead while the channel is at rest:
//! no task in it is unfinished, and the lead has been idle for [`QUIET_MS`].
//! A worker's done line or an agent's message never starts one, so a goal in
//! progress keeps its conversation.

use crate::board::channels::finished;
use crate::board::client::{Message, TaskThread};
use crate::board::doorbell::Terminal;
use crate::runtime::Status;

/// How long a lead has been idle before the person's next message to it
/// counts as a new goal: a conversation that stopped.
pub const QUIET_MS: u64 = 10 * 60 * 1000;

/// The newest top-level messages a fresh lead is shown, so a follow-up like
/// "revert that too" still finds what it follows.
pub const RECENT: usize = 8;

/// How much of a message's first line the brief keeps.
const FIRST_LINE: usize = 100;

/// Whether the person's message to `lead` starts a new goal: [`quiet`] and
/// [`at_rest`], with `tasks` read from the board for this decision (a cache
/// that was never filled would read as a channel with no tasks).
pub fn starts_goal(lead: &Terminal, tasks: &[TaskThread], now_ms: u64) -> bool {
    quiet(lead, now_ms) && at_rest(tasks)
}

/// The lead is up, idle, and has been for [`QUIET_MS`]. `since` and `now_ms`
/// are wall-clock milliseconds: core's `status_ms`, which is why the glue runs
/// only on the core runtime (the TUI's episode is a sequence number).
pub fn quiet(lead: &Terminal, now_ms: u64) -> bool {
    matches!(lead.status, Status::Idle | Status::Done) && lead.ready && now_ms.saturating_sub(lead.since) >= QUIET_MS
}

/// No task in the channel is unfinished.
pub fn at_rest(tasks: &[TaskThread]) -> bool {
    tasks.iter().filter_map(|thread| thread.message.task.as_ref()).all(|task| finished(&task.state))
}

/// What a fresh lead is told ahead of its ring, on one line: who it is on the
/// board, that this conversation is a new goal, and the channel's newest
/// top-level messages (oldest first, as `messages` gives them) before
/// `current`, the message the ring names.
pub fn brief(introduction: &str, channel: &str, messages: &[Message], current: &str, principal: &str) -> String {
    let roots: Vec<&Message> = messages.iter().filter(|message| message.re.is_none() && message.id != current).collect();
    let recent = &roots[roots.len().saturating_sub(RECENT)..];
    let mut line = format!("{introduction} board: this is a fresh conversation for a new goal in channel {channel}.");
    if !recent.is_empty() {
        let said: Vec<String> = recent
            .iter()
            .map(|message| format!("#{} {}: {}", message.id, author(message, principal), first_line(&message.text)))
            .collect();
        line.push_str(&format!(" The newest messages in the channel, oldest first: {}.", said.join(" | ")));
        line.push_str(" Read any of them with vb read <id>.");
    }
    line
}

/// `person` for the person, else the board profile that wrote it.
fn author(message: &Message, principal: &str) -> String {
    match message.actor() {
        Some(actor) if actor == principal => "person".to_owned(),
        Some(actor) => actor.rsplit_once('+').map_or(actor, |(_, profile)| profile).to_owned(),
        None => "unknown".to_owned(),
    }
}

/// A message's first line, without control characters: the brief is typed
/// into an agent's terminal, where a carriage return would submit it early and
/// an escape could end a bracketed paste.
fn first_line(text: &str) -> String {
    let line = text.lines().map(str::trim).find(|line| !line.is_empty()).unwrap_or("");
    let clean: String = line.chars().filter(|c| !c.is_control()).collect();
    match clean.char_indices().nth(FIRST_LINE) {
        Some((cut, _)) => format!("{}…", &clean[..cut]),
        None => clean,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lead(status: Status, since: u64) -> Terminal {
        Terminal {
            pane: "t12".into(),
            profile: "hermes-2".into(),
            actor: "local:user:aguxez+hermes-2".into(),
            channel: "agent-terminal".into(),
            kind: Some("hermes".into()),
            parent: None,
            lead: None,
            cwd: Some("/home/u/src/agent-terminal".into()),
            status,
            ready: true,
            since,
        }
    }

    fn task(state: &str) -> TaskThread {
        serde_json::from_value(serde_json::json!({
            "message": { "id": "34", "channel": "agent-terminal", "text": "t", "task": { "state": state } }
        }))
        .expect("a task")
    }

    fn message(id: &str, actor: &str, text: &str, re: Option<&str>) -> Message {
        serde_json::from_value(serde_json::json!({ "id": id, "channel": "agent-terminal", "text": text, "re": re, "by": actor }))
            .expect("a message")
    }

    const NOW: u64 = 100 * 60 * 1000;

    #[test]
    fn a_quiet_idle_lead_in_a_channel_at_rest_starts_a_goal() {
        let tasks = vec![task("completed"), task("canceled"), task("failed")];
        assert!(starts_goal(&lead(Status::Idle, NOW - QUIET_MS), &tasks, NOW));
        assert!(starts_goal(&lead(Status::Done, NOW - QUIET_MS - 1), &[], NOW));
    }

    #[test]
    fn a_recent_busy_or_unfinished_channel_keeps_the_conversation() {
        assert!(!starts_goal(&lead(Status::Idle, NOW - QUIET_MS + 1), &[], NOW), "talked within ten minutes");
        assert!(!starts_goal(&lead(Status::Working, 0), &[], NOW), "mid-turn");
        for state in ["waiting", "ready", "claimed", "blocked"] {
            assert!(!starts_goal(&lead(Status::Idle, 0), &[task("completed"), task(state)], NOW), "a {state} task is a goal in progress");
        }
        let mut booting = lead(Status::Idle, 0);
        booting.ready = false;
        assert!(!starts_goal(&booting, &[], NOW));
    }

    #[test]
    fn the_brief_names_the_newest_top_level_messages_oldest_first() {
        let mut messages: Vec<Message> = (1..=10)
            .map(|n| message(&n.to_string(), "local:user:aguxez", &format!("goal {n}\nmore"), None))
            .collect();
        messages.push(message("11", "local:user:aguxez+codex-3", "a reply", Some("10")));
        messages.push(message("12", "local:user:aguxez+hermes-2", "Reverted it", None));
        messages.push(message("13", "local:user:aguxez", "the message the ring names", None));
        let line = brief("You are board profile hermes-2.", "agent-terminal", &messages, "13", "local:user:aguxez");
        assert_eq!(
            line,
            "You are board profile hermes-2. board: this is a fresh conversation for a new goal in channel agent-terminal. \
             The newest messages in the channel, oldest first: #4 person: goal 4 | #5 person: goal 5 | #6 person: goal 6 | #7 person: goal 7 | \
             #8 person: goal 8 | #9 person: goal 9 | #10 person: goal 10 | #12 hermes-2: Reverted it. Read any of them with vb read <id>."
        );
    }

    #[test]
    fn a_long_first_line_is_cut_and_an_empty_channel_says_only_who_and_what() {
        let long = "x".repeat(150);
        let line = brief("Intro.", "c", &[message("1", "local:user:aguxez", &long, None)], "2", "local:user:aguxez");
        assert!(line.contains(&format!("#1 person: {}…", "x".repeat(100))));
        assert_eq!(brief("Intro.", "c", &[], "2", "local:user:aguxez"), "Intro. board: this is a fresh conversation for a new goal in channel c.");
    }

    #[test]
    fn control_characters_never_reach_the_terminal() {
        let typed = "x\r/clear\r\u{1b}[201~ rest";
        let line = brief("Intro.", "c", &[message("1", "local:user:aguxez+codex-3", typed, None)], "2", "local:user:aguxez");
        assert!(line.contains("#1 codex-3: x/clear[201~ rest"), "{line}");
        assert!(!line.chars().any(char::is_control));
    }
}
