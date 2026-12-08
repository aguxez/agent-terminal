//! The host's side of the canvas (goal #8283): reading it from the board, and
//! doing what the person asks of goals and notes. The rules are
//! `board::standing` and `board::notes`; this is their I/O.

use std::collections::{BTreeMap, BTreeSet};

use at_harness::Attached;
use at_proto::{BroughtIn, Canvas, ChannelId, GoalAct, Media, NoteAct, SentFile, TaskId, TaskState, ThinkKind};

use super::{with_hints, Host};
use crate::attachments;
use crate::board::client::{self, Attachment, Detail, Message, TaskThread};
use crate::board::glue::unix_now;
use crate::board::standing::{self, Change};
use crate::board::{channels, goals, links, notes, workers};

/// A channel's note and thought threads, as the board lists them now.
struct Asides {
    notes: Vec<TaskThread>,
    thoughts: Vec<TaskThread>,
}

/// `ClientMsg::EditNote`: the note and what it is to say and carry from now.
pub(crate) struct NoteEdit<'a> {
    pub note: &'a str,
    pub text: &'a str,
    pub keep: &'a [String],
    pub media: &'a [String],
    pub files: &'a [SentFile],
}

const BLANK: &str = "a note needs words or a file";

fn unanswered(error: impl std::fmt::Display) -> String {
    format!("the board did not answer: {error}")
}

impl Host {
    fn served_board(&self) -> Result<&client::Client, String> {
        self.board.as_ref().ok_or_else(|| "this host serves no board, so it has no channels".to_owned())
    }

    async fn asides(&self, board: &client::Client, channel: &str) -> Result<Asides, String> {
        let (notes, thoughts) = tokio::try_join!(
            board.labelled_threads(channel, notes::NOTE_LABEL),
            board.labelled_threads(channel, notes::THINK_LABEL),
        )
        .map_err(unanswered)?;
        let roots = notes.iter().chain(&thoughts).map(|thread| thread.message.id.clone()).collect();
        self.directory.set_asides(channel, roots);
        Ok(Asides { notes, thoughts })
    }

    /// `messages` without the notes, the thoughts and the replies in their
    /// threads, none of which the channel's log draws.
    pub(super) async fn talk<'a>(&self, board: &client::Client, channel: &str, messages: &'a [Message]) -> Vec<&'a Message> {
        let here: BTreeSet<&str> = messages.iter().map(|message| message.id.as_str()).collect();
        // Only a reply whose root is off the page needs the roots known.
        let off_page = messages.iter().any(|message| message.re.as_deref().is_some_and(|re| !here.contains(re)));
        let mut roots = self.directory.asides(channel);
        if roots.is_none() && off_page {
            if let Err(reason) = self.asides(board, channel).await {
                eprintln!("board: reading {channel}'s notes and thoughts failed: {reason}");
            }
            roots = self.directory.asides(channel);
        }
        let mut roots = roots.unwrap_or_default();
        roots.extend(messages.iter().filter(|message| notes::is_aside(message)).map(|message| message.id.clone()));
        messages.iter().filter(|message| !roots.contains(message.root())).collect()
    }

    /// A channel's canvas, read from the board now.
    pub(crate) async fn canvas(&self, channel: &str) -> Result<Canvas, String> {
        let board = self.served_board()?;
        let tasks = self.channel_tasks(board, channel).await?;
        let mut asides = self.asides(board, channel).await?;
        asides.notes = self.current_notes(board, asides.notes).await?;
        let faces = self.faces(board);
        let facts = self.goal_facts(board, channel).await;
        let mut histories = BTreeMap::new();
        for thread in &tasks {
            histories.insert(thread.message.id.clone(), self.history(board, thread).await);
        }
        let quiet = self.directory.parked(channel);
        let mut standings =
            standing::standings(&tasks, &standing::Facts { goals: &facts, histories: &histories, quiet: &quiet, faces: &faces, now: unix_now() });
        for goal in standings.iter_mut().filter(|goal| goal.stalled && goal.state == TaskState::Working) {
            // A lead waiting on Looks right has not stalled.
            goal.stalled = self.waiting_readback(board, &goal.id.0).await.is_none();
        }
        let open = notes::open_homes(&tasks, &faces);
        let files = self.media_by_file(board, asides.notes.iter().flat_map(|thread| &thread.message.attachments)).await;
        let mut thoughts = Vec::new();
        for thread in notes::shown(&asides.thoughts) {
            let detail = if thread.replies == 0 {
                Detail { message: thread.message.clone(), replies: Vec::new() }
            } else {
                board.thread(&thread.message.id).await.map_err(unanswered)?
            };
            thoughts.push(notes::thought(&detail, &open, &faces));
        }
        Ok(Canvas { goals: standings, notes: notes::canvas(&asides.notes, &open, &files, &faces), thoughts })
    }

    /// Each attachment's media by the attachment's id, leaving out those the
    /// board would not give.
    async fn media_by_file<'a>(&self, board: &client::Client, attachments: impl Iterator<Item = &'a Attachment>) -> BTreeMap<String, Media> {
        let mut files = BTreeMap::new();
        for file in attachments {
            if let Some(media) = self.file_media(board, file).await {
                files.insert(file.id.clone(), media);
            }
        }
        files
    }

    /// The thread of `id`, which must be the root of one in `channel`.
    async fn thread_in(&self, board: &client::Client, channel: &ChannelId, id: &str) -> Result<Detail, String> {
        let detail = board.thread(id).await.map_err(|error| format!("reading #{id} failed: {error}"))?;
        if detail.message.channel != channel.0 || detail.message.re.is_some() {
            return Err(format!("#{id} is not in {}", channel.0));
        }
        Ok(detail)
    }

    /// The root `id`, which must be a message of `channel`.
    async fn root_in(&self, board: &client::Client, channel: &ChannelId, id: &str) -> Result<Message, String> {
        Ok(self.thread_in(board, channel, id).await?.message)
    }

    async fn goal_in(&self, board: &client::Client, channel: &ChannelId, goal: &str) -> Result<Message, String> {
        let root = self.root_in(board, channel, goal).await?;
        if !goals::is_goal(&root) || root.task.is_none() {
            return Err(format!("#{goal} is not a goal"));
        }
        Ok(root)
    }

    async fn write_change(&self, board: &client::Client, root: &Message, change: &Change) -> Result<(), String> {
        if !change.set.is_empty() {
            board.label(&root.id, &change.set).await.map_err(|error| format!("writing on #{} failed: {error}", root.id))?;
        }
        let unset: Vec<&str> = change.unset.iter().copied().filter(|key| root.labels.contains_key(*key)).collect();
        if !unset.is_empty() {
            board.unlabel(&root.id, &unset).await.map_err(|error| format!("writing on #{} failed: {error}", root.id))?;
        }
        Ok(())
    }

    /// Tell the glue and every watching phone that the board changed under
    /// them, reading the tasks first so neither draws what was there before.
    async fn changed(&self, board: &client::Client, channel: &str) {
        match board.task_threads("all", Some(channel)).await {
            Ok(tasks) => self.directory.put(channel, tasks),
            Err(error) => {
                eprintln!("board: reading the tasks in {channel} failed: {error:#}");
                self.directory.bump();
            }
        }
        self.directory.wake();
    }

    pub(crate) async fn goal_act(&self, channel: &ChannelId, goal: &TaskId, act: GoalAct) -> Result<(), String> {
        let board = self.served_board()?;
        let root = self.goal_in(board, channel, &goal.0).await?;
        let change = standing::change(&root, act, unix_now())?;
        if act == GoalAct::Nudge {
            return self.nudge(board, &channel.0, &goal.0).await;
        }
        self.write_change(board, &root, &change).await?;
        if act == GoalAct::Unpark {
            // The lead to come has heard of none of the notes handed over.
            self.untell(board, &channel.0, &goal.0).await?;
        }
        self.changed(board, &channel.0).await;
        Ok(())
    }

    pub(crate) async fn link_goals(
        &self,
        channel: &ChannelId,
        a: &TaskId,
        b: &TaskId,
        unlink: bool,
        already_told: Option<&str>,
    ) -> Result<Vec<TaskId>, String> {
        let board = self.served_board()?;
        let root_a = self.goal_in(board, channel, &a.0).await?;
        let root_b = self.goal_in(board, channel, &b.0).await?;
        links::validate(&root_a, &root_b, unlink)?;
        let now = unix_now().to_string();
        for (root, other) in [(&root_a, &root_b.id), (&root_b, &root_a.id)] {
            let link_key = links::link_label(other);
            let told_key = links::told_label(other);
            if unlink {
                let unset: Vec<&str> = [link_key.as_str(), told_key.as_str()]
                    .into_iter()
                    .filter(|key| root.labels.contains_key(*key))
                    .collect();
                if !unset.is_empty() {
                    board.unlabel(&root.id, &unset).await.map_err(|error| format!("writing on #{} failed: {error}", root.id))?;
                }
            } else {
                let mut set = BTreeMap::from([(link_key, now.clone())]);
                let skip_tell = already_told == Some(root.id.as_str());
                if skip_tell {
                    set.insert(told_key.clone(), now.clone());
                }
                board.label(&root.id, &set).await.map_err(|error| format!("writing on #{} failed: {error}", root.id))?;
                if !skip_tell && root.labels.contains_key(&told_key) {
                    board.unlabel(&root.id, &[told_key.as_str()]).await.map_err(|error| format!("writing on #{} failed: {error}", root.id))?;
                }
            }
        }
        self.changed(board, &channel.0).await;
        let tasks = self.directory.tasks(&channel.0);
        let linked = links::links_by_goal(&tasks).remove(&a.0).unwrap_or_default().into_iter().map(TaskId).collect();
        Ok(linked)
    }

    pub(crate) async fn untell(&self, board: &client::Client, channel: &str, goal: &str) -> Result<(), String> {
        let notes = board.labelled_threads(channel, notes::NOTE_LABEL).await.map_err(unanswered)?;
        let told = notes.iter().map(|thread| &thread.message).filter(|note| {
            note.labels.get(notes::NOTE_GOAL_LABEL).is_some_and(|handed| handed == goal) && note.labels.contains_key(notes::TOLD_LABEL)
        });
        for note in told {
            board.unlabel(&note.id, &[notes::TOLD_LABEL]).await.map_err(|error| format!("writing on #{} failed: {error}", note.id))?;
        }
        if let Ok(detail) = board.thread(goal).await {
            let keys = links::told_labels(&detail.message);
            if !keys.is_empty() {
                let refs: Vec<&str> = keys.iter().map(String::as_str).collect();
                board.unlabel(goal, &refs).await.map_err(|error| format!("writing on #{goal} failed: {error}"))?;
            }
        }
        Ok(())
    }

    /// Type to a goal's idle lead that the person wants it going again. It is
    /// typed and not posted, so nothing new lands in the person's channel.
    async fn nudge(&self, board: &client::Client, channel: &str, goal: &str) -> Result<(), String> {
        let fleet = self.runtime_fleet().await.map_err(|error| format!("reading the fleet failed: {error:#}"))?;
        let terminals = crate::board::glue::bound(&fleet, board.url(), board.principal());
        let lead = workers::lead_for(channel, Some(goal), &terminals).ok_or_else(|| format!("goal #{goal} has no lead to nudge"))?;
        if let Err(why) = self.quiet(&lead.pane).await {
            eprintln!("board: goal #{goal}'s lead was not nudged: {why}");
            return Err(format!("goal #{goal}'s lead is not waiting for words"));
        }
        let line = format!(
            "board: the person nudged you, the lead of goal #{goal}: you went idle without finishing or asking. \
             Pick up where you stopped: read vb read {goal}, then finish it or ask on the board."
        );
        self.ring(&lead.pane, &line).await.map_err(|error| format!("goal #{goal}'s lead was not reached: {error:#}"))
    }

    pub(crate) async fn add_note(
        &self,
        channel: &ChannelId,
        text: &str,
        media: &[String],
        files: &[SentFile],
        brought: Option<&BroughtIn>,
    ) -> Result<String, String> {
        let board = self.served_board()?;
        let attached = attachments::attached(&self.uploads, media, files)?;
        if text.trim().is_empty() && attached.is_empty() {
            return Err(BLANK.to_owned());
        }
        let mut words = text.to_owned();
        let ids = self.upload_or_hint(board, &mut words, &attached).await?;
        let id = board
            .post_labelled(&channel.0, &words, None, &ids, &notes::new_labels(brought))
            .await
            .map_err(|error| format!("posting to {} failed: {error}", channel.0))?;
        self.warm_media(&attachments::sent(media, &attached));
        self.directory.add_aside(&channel.0, &id);
        self.directory.bump();
        Ok(id)
    }

    /// Rewrite a loose note where it is, answering its id. The board edits only
    /// a message's text, so other files, or words taken out, are written beside
    /// it as `notes::revision` says. The labels go last: until they do, the note
    /// reads with the files it had, and the same edit asked again lands the same.
    pub(crate) async fn edit_note(&self, channel: &ChannelId, edit: NoteEdit<'_>) -> Result<String, String> {
        let board = self.served_board()?;
        let NoteEdit { note, text, keep, media, files } = edit;
        let attached = attachments::attached(&self.uploads, media, files)?;
        if text.trim().is_empty() && keep.is_empty() && attached.is_empty() {
            return Err(BLANK.to_owned());
        }
        let thread = self.note_in(board, channel, note).await?;
        let root = &thread.message;
        notes::editable(root)?;
        let now = notes::current(root, &thread.replies);
        let readable = self.media_by_file(board, now.attachments.iter()).await;
        let mut carried = notes::kept(&now, &readable, keep)?;
        let mut words = text.to_owned();
        carried.extend(self.upload_or_hint(board, &mut words, &attached).await?);
        let revision = notes::revision(root, &now, &words, &carried);
        let failed = |error: anyhow::Error| format!("editing #{note} failed: {error}");
        let reply = match revision.reply {
            Some(line) => Some(board.post_message(&channel.0, line, Some(note), &carried).await.map_err(failed)?),
            None => None,
        };
        if let Some(words) = &revision.words {
            board.edit(note, words).await.map_err(failed)?;
        }
        self.write_change(board, root, &revision.labels(reply.as_deref())).await?;
        self.warm_media(&attachments::sent(media, &attached));
        self.directory.bump();
        self.directory.wake();
        Ok(root.id.clone())
    }

    /// The board's ids for a note's new uploads. A board that keeps no file this
    /// big gets none, and each upload's path joins `words` instead.
    async fn upload_or_hint(&self, board: &client::Client, words: &mut String, attached: &[Attached]) -> Result<Vec<String>, String> {
        match self.upload_attachments(board, attached).await {
            Ok(ids) => Ok(ids),
            Err(error) if client::refused(&error, "no_files") || client::refused(&error, "too_large") => {
                eprintln!("board: it keeps no file this big, so each upload rides in the note as its path");
                *words = with_hints(words, attached);
                Ok(Vec::new())
            }
            Err(error) => Err(format!("uploading to the board failed: {error}")),
        }
    }

    /// The thread of `id`, whose root must be a note of `channel`.
    async fn note_in(&self, board: &client::Client, channel: &ChannelId, id: &str) -> Result<Detail, String> {
        let thread = self.thread_in(board, channel, id).await?;
        if !notes::is_note(&thread.message) {
            return Err(format!("#{id} is not a note"));
        }
        Ok(thread)
    }

    /// `threads` of notes, each root as its edits left it (`notes::current`).
    /// Only a note with a later reply than the one holding its files costs a
    /// read of its thread.
    pub(crate) async fn current_notes(&self, board: &client::Client, mut threads: Vec<TaskThread>) -> Result<Vec<TaskThread>, String> {
        for thread in &mut threads {
            let last = thread.last.as_slice();
            let unread = notes::files_reply(&thread.message).is_some_and(|id| !last.iter().any(|reply| reply.id == id));
            thread.message = if unread {
                let detail = board.thread(&thread.message.id).await.map_err(unanswered)?;
                notes::current(&thread.message, &detail.replies)
            } else {
                notes::current(&thread.message, last)
            };
        }
        Ok(threads)
    }

    /// The notes among `ids`, each of which must be one of `channel`'s.
    async fn notes_in(&self, board: &client::Client, channel: &ChannelId, ids: &[String]) -> Result<Vec<Message>, String> {
        if ids.is_empty() {
            return Err("no notes were named".to_owned());
        }
        let mut found = Vec::new();
        for id in ids {
            let thread = self.note_in(board, channel, id).await?;
            found.push(notes::current(&thread.message, &thread.replies));
        }
        Ok(found)
    }

    pub(crate) async fn note_act(&self, channel: &ChannelId, ids: &[String], act: &NoteAct) -> Result<(), String> {
        let board = self.served_board()?;
        if ids.is_empty() {
            return Err("no notes were named".to_owned());
        }
        if let NoteAct::File { goal } = act {
            let root = self.goal_in(board, channel, &goal.0).await?;
            if root.task.as_ref().is_none_or(|task| channels::finished(&task.state)) {
                return Err(format!("goal #{} is over", goal.0));
            }
        }
        // Every one is checked before any is written, so a bad id moves nothing.
        let mut changes = Vec::new();
        for id in ids {
            let root = self.root_in(board, channel, id).await?;
            let change = notes::change(&root, act, unix_now())?;
            changes.push((root, change));
        }
        for (root, change) in &changes {
            self.write_change(board, root, change).await?;
        }
        self.directory.bump();
        self.directory.wake();
        Ok(())
    }

    pub(crate) async fn think(&self, channel: &ChannelId, kind: ThinkKind, ids: &[String]) -> Result<String, String> {
        let board = self.served_board()?;
        self.notes_in(board, channel, ids).await?;
        let labels = BTreeMap::from([(notes::THINK_LABEL.to_owned(), notes::think_word(kind).to_owned())]);
        let id = board
            .post_labelled(&channel.0, &notes::thought_text(kind, ids), None, &[], &labels)
            .await
            .map_err(|error| format!("posting to {} failed: {error}", channel.0))?;
        self.directory.add_aside(&channel.0, &id);
        self.directory.bump();
        self.directory.wake();
        Ok(id)
    }

    /// The notes and thoughts a new goal is gathered from, when each can be
    /// handed to it. A note is read as its edits left it.
    pub(super) async fn gatherable(&self, channel: &ChannelId, ids: &[String]) -> Result<Vec<Message>, String> {
        let mut found = Vec::new();
        if ids.is_empty() {
            return Ok(found);
        }
        let board = self.served_board()?;
        for id in ids {
            let thread = self.thread_in(board, channel, id).await?;
            if notes::is_note(&thread.message) {
                found.push(notes::current(&thread.message, &thread.replies));
            } else if notes::is_thought(&thread.message) {
                found.push(thread.message);
            } else {
                return Err(format!("#{id} is not a note or a thought"));
            }
        }
        Ok(found)
    }

    /// Hand `gathered` to the goal just posted. Its lead counts as told of
    /// the notes in `covered`, whose words and files the goal itself carries;
    /// a thought is only marked as begun, since it is not for the lead to read.
    pub(super) async fn gather(
        &self,
        board: &client::Client,
        goal: &str,
        gathered: &[Message],
        covered: &BTreeSet<&str>,
    ) -> Result<(), String> {
        let now = unix_now().to_string();
        for root in gathered {
            let id = &root.id;
            let mut labels = BTreeMap::from([(notes::BEGAN_LABEL.to_owned(), goal.to_owned())]);
            if notes::is_note(root) {
                labels.insert(notes::NOTE_GOAL_LABEL.to_owned(), goal.to_owned());
                if covered.contains(id.as_str()) {
                    labels.insert(notes::TOLD_LABEL.to_owned(), now.clone());
                }
            }
            board.label(id, &labels).await.map_err(|error| format!("{goal} is posted, but handing it #{id} failed: {error}"))?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::board::glue::tests::{goal_host, recording_board};
    use crate::serve::Posting;
    use at_proto::{ChannelEntry, ThoughtState};

    const GOAL: &str = r#"{"message":{"id":"21","channel":"redil","text":"Add Spanish to bookings","labels":{"goal":"21"},"task":{"state":"ready"}},"replies":[]}"#;
    const NOTE: &str = r#"{"message":{"id":"61","channel":"redil","text":"Spanish dates too","labels":{"note":"1","note.brought":"text"},"by":{"actor":"local:user:ada"}},"replies":[]}"#;
    const OK: (&str, &str, u16, &str) = ("*", "", 200, r#"{"ok":true}"#);

    fn channel() -> ChannelId {
        ChannelId("redil".into())
    }

    #[tokio::test]
    async fn the_canvas_carries_the_notes_and_thoughts_the_log_leaves_out() {
        let tasks = r#"{"tasks":[{"message":{"id":"21","channel":"redil","text":"Add Spanish to bookings","labels":{"goal":"21"},"task":{"state":"ready"}}}]}"#;
        let notes = r#"{"threads":[{"message":{"id":"61","channel":"redil","text":"Spanish dates too","labels":{"note":"1","note.brought":"text"},"by":{"actor":"local:user:ada"}}}]}"#;
        let thoughts = r#"{"threads":[{"message":{"id":"62","channel":"redil","text":"think #61","labels":{"think":"think"},"by":{"actor":"local:user:ada"}}}]}"#;
        let log = r#"{"messages":[
            {"id":"21","channel":"redil","text":"Add Spanish to bookings","labels":{"goal":"21"}},
            {"id":"61","channel":"redil","text":"Spanish dates too","labels":{"note":"1"}},
            {"id":"63","channel":"redil","text":"and months","re":"62"}]}"#;
        let (url, _) = recording_board(vec![
            ("GET", "/tasks", 200, tasks),
            ("GET", "/messages", 200, log),
            ("GET", "/threads?channel=redil&label=note&limit=100", 200, notes),
            ("GET", "/threads?channel=redil&label=think&limit=100", 200, thoughts),
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let canvas = host.canvas("redil").await.expect("a canvas");
        assert_eq!(canvas.goals.len(), 1);
        let suggested = canvas.notes[0].brought.as_ref().and_then(|brought| brought.suggested.clone());
        assert_eq!(suggested, Some(TaskId("21".into())));
        assert_eq!(canvas.thoughts[0].state, ThoughtState::Thinking);
        let entries = host.channel_log("redil").await.expect("the log").entries;
        assert!(matches!(entries.as_slice(), [ChannelEntry::Goal(goal)] if goal.id.0 == "21"), "{entries:?}");
    }

    #[tokio::test]
    async fn a_goal_gathered_from_notes_carries_their_files_and_leaves_what_did_not_fit_to_be_told() {
        const PHOTOS: &str = r#"{"message":{"id":"61","channel":"redil","text":"","labels":{"note":"1"},"attachments":[{"id":"a1"},{"id":"a2"}]},"replies":[]}"#;
        const MANY: &str = r#"{"message":{"id":"62","channel":"redil","text":"the rest","labels":{"note":"1"},"attachments":[{"id":"b1"},{"id":"b2"},{"id":"b3"},{"id":"b4"},{"id":"b5"},{"id":"b6"},{"id":"b7"},{"id":"b8"},{"id":"b9"}]},"replies":[]}"#;
        let (url, seen) = recording_board(vec![
            ("GET", "/messages/61", 200, PHOTOS),
            ("GET", "/messages/62", 200, MANY),
            ("GET", "/messages/63", 200, PLAIN),
            ("POST", "/messages", 200, r#"{"message":{"id":"70"}}"#),
            OK,
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let notes = ["61".to_owned(), "62".to_owned(), "63".to_owned()];
        host.post(Posting {
            channel: &channel(),
            text: "New photos for the team page",
            thread: None,
            mentions: &[],
            media: &[],
            files: &[],
            resume: false,
            terms: None,
            agrees: None,
            hardline: None,
            notes: &notes,
        })
        .await
        .expect("a goal");
        let written: Vec<String> = crate::state::lock(&seen).iter().filter(|line| line.starts_with("POST")).cloned().collect();
        let [goal, photos, many, plain] = written.as_slice() else { panic!("{written:?}") };
        assert_eq!(goal, r#"POST /messages {"attachments":["a1","a2"],"channel":"redil","text":"New photos for the team page"}"#);
        for (line, note, told) in [(photos, "61", true), (many, "62", false), (plain, "63", true)] {
            let handed = format!(r#"POST /messages/{note}/labels {{"set":{{"note.began":"70","note.goal":"70""#);
            assert!(line.starts_with(&handed), "{line}");
            assert_eq!(line.contains("note.told"), told, "{line}");
        }
    }

    #[tokio::test]
    async fn a_goal_gathered_from_a_thought_and_its_notes_begins_all_of_them_and_carries_the_notes_files() {
        const THOUGHT: &str = r#"{"message":{"id":"64","channel":"redil","text":"think #61 #63","labels":{"think":"think"},"by":{"actor":"local:user:ada"}},"replies":[]}"#;
        let (url, seen) = recording_board(vec![
            ("GET", "/messages/61", 200, CARRYING),
            ("GET", "/messages/63", 200, PLAIN),
            ("GET", "/messages/64", 200, THOUGHT),
            ("POST", "/messages", 200, r#"{"message":{"id":"70"}}"#),
            OK,
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let notes = ["64".to_owned(), "61".to_owned(), "63".to_owned()];
        host.post(Posting {
            channel: &channel(),
            text: "Price list page",
            thread: None,
            mentions: &[],
            media: &[],
            files: &[],
            resume: false,
            terms: None,
            agrees: None,
            hardline: None,
            notes: &notes,
        })
        .await
        .expect("a goal");
        let written = writes(&seen);
        let [goal, thought, carrying, plain] = written.as_slice() else { panic!("{written:?}") };
        assert_eq!(goal, r#"POST /messages {"attachments":["a1","a2","a3"],"channel":"redil","text":"Price list page"}"#);
        assert_eq!(thought, r#"POST /messages/64/labels {"set":{"note.began":"70"}}"#);
        for (line, note) in [(carrying, "61"), (plain, "63")] {
            let handed = format!(r#"POST /messages/{note}/labels {{"set":{{"note.began":"70","note.goal":"70","note.told":""#);
            assert!(line.starts_with(&handed), "{line}");
        }
    }

    #[tokio::test]
    async fn a_thought_and_the_notes_a_goal_began_from_leave_the_canvas() {
        let notes = r#"{"threads":[
            {"message":{"id":"61","channel":"redil","text":"Spanish dates too","labels":{"note":"1","note.goal":"70","note.began":"70","note.told":"9"}}}]}"#;
        let thoughts = r#"{"threads":[
            {"message":{"id":"64","channel":"redil","text":"think #61","labels":{"think":"think","note.began":"70"},"by":{"actor":"local:user:ada"}}}]}"#;
        let (url, _) = recording_board(vec![
            ("GET", "/tasks", 200, r#"{"tasks":[]}"#),
            ("GET", "/threads?channel=redil&label=note&limit=100", 200, notes),
            ("GET", "/threads?channel=redil&label=think&limit=100", 200, thoughts),
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let canvas = host.canvas("redil").await.expect("a canvas");
        assert!(canvas.notes.is_empty() && canvas.thoughts.is_empty(), "{canvas:?}");
    }

    #[tokio::test]
    async fn the_notes_a_goal_began_from_leave_the_canvas_and_one_filed_later_stays() {
        let tasks = r#"{"tasks":[{"message":{"id":"21","channel":"redil","text":"Add Spanish to bookings","labels":{"goal":"21"},"task":{"state":"ready"}}}]}"#;
        let notes = r#"{"threads":[
            {"message":{"id":"61","channel":"redil","text":"Spanish dates too","labels":{"note":"1","note.goal":"21","note.began":"21","note.told":"9"}}},
            {"message":{"id":"63","channel":"redil","text":"and months","labels":{"note":"1","note.goal":"21"}}}]}"#;
        let (url, _) = recording_board(vec![
            ("GET", "/tasks", 200, tasks),
            ("GET", "/threads?channel=redil&label=note&limit=100", 200, notes),
            ("GET", "/threads?channel=redil&label=think&limit=100", 200, r#"{"threads":[]}"#),
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let canvas = host.canvas("redil").await.expect("a canvas");
        let drawn: Vec<&str> = canvas.notes.iter().map(|note| note.id.as_str()).collect();
        assert_eq!(drawn, ["63"]);
    }

    /// A loose note carrying a photo, a file and another photo.
    const CARRYING: &str = r#"{"message":{"id":"61","channel":"redil","text":"price list","labels":{"note":"1"},"attachments":[
        {"id":"a1","name":"1111111111111111111111111111111111111111111111111111111111111111.jpg"},
        {"id":"a2","name":"prices.log","size":3},
        {"id":"a3","name":"2222222222222222222222222222222222222222222222222222222222222222.jpg"}]},"replies":[]}"#;
    const FIRST_PHOTO: &str = "1111111111111111111111111111111111111111111111111111111111111111";
    const SECOND_PHOTO: &str = "2222222222222222222222222222222222222222222222222222222222222222";

    const PLAIN: &str = r#"{"message":{"id":"63","channel":"redil","text":"words","labels":{"note":"1"}},"replies":[]}"#;

    fn sha(bytes: &[u8]) -> String {
        use sha2::Digest as _;
        format!("{:x}", sha2::Sha256::digest(bytes))
    }

    fn writes(seen: &std::sync::Mutex<Vec<String>>) -> Vec<String> {
        crate::state::lock(seen).iter().filter(|line| line.starts_with("POST")).cloned().collect()
    }

    fn edit<'a>(note: &'a str, text: &'a str, keep: &'a [String], media: &'a [String]) -> NoteEdit<'a> {
        NoteEdit { note, text, keep, media, files: &[] }
    }

    const REPLIED: (&str, &str, u16, &str) = ("POST", "/messages", 200, r#"{"message":{"id":"70"}}"#);
    const UPLOADED: (&str, &str, u16, &str) = ("POST", "/attachments", 200, r#"{"attachment":{"id":"a9"}}"#);
    const FILES_HERE: &str = "This note's files are the ones on this reply, in place of any above.";
    const NO_WORDS: &str = "This note has no words now, whatever it reads above. Its files are the ones on this reply.";

    fn replied(files: &[&str], line: &str) -> String {
        let files = if files.is_empty() { String::new() } else { format!(r#""attachments":{},"#, serde_json::json!(files)) };
        format!(r#"POST /messages {{{files}"re":"61","text":{}}}"#, serde_json::json!(line))
    }

    /// An edit of note 61 and what it is to write.
    struct Case<'a> {
        text: &'a str,
        keep: &'a [String],
        media: &'a [String],
        writes: Vec<String>,
    }

    fn no_new_root(written: &[String]) {
        for line in written.iter().filter(|line| line.starts_with("POST /messages {")) {
            assert!(line.contains(r#""re":"61""#) && !line.contains(r#""channel""#), "a new root: {line}");
        }
        assert!(!written.iter().any(|line| line.contains("note.discarded")), "{written:?}");
    }

    #[tokio::test]
    async fn an_edit_that_adds_a_photo_to_a_note_of_words_keeps_the_note_and_replies_with_its_files() {
        let (url, seen) = recording_board(vec![
            ("GET", "/messages/63", 200, PLAIN),
            UPLOADED,
            REPLIED,
            ("POST", "/messages/63/edit", 200, r#"{"ok":true}"#),
            OK,
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let added = vec![format!("{}.jpg", sha(b"added photo"))];
        host.uploads.write(&added[0], 0, "YWRkZWQgcGhvdG8=", true).await.expect("an upload");
        assert_eq!(host.edit_note(&channel(), edit("63", "words and a photo", &[], &added)).await, Ok("63".to_owned()));
        let written = writes(&seen);
        let [upload, reply, words, labels] = written.as_slice() else { panic!("{written:?}") };
        assert!(upload.starts_with("POST /attachments"), "{upload}");
        assert_eq!(reply, &format!(r#"POST /messages {{"attachments":["a9"],"re":"63","text":"{FILES_HERE}"}}"#));
        assert_eq!(words, r#"POST /messages/63/edit {"text":"words and a photo"}"#);
        assert_eq!(labels, r#"POST /messages/63/labels {"set":{"note.files":"70"}}"#);
    }

    #[tokio::test]
    async fn an_edit_that_changes_files_or_leaves_no_words_is_written_beside_the_same_note() {
        let (url, seen) = recording_board(vec![
            ("GET", "/messages/61", 200, CARRYING),
            ("GET", "/attachments/a2", 200, "log"),
            UPLOADED,
            REPLIED,
            ("POST", "/messages/61/edit", 200, r#"{"ok":true}"#),
            OK,
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let all = [FIRST_PHOTO.to_owned(), sha(b"log"), SECOND_PHOTO.to_owned()];
        let added = [format!("{}.jpg", sha(b"photo"))];
        host.uploads.write(&added[0], 0, "cGhvdG8=", true).await.expect("an upload");
        let pointed = r#"POST /messages/61/labels {"set":{"note.files":"70"}}"#.to_owned();
        let blanked = r#"POST /messages/61/labels {"set":{"note.blank":"1","note.files":"70"}}"#.to_owned();
        let reworded = r#"POST /messages/61/edit {"text":"new prices"}"#.to_owned();
        let cases = [
            Case { text: "price list", keep: &all, media: &added, writes: vec![replied(&["a1", "a2", "a3", "a9"], FILES_HERE), pointed.clone()] },
            Case { text: "new prices", keep: &all[1..], media: &[], writes: vec![replied(&["a2", "a3"], FILES_HERE), reworded, pointed.clone()] },
            Case { text: "price list", keep: &[], media: &added, writes: vec![replied(&["a9"], FILES_HERE), pointed] },
            Case { text: " ", keep: &all, media: &[], writes: vec![replied(&["a1", "a2", "a3"], NO_WORDS), blanked.clone()] },
            Case { text: "", keep: &all[..1], media: &added, writes: vec![replied(&["a1", "a9"], NO_WORDS), blanked] },
        ];
        for Case { text, keep, media, writes: expected } in cases {
            let before = writes(&seen).len();
            assert_eq!(host.edit_note(&channel(), edit("61", text, keep, media)).await, Ok("61".to_owned()));
            let mut written = writes(&seen).split_off(before);
            no_new_root(&written);
            written.retain(|line| !line.starts_with("POST /attachments"));
            assert_eq!(written, expected, "{text:?} keeping {}", keep.len());
        }
    }

    /// `CARRYING` after an edit dropped the log, added a file and took the words
    /// out: its files are on reply 70, with an agent's word after it.
    const REVISED: &str = r#"{"message":{"id":"61","channel":"redil","text":"price list","labels":{"note":"1","note.files":"70","note.blank":"1"},"attachments":[
        {"id":"a1","name":"1111111111111111111111111111111111111111111111111111111111111111.jpg"},
        {"id":"a2","name":"prices.log","size":3}]},"replies":[
        {"id":"70","re":"61","text":"files","attachments":[
            {"id":"a1","name":"1111111111111111111111111111111111111111111111111111111111111111.jpg"},
            {"id":"a3","name":"2222222222222222222222222222222222222222222222222222222222222222.jpg"}]},
        {"id":"71","re":"61","text":"seen"}]}"#;

    #[tokio::test]
    async fn the_canvas_and_a_goal_read_an_edited_note_as_its_edits_left_it() {
        let root = serde_json::from_str::<serde_json::Value>(REVISED).expect("a thread");
        let listed = serde_json::json!({"threads": [{"message": root["message"], "replies": 2, "last": root["replies"][1]}]});
        let listed: &'static str = Box::leak(listed.to_string().into_boxed_str());
        let (url, seen) = recording_board(vec![
            ("GET", "/tasks", 200, r#"{"tasks":[]}"#),
            ("GET", "/threads?channel=redil&label=note&limit=100", 200, listed),
            ("GET", "/threads?channel=redil&label=think&limit=100", 200, r#"{"threads":[]}"#),
            ("GET", "/messages/61", 200, REVISED),
            ("POST", "/messages", 200, r#"{"message":{"id":"80"}}"#),
            OK,
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let canvas = host.canvas("redil").await.expect("a canvas");
        let [note] = canvas.notes.as_slice() else { panic!("{:?}", canvas.notes) };
        let media: Vec<&str> = note.media.iter().map(|item| item.id.as_str()).collect();
        assert_eq!((note.id.as_str(), note.text.as_str(), media), ("61", "", vec![FIRST_PHOTO, SECOND_PHOTO]));
        host.post(Posting {
            channel: &channel(),
            text: "New photos for the team page",
            thread: None,
            mentions: &[],
            media: &[],
            files: &[],
            resume: false,
            terms: None,
            agrees: None,
            hardline: None,
            notes: &["61".to_owned()],
        })
        .await
        .expect("a goal");
        assert_eq!(writes(&seen)[0], r#"POST /messages {"attachments":["a1","a3"],"channel":"redil","text":"New photos for the team page"}"#);
    }

    #[tokio::test]
    async fn a_note_edited_again_starts_from_the_files_of_its_last_edit() {
        let (url, seen) = recording_board(vec![
            ("GET", "/messages/61", 200, REVISED),
            REPLIED,
            ("POST", "/messages/61/edit", 200, r#"{"ok":true}"#),
            OK,
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let keep = [SECOND_PHOTO.to_owned()];
        assert_eq!(host.edit_note(&channel(), edit("61", "words again", &keep, &[])).await, Ok("61".to_owned()));
        assert_eq!(
            writes(&seen),
            [
                replied(&["a3"], FILES_HERE),
                r#"POST /messages/61/edit {"text":"words again"}"#.to_owned(),
                r#"POST /messages/61/labels {"set":{"note.files":"70"}}"#.to_owned(),
                r#"POST /messages/61/labels {"unset":["note.blank"]}"#.to_owned(),
            ]
        );
        // Its old words back, and every file: only the label that hid them goes.
        let before = writes(&seen).len();
        let all = [FIRST_PHOTO.to_owned(), SECOND_PHOTO.to_owned()];
        assert_eq!(host.edit_note(&channel(), edit("61", "price list", &all, &[])).await, Ok("61".to_owned()));
        let written = writes(&seen).split_off(before);
        assert_eq!(
            written,
            [
                replied(&["a1", "a3"], FILES_HERE),
                r#"POST /messages/61/labels {"set":{"note.files":"70"}}"#.to_owned(),
                r#"POST /messages/61/labels {"unset":["note.blank"]}"#.to_owned(),
            ]
        );
    }

    #[tokio::test]
    async fn an_edit_that_keeps_every_file_rewrites_the_note_where_it_is() {
        let (url, seen) = recording_board(vec![
            ("GET", "/messages/61", 200, CARRYING),
            ("GET", "/messages/63", 200, PLAIN),
            ("GET", "/attachments/a2", 200, "log"),
            ("POST", "/messages/61/edit", 200, r#"{"ok":true}"#),
            ("POST", "/messages/63/edit", 200, r#"{"ok":true}"#),
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let mut feed = host.directory().subscribe();
        feed.mark_unchanged();
        let all = [SECOND_PHOTO.to_owned(), sha(b"log"), FIRST_PHOTO.to_owned()];
        assert_eq!(host.edit_note(&channel(), edit("61", "new prices", &all, &[])).await, Ok("61".to_owned()));
        assert!(feed.has_changed().expect("the feed"), "the canvas is read again");
        assert_eq!(writes(&seen), [r#"POST /messages/61/edit {"text":"new prices"}"#]);
        assert_eq!(host.edit_note(&channel(), edit("63", "words alone", &[], &[])).await, Ok("63".to_owned()));
        assert_eq!(writes(&seen).last().map(String::as_str), Some(r#"POST /messages/63/edit {"text":"words alone"}"#));
        assert_eq!(writes(&seen).len(), 2);
    }

    #[tokio::test]
    async fn an_edit_the_board_refuses_posts_and_discards_nothing() {
        let (url, seen) = recording_board(vec![
            ("GET", "/messages/63", 200, PLAIN),
            ("POST", "/messages/63/edit", 403, r#"{"error":{"code":"forbidden","message":"not yours"}}"#),
            OK,
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let refused = host.edit_note(&channel(), edit("63", "other words", &[], &[])).await.expect_err("refused");
        assert!(refused.starts_with("editing #63 failed:"), "{refused}");
        assert_eq!(writes(&seen), [r#"POST /messages/63/edit {"text":"other words"}"#]);
    }

    #[tokio::test]
    async fn an_edit_that_drops_every_file_says_so_beside_the_note() {
        let (url, seen) = recording_board(vec![("GET", "/messages/61", 200, CARRYING), REPLIED, OK]).await;
        let (host, _) = goal_host(&url, &[]).await;
        assert_eq!(host.edit_note(&channel(), edit("61", "price list", &[], &[])).await, Ok("61".to_owned()));
        let written = writes(&seen);
        no_new_root(&written);
        assert_eq!(written, [replied(&[], "This note carries no files now."), r#"POST /messages/61/labels {"set":{"note.files":"70"}}"#.to_owned()]);
    }

    #[tokio::test]
    async fn an_edit_whose_files_cannot_be_written_changes_nothing_on_the_note() {
        let (url, seen) = recording_board(vec![("GET", "/messages/61", 200, CARRYING), ("POST", "/messages", 409, r#"{"error":{"code":"nope","message":"no"}}"#), OK]).await;
        let (host, _) = goal_host(&url, &[]).await;
        let keep = vec![FIRST_PHOTO.to_owned()];
        let refused = host.edit_note(&channel(), edit("61", "new prices", &keep, &[])).await.expect_err("not posted");
        assert!(refused.starts_with("editing #61 failed:"), "{refused}");
        let written = writes(&seen);
        assert!(matches!(written.as_slice(), [reply] if reply.starts_with(r#"POST /messages {"attachments":["a1"],"re":"61""#)), "{written:?}");
    }

    #[tokio::test]
    async fn an_edit_is_refused_before_anything_is_written() {
        let filed = r#"{"message":{"id":"62","channel":"redil","text":"x","labels":{"note":"1","note.goal":"21"}},"replies":[]}"#;
        let (url, seen) = recording_board(vec![("GET", "/messages/21", 200, GOAL), ("GET", "/messages/61", 200, CARRYING), ("GET", "/messages/62", 200, filed), OK]).await;
        let (host, _) = goal_host(&url, &[]).await;
        let unknown = ["4".repeat(64)];
        for (note, text, keep, reason) in [
            ("61", " ", &[][..], BLANK.to_owned()),
            ("21", "words", &[][..], "#21 is not a note".to_owned()),
            ("62", "words", &[][..], "#62 is in a goal".to_owned()),
            ("61", "words", &unknown[..], format!("#61 carries no file {}", unknown[0])),
        ] {
            assert_eq!(host.edit_note(&channel(), edit(note, text, keep, &[])).await, Err(reason));
        }
        assert_eq!(writes(&seen), Vec::<String>::new());
    }

    #[tokio::test]
    async fn a_note_is_posted_labelled_and_filed_in_an_open_goal_only() {
        let over = r#"{"message":{"id":"20","channel":"redil","text":"g","labels":{"goal":"20"},"task":{"state":"completed"}},"replies":[]}"#;
        let (url, seen) = recording_board(vec![
            ("GET", "/messages/20", 200, over),
            ("GET", "/messages/21", 200, GOAL),
            ("GET", "/messages/61", 200, NOTE),
            ("POST", "/messages", 200, r#"{"message":{"id":"70"}}"#),
            OK,
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let id = host.add_note(&channel(), "dark mode", &[], &[], None).await.expect("a note");
        assert_eq!(id, "70");
        let file = |goal: &str| NoteAct::File { goal: TaskId(goal.into()) };
        assert!(host.note_act(&channel(), &["61".into()], &file("20")).await.is_err());
        host.note_act(&channel(), &["61".into()], &file("21")).await.expect("filed");
        let written: Vec<String> = crate::state::lock(&seen).iter().filter(|line| line.starts_with("POST")).cloned().collect();
        assert_eq!(
            written,
            [
                r#"POST /messages {"channel":"redil","labels":{"note":"1"},"text":"dark mode"}"#,
                r#"POST /messages/61/labels {"set":{"note.goal":"21"}}"#,
            ]
        );
    }
}
