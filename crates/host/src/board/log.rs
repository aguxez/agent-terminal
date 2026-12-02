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

use std::collections::{BTreeMap, BTreeSet};

use at_proto::{Author, ChannelEntry, ChannelGoal, FileInfo, GoalCloser, Hold, Media, MediaKind, PaneId, ReadBack, TaskId, TaskState};

use crate::board::client::{Attachment, By, Event, Message, Task, TaskThread};
use crate::board::goals;
use crate::board::terms;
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
    /// When the board recorded the hold, unix seconds, when its history says.
    pub at: Option<i64>,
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

/// The newest `task.blocked` on `task` in a thread's events: its actor, what
/// it asked and when the board recorded it.
pub fn last_ask(events: &[Event], task: &str) -> Option<Ask> {
    events
        .iter()
        .rev()
        .filter(|event| event.kind == "task.blocked" && event.payload.id.as_deref() == Some(task))
        .find_map(|event| {
            Some(Ask {
                actor: event.payload.by.as_ref()?.actor.clone(),
                text: event.payload.reason.clone().unwrap_or_default(),
                at: event.created_at.as_deref().and_then(at_seconds),
            })
        })
}

/// A hold as the board's history records it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ask {
    pub actor: String,
    pub text: String,
    pub at: Option<i64>,
}

/// When `task` was last claimed.
pub fn started_at(events: &[Event], task: &str) -> Option<i64> {
    events
        .iter()
        .rev()
        .filter(|event| event.kind == "task.claimed" && event.payload.id.as_deref() == Some(task))
        .find_map(|event| event.created_at.as_deref().and_then(at_seconds))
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

/// Who finished `task`: the actor of its newest `task.completed`,
/// `task.failed` or `task.canceled` in a thread's events. No view of a task
/// says, and a completed goal's claim is gone with its lead's name in it.
pub fn closer(events: &[Event], task: &str) -> Option<String> {
    events
        .iter()
        .rev()
        .filter(|event| matches!(event.kind.as_str(), "task.completed" | "task.failed" | "task.canceled"))
        .filter(|event| event.payload.id.as_deref() == Some(task))
        .find_map(|event| Some(event.payload.by.as_ref()?.actor.clone()))
}

/// What a channel's goals need besides its task list (decision BO).
#[derive(Debug, Clone, Default)]
pub struct GoalFacts {
    /// The goals whose lead failed to start, with why (decision BR): they read
    /// `failed` while the board's task stays as it is.
    pub unstarted: BTreeMap<String, String>,
    /// Who finished each finished task, by task, from its history.
    pub closers: BTreeMap<String, String>,
    /// The name the app gave each goal's lead, by goal: while it runs from
    /// the fleet, once it ended from the host's record.
    pub leads: BTreeMap<String, String>,
    /// The goal of each bound terminal, by the actor it writes as: a task with
    /// no `goal` label belongs to its maker's goal.
    pub makers: BTreeMap<String, String>,
    /// The goals whose lead rested past the grace with nothing working
    /// (decision BY), as the glue's last pass found them.
    pub stalled: BTreeSet<String>,
}

impl GoalFacts {
    pub(crate) fn goal_of(&self, message: &Message) -> Option<String> {
        goals::goal_by_maker(message, |actor| self.makers.get(actor).cloned())
    }
}

/// The whole log: the channel's messages, tasks and goals in the board's
/// order, with what the host did merged in by time.
#[allow(clippy::too_many_arguments)]
pub fn entries(
    messages: &[Message],
    tasks: &[TaskThread],
    asked: &BTreeMap<String, Held>,
    finished: &BTreeMap<String, i64>,
    files: &BTreeMap<String, Media>,
    faces: &Faces,
    goals: &GoalFacts,
    host: &[ChannelEntry],
) -> Vec<ChannelEntry> {
    let roots: BTreeMap<&str, &TaskThread> = tasks.iter().map(|thread| (thread.message.id.as_str(), thread)).collect();
    let readbacks = readbacks(messages, faces);
    let mut timed: Vec<(i64, ChannelEntry)> = Vec::new();
    for message in messages {
        let at = message_at(message);
        match roots.get(message.id.as_str()) {
            Some(thread) if goals::is_goal(&thread.message) => {
                let readback = readbacks.get(message.id.as_str()).copied();
                timed.push((at, goal_entry(thread, tasks, asked, finished, files, faces, goals, readback)));
            }
            Some(thread) => timed.push((at, task_entry(thread, asked, finished, faces, goals))),
            None => timed.push((
                at,
                ChannelEntry::Message {
                    id: message.id.clone(),
                    by: faces.message_author(message),
                    at,
                    text: mentions_to_app(&message.text, faces),
                    thread: message.re.clone(),
                    media: media_of_message(message, files),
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

/// The newest read-back an agent posted in each goal's thread, by goal.
fn readbacks<'a>(messages: &'a [Message], faces: &Faces) -> BTreeMap<&'a str, &'a str> {
    let mut newest: BTreeMap<&str, &str> = BTreeMap::new();
    for message in messages {
        let Some(goal) = message.re.as_deref() else { continue };
        if !message.labels.contains_key(terms::READBACK_LABEL) || !matches!(faces.message_author(message), Author::Agent { .. }) {
            continue;
        }
        let slot = newest.entry(goal).or_insert(message.id.as_str());
        if goals::id_rank(&message.id) > goals::id_rank(slot) {
            *slot = message.id.as_str();
        }
    }
    newest
}

/// The goal's read-back: the newest one in hand, agreed when the root's
/// agreement names it; else the agreed one the root names, whose reply may be
/// on an older page.
fn readback_of(root: &Message, newest: Option<&str>) -> Option<ReadBack> {
    let agreed = terms::agreed(&root.labels);
    match (newest, agreed) {
        (Some(id), agreed) => Some(ReadBack {
            id: id.to_owned(),
            agreed: agreed.filter(|(agreed, _)| agreed == id).map(|(_, at)| at),
        }),
        (None, Some((id, at))) => Some(ReadBack { id, agreed: Some(at) }),
        (None, None) => None,
    }
}

/// The read-back a goal's thread waits on the person for: its lead's newest,
/// while the goal runs on terms, nobody said Looks right and no hold of the
/// goal's own asks first.
pub fn waiting_readback(root: &Message, replies: &[Message], faces: &Faces) -> Option<String> {
    if !goals::is_goal(root) || terms::from_labels(&root.labels).is_none() {
        return None;
    }
    if root.task.as_ref().is_some_and(|task| task.state == "blocked" || crate::board::channels::finished(&task.state)) {
        return None;
    }
    let newest = readbacks(replies, faces).get(root.id.as_str()).copied();
    readback_of(root, newest).filter(|readback| readback.agreed.is_none()).map(|readback| readback.id)
}

fn entry_at(entry: &ChannelEntry) -> i64 {
    match entry {
        ChannelEntry::Message { at, .. } | ChannelEntry::Task { at, .. } | ChannelEntry::Host { at, .. } => *at,
        ChannelEntry::Goal(goal) => goal.at,
    }
}

fn message_at(message: &Message) -> i64 {
    message.created_at.as_deref().and_then(at_seconds).unwrap_or_default()
}

fn media_of_message(message: &Message, files: &BTreeMap<String, Media>) -> Vec<Media> {
    message.attachments.iter().filter_map(|file| files.get(&file.id).cloned()).collect()
}

/// Who holds a task and the question it is held on, if any.
fn holder_and_hold(message: &Message, asked: &BTreeMap<String, Held>, faces: &Faces) -> (Option<Author>, Option<Hold>) {
    let task = message.task.as_ref();
    let question = asked.get(&message.id);
    let holder = task
        .and_then(|task| task.claim.as_ref().map(|claim| faces.author(&claim.actor)))
        .or_else(|| task.filter(|task| task.blocked.is_some()).and(question).map(|held| held.by.clone()));
    let at = question.and_then(|held| held.at);
    let hold = match task.and_then(|task| task.blocked.as_ref()) {
        // The board's own word for what is asked now; who asked comes from its
        // history, else the claim's holder, the one a hold comes from.
        Some(blocked_note) => Some(Hold {
            by: question
                .map(|held| held.by.clone())
                .or_else(|| holder.clone())
                .unwrap_or_else(|| faces.message_author(message)),
            text: blocked_note.reason.clone(),
            answered: false,
            at,
        }),
        None => question.map(|held| Hold { by: held.by.clone(), text: held.text.clone(), answered: true, at }),
    };
    (holder, hold)
}

fn result_of(task: Option<&Task>) -> Option<String> {
    task.and_then(|task| match task.state.as_str() {
        "completed" => task.result.clone(),
        "failed" | "canceled" => task.result.clone().or_else(|| task.reason.clone()),
        _ => None,
    })
}

fn task_entry(
    thread: &TaskThread,
    asked: &BTreeMap<String, Held>,
    finished: &BTreeMap<String, i64>,
    faces: &Faces,
    goals: &GoalFacts,
) -> ChannelEntry {
    let message = &thread.message;
    let task = message.task.as_ref();
    let (title, detail) = title_and_detail(&message.text);
    let (holder, hold) = holder_and_hold(message, asked, faces);
    ChannelEntry::Task {
        id: TaskId(message.id.clone()),
        by: faces.message_author(message),
        at: message_at(message),
        title,
        detail,
        state: task.map(|task| state_of(&task.state)).unwrap_or(TaskState::Waiting),
        holder,
        needs: task.map(|task| task.needs.iter().cloned().map(TaskId).collect()).unwrap_or_default(),
        hold,
        result: result_of(task),
        finished_at: finished_time(task, thread, finished.get(&message.id).copied()),
        goal: goals.goal_of(message).map(TaskId),
    }
}

/// A goal's line (decision BO): the person's message with its lead, how many
/// tasks it holds, and who closed it once it is over.
#[allow(clippy::too_many_arguments)]
fn goal_entry(
    thread: &TaskThread,
    tasks: &[TaskThread],
    asked: &BTreeMap<String, Held>,
    finished: &BTreeMap<String, i64>,
    files: &BTreeMap<String, Media>,
    faces: &Faces,
    facts: &GoalFacts,
    readback: Option<&str>,
) -> ChannelEntry {
    let message = &thread.message;
    let id = message.id.as_str();
    let task = message.task.as_ref();
    let open = task.is_some_and(|task| !crate::board::channels::finished(&task.state));
    let members: Vec<&Message> = tasks
        .iter()
        .map(|thread| &thread.message)
        .filter(|member| facts.goal_of(member).as_deref() == Some(id))
        .collect();
    let terms = terms::from_labels(&message.labels);
    let hardline = crate::board::hardline::ask_of(Some(message), &members, terms.as_ref(), asked, crate::board::glue::unix_now()).filter(|_| open);
    let unstarted = facts.unstarted.get(id).filter(|_| open);
    let parked = hardline.as_ref().filter(|ask| ask.parked).map(|ask| ask.task.0.as_str());
    let state = goal_state(message, &members, parked, unstarted.is_some());
    let (holder, hold) = holder_and_hold(message, asked, faces);
    let closer = facts.closers.get(id).filter(|actor| *actor != &faces.principal);
    let lead = holder
        .or_else(|| task.and_then(|task| task.assigned.as_deref()).map(|actor| faces.author(actor)))
        .or_else(|| closer.map(|actor| faces.author(actor)));
    let readback = readback_of(message, readback);
    ChannelEntry::Goal(ChannelGoal {
        id: TaskId(id.to_owned()),
        by: faces.message_author(message),
        at: message_at(message),
        text: mentions_to_app(&message.text, faces),
        media: media_of_message(message, files),
        state,
        lead,
        tasks: u32::try_from(members.len()).unwrap_or(u32::MAX),
        waiting: None,
        hold,
        result: unstarted.map(|why| format!("its lead didn't start · {why}")).or_else(|| result_of(task)),
        closed: task.and_then(|task| closed_by(message, &task.state, facts.closers.get(id), faces, facts)),
        finished_at: finished_time(task, thread, finished.get(id).copied()),
        terms,
        stalled: state == TaskState::Working
            && facts.stalled.contains(id)
            && !readback.as_ref().is_some_and(|readback| readback.agreed.is_none()),
        readback,
        hardline,
        receipt: (state == TaskState::Done).then(|| crate::board::receipt::from_labels(&message.labels)).flatten(),
    })
}

/// Whether a task waits on the person now. While the goal's hard-line question
/// is parked (`parked`, the task it is asked on), a task held on a hard line
/// asks nothing yet.
pub(crate) fn asks(message: &Message, parked: Option<&str>) -> bool {
    message.task.as_ref().is_some_and(|task| task.blocked.is_some())
        && !(parked.is_some() && crate::board::hardline::line_of(message).is_some())
}

/// A goal's state as the phone reads it, from its `root`, its tasks
/// (`members`), the task its parked question is on, and whether its lead
/// failed to start.
pub(crate) fn goal_state(root: &Message, members: &[&Message], parked: Option<&str>, unstarted: bool) -> TaskState {
    let task = root.task.as_ref();
    let open = task.is_some_and(|task| !crate::board::channels::finished(&task.state));
    if unstarted && open {
        TaskState::Failed
    } else if open && (asks(root, parked) || members.iter().any(|member| asks(member, parked))) {
        // A parked question holds back nothing: the goal's other tasks carry
        // on, so the goal does not read blocked until the question is asked.
        TaskState::Blocked
    } else if parked == Some(root.id.as_str()) {
        // The lead's own question blocks the goal on the board; parked, it
        // still reads as working, as a worker's parked question does.
        TaskState::Working
    } else {
        task.map(|task| state_of(&task.state)).unwrap_or(TaskState::Waiting)
    }
}

/// Who closed a goal: the host when it settled it (its `settled` label), the
/// person when it reads canceled, else the agent that completed, failed or
/// canceled it, its lead, named as the app named it.
fn closed_by(message: &Message, state: &str, closer: Option<&String>, faces: &Faces, facts: &GoalFacts) -> Option<GoalCloser> {
    let lead = |actor: &str| match faces.author(actor) {
        Author::Agent { profile, .. } => {
            Some(GoalCloser::Lead { name: facts.leads.get(&message.id).cloned().unwrap_or(profile) })
        }
        Author::You | Author::Someone { .. } => None,
    };
    match state {
        "completed" => {
            let settled = message.labels.get(goals::SETTLED_LABEL).map(|commit| commit.trim()).filter(|commit| !commit.is_empty());
            match settled {
                Some(commit) => Some(GoalCloser::Itself { commit: commit.to_owned() }),
                None => closer.and_then(|actor| lead(actor)),
            }
        }
        "canceled" => match closer {
            Some(actor) if *actor != faces.principal => lead(actor),
            _ => Some(GoalCloser::You),
        },
        // The lead that failed it gave up on it; the app words a failed goal's
        // lead that way (decision BR).
        "failed" => closer.and_then(|actor| lead(actor)),
        _ => None,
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
    use at_proto::{Access, AskWhen, DoneMeans, GoalTerms};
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
            ChannelEntry::Goal(goal) => goal.id.0.clone(),
            ChannelEntry::Host { .. } => "host".into(),
        }
    }

    #[test]
    fn a_channel_reads_oldest_first_and_every_message_is_one_entry() {
        let entries = entries(&channel(), &[], &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &GoalFacts::default(), &[]);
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
        let entries = entries(&channel(), &tasks(), &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &GoalFacts::default(), &[]);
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
        let held = Held { by: faces(&[]).author(actor), text: "commit it? the sandbox cannot write .git".into(), at: None };
        [("5".to_owned(), held)].into_iter().collect()
    }

    #[test]
    fn a_hold_names_who_asked_and_what_they_asked_and_the_held_task_is_theirs() {
        let detail = blocked_thread();
        let messages = vec![detail.message.clone()];
        let threads = vec![TaskThread { message: detail.message, replies: 0, last: None }];
        let entries = entries(&messages, &threads, &asked("local:user:aguxez+codex"), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &GoalFacts::default(), &[]);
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
        let entries = entries(&[ready], &tasks(), &asked("local:user:aguxez+codex"), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &GoalFacts::default(), &[]);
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
        let at = |finished: &BTreeMap<String, i64>| match &entries(&roots, &[thread.clone()], &BTreeMap::new(), finished, &BTreeMap::new(), &faces(&[]), &GoalFacts::default(), &[])[..] {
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
                {"cursor":"19","type":"task.blocked","createdAt":"2026-11-23T10:20:00.000Z","payload":{"id":"6","reason":"the exact wording?","by":{"actor":"local:user:a+codex-2","principal":"local:user:a","profile":"codex-2"}}},
                {"cursor":"20","type":"task.blocked","payload":{"id":"7","reason":"other task","by":{"actor":"local:user:a+claude","principal":"local:user:a","profile":"claude"}}},
                {"cursor":"22","type":"task.unblocked","payload":{"id":"6","by":{"actor":"local:user:a","principal":"local:user:a","profile":null}}}]"#,
        )
        .expect("events");
        assert_eq!(
            last_ask(&events, "6"),
            Some(Ask { actor: "local:user:a+codex-2".into(), text: "the exact wording?".into(), at: at_seconds("2026-11-23T10:20:00.000Z") })
        );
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

    // Captured from a scratch `vb serve` 0.54.0 (2026-11-24) driven the way the
    // host and its agents drive the deployed one: goal #2 claimed by its lead
    // hermes-1 with task #8 on hold and #10 ready; #15 completed by its lead
    // hermes-3; #21 ready with no lead yet; #24 labelled `settled=0d41b2e` and
    // completed as the person; #29 canceled by the person, with its task #34.
    fn goal_channel() -> (Vec<Message>, Vec<TaskThread>) {
        let messages = serde_json::from_str::<Page>(include_str!("../../tests/fixtures/board/goal-messages.json")).expect("the captured channel").messages;
        let tasks = serde_json::from_str::<Tasks>(include_str!("../../tests/fixtures/board/goal-tasks.json")).expect("the captured tasks").tasks;
        (messages, tasks)
    }

    fn goal_events(file: &str) -> Vec<Event> {
        #[derive(Deserialize)]
        struct Events {
            events: Vec<Event>,
        }
        let text = match file {
            "lead" => include_str!("../../tests/fixtures/board/events-goal-lead-closed.json"),
            "canceled" => include_str!("../../tests/fixtures/board/events-goal-canceled.json"),
            _ => include_str!("../../tests/fixtures/board/events-goal-settled.json"),
        };
        serde_json::from_str::<Events>(text).expect("the captured history").events
    }

    fn goal_facts() -> GoalFacts {
        let mut closers = BTreeMap::new();
        for (file, goal) in [("lead", "15"), ("canceled", "29"), ("settled", "24")] {
            if let Some(actor) = closer(&goal_events(file), goal) {
                closers.insert(goal.to_owned(), actor);
            }
        }
        GoalFacts { unstarted: BTreeMap::new(), closers, leads: BTreeMap::from([("15".to_owned(), "hermes 03".to_owned())]), makers: BTreeMap::new(), stalled: BTreeSet::new() }
    }

    fn goal_line(entries: &[ChannelEntry], id: &str) -> ChannelGoal {
        entries
            .iter()
            .find_map(|entry| match entry {
                ChannelEntry::Goal(goal) if goal.id.0 == id => Some(goal.clone()),
                _ => None,
            })
            .unwrap_or_else(|| panic!("goal #{id} in {entries:?}"))
    }

    #[test]
    fn the_last_actor_to_finish_a_task_closed_it() {
        assert_eq!(closer(&goal_events("lead"), "15").as_deref(), Some("local:user:aguxez+hermes-3"));
        assert_eq!(closer(&goal_events("canceled"), "29").as_deref(), Some("local:user:aguxez"));
        assert_eq!(closer(&goal_events("settled"), "24").as_deref(), Some("local:user:aguxez"), "the host settles as the person");
        assert_eq!(closer(&goal_events("lead"), "29"), None, "another task's history says nothing of it");
    }

    #[test]
    fn a_goal_is_a_goal_line_with_its_lead_its_tasks_and_its_state() {
        let (messages, tasks) = goal_channel();
        let entries = entries(&messages, &tasks, &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[("hermes-1", "t5")]), &goal_facts(), &[]);
        let running = goal_line(&entries, "2");
        assert_eq!(running.state, TaskState::Blocked, "task #8 of it is on hold for the person");
        assert_eq!(running.lead, Some(Author::Agent { pane: Some(PaneId("t5".into())), profile: "hermes-1".into() }));
        assert_eq!(running.tasks, 2);
        assert_eq!(running.text, "ship the thing @[t5]", "a mention reads as the phone's");
        assert_eq!(running.by, Author::You);
        assert_eq!((running.waiting, running.closed, running.result), (None, None, None));

        let unled = goal_line(&entries, "21");
        assert_eq!(unled.state, TaskState::Ready, "a goal with no lead yet is ready, never waiting for a slot");
        assert_eq!((unled.lead, unled.tasks, unled.waiting), (None, 0, None));

        let task = entries.iter().find(|entry| id_of(entry) == "8").expect("task #8");
        assert!(matches!(task, ChannelEntry::Task { goal: Some(goal), state: TaskState::Blocked, .. } if goal.0 == "2"), "{task:?}");
        let ready = entries.iter().find(|entry| id_of(entry) == "10").expect("task #10");
        assert!(matches!(ready, ChannelEntry::Task { goal: Some(goal), .. } if goal.0 == "2"), "{ready:?}");
    }

    fn reply(id: &str, root: &str, actor: &str, labels: &[(&str, &str)]) -> Message {
        serde_json::from_value(serde_json::json!({
            "id": id,
            "channel": "nails",
            "text": "said back",
            "re": root,
            "by": { "actor": actor, "principal": ME, "profile": null },
            "created_at": "2026-11-26T21:00:54.527Z",
            "labels": labels.iter().map(|(key, value)| ((*key).to_owned(), (*value).to_owned())).collect::<BTreeMap<_, _>>(),
        }))
        .expect("a reply")
    }

    #[test]
    fn a_goal_waits_on_its_newest_read_back_until_looks_right() {
        let (_, mut tasks) = goal_channel();
        let root = &mut tasks.iter_mut().find(|thread| thread.message.id == "2").expect("goal #2").message;
        if let Some(task) = root.task.as_mut() {
            task.blocked = None;
            task.state = "claimed".into();
        }
        let lead = format!("{ME}+hermes-1");
        let replies = [reply("40", "2", &lead, &[(terms::READBACK_LABEL, "1")]), reply("41", "2", ME, &[(terms::READBACK_LABEL, "1")])];
        assert_eq!(waiting_readback(root, &replies, &faces(&[])), None, "a goal sent before terms has no read-back");

        root.labels.extend(terms::labels(&GoalTerms { done: DoneMeans::Merge, access: Access::Full, back: None, ask: AskWhen::RightAway }));
        assert_eq!(waiting_readback(root, &replies, &faces(&[])).as_deref(), Some("40"), "the person's own label is not a read-back");
        assert_eq!(waiting_readback(root, &replies[1..], &faces(&[])), None);

        if let Some(task) = root.task.as_mut() {
            task.state = "blocked".into();
        }
        assert_eq!(waiting_readback(root, &replies, &faces(&[])), None, "a hold of the goal's own asks first");
        if let Some(task) = root.task.as_mut() {
            task.state = "claimed".into();
        }
        root.labels.extend(terms::agreed_label("40", 1_795_340_080));
        assert_eq!(waiting_readback(root, &replies, &faces(&[])), None, "Looks right was said");
    }

    #[test]
    fn a_goal_reads_back_its_terms_its_read_back_and_whether_it_stalled() {
        let (mut messages, mut tasks) = goal_channel();
        for thread in &mut tasks {
            if let Some(task) = thread.message.task.as_mut() {
                task.blocked = None;
            }
        }
        let sent = GoalTerms { done: DoneMeans::Pr, access: Access::Branch, back: Some(1_795_344_720), ask: AskWhen::AtBack };
        let root = tasks.iter_mut().find(|thread| thread.message.id == "2").expect("goal #2");
        root.message.labels.extend(terms::labels(&sent));
        let lead = format!("{ME}+hermes-1");
        messages.push(reply("40", "2", &lead, &[(terms::READBACK_LABEL, "1")]));
        messages.push(reply("41", "2", ME, &[(terms::READBACK_LABEL, "1")]));
        let facts = GoalFacts { stalled: BTreeSet::from(["2".to_owned()]), ..goal_facts() };
        let read = |tasks: &[TaskThread], messages: &[Message]| {
            goal_line(&entries(messages, tasks, &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &facts, &[]), "2")
        };

        let said = read(&tasks, &messages);
        assert_eq!(said.terms, Some(sent));
        assert_eq!(said.readback, Some(ReadBack { id: "40".into(), agreed: None }), "the person's own label is not a read-back");
        assert!(!said.stalled, "a lead waiting on Looks right waits for the person");

        let root = tasks.iter_mut().find(|thread| thread.message.id == "2").expect("goal #2");
        root.message.labels.extend(terms::agreed_label("40", 1_795_340_080));
        let agreed = read(&tasks, &messages);
        assert_eq!(agreed.readback, Some(ReadBack { id: "40".into(), agreed: Some(1_795_340_080) }));
        assert!(agreed.stalled);

        messages.push(reply("45", "2", &lead, &[(terms::READBACK_LABEL, "1")]));
        assert_eq!(read(&tasks, &messages).readback, Some(ReadBack { id: "45".into(), agreed: None }), "a newer read-back waits for its own Looks right");
        let paged: Vec<Message> = messages.iter().filter(|message| message.re.is_none()).cloned().collect();
        assert_eq!(read(&tasks, &paged).readback, Some(ReadBack { id: "40".into(), agreed: Some(1_795_340_080) }), "the root keeps the agreement off the page");
        assert_eq!(goal_line(&entries(&messages, &tasks, &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &goal_facts(), &[]), "21").terms, None);

        let found = at_proto::Receipt { pr: None, tests: None, diff: Some(at_proto::DiffSize { files: 2, added: 9, removed: 1 }), commit: Some("0d41b2e".into()), past: vec!["force-push".into()] };
        for id in ["15", "2"] {
            let goal = tasks.iter_mut().find(|thread| thread.message.id == id).expect("a goal");
            goal.message.labels.extend(crate::board::receipt::label(&found).expect("a label"));
        }
        let entries = entries(&messages, &tasks, &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &facts, &[]);
        assert_eq!(goal_line(&entries, "15").receipt, Some(found), "a done goal shows its receipt");
        assert_eq!(goal_line(&entries, "2").receipt, None, "a goal still working has none to show");
    }

    #[test]
    fn a_hard_line_question_parks_until_the_check_back_and_then_blocks_the_goal() {
        let now = crate::board::glue::unix_now();
        let read = |ask: AskWhen, back: i64| {
            let (messages, mut tasks) = goal_channel();
            let terms = GoalTerms { done: DoneMeans::Pr, access: Access::Branch, back: Some(back), ask };
            tasks.iter_mut().find(|thread| thread.message.id == "2").expect("goal #2").message.labels.extend(terms::labels(&terms));
            tasks.iter_mut().find(|thread| thread.message.id == "8").expect("task #8").message.labels.insert("hardline".into(), "force-push".into());
            goal_line(&entries(&messages, &tasks, &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &goal_facts(), &[]), "2")
        };

        let parked = read(AskWhen::AtBack, now + 3_600);
        let ask = parked.hardline.clone().expect("the goal's question");
        assert_eq!((ask.task.0.as_str(), ask.kind.as_str(), ask.parked, ask.until), ("8", "force-push", true, Some(now + 3_600)));
        assert!(!ask.words.is_empty(), "the agent's own words ride along");
        assert_ne!(parked.state, TaskState::Blocked, "the goal's other tasks carry on while it is parked");

        let right_away = read(AskWhen::RightAway, now + 3_600);
        assert_eq!(right_away.hardline.as_ref().map(|ask| ask.parked), Some(false));
        assert_eq!(right_away.state, TaskState::Blocked);

        let back = read(AskWhen::AtBack, now - 60);
        assert_eq!(back.hardline.as_ref().map(|ask| ask.parked), Some(false));
        assert_eq!(back.state, TaskState::Blocked);

        // The lead's own question blocks the goal's root on the board.
        let lead_asks = |back: i64| {
            let (messages, mut tasks) = goal_channel();
            let terms = GoalTerms { done: DoneMeans::Pr, access: Access::Branch, back: Some(back), ask: AskWhen::AtBack };
            let root = &mut tasks.iter_mut().find(|thread| thread.message.id == "2").expect("goal #2").message;
            root.labels.extend(terms::labels(&terms));
            root.labels.insert("hardline".into(), "merge-to-main".into());
            if let Some(task) = root.task.as_mut() {
                task.state = "blocked".into();
                task.blocked = Some(serde_json::from_str(r#"{"reason":"may I merge?"}"#).expect("a hold"));
            }
            // #8's plain hold would block the goal on its own: lift it, so only the lead asks.
            if let Some(task) = tasks.iter_mut().find(|thread| thread.message.id == "8").and_then(|thread| thread.message.task.as_mut()) {
                task.state = "claimed".into();
                task.blocked = None;
            }
            goal_line(&entries(&messages, &tasks, &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &goal_facts(), &[]), "2")
        };
        let parked = lead_asks(now + 3_600);
        assert_eq!(parked.hardline.as_ref().map(|ask| (ask.task.0.as_str(), ask.parked)), Some(("2", true)));
        assert_eq!(parked.state, TaskState::Working, "parked, the lead's own question leaves the goal working");
        assert_eq!(lead_asks(now - 60).state, TaskState::Blocked, "asked, it blocks the goal");
    }

    #[test]
    fn a_hard_line_question_is_stamped_with_the_time_its_task_was_blocked() {
        let (messages, mut tasks) = goal_channel();
        tasks.iter_mut().find(|thread| thread.message.id == "8").expect("task #8").message.labels.insert("hardline".into(), "force-push".into());
        let asked = BTreeMap::from([("8".to_owned(), Held { by: faces(&[]).author("local:user:aguxez+hermes-1"), text: "may I?".into(), at: Some(1_795_340_500) })]);
        let read = |asked: &BTreeMap<String, Held>| {
            goal_line(&entries(&messages, &tasks, asked, &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &goal_facts(), &[]), "2").hardline.expect("the goal's question").at
        };
        assert_eq!(read(&asked), 1_795_340_500);
        assert_eq!(read(&BTreeMap::new()), 0, "a hold the history has not yet recorded has no time");
    }

    #[test]
    fn a_goal_with_nothing_on_hold_reads_its_own_state() {
        let (messages, mut tasks) = goal_channel();
        for thread in &mut tasks {
            if let Some(task) = thread.message.task.as_mut() {
                task.blocked = None;
            }
        }
        let facts = goal_facts();
        let entries = entries(&messages, &tasks, &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &facts, &[]);
        assert_eq!(goal_line(&entries, "2").state, TaskState::Working);
        assert_eq!(goal_line(&entries, "21").state, TaskState::Ready, "no lead yet, still its own state");
        assert_eq!(goal_line(&entries, "21").waiting, None);
    }

    #[test]
    fn a_goal_on_hold_itself_carries_its_question() {
        let (messages, mut tasks) = goal_channel();
        let goal = tasks.iter_mut().find(|thread| thread.message.id == "2").and_then(|thread| thread.message.task.as_mut()).expect("goal #2");
        goal.state = "blocked".into();
        goal.claim = None;
        goal.blocked = Some(crate::board::client::Blocked { kind: None, reason: "which branch?".into() });
        let asked = BTreeMap::from([("2".to_owned(), Held { by: faces(&[]).author("local:user:aguxez+hermes-1"), text: "which branch?".into(), at: None })]);
        let entries = entries(&messages, &tasks, &asked, &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &goal_facts(), &[]);
        let line = goal_line(&entries, "2");
        assert_eq!(line.state, TaskState::Blocked);
        let hold = line.hold.expect("its hold");
        assert_eq!((hold.text.as_str(), hold.answered), ("which branch?", false));
        assert_eq!(hold.by, Author::Agent { pane: None, profile: "hermes-1".into() });
        assert_eq!(line.lead, Some(Author::Agent { pane: None, profile: "hermes-1".into() }), "kept for its lead while held");
    }

    #[test]
    fn a_closed_goal_says_who_closed_it() {
        let (messages, tasks) = goal_channel();
        let finished = BTreeMap::from([("15".to_owned(), 1_795_340_000_i64)]);
        let entries = entries(&messages, &tasks, &BTreeMap::new(), &finished, &BTreeMap::new(), &faces(&[]), &goal_facts(), &[]);

        let by_lead = goal_line(&entries, "15");
        assert_eq!(by_lead.state, TaskState::Done);
        assert_eq!(by_lead.closed, Some(GoalCloser::Lead { name: "hermes 03".into() }));
        assert_eq!(by_lead.lead, Some(Author::Agent { pane: None, profile: "hermes-3".into() }), "its claim is gone; its closer led it");
        assert_eq!(by_lead.result.as_deref(), Some("done in 0d41b2e"));
        assert_eq!(by_lead.finished_at, Some(1_795_340_000));

        let by_itself = goal_line(&entries, "24");
        assert_eq!(by_itself.closed, Some(GoalCloser::Itself { commit: "0d41b2e".into() }), "the settle's label, not the person who completed it");
        assert_eq!(by_itself.lead, None);

        let by_you = goal_line(&entries, "29");
        assert_eq!(by_you.state, TaskState::Canceled);
        assert_eq!(by_you.closed, Some(GoalCloser::You));
        assert_eq!(by_you.tasks, 1);

        let unnamed = GoalFacts { leads: BTreeMap::new(), ..goal_facts() };
        let entries = super::entries(&messages, &tasks, &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &unnamed, &[]);
        assert_eq!(goal_line(&entries, "15").closed, Some(GoalCloser::Lead { name: "hermes-3".into() }), "no record of its name: its profile");
    }

    #[test]
    fn a_goal_its_lead_failed_names_that_lead_and_the_boards_reason() {
        let (messages, mut tasks) = goal_channel();
        let goal = tasks.iter_mut().find(|thread| thread.message.id == "15").and_then(|thread| thread.message.task.as_mut()).expect("goal #15");
        goal.state = "failed".into();
        goal.result = None;
        goal.reason = Some("no way to build it".into());
        let entries = entries(&messages, &tasks, &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &goal_facts(), &[]);
        let line = goal_line(&entries, "15");
        assert_eq!(line.state, TaskState::Failed);
        assert_eq!(line.closed, Some(GoalCloser::Lead { name: "hermes 03".into() }), "who gave up on it");
        assert_eq!(line.result.as_deref(), Some("no way to build it"));
    }

    #[test]
    fn a_goal_whose_lead_never_started_reads_failed_while_its_task_stays_open() {
        let (messages, tasks) = goal_channel();
        let facts = GoalFacts {
            unstarted: BTreeMap::from([("21".to_owned(), "no workspace serves agent-terminal".to_owned()), ("15".to_owned(), "stale".to_owned())]),
            ..goal_facts()
        };
        let entries = entries(&messages, &tasks, &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &facts, &[]);
        let line = goal_line(&entries, "21");
        assert_eq!(line.state, TaskState::Failed);
        assert_eq!(line.result.as_deref(), Some("its lead didn't start · no workspace serves agent-terminal"));
        assert_eq!((line.lead, line.closed, line.waiting), (None, None, None));
        assert_eq!(goal_line(&entries, "15").state, TaskState::Done, "a finished goal keeps the board's state whatever the host remembers");
    }

    #[test]
    fn a_task_with_no_goal_label_belongs_to_its_makers_goal() {
        let (messages, mut tasks) = goal_channel();
        let ten = tasks.iter_mut().find(|thread| thread.message.id == "10").expect("task #10");
        ten.message.labels.remove("goal");
        let facts = GoalFacts { makers: BTreeMap::from([("local:user:aguxez+hermes-1".to_owned(), "2".to_owned())]), ..goal_facts() };
        let entries = entries(&messages, &tasks, &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &facts, &[]);
        assert!(matches!(entries.iter().find(|entry| id_of(entry) == "10"), Some(ChannelEntry::Task { goal: Some(goal), .. }) if goal.0 == "2"));
        assert_eq!(goal_line(&entries, "2").tasks, 2);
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
        let entries = entries(&[], &[], &BTreeMap::new(), &BTreeMap::new(), &BTreeMap::new(), &faces(&[]), &GoalFacts::default(), &host);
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

