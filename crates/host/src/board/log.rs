//! A channel's log, as the phone reads it.
//!
//! The board stores the story in two lists that name each other: a channel's
//! messages, oldest first, and its tasks with their state. This module is the
//! one place that turns both into `at-proto`'s `ChannelEntry`, so every rule —
//! which author an actor is, how a mention travels, what a task's line says —
//! is a unit test over captured board JSON.
//!
//! The board names an actor `principal` or `principal+profile`; the phone names
//! a member by its pane. A mention crosses that line here: the board's
//! `@[principal+profile]` becomes `@[pane]` for a member the fleet holds, and
//! `@handle/profile` for one it does not.

use std::collections::BTreeMap;

use at_proto::{Author, ChannelEntry, FileInfo, Hold, Media, MediaKind, PaneId, TaskId, TaskState};

use crate::board::client::{Attachment, By, Event, Message, Task, TaskThread};
use crate::board::leases::at_seconds;

/// Who the host writes as, and where each board profile sits on this host.
#[derive(Debug, Clone, Default)]
pub struct Faces {
    /// The principal the host's token belongs to.
    pub principal: String,
    /// The handle the board knows that principal by.
    pub handle: String,
    /// A profile's pane, for the profiles this fleet is holding.
    pub panes: BTreeMap<String, PaneId>,
}

impl Faces {
    pub fn author(&self, actor: &str) -> Author {
        if actor == self.principal {
            return Author::You;
        }
        if let Some(profile) = actor.strip_prefix(&format!("{}+", self.principal)) {
            return Author::Agent { pane: self.panes.get(profile).cloned(), profile: profile.to_owned() };
        }
        let (handle, profile) = handle_of(actor);
        match profile {
            Some(profile) => Author::Agent { pane: self.panes.get(&profile).cloned(), profile },
            None => Author::Someone { handle },
        }
    }

    /// The author of a message, using the handle the board showed when it did.
    pub fn message_author(&self, message: &Message) -> Author {
        let Some(by) = message.by.as_ref() else {
            return match message.author.as_ref() {
                Some(shown) if !shown.handle.is_empty() => Author::Someone { handle: shown.handle.clone() },
                _ => Author::Someone { handle: String::new() },
            };
        };
        match by {
            By::Record(record) => {
                if record.actor == self.principal {
                    return Author::You;
                }
                if let Some(profile) = record.actor.strip_prefix(&format!("{}+", self.principal)) {
                    return Author::Agent { pane: self.panes.get(profile).cloned(), profile: profile.to_owned() };
                }
                match &record.profile {
                    Some(profile) => Author::Agent { pane: self.panes.get(profile).cloned(), profile: profile.clone() },
                    None => match message.author.as_ref().filter(|shown| !shown.handle.is_empty()) {
                        Some(shown) => Author::Someone { handle: shown.handle.clone() },
                        None => Author::Someone { handle: handle_of(&record.actor).0 },
                    },
                }
            }
            By::Actor(actor) => self.author(actor),
        }
    }
}

/// The board handle and profile an actor id names: `local:user:ada+codex-2` is
/// `ada` as `codex-2`.
fn handle_of(actor: &str) -> (String, Option<String>) {
    let tail = actor.rsplit(':').next().unwrap_or(actor);
    match tail.split_once('+') {
        Some((handle, profile)) => (handle.to_owned(), Some(profile.to_owned())),
        None => (tail.to_owned(), None),
    }
}

/// The board's `@[actor]` mentions as the phone reads them: `@[pane]` for a
/// member the fleet holds, else `@handle` or `@handle/profile`.
pub fn mentions_to_app(text: &str, faces: &Faces) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = rest.find("@[") {
        out.push_str(&rest[..start]);
        let after = &rest[start + 2..];
        let Some(end) = after.find(']') else {
            out.push_str(&rest[start..]);
            return out;
        };
        let actor = &after[..end];
        out.push('@');
        match actor.strip_prefix(&format!("{}+", faces.principal)) {
            Some(profile) => match faces.panes.get(profile) {
                Some(pane) => {
                    out.push('[');
                    out.push_str(&pane.0);
                    out.push(']');
                }
                None => {
                    out.push_str(&faces.handle);
                    out.push('/');
                    out.push_str(profile);
                }
            },
            None if actor == faces.principal => out.push_str(&faces.handle),
            None => {
                let (handle, profile) = handle_of(actor);
                out.push_str(&handle);
                if let Some(profile) = profile {
                    out.push('/');
                    out.push_str(&profile);
                }
            }
        }
        rest = &after[end + 1..];
    }
    out.push_str(rest);
    out
}

/// The phone's `@[pane]` mentions as the board stores them: `@[actor]` for each
/// pane the caller named.
pub fn mentions_to_board(text: &str, actors: &BTreeMap<String, String>) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = rest.find("@[") {
        out.push_str(&rest[..start]);
        let after = &rest[start + 2..];
        let Some(end) = after.find(']') else {
            out.push_str(&rest[start..]);
            return out;
        };
        match actors.get(&after[..end]) {
            Some(actor) => {
                out.push_str("@[");
                out.push_str(actor);
                out.push(']');
            }
            None => {
                out.push_str(&rest[start..start + 2]);
                out.push_str(&after[..end]);
                out.push(']');
            }
        }
        rest = &after[end + 1..];
    }
    out.push_str(rest);
    out
}

/// Past this many characters a first line is a whole spec, not a title.
const TITLE_MAX: usize = 120;

/// A task's first line, and the rest of what it says. A lead that writes its
/// whole spec on one line gets its first sentence as the title, so the
/// thread's head folds the rest as a description (decision BL).
pub fn title_and_detail(text: &str) -> (String, String) {
    let (line, rest) = match text.trim().split_once('\n') {
        Some((line, rest)) => (line.trim_end(), rest.trim()),
        None => (text.trim(), ""),
    };
    if line.chars().count() <= TITLE_MAX {
        return (line.to_owned(), rest.to_owned());
    }
    let Some((title, more)) = first_sentence(line) else {
        return (line.to_owned(), rest.to_owned());
    };
    let detail = if rest.is_empty() { more.to_owned() } else { format!("{more}\n{rest}") };
    (title.to_owned(), detail)
}

/// The first sentence of [line] and what follows it, when anything does. A
/// stop before a lowercase word (`e.g. grey`) does not end a sentence.
fn first_sentence(line: &str) -> Option<(&str, &str)> {
    line.match_indices(['.', '?', '!']).find_map(|(at, _)| {
        let (title, more) = line.split_at(at + 1);
        let next = more.strip_prefix(' ')?.trim_start();
        let first = next.chars().next()?;
        (!first.is_lowercase()).then_some((title, next))
    })
}

/// The phone's word for a board task state.
pub fn state_of(state: &str) -> TaskState {
    match state {
        "waiting" => TaskState::Waiting,
        "ready" => TaskState::Ready,
        "claimed" => TaskState::Working,
        "blocked" => TaskState::Blocked,
        "completed" => TaskState::Done,
        "failed" => TaskState::Failed,
        "canceled" => TaskState::Canceled,
        _ => TaskState::Waiting,
    }
}

/// The latest question a task was held on: who asked and what. A held task
/// shows it with Reply and Resume; once lifted it stays as the record, which
/// the board's history keeps, so it survives a reconnect or a host restart.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Held {
    pub by: Author,
    pub text: String,
}

/// An attachment as the phone draws it, given the SHA-256 of its bytes (the
/// id the phone keys its own copy by): a photo or video by its extension, any
/// other file by its name and size.
pub fn media_of(file: &Attachment, sha: String) -> Media {
    let ext = file.name.rsplit_once('.').map(|(_, ext)| ext.to_ascii_lowercase()).unwrap_or_default();
    match at_proto::media_kind(&ext) {
        Some(kind) => Media { id: sha, kind, file: None },
        None => Media {
            id: sha,
            kind: MediaKind::File,
            file: Some(FileInfo { name: file.name.clone(), bytes: file.size }),
        },
    }
}

/// The SHA-256 an attachment's own name carries: the host uploads a photo or
/// video under its upload name, `<sha>.<ext>`, so it never has to be read back.
pub fn named_sha(file: &Attachment) -> Option<String> {
    at_proto::upload_kind(&file.name)?;
    file.name.split_once('.').map(|(id, _)| id.to_owned())
}

/// The newest `task.blocked` on `task` in a thread's events: its actor and
/// what it asked.
pub fn last_ask(events: &[Event], task: &str) -> Option<(String, String)> {
    events
        .iter()
        .rev()
        .filter(|event| event.kind == "task.blocked" && event.payload.id.as_deref() == Some(task))
        .find_map(|event| Some((event.payload.by.as_ref()?.actor.clone(), event.payload.reason.clone().unwrap_or_default())))
}

/// When the board recorded `task` finishing: its newest `task.completed`,
/// `task.failed` or `task.canceled` in a thread's events. A failed task that
/// was reopened and finished again takes the later one.
pub fn finished_at(events: &[Event], task: &str) -> Option<i64> {
    events
        .iter()
        .rev()
        .filter(|event| matches!(event.kind.as_str(), "task.completed" | "task.failed" | "task.canceled"))
        .filter(|event| event.payload.id.as_deref() == Some(task))
        .find_map(|event| event.created_at.as_deref().and_then(at_seconds))
}

/// The whole log: the channel's messages and tasks in the board's order, with
/// what the host did merged in by time.
pub fn entries(
    messages: &[Message],
    tasks: &[TaskThread],
    asked: &BTreeMap<String, Held>,
    finished: &BTreeMap<String, i64>,
    files: &BTreeMap<String, Media>,
    faces: &Faces,
    host: &[ChannelEntry],
) -> Vec<ChannelEntry> {
    let roots: BTreeMap<&str, &TaskThread> = tasks.iter().map(|thread| (thread.message.id.as_str(), thread)).collect();
    let mut timed: Vec<(i64, ChannelEntry)> = Vec::new();
    for message in messages {
        let at = message_at(message);
        match roots.get(message.id.as_str()) {
            Some(thread) => timed.push((at, task_entry(thread, asked, finished, faces))),
            None => timed.push((
                at,
                ChannelEntry::Message {
                    id: message.id.clone(),
                    by: faces.message_author(message),
                    at,
                    text: mentions_to_app(&message.text, faces),
                    thread: message.re.clone(),
                    media: message.attachments.iter().filter_map(|file| files.get(&file.id).cloned()).collect(),
                },
            )),
        }
    }
    for entry in host {
        timed.push((entry_at(entry), entry.clone()));
    }
    timed.sort_by_key(|(at, _)| *at);
    timed.into_iter().map(|(_, entry)| entry).collect()
}

fn entry_at(entry: &ChannelEntry) -> i64 {
    match entry {
        ChannelEntry::Message { at, .. } | ChannelEntry::Task { at, .. } | ChannelEntry::Host { at, .. } => *at,
    }
}

fn message_at(message: &Message) -> i64 {
    message.created_at.as_deref().and_then(at_seconds).unwrap_or_default()
}

fn task_entry(
    thread: &TaskThread,
    asked: &BTreeMap<String, Held>,
    finished: &BTreeMap<String, i64>,
    faces: &Faces,
) -> ChannelEntry {
    let message = &thread.message;
    let id = message.id.clone();
    let at = message_at(message);
    let task = message.task.as_ref();
    let state = task.map(|task| state_of(&task.state)).unwrap_or(TaskState::Waiting);
    let (title, detail) = title_and_detail(&message.text);
    let by = faces.message_author(message);
    let question = asked.get(&id);
    let holder = task
        .and_then(|task| task.claim.as_ref().map(|claim| faces.author(&claim.actor)))
        .or_else(|| task.filter(|task| task.blocked.is_some()).and(question).map(|held| held.by.clone()));
    let hold = match task.and_then(|task| task.blocked.as_ref()) {
        // The board's own word for what is asked now; who asked comes from its
        // history, else the claim's holder, the one a hold comes from.
        Some(blocked_note) => Some(Hold {
            by: question.map(|held| held.by.clone()).or_else(|| holder.clone()).unwrap_or_else(|| by.clone()),
            text: blocked_note.reason.clone(),
            answered: false,
        }),
        None => question.map(|held| Hold { by: held.by.clone(), text: held.text.clone(), answered: true }),
    };
    ChannelEntry::Task {
        id: TaskId(id),
        by,
        at,
        title,
        detail,
        state,
        holder,
        needs: task.map(|task| task.needs.iter().cloned().map(TaskId).collect()).unwrap_or_default(),
        hold,
        result: task.and_then(|task| match task.state.as_str() {
            "completed" => task.result.clone(),
            "failed" | "canceled" => task.result.clone().or_else(|| task.reason.clone()),
            _ => None,
        }),
        finished_at: finished_time(task, thread, finished.get(&thread.message.id).copied()),
    }
}

/// [`finished_at`] read from the task's history, `recorded`.
fn finished_time(task: Option<&Task>, thread: &TaskThread, recorded: Option<i64>) -> Option<i64> {
    let state = task?.state.as_str();
    if !matches!(state, "completed" | "failed" | "canceled") {
        return None;
    }
    // No view of a task says when it finished; without its history (the read
    // failed) the thread's last message is the nearest the view gives.
    recorded.or_else(|| thread.last.as_ref().and_then(|last| last.created_at.as_deref()).and_then(at_seconds))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::board::client::{Detail, Message, TaskThread};
    use serde::Deserialize;

    const ME: &str = "local:user:aguxez";

    #[derive(Deserialize)]
    struct Page {
        messages: Vec<Message>,
    }

    #[derive(Deserialize)]
    struct Tasks {
        tasks: Vec<TaskThread>,
    }

    fn faces(panes: &[(&str, &str)]) -> Faces {
        Faces {
            principal: ME.into(),
            handle: "aguxez".into(),
            panes: panes.iter().map(|(profile, pane)| ((*profile).to_owned(), PaneId((*pane).to_owned()))).collect(),
        }
    }

    fn channel() -> Vec<Message> {
        serde_json::from_str::<Page>(include_str!("../../tests/fixtures/board/messages.json"))
            .expect("the captured channel")
            .messages
    }

    fn tasks() -> Vec<TaskThread> {
        serde_json::from_str::<Tasks>(include_str!("../../tests/fixtures/board/tasks.json"))
            .expect("the captured tasks")
            .tasks
    }

    fn blocked_thread() -> Detail {
        serde_json::from_str(include_str!("../../tests/fixtures/board/thread-blocked.json")).expect("the blocked task")
    }

    fn id_of(entry: &ChannelEntry) -> String {
        match entry {
            ChannelEntry::Message { id, .. } => id.clone(),
            ChannelEntry::Task { id, .. } => id.0.clone(),
            ChannelEntry::Host { .. } => "host".into(),
        }
    }

    #[test]
    fn a_channel_reads_oldest_first_and_every_message_is_one_entry() {
        let entries = entries(&channel(), &[], &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &[]);
        assert_eq!(
            entries.iter().map(id_of).collect::<Vec<_>>(),
            vec!["2", "4", "5", "7", "9", "14", "18", "22", "25"]
        );
        assert!(entries.iter().all(|entry| matches!(entry, ChannelEntry::Message { .. })), "nothing is a task yet");
        let reply = entries.iter().find(|entry| id_of(entry) == "14").expect("the reply");
        assert!(
            matches!(reply, ChannelEntry::Message { thread: Some(root), by: Author::You, .. } if root == "5"),
            "a reply names its root, and the person is You: {reply:?}"
        );
        let root = entries.iter().find(|entry| id_of(entry) == "2").expect("the root");
        assert!(matches!(root, ChannelEntry::Message { thread: None, .. }));
    }

    #[test]
    fn a_task_line_follows_its_state_needs_holder_and_result() {
        let entries = entries(&channel(), &tasks(), &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &[]);
        let line = |id: &str| entries.iter().find(|entry| id_of(entry) == id).cloned().expect("a task");
        match line("7") {
            ChannelEntry::Task { state, needs, holder, .. } => {
                assert_eq!(state, TaskState::Waiting);
                assert_eq!(needs, vec![TaskId("5".into())]);
                assert_eq!(holder, None, "nobody holds a waiting task");
            }
            other => panic!("expected a task, got {other:?}"),
        }
        match line("9") {
            ChannelEntry::Task { state, result, finished_at, by, .. } => {
                assert_eq!(state, TaskState::Done);
                assert_eq!(result.as_deref(), Some("tests pass in 0.4s"));
                assert_eq!(
                    finished_at, None,
                    "the board's task list dates a finished task by its last reply, and this one has none"
                );
                assert_eq!(by, Author::You, "the person wrote task 9");
            }
            other => panic!("expected a task, got {other:?}"),
        }
        match line("18") {
            ChannelEntry::Task { state, result, .. } => {
                assert_eq!(state, TaskState::Failed);
                assert_eq!(result.as_deref(), Some("the key store refused the rotation"));
            }
            other => panic!("expected a task, got {other:?}"),
        }
        match line("22") {
            ChannelEntry::Task { state, result, .. } => {
                assert_eq!(state, TaskState::Canceled);
                assert_eq!(result.as_deref(), Some("superseded by the new job"));
            }
            other => panic!("expected a task, got {other:?}"),
        }
    }

    fn asked(actor: &str) -> BTreeMap<String, Held> {
        let held = Held { by: faces(&[]).author(actor), text: "commit it? the sandbox cannot write .git".into() };
        [("5".to_owned(), held)].into_iter().collect()
    }

    #[test]
    fn a_hold_names_who_asked_and_what_they_asked_and_the_held_task_is_theirs() {
        let detail = blocked_thread();
        let messages = vec![detail.message.clone()];
        let threads = vec![TaskThread { message: detail.message, replies: 0, last: None }];
        let entries = entries(&messages, &threads, &asked("local:user:aguxez+codex"), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &[]);
        match entries.first().expect("the task") {
            ChannelEntry::Task { state, holder, hold, .. } => {
                assert_eq!(*state, TaskState::Blocked);
                assert_eq!(holder, &Some(Author::Agent { pane: None, profile: "codex".into() }));
                let hold = hold.as_ref().expect("a hold");
                assert_eq!(hold.by, Author::Agent { pane: None, profile: "codex".into() });
                assert_eq!(hold.text, "commit it? the sandbox cannot write .git");
                assert!(!hold.answered);
            }
            other => panic!("expected a task, got {other:?}"),
        }
    }

    #[test]
    fn a_lifted_hold_is_drawn_answered_from_the_history_alone() {
        // A fresh read, as after a reconnect or a host restart: nothing was
        // shown before, and the board's history still names the question.
        let ready = channel().into_iter().find(|message| message.id == "5").expect("the task, now ready");
        let entries = entries(&[ready], &tasks(), &asked("local:user:aguxez+codex"), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &[]);
        match entries.first().expect("the task") {
            ChannelEntry::Task { hold, state, .. } => {
                assert_eq!(*state, TaskState::Ready);
                let hold = hold.as_ref().expect("the question stays");
                assert!(hold.answered, "the board lifted it");
                assert_eq!(hold.by, Author::Agent { pane: None, profile: "codex".into() });
                assert_eq!(hold.text, "commit it? the sandbox cannot write .git");
            }
            other => panic!("expected a task, got {other:?}"),
        }
    }

    fn completed_history() -> Vec<Event> {
        #[derive(Deserialize)]
        struct Events {
            events: Vec<Event>,
        }
        serde_json::from_str::<Events>(include_str!("../../tests/fixtures/board/events-completed.json"))
            .expect("the captured history")
            .events
    }

    #[test]
    fn a_task_finished_when_the_board_recorded_it_not_at_a_later_reply() {
        // Captured from vb serve 0.54.0: #100 completed at 10:27:27, and a reply came at 10:30:03.
        let events = completed_history();
        let completed = at_seconds("2026-11-23T10:27:27.580Z");
        let reply = at_seconds("2026-11-23T10:30:03.076Z");
        assert_eq!(finished_at(&events, "100"), completed);
        assert_eq!(finished_at(&events, "101"), None, "another task's history says nothing of it");

        let mut thread = tasks().into_iter().next().expect("a captured task");
        thread.message.id = "100".into();
        if let Some(task) = thread.message.task.as_mut() {
            task.state = "completed".into();
        }
        thread.last = events.iter().rev().find_map(|event| event.message.clone().filter(|m| m.re.is_some()));
        assert_eq!(thread.last.as_ref().and_then(|last| last.created_at.as_deref()).and_then(at_seconds), reply);

        let finished = BTreeMap::from([("100".to_owned(), completed.expect("a time"))]);
        let roots = [thread.message.clone()];
        let at = |finished: &BTreeMap<String, i64>| match &entries(&roots, &[thread.clone()], &BTreeMap::new(), finished, &BTreeMap::new(), &faces(&[]), &[])[..] {
            [ChannelEntry::Task { finished_at, .. }] => *finished_at,
            other => panic!("one task line, got {other:?}"),
        };
        assert_eq!(at(&finished), completed);
        assert_eq!(at(&BTreeMap::new()), reply, "with no history read, the last message is all the view gives");
    }

    #[test]
    fn a_reopened_task_finished_at_its_newest_end() {
        let events: Vec<Event> = serde_json::from_str(
            r#"[{"cursor":"3","type":"task.failed","createdAt":"2026-11-23T10:00:00.000Z","payload":{"id":"6","reason":"tests failed"}},
                {"cursor":"4","type":"task.reopened","createdAt":"2026-11-23T10:05:00.000Z","payload":{"id":"6"}},
                {"cursor":"5","type":"task.completed","createdAt":"2026-11-23T10:20:00.000Z","payload":{"id":"6","result":"a1c9e3"}},
                {"cursor":"6","type":"message.posted","createdAt":"2026-11-23T10:25:00.000Z","payload":{"re":"6"}}]"#,
        )
        .expect("events");
        assert_eq!(finished_at(&events, "6"), at_seconds("2026-11-23T10:20:00.000Z"));
    }

    #[test]
    fn the_last_ask_is_the_newest_hold_on_that_task() {
        let events: Vec<Event> = serde_json::from_str(
            r#"[{"cursor":"13","type":"task.blocked","payload":{"id":"6","reason":"which greeting?","by":{"actor":"local:user:a+codex","principal":"local:user:a","profile":"codex"}}},
                {"cursor":"15","type":"task.unblocked","payload":{"id":"6","by":{"actor":"local:user:a","principal":"local:user:a","profile":null}}},
                {"cursor":"19","type":"task.blocked","payload":{"id":"6","reason":"the exact wording?","by":{"actor":"local:user:a+codex-2","principal":"local:user:a","profile":"codex-2"}}},
                {"cursor":"20","type":"task.blocked","payload":{"id":"7","reason":"other task","by":{"actor":"local:user:a+claude","principal":"local:user:a","profile":"claude"}}},
                {"cursor":"22","type":"task.unblocked","payload":{"id":"6","by":{"actor":"local:user:a","principal":"local:user:a","profile":null}}}]"#,
        )
        .expect("events");
        assert_eq!(last_ask(&events, "6"), Some(("local:user:a+codex-2".into(), "the exact wording?".into())));
        assert_eq!(last_ask(&events, "8"), None);
    }

    #[test]
    fn a_mention_of_a_member_the_fleet_holds_is_its_pane() {
        let text = "@[local:user:aguxez+codex-2] and @[local:user:aguxez] and @[other:user:x+claude] and @[stranger]";
        assert_eq!(
            mentions_to_app(text, &faces(&[("codex-2", "t4")])),
            "@[t4] and @aguxez and @x/claude and @stranger"
        );
        assert_eq!(
            mentions_to_app("@[local:user:aguxez+codex-2]", &faces(&[])),
            "@aguxez/codex-2",
            "a member whose terminal is gone is named, not dropped"
        );
    }

    #[test]
    fn a_pane_mention_becomes_the_boards_actor() {
        let actors: BTreeMap<String, String> = [("t4".to_owned(), "local:user:aguxez+codex-2".to_owned())]
            .into_iter()
            .collect();
        assert_eq!(
            mentions_to_board("@[t4] plan it, cc @[t9]", &actors),
            "@[local:user:aguxez+codex-2] plan it, cc @[t9]",
            "a pane the caller did not name is left as it came"
        );
        assert_eq!(mentions_to_board("nothing here", &actors), "nothing here");
        assert_eq!(mentions_to_board("@[unterminated", &actors), "@[unterminated");
    }

    #[test]
    fn a_task_is_its_first_line_and_the_rest_is_detail() {
        assert_eq!(
            title_and_detail("Add reminder_at to bookings\nmigration 0042 plus the model field"),
            ("Add reminder_at to bookings".to_owned(), "migration 0042 plus the model field".to_owned())
        );
        assert_eq!(title_and_detail("one line"), ("one line".to_owned(), String::new()));
        assert_eq!(title_and_detail("head\n\nbody\n"), ("head".to_owned(), "body".to_owned()));
    }

    #[test]
    fn a_spec_written_as_one_long_line_takes_its_first_sentence_as_the_title() {
        let spec = "Goal #452 step 2/2: make one edit of our source clip, following the spec posted in the \
                    research task's thread (read it first). Source: board attachment NI58EK20, already at \
                    /tmp/g452/source.mp4. Draw an iOS-style switch, e.g. grey to green.";
        let (title, detail) = title_and_detail(spec);
        assert_eq!(
            title,
            "Goal #452 step 2/2: make one edit of our source clip, following the spec posted in the research \
             task's thread (read it first)."
        );
        assert!(detail.starts_with("Source: board attachment NI58EK20"), "{detail}");
        assert!(detail.ends_with("grey to green."), "{detail}");

        let (title, detail) = title_and_detail(&format!("{spec}\nRules: no push."));
        assert!(title.ends_with("(read it first)."), "{title}");
        assert!(detail.ends_with("grey to green.\nRules: no push."), "{detail}");

        let short = "Fix the head. It overlaps.";
        assert_eq!(title_and_detail(short), (short.to_owned(), String::new()), "a short line stays whole");
        let abbreviated = "Draw an iOS-style switch in the media sheet's controls row, e.g. grey to green, with the \
                           thumb sliding across. Then wire it to the setting.";
        let (title, detail) = title_and_detail(abbreviated);
        assert!(title.ends_with("with the thumb sliding across."), "a stop before a lowercase word is no sentence end: {title}");
        assert_eq!(detail, "Then wire it to the setting.");
        let unbroken = "word ".repeat(40);
        assert_eq!(title_and_detail(&unbroken).0, unbroken.trim(), "no sentence end, nothing to split at");
    }

    #[test]
    fn each_board_state_is_one_of_the_phones_own() {
        for (board, phone) in [
            ("waiting", TaskState::Waiting),
            ("ready", TaskState::Ready),
            ("claimed", TaskState::Working),
            ("blocked", TaskState::Blocked),
            ("completed", TaskState::Done),
            ("failed", TaskState::Failed),
            ("canceled", TaskState::Canceled),
        ] {
            assert_eq!(state_of(board), phone, "{board}");
        }
        assert_eq!(state_of("something new"), TaskState::Waiting);
    }

    #[test]
    fn what_the_host_did_is_merged_into_the_log_by_time() {
        let starts = vec![crate::board::channels::Start {
            at: 1_760_000_000,
            channel: "nails".into(),
            lead: PaneId("t2".into()),
            worker: PaneId("t4".into()),
        }];
        let host = crate::board::channels::host_entries(&starts, &[], "nails");
        let entries = entries(&[], &[], &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &host);
        assert!(matches!(&entries[0], ChannelEntry::Host { at: 1_760_000_000, .. }));
    }

    #[test]
    fn the_person_is_you_and_everyone_else_is_named() {
        let faces = faces(&[("codex", "t2")]);
        assert_eq!(faces.author(ME), Author::You);
        assert_eq!(
            faces.author("local:user:aguxez+codex"),
            Author::Agent { pane: Some(PaneId("t2".into())), profile: "codex".into() }
        );
        assert_eq!(
            faces.author("local:user:aguxez+codex-9"),
            Author::Agent { pane: None, profile: "codex-9".into() }
        );
        assert_eq!(faces.author("someone:user:sam"), Author::Someone { handle: "sam".into() });
    }
}

