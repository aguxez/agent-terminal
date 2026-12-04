//! A workspace's loose notes and what headless agents were asked about them
//! (goal #8283), kept as board threads told apart by their labels. Neither is
//! a goal, an entry of the channel's log, nor a ring for anybody.

use std::collections::{BTreeMap, BTreeSet};

use at_proto::{
    Author, Brought, BroughtIn, BroughtKind, Bundle, BundleInto, CanvasNote, Media, NoteAct, Said, SaidKind, TaskId, ThinkKind,
    Thought, ThoughtState,
};

use crate::board::channels::finished;
use crate::board::client::{Detail, Message, TaskThread};
use crate::board::leases::at_seconds;
use crate::board::log::{self, Faces};
use crate::board::standing::Change;
use crate::board::{goals, summary};

pub const NOTE_LABEL: &str = "note";
/// The goal a note was handed to.
pub const NOTE_GOAL_LABEL: &str = "note.goal";
/// The goal a note was gathered into at its start. That goal carries its words
/// and files, so the canvas draws it no more.
pub const BEGAN_LABEL: &str = "note.began";
/// The unix second that goal's lead heard of it.
pub const TOLD_LABEL: &str = "note.told";
pub const DISCARDED_LABEL: &str = "note.discarded";
/// On an edited note: the reply in its thread that carries its files from then
/// on, since the board edits a message's text and never its files.
pub const FILES_LABEL: &str = "note.files";
/// On a note edited to no words: the board takes no blank text for a message
/// without files, so the old words stay on it, unread.
pub const BLANK_LABEL: &str = "note.blank";
/// On a note shared in from another app: `text`, `link` or `file`.
pub const BROUGHT_LABEL: &str = "note.brought";
pub const FROM_LABEL: &str = "note.from";
/// The unix second a brought note left the tray for the canvas.
pub const PLACED_LABEL: &str = "note.placed";
/// On the root of a thought: `think` or `sort`.
pub const THINK_LABEL: &str = "think";
/// On that root: the newest message of the person's that went unanswered, and
/// why.
pub const FAILED_LABEL: &str = "think.failed";
pub const REASON_LABEL: &str = "think.reason";

/// The most a label's value holds.
const LABEL_VALUE: usize = 256;
/// The thoughts a canvas carries, the newest.
pub const THOUGHTS: usize = 5;
const TOLD_CHARS: usize = 160;

pub fn is_note(root: &Message) -> bool {
    root.re.is_none() && root.labels.contains_key(NOTE_LABEL)
}

pub fn is_thought(root: &Message) -> bool {
    root.re.is_none() && root.labels.contains_key(THINK_LABEL)
}

/// A thread that is a note's or a thought's: beside the channel's talk.
pub fn is_aside(root: &Message) -> bool {
    is_note(root) || is_thought(root)
}

fn clipped(text: &str, chars: usize) -> String {
    text.chars().take(chars).collect()
}

/// The labels a new note is posted with.
pub fn new_labels(brought: Option<&BroughtIn>) -> BTreeMap<String, String> {
    let mut labels = BTreeMap::from([(NOTE_LABEL.to_owned(), "1".to_owned())]);
    if let Some(brought) = brought {
        labels.insert(BROUGHT_LABEL.to_owned(), kind_word(brought.kind).to_owned());
        if let Some(from) = brought.from.as_deref().map(str::trim).filter(|from| !from.is_empty()) {
            labels.insert(FROM_LABEL.to_owned(), clipped(from, LABEL_VALUE));
        }
    }
    labels
}

fn kind_word(kind: BroughtKind) -> &'static str {
    match kind {
        BroughtKind::Text => "text",
        BroughtKind::Link => "link",
        BroughtKind::File => "file",
    }
}

fn brought_of(labels: &BTreeMap<String, String>) -> Option<BroughtIn> {
    let kind = match labels.get(BROUGHT_LABEL)?.as_str() {
        "link" => BroughtKind::Link,
        "file" => BroughtKind::File,
        _ => BroughtKind::Text,
    };
    Some(BroughtIn { kind, from: labels.get(FROM_LABEL).cloned() })
}

/// What `act` writes on `root`, or why it cannot be done to it. For
/// [`NoteAct::File`] the caller has checked that the goal is open.
pub fn change(root: &Message, act: &NoteAct, now: i64) -> Result<Change, String> {
    let id = &root.id;
    let stamped = |key: &str| BTreeMap::from([(key.to_owned(), now.to_string())]);
    let note = || if is_note(root) { Ok(()) } else { Err(format!("#{id} is not a note")) };
    match act {
        NoteAct::Discard if is_aside(root) => Ok(Change { set: stamped(DISCARDED_LABEL), unset: Vec::new() }),
        NoteAct::Restore if is_aside(root) => Ok(Change { set: BTreeMap::new(), unset: vec![DISCARDED_LABEL] }),
        NoteAct::Discard | NoteAct::Restore => Err(format!("#{id} is not a note")),
        NoteAct::File { goal } => note().map(|()| Change {
            set: BTreeMap::from([(NOTE_GOAL_LABEL.to_owned(), goal.0.clone())]),
            unset: vec![BEGAN_LABEL, TOLD_LABEL, DISCARDED_LABEL],
        }),
        NoteAct::Unfile => note().map(|()| Change { set: BTreeMap::new(), unset: vec![NOTE_GOAL_LABEL, BEGAN_LABEL, TOLD_LABEL] }),
        NoteAct::Place if root.labels.contains_key(BROUGHT_LABEL) => Ok(Change { set: stamped(PLACED_LABEL), unset: Vec::new() }),
        NoteAct::Place => Err(format!("#{id} was not brought in")),
    }
}

/// Why the note `root` cannot be rewritten: only one lying loose on the canvas
/// can.
pub fn editable(root: &Message) -> Result<(), String> {
    let id = &root.id;
    if root.labels.contains_key(NOTE_GOAL_LABEL) {
        Err(format!("#{id} is in a goal"))
    } else if discarded(root) {
        Err(format!("#{id} was discarded"))
    } else if root.labels.contains_key(BROUGHT_LABEL) && waiting_in_tray(root) {
        Err(format!("#{id} still waits in the tray"))
    } else {
        Ok(())
    }
}

/// The reply `root`'s files are read from, once an edit has written one.
pub fn files_reply(root: &Message) -> Option<&str> {
    root.labels.get(FILES_LABEL).map(String::as_str)
}

/// A note as its edits left it: `root` with the words and files it has now.
/// `replies` holds the one [`files_reply`] names. Whatever reads a note's words
/// or files reads this, never the root alone.
pub fn current(root: &Message, replies: &[Message]) -> Message {
    let mut note = root.clone();
    if root.labels.contains_key(BLANK_LABEL) {
        note.text.clear();
    }
    if let Some(revised) = files_reply(root).and_then(|id| replies.iter().find(|reply| reply.id == id)) {
        note.attachments.clone_from(&revised.attachments);
    }
    note
}

/// What an edit writes on a note, which keeps its id whatever changes.
#[derive(Debug, PartialEq, Eq)]
pub struct Revision {
    /// A reply to post in the note's thread, carrying all the files it has from
    /// now, in these words for whoever reads the thread on the board.
    pub reply: Option<&'static str>,
    /// New words for the board's own edit of the note.
    pub words: Option<String>,
    blank: bool,
    hide: bool,
}

impl Revision {
    /// The labels that make the note read as edited, `reply` being the id of the
    /// reply just posted.
    pub fn labels(&self, reply: Option<&str>) -> Change {
        let mut set = BTreeMap::new();
        if let Some(reply) = reply {
            set.insert(FILES_LABEL.to_owned(), reply.to_owned());
        }
        if self.hide {
            set.insert(BLANK_LABEL.to_owned(), "1".to_owned());
        }
        Change { set, unset: if self.blank { Vec::new() } else { vec![BLANK_LABEL] } }
    }
}

/// How the note `root`, reading as `now`, comes to say `text` and carry `files`
/// (attachment ids).
pub fn revision(root: &Message, now: &Message, text: &str, files: &[String]) -> Revision {
    let blank = text.trim().is_empty();
    let refiled = !now.attachments.iter().map(|file| &file.id).eq(files);
    let emptied = blank && !now.text.trim().is_empty();
    let refilled = !blank && root.labels.contains_key(BLANK_LABEL);
    let reply = (refiled || emptied || refilled).then_some(match (blank, files.is_empty()) {
        (true, _) => "This note has no words now, whatever it reads above. Its files are the ones on this reply.",
        (false, true) => "This note carries no files now.",
        (false, false) => "This note's files are the ones on this reply, in place of any above.",
    });
    Revision { reply, words: (!blank && text != root.text).then(|| text.to_owned()), blank, hide: blank && !root.text.trim().is_empty() }
}

/// The attachments of `note` an edit carries over, in the note's order: one for
/// each media id in `keep`, so one of two copies of a file can be dropped, and
/// every one with no media, which nobody was shown to drop. `files` maps
/// attachment ids to their media.
pub fn kept(note: &Message, files: &BTreeMap<String, Media>, keep: &[String]) -> Result<Vec<String>, String> {
    let mut wanted: Vec<&str> = keep.iter().map(String::as_str).collect();
    let mut carried = Vec::new();
    for file in &note.attachments {
        let Some(media) = files.get(&file.id) else {
            carried.push(file.id.clone());
            continue;
        };
        if let Some(at) = wanted.iter().position(|id| *id == media.id) {
            wanted.swap_remove(at);
            carried.push(file.id.clone());
        }
    }
    match wanted.first() {
        Some(id) => Err(format!("#{} carries no file {id}", note.id)),
        None => Ok(carried),
    }
}

/// An open goal a note may belong to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Home {
    pub id: String,
    pub title: String,
}

fn discarded(root: &Message) -> bool {
    root.labels.contains_key(DISCARDED_LABEL)
}

fn waiting_in_tray(root: &Message) -> bool {
    [PLACED_LABEL, NOTE_GOAL_LABEL].iter().all(|key| !root.labels.contains_key(*key))
}

/// The open goals among a channel's tasks, with the titles words are matched
/// against.
pub fn open_homes(tasks: &[TaskThread], faces: &Faces) -> Vec<Home> {
    tasks
        .iter()
        .map(|thread| &thread.message)
        .filter(|message| goals::is_goal(message) && message.task.as_ref().is_some_and(|task| !finished(&task.state)))
        .map(|message| Home { id: message.id.clone(), title: summary::first_line(&message.text, faces) })
        .collect()
}

/// The notes a canvas draws, oldest first: those not discarded, not gathered
/// into a goal at its start, and not handed to a goal that is no longer among
/// `open`.
pub fn canvas(notes: &[TaskThread], open: &[Home], files: &BTreeMap<String, Media>, faces: &Faces) -> Vec<CanvasNote> {
    let mut kept: Vec<CanvasNote> = notes
        .iter()
        .map(|thread| &thread.message)
        .filter(|root| is_note(root) && !discarded(root) && !root.labels.contains_key(BEGAN_LABEL))
        .filter_map(|root| {
            let goal = root.labels.get(NOTE_GOAL_LABEL);
            if goal.is_some_and(|goal| !open.iter().any(|home| &home.id == goal)) {
                return None;
            }
            let brought = brought_of(&root.labels).map(|what| {
                let waiting = waiting_in_tray(root);
                let names = root.attachments.iter().map(|file| file.name.as_str());
                let suggested = waiting.then(|| suggest(&root.text, names, open)).flatten();
                Brought { what, waiting, suggested }
            });
            Some(CanvasNote {
                id: root.id.clone(),
                by: faces.message_author(root),
                at: at_of(root),
                text: log::mentions_to_app(&root.text, faces),
                media: root.attachments.iter().filter_map(|file| files.get(&file.id).cloned()).collect(),
                goal: goal.cloned().map(TaskId),
                told: root.labels.contains_key(TOLD_LABEL),
                brought,
            })
        })
        .collect();
    kept.sort_by(|left, right| goals::id_rank(&left.id).cmp(&goals::id_rank(&right.id)));
    kept
}

fn at_of(message: &Message) -> i64 {
    message.created_at.as_deref().and_then(at_seconds).unwrap_or_default()
}

const COMMON: [&str; 16] =
    ["this", "that", "with", "from", "have", "should", "would", "could", "when", "what", "their", "there", "into", "about", "http", "https"];

fn words(text: &str) -> BTreeSet<String> {
    text.split(|character: char| !character.is_alphanumeric())
        .filter(|word| word.chars().count() >= 4)
        .map(str::to_lowercase)
        .filter(|word| !COMMON.contains(&word.as_str()))
        .collect()
}

/// The open goal whose title shares the most words with what was brought in;
/// the newest of equals, and none when it shares no word with any.
pub fn suggest<'a>(text: &str, names: impl Iterator<Item = &'a str>, open: &[Home]) -> Option<TaskId> {
    let mut brought = words(text);
    names.for_each(|name| brought.extend(words(name)));
    open.iter()
        .map(|home| (words(&home.title).intersection(&brought).count(), goals::id_rank(&home.id), &home.id))
        .filter(|(shared, ..)| *shared > 0)
        .max()
        .map(|(.., id)| TaskId(id.clone()))
}

/// The notes handed to a goal whose lead has not heard of them, as
/// `(note, goal)`.
pub fn untold(notes: &[TaskThread]) -> Vec<(&Message, &str)> {
    notes
        .iter()
        .map(|thread| &thread.message)
        .filter(|root| is_note(root) && !discarded(root) && !root.labels.contains_key(TOLD_LABEL))
        .filter_map(|root| Some((root, root.labels.get(NOTE_GOAL_LABEL)?.as_str())))
        .collect()
}

/// The most files a message of the board holds.
const MESSAGE_FILES: usize = 10;

/// Puts the files of the notes a new goal is gathered from after the ones it
/// posts (`files`, attachment ids), since its text carries only their words.
/// Names the notes whose files are all on it; the rest are left for its lead
/// to be told of.
pub fn carry<'a>(notes: &'a [Message], files: &mut Vec<String>) -> BTreeSet<&'a str> {
    let mut covered = BTreeSet::new();
    for note in notes {
        let more: Vec<String> = note.attachments.iter().map(|file| file.id.clone()).filter(|id| !files.contains(id)).collect();
        if more.is_empty() || files.len() + more.len() <= MESSAGE_FILES {
            files.extend(more);
            covered.insert(note.id.as_str());
        }
    }
    covered
}

/// What the host types to a goal's lead about the notes handed to its goal.
pub fn told_line(goal: &str, notes: &[&Message]) -> String {
    let ids: Vec<String> = notes.iter().map(|note| format!("#{}", note.id)).collect();
    let first = match notes {
        [note] => note.text.lines().map(str::trim).find(|line| !line.is_empty()).unwrap_or_default(),
        _ => "",
    };
    let (what, verb) = if ids.len() == 1 { ("note", "was") } else { ("notes", "were") };
    let said = if first.is_empty() { String::new() } else { format!(" {}", clipped(first, TOLD_CHARS)) };
    format!("board: {what} {} {verb} added to your goal #{goal}.{said} Read each with: vb read <id>", ids.join(", "))
}

/// The root of a new thought: what it is asked to do, and about which notes.
pub fn thought_text(kind: ThinkKind, notes: &[String]) -> String {
    let ids: Vec<String> = notes.iter().map(|note| format!("#{note}")).collect();
    format!("{} {}", think_word(kind), ids.join(" "))
}

pub fn think_word(kind: ThinkKind) -> &'static str {
    match kind {
        ThinkKind::Think => "think",
        ThinkKind::Sort => "sort",
    }
}

pub fn kind_of(root: &Message) -> ThinkKind {
    match root.labels.get(THINK_LABEL).map(String::as_str) {
        Some("sort") => ThinkKind::Sort,
        _ => ThinkKind::Think,
    }
}

/// The notes a thought's root names.
pub fn asked_about(root: &Message) -> Vec<String> {
    root.text
        .lines()
        .next()
        .unwrap_or_default()
        .split_whitespace()
        .filter_map(|word| word.strip_prefix('#'))
        .filter(|id| !id.is_empty() && id.chars().all(|character| character.is_ascii_digit()))
        .map(str::to_owned)
        .collect()
}

pub fn by_person(message: &Message, principal: &str) -> bool {
    message.actor() == Some(principal)
}

/// The person's message a thought still owes an answer: the thread ends with
/// it, the root counting when nothing was said, and it has not failed.
pub fn owed<'a>(root: &'a Message, last: Option<&'a Message>, principal: &str) -> Option<&'a str> {
    if !is_thought(root) || discarded(root) || root.labels.contains_key(BEGAN_LABEL) {
        return None;
    }
    let newest = last.unwrap_or(root);
    let failed = root.labels.get(FAILED_LABEL).is_some_and(|failed| failed == &newest.id);
    (by_person(newest, principal) && !failed).then_some(newest.id.as_str())
}

/// The labels that keep why the person's message `unanswered` got no answer.
pub fn failed_labels(unanswered: &str, reason: &str) -> BTreeMap<String, String> {
    let reason = reason.lines().next().unwrap_or_default();
    BTreeMap::from([(FAILED_LABEL.to_owned(), unanswered.to_owned()), (REASON_LABEL.to_owned(), clipped(reason, LABEL_VALUE / 2))])
}

/// The profile a headless `harness` posts its answer to `thought` under, one a
/// thought, so no pane's name is ever taken for it.
pub fn thinker_profile(harness: &str, thought: &str) -> String {
    format!("{harness}{}", thinker_suffix(thought))
}

fn thinker_suffix(thought: &str) -> String {
    format!("-think-{thought}")
}

/// A headless thinker reads as its harness, not as the profile it posts under.
fn thinker(author: Author, thought: &str) -> Author {
    match author {
        Author::Agent { pane: None, profile } => {
            let profile = profile.strip_suffix(&thinker_suffix(thought)).map(str::to_owned).unwrap_or(profile);
            Author::Agent { pane: None, profile }
        }
        other => other,
    }
}

/// A thought as the canvas draws it, from its thread; `open` are the goals
/// its words may name.
pub fn thought(detail: &Detail, open: &[Home], faces: &Faces) -> Thought {
    let root = &detail.message;
    let kind = kind_of(root);
    let notes = asked_about(root);
    let mut said = Vec::new();
    let mut bundles = Vec::new();
    let mut by = None;
    for reply in &detail.replies {
        let at = at_of(reply);
        let author = thinker(faces.message_author(reply), &root.id);
        if by_person(reply, &faces.principal) {
            said.push(Said { at, by: author, kind: SaidKind::You, text: log::mentions_to_app(&reply.text, faces), goal: None, choices: Vec::new() });
            continue;
        }
        by = Some(author.clone());
        match kind {
            ThinkKind::Think => said.extend(read_thought(&reply.text, open).into_iter().map(|line| Said {
                at,
                by: author.clone(),
                kind: line.kind,
                text: line.text,
                goal: line.goal,
                choices: line.choices,
            })),
            ThinkKind::Sort => bundles = read_sort(&reply.text, &notes, open),
        }
    }
    let newest = detail.replies.last().unwrap_or(root);
    let state = if !by_person(newest, &faces.principal) {
        ThoughtState::Answered
    } else if root.labels.get(FAILED_LABEL).is_some_and(|failed| failed == &newest.id) {
        ThoughtState::Failed { reason: root.labels.get(REASON_LABEL).cloned().unwrap_or_default() }
    } else {
        ThoughtState::Thinking
    };
    Thought { id: root.id.clone(), at: at_of(root), kind, notes, state, by, said, bundles }
}

/// The thought roots a canvas carries, oldest first: the newest `THOUGHTS`
/// that think and the newest `THOUGHTS` sorts, neither pushing out the other,
/// none discarded or already handed to a goal.
pub fn shown(thoughts: &[TaskThread]) -> Vec<&TaskThread> {
    let mut kept: Vec<&TaskThread> = thoughts
        .iter()
        .filter(|thread| is_thought(&thread.message) && !discarded(&thread.message) && !thread.message.labels.contains_key(BEGAN_LABEL))
        .collect();
    kept.sort_by(|left, right| goals::id_rank(&left.message.id).cmp(&goals::id_rank(&right.message.id)));
    let (sorts, thinks): (Vec<_>, Vec<_>) = kept.into_iter().partition(|thread| kind_of(&thread.message) == ThinkKind::Sort);
    let mut shown: Vec<&TaskThread> = [sorts, thinks].into_iter().flat_map(|group| group.into_iter().rev().take(THOUGHTS)).collect();
    shown.sort_by(|left, right| goals::id_rank(&left.message.id).cmp(&goals::id_rank(&right.message.id)));
    shown
}

/// What a headless agent is asked: the notes, the open goals, what was said
/// so far, and the shape its answer is read in.
pub fn prompt(detail: &Detail, notes: &[TaskThread], open: &[Home], principal: &str) -> String {
    let kind = kind_of(&detail.message);
    let mut text = String::from(
        "You are helping the person who owns the workspace in this folder. Read its code and docs as you need. \
         Change nothing: edit no file and run nothing that writes. Your whole reply is read by a program.\n\nOpen goals:\n",
    );
    if open.is_empty() {
        text.push_str("none\n");
    }
    for home in open {
        text.push_str(&format!("#{} {}\n", home.id, home.title));
    }
    text.push_str("\nNotes:\n");
    for id in asked_about(&detail.message) {
        if let Some(note) = notes.iter().map(|thread| &thread.message).find(|note| note.id == id) {
            let files: Vec<&str> = note.attachments.iter().map(|file| file.name.as_str()).collect();
            let files = if files.is_empty() { String::new() } else { format!(" (files: {})", files.join(", ")) };
            text.push_str(&format!("#{id} {}{files}\n", note.text.replace('\n', " ")));
        }
    }
    if !detail.replies.is_empty() {
        text.push_str("\nSaid so far:\n");
        for reply in &detail.replies {
            let who = if by_person(reply, principal) { "person" } else { "you" };
            text.push_str(&format!("{who}: {}\n", reply.text));
        }
    }
    text.push_str(match kind {
        ThinkKind::Think => {
            "\nThink the notes through. Answer in short plain lines, each starting with one of:\n\
             option: <a way to do it>\n\
             option #<goal>: <a way that belongs in that open goal>\n\
             risk: <what could go wrong>\n\
             asks: <one question only the person can answer> | <choice> | <choice>\n\
             then: <what you would do next>\n"
        }
        ThinkKind::Sort => {
            "\nSort the notes into bundles, one line each, every note once:\n\
             goal #<goal>: <note ids>   (they belong to that open goal)\n\
             new \"<title>\": <note ids>   (they could be one new goal)\n\
             keep: <note ids>   (ideas to keep as they are)\n\
             Write nothing else.\n"
        }
    });
    text
}

#[derive(Debug, PartialEq, Eq)]
struct Line {
    kind: SaidKind,
    text: String,
    goal: Option<TaskId>,
    choices: Vec<String>,
}

fn unmarked(line: &str) -> &str {
    let line = line.trim();
    line.strip_prefix("- ").or_else(|| line.strip_prefix("* ")).unwrap_or(line)
}

fn open_goal(word: &str, open: &[Home]) -> Option<TaskId> {
    let id = word.trim().strip_prefix('#')?;
    open.iter().any(|home| home.id == id).then(|| TaskId(id.to_owned()))
}

/// A `Think` answer: each prefixed line is one thing said, and a line with no
/// prefix goes on with the one before it.
fn read_thought(reply: &str, open: &[Home]) -> Vec<Line> {
    let mut lines: Vec<Line> = Vec::new();
    for raw in reply.lines().map(unmarked).filter(|line| !line.is_empty()) {
        let opened = raw.split_once(':').and_then(|(head, rest)| {
            let mut head = head.split_whitespace();
            let kind = match head.next()?.to_ascii_lowercase().as_str() {
                "option" => SaidKind::Option,
                "risk" => SaidKind::Risk,
                "asks" => SaidKind::Asks,
                "then" => SaidKind::Then,
                _ => return None,
            };
            let goal = match head.next() {
                Some(word) if word.starts_with('#') => open_goal(word, open),
                Some(_) => return None,
                None => None,
            };
            Some((kind, goal, rest.trim()))
        });
        match (opened, lines.last_mut()) {
            (Some((kind, goal, rest)), _) => {
                let mut parts = rest.split('|').map(str::trim);
                let (text, choices) = if kind == SaidKind::Asks {
                    (parts.next().unwrap_or_default(), parts.filter(|part| !part.is_empty()).map(str::to_owned).collect())
                } else {
                    (rest, Vec::new())
                };
                lines.push(Line { kind, text: text.to_owned(), goal, choices });
            }
            (None, Some(last)) => {
                if !last.text.is_empty() {
                    last.text.push('\n');
                }
                last.text.push_str(raw);
            }
            (None, None) => lines.push(Line { kind: SaidKind::Plain, text: raw.to_owned(), goal: None, choices: Vec::new() }),
        }
    }
    lines
}

/// A `Sort` answer as bundles of the notes it was asked about: a note goes
/// where it is first put, and one put nowhere is kept.
fn read_sort(reply: &str, asked: &[String], open: &[Home]) -> Vec<Bundle> {
    let mut left: Vec<String> = asked.to_vec();
    let mut bundles = Vec::new();
    let mut kept = Vec::new();
    for line in reply.lines().map(unmarked) {
        let Some((head, ids)) = line.rsplit_once(':') else { continue };
        let head = head.trim();
        let into = if let Some(goal) = head.strip_prefix("goal ") {
            open_goal(goal, open).map(|goal| BundleInto::Goal { goal })
        } else if let Some(title) = head.strip_prefix("new ") {
            let title = title.trim().trim_matches('"').trim();
            (!title.is_empty()).then(|| BundleInto::New { title: title.to_owned() })
        } else if head.eq_ignore_ascii_case("keep") {
            Some(BundleInto::Keep)
        } else {
            None
        };
        let Some(into) = into else { continue };
        let mut notes = Vec::new();
        for id in ids.split(|character: char| !character.is_ascii_digit()).filter(|id| !id.is_empty()) {
            if let Some(found) = left.iter().position(|note| note == id) {
                notes.push(left.remove(found));
            }
        }
        match into {
            BundleInto::Keep => kept.append(&mut notes),
            into if !notes.is_empty() => bundles.push(Bundle { notes, into }),
            _ => {}
        }
    }
    kept.append(&mut left);
    if !kept.is_empty() {
        bundles.push(Bundle { notes: kept, into: BundleInto::Keep });
    }
    bundles
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    const ME: &str = "local:user:ada";

    fn message(value: Value) -> Message {
        serde_json::from_value(value).expect("a message")
    }

    fn note(id: &str, text: &str, labels: Value) -> TaskThread {
        let mut labels = labels;
        labels[NOTE_LABEL] = json!("1");
        TaskThread { message: message(json!({"id": id, "text": text, "labels": labels, "by": {"actor": ME}})), replies: 0, last: None }
    }

    fn homes() -> Vec<Home> {
        [("21", "Add Spanish to the booking page"), ("44", "Reminder emails for bookings")]
            .map(|(id, title)| Home { id: id.into(), title: title.into() })
            .into()
    }

    fn faces() -> Faces {
        Faces { principal: ME.into(), handle: "ada".into(), panes: BTreeMap::new() }
    }

    #[test]
    fn a_canvas_keeps_loose_filed_and_brought_notes_and_suggests_a_home_by_its_words() {
        let notes = [
            note("61", "Staff photos", json!({})),
            note("62", "Reminder emails bounce", json!({"note.brought": "text", "note.from": "Gmail"})),
            note("63", "Reminder emails", json!({"note.brought": "link", "note.placed": "9"})),
            note("64", "gone", json!({"note.discarded": "9"})),
            note("65", "to a finished goal", json!({"note.goal": "7"})),
            note("66", "to an open one", json!({"note.goal": "21", "note.told": "9"})),
            note("67", "an open one began from it", json!({"note.goal": "21", "note.began": "21", "note.told": "9"})),
        ];
        let drawn = canvas(&notes, &homes(), &BTreeMap::new(), &faces());
        type Seen<'a> = (&'a str, Option<&'a str>, Option<bool>, Option<&'a str>);
        let seen: Vec<Seen> = drawn
            .iter()
            .map(|note| {
                let brought = note.brought.as_ref();
                (
                    note.id.as_str(),
                    note.goal.as_ref().map(|goal| goal.0.as_str()),
                    brought.map(|brought| brought.waiting),
                    brought.and_then(|brought| brought.suggested.as_ref()).map(|goal| goal.0.as_str()),
                )
            })
            .collect();
        assert_eq!(seen, [("61", None, None, None), ("62", None, Some(true), Some("44")), ("63", None, Some(false), None), ("66", Some("21"), None, None)]);
        assert_eq!(untold(&notes).into_iter().map(|(note, goal)| (note.id.as_str(), goal)).collect::<Vec<_>>(), [("65", "7")]);
    }

    #[test]
    fn each_note_act_says_what_it_writes_or_why_it_cannot() {
        let plain = note("61", "x", json!({})).message;
        let brought = note("62", "x", json!({"note.brought": "text"})).message;
        let talk = message(json!({"id": "9", "text": "hi"}));
        let filed = change(&plain, &NoteAct::File { goal: TaskId("21".into()) }, 5).expect("file");
        assert_eq!(filed.set.get(NOTE_GOAL_LABEL).map(String::as_str), Some("21"));
        let moved = change(&plain, &NoteAct::File { goal: TaskId("44".into()) }, 5).expect("filed again");
        let freed = change(&plain, &NoteAct::Unfile, 5).expect("unfiled");
        assert!(moved.unset.contains(&BEGAN_LABEL) && freed.unset.contains(&BEGAN_LABEL), "it shows where it is put next");
        assert_eq!(change(&brought, &NoteAct::Place, 5).expect("place").set.len(), 1);
        assert!(change(&plain, &NoteAct::Place, 5).is_err());
        for act in [NoteAct::Discard, NoteAct::Restore, NoteAct::Unfile] {
            assert!(change(&talk, &act, 5).is_err(), "{act:?}");
        }
    }

    fn thread(root_labels: Value, replies: &[(&str, &str, &str)]) -> Detail {
        let replies: Vec<Value> = replies.iter().map(|(id, actor, text)| json!({"id": id, "re": "70", "text": text, "by": {"actor": actor}})).collect();
        serde_json::from_value(json!({"message": {"id": "70", "text": "think #61 #62", "labels": root_labels, "by": {"actor": ME}}, "replies": replies}))
            .expect("a thread")
    }

    #[test]
    fn a_thought_reads_thinking_until_answered_and_failed_until_asked_again() {
        let agent = "local:user:ada+codex-think-70";
        let labels = json!({"think": "think"});
        let fresh = thought(&thread(labels.clone(), &[]), &homes(), &faces());
        assert_eq!((fresh.state, fresh.notes), (ThoughtState::Thinking, vec!["61".to_owned(), "62".to_owned()]));
        let answered = thread(labels, &[("71", agent, "option #21: SMS only\n- risk: cost\nand more\nasks: Soon? | Yes | No\nthen: one goal")]);
        let read = thought(&answered, &homes(), &faces());
        assert_eq!(read.state, ThoughtState::Answered);
        assert_eq!(
            read.said.iter().map(|said| (said.kind, said.text.as_str())).collect::<Vec<_>>(),
            [(SaidKind::Option, "SMS only"), (SaidKind::Risk, "cost\nand more"), (SaidKind::Asks, "Soon?"), (SaidKind::Then, "one goal")]
        );
        assert_eq!((read.said[0].goal.clone(), read.said[2].choices.clone()), (Some(TaskId("21".into())), vec!["Yes".to_owned(), "No".to_owned()]));
        assert_eq!(read.by, Some(Author::Agent { pane: None, profile: "codex".into() }));
        assert_eq!(thinker_profile("codex", "70"), "codex-think-70");
        let failed = thread(json!({"think": "think", "think.failed": "70", "think.reason": "codex did not start"}), &[]);
        assert_eq!(owed(&failed.message, None, ME), None);
        assert_eq!(thought(&failed, &homes(), &faces()).state, ThoughtState::Failed { reason: "codex did not start".into() });
        let again = thread(json!({"think": "think", "think.failed": "70"}), &[("72", ME, "try again")]);
        assert_eq!(owed(&again.message, again.replies.last(), ME), Some("72"));
        assert_eq!(owed(&answered.message, answered.replies.last(), ME), None);
    }

    fn root(id: &str, kind: &str, extra: Value) -> TaskThread {
        let mut labels = extra;
        labels[THINK_LABEL] = json!(kind);
        TaskThread { message: message(json!({"id": id, "text": "think", "labels": labels, "by": {"actor": ME}})), replies: 0, last: None }
    }

    fn ids(shown: &[&TaskThread]) -> Vec<String> {
        shown.iter().map(|thread| thread.message.id.clone()).collect()
    }

    #[test]
    fn a_thought_that_began_a_goal_is_neither_shown_nor_owed_an_answer() {
        let began = root("70", "think", json!({BEGAN_LABEL: "80"}));
        let open = root("71", "think", json!({}));
        let all = [began.clone(), open];
        assert_eq!(ids(&shown(&all)), ["71"]);
        assert_eq!(owed(&began.message, None, ME), None);
        assert_eq!(owed(&all[1].message, None, ME), Some("71"));
    }

    #[test]
    fn sorts_do_not_push_the_thoughts_that_think_off_the_canvas() {
        let mut all = vec![root("10", "think", json!({})), root("11", "think", json!({}))];
        all.extend((20..20 + THOUGHTS * 2).map(|id| root(&id.to_string(), "sort", json!({}))));
        let kept = ids(&shown(&all));
        assert!(kept.contains(&"10".to_owned()) && kept.contains(&"11".to_owned()), "{kept:?}");
        assert_eq!(kept.iter().filter(|id| id.as_str() >= "20").count(), THOUGHTS, "{kept:?}");
        let mut thinks: Vec<_> = (30..30 + THOUGHTS + 2).map(|id| root(&id.to_string(), "think", json!({}))).collect();
        thinks.push(root("90", "sort", json!({})));
        let kept = ids(&shown(&thinks));
        assert_eq!(kept.len(), THOUGHTS + 1, "{kept:?}");
        assert!(!kept.contains(&"30".to_owned()) && kept.contains(&"90".to_owned()), "{kept:?}");
    }

    #[test]
    fn a_sort_answer_puts_each_note_once_and_keeps_the_rest() {
        let asked: Vec<String> = ["61", "62", "63", "64"].map(str::to_owned).into();
        let bundles = read_sort("goal #44: 61, 99\ngoal #5: 62\nnew \"Tidy: the site\": 62 61\nkeep: 63", &asked, &homes());
        assert_eq!(
            bundles,
            [
                Bundle { notes: vec!["61".into()], into: BundleInto::Goal { goal: TaskId("44".into()) } },
                Bundle { notes: vec!["62".into()], into: BundleInto::New { title: "Tidy: the site".into() } },
                Bundle { notes: vec!["63".into(), "64".into()], into: BundleInto::Keep },
            ]
        );
    }

    #[test]
    fn only_a_loose_note_that_has_left_the_tray_can_be_rewritten() {
        let refusal = |labels| editable(&note("61", "x", labels).message).err();
        assert_eq!(refusal(json!({})), None);
        assert_eq!(refusal(json!({"note.brought": "text", "note.placed": "9"})), None);
        assert_eq!(refusal(json!({"note.goal": "21"})).as_deref(), Some("#61 is in a goal"));
        assert_eq!(refusal(json!({"note.discarded": "9"})).as_deref(), Some("#61 was discarded"));
        assert_eq!(refusal(json!({"note.brought": "file"})).as_deref(), Some("#61 still waits in the tray"));
    }

    #[test]
    fn an_edit_keeps_the_named_files_in_the_notes_order_one_for_each_id() {
        let carrying = message(json!({"id": "61", "attachments": [{"id": "a1"}, {"id": "a2"}, {"id": "a3"}, {"id": "a4"}]}));
        let media = |id: &str| Media { id: id.to_owned(), kind: at_proto::MediaKind::Photo, file: None };
        let files = BTreeMap::from([("a1", "x"), ("a2", "y"), ("a3", "z"), ("a4", "x")].map(|(file, id)| (file.to_owned(), media(id))));
        let carried = |keep: &[&str]| kept(&carrying, &files, &keep.iter().map(|id| (*id).to_owned()).collect::<Vec<_>>());
        assert_eq!(carried(&["z", "x"]), Ok(vec!["a1".to_owned(), "a3".to_owned()]));
        assert_eq!(carried(&["x", "x"]), Ok(vec!["a1".to_owned(), "a4".to_owned()]));
        assert_eq!(carried(&[]), Ok(Vec::new()));
        assert_eq!(carried(&["y", "w"]), Err("#61 carries no file w".to_owned()));
        assert_eq!(carried(&["y", "y"]), Err("#61 carries no file y".to_owned()));
        let unread = BTreeMap::from([("a1".to_owned(), media("x"))]);
        assert_eq!(kept(&carrying, &unread, &[]), Ok(vec!["a2".to_owned(), "a3".to_owned(), "a4".to_owned()]), "what nobody saw stays");
    }

    #[test]
    fn a_note_reads_as_its_edits_left_it() {
        let root = message(json!({"id": "61", "text": "old", "attachments": [{"id": "a1"}]}));
        let reply = message(json!({"id": "70", "re": "61", "text": "files", "attachments": [{"id": "a2"}]}));
        let read = |labels: Value| {
            let mut root = root.clone();
            root.labels = serde_json::from_value(labels).expect("labels");
            let now = current(&root, std::slice::from_ref(&reply));
            (now.id, now.text, now.attachments.into_iter().map(|file| file.id).collect::<Vec<_>>())
        };
        let id = || "61".to_owned();
        assert_eq!(read(json!({})), (id(), "old".to_owned(), vec!["a1".to_owned()]));
        assert_eq!(read(json!({"note.files": "70"})), (id(), "old".to_owned(), vec!["a2".to_owned()]));
        assert_eq!(read(json!({"note.blank": "1"})), (id(), String::new(), vec!["a1".to_owned()]));
        let edited = note("61", "old", json!({"note.files": "70", "note.blank": "1"})).message;
        let drawn = current(&edited, std::slice::from_ref(&reply));
        let thread = [TaskThread { message: drawn, replies: 1, last: None }];
        let media = Media { id: "x".into(), kind: at_proto::MediaKind::Photo, file: None };
        let cards = canvas(&thread, &homes(), &BTreeMap::from([("a2".to_owned(), media.clone())]), &faces());
        assert_eq!((cards[0].text.as_str(), cards[0].media.clone()), ("", vec![media]));
    }

    #[test]
    fn a_new_brought_note_keeps_what_and_where_from() {
        let labels = new_labels(Some(&BroughtIn { kind: BroughtKind::Link, from: Some(" Chrome ".into()) }));
        assert_eq!(brought_of(&labels), Some(BroughtIn { kind: BroughtKind::Link, from: Some("Chrome".into()) }));
        assert_eq!(thought_text(ThinkKind::Sort, &["61".into(), "62".into()]), "sort #61 #62");
    }
}
