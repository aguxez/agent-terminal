//! The host's side of the canvas (goal #8283): reading it from the board, and
//! doing what the person asks of goals and notes. The rules are
//! `board::standing` and `board::notes`; this is their I/O.

use std::collections::{BTreeMap, BTreeSet};

use at_proto::{BroughtIn, Canvas, ChannelId, GoalAct, NoteAct, SentFile, TaskId, TaskState, ThinkKind};

use super::{with_hints, Host};
use crate::attachments;
use crate::board::client::{self, Detail, Message, TaskThread};
use crate::board::glue::unix_now;
use crate::board::standing::{self, Change};
use crate::board::{channels, goals, notes, workers};

/// A channel's note and thought threads, as the board lists them now.
struct Asides {
    notes: Vec<TaskThread>,
    thoughts: Vec<TaskThread>,
}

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
        let asides = self.asides(board, channel).await?;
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
        let mut files = BTreeMap::new();
        for file in asides.notes.iter().flat_map(|thread| &thread.message.attachments) {
            if let Some(media) = self.file_media(board, file).await {
                files.insert(file.id.clone(), media);
            }
        }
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

    /// The root `id`, which must be a message of `channel`.
    async fn root_in(&self, board: &client::Client, channel: &ChannelId, id: &str) -> Result<Message, String> {
        let message = board.thread(id).await.map_err(|error| format!("reading #{id} failed: {error}"))?.message;
        if message.channel != channel.0 || message.re.is_some() {
            return Err(format!("#{id} is not in {}", channel.0));
        }
        Ok(message)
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

    pub(crate) async fn untell(&self, board: &client::Client, channel: &str, goal: &str) -> Result<(), String> {
        let notes = board.labelled_threads(channel, notes::NOTE_LABEL).await.map_err(unanswered)?;
        let told = notes.iter().map(|thread| &thread.message).filter(|note| {
            note.labels.get(notes::NOTE_GOAL_LABEL).is_some_and(|handed| handed == goal) && note.labels.contains_key(notes::TOLD_LABEL)
        });
        for note in told {
            board.unlabel(&note.id, &[notes::TOLD_LABEL]).await.map_err(|error| format!("writing on #{} failed: {error}", note.id))?;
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
            return Err("a note needs words or a file".to_owned());
        }
        let mut text = text.to_owned();
        let attachments = match self.upload_attachments(board, &attached).await {
            Ok(ids) => ids,
            Err(error) if client::refused(&error, "no_files") || client::refused(&error, "too_large") => {
                eprintln!("board: it keeps no file this big, so each upload rides in the note as its path");
                text = with_hints(&text, &attached);
                Vec::new()
            }
            Err(error) => return Err(format!("uploading to the board failed: {error}")),
        };
        let id = board
            .post_labelled(&channel.0, &text, None, &attachments, &notes::new_labels(brought))
            .await
            .map_err(|error| format!("posting to {} failed: {error}", channel.0))?;
        self.warm_media(&attachments::sent(media, &attached));
        self.directory.add_aside(&channel.0, &id);
        self.directory.bump();
        Ok(id)
    }

    /// The notes among `ids`, each of which must be one of `channel`'s.
    async fn notes_in(&self, board: &client::Client, channel: &ChannelId, ids: &[String]) -> Result<Vec<Message>, String> {
        if ids.is_empty() {
            return Err("no notes were named".to_owned());
        }
        let mut found = Vec::new();
        for id in ids {
            let root = self.root_in(board, channel, id).await?;
            if !notes::is_note(&root) {
                return Err(format!("#{id} is not a note"));
            }
            found.push(root);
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

    /// The notes a new goal is gathered from, when each can be handed to it.
    pub(super) async fn gatherable(&self, channel: &ChannelId, ids: &[String]) -> Result<Vec<Message>, String> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        self.notes_in(self.served_board()?, channel, ids).await
    }

    /// Hand `ids` to the goal just posted. Its lead counts as told of those
    /// in `covered`, whose words and files the goal itself carries.
    pub(super) async fn gather(
        &self,
        board: &client::Client,
        goal: &str,
        ids: &[String],
        covered: &BTreeSet<&str>,
    ) -> Result<(), String> {
        let now = unix_now().to_string();
        for id in ids {
            let mut labels = BTreeMap::from([
                (notes::NOTE_GOAL_LABEL.to_owned(), goal.to_owned()),
                (notes::BEGAN_LABEL.to_owned(), goal.to_owned()),
            ]);
            if covered.contains(id.as_str()) {
                labels.insert(notes::TOLD_LABEL.to_owned(), now.clone());
            }
            board.label(id, &labels).await.map_err(|error| format!("{goal} is posted, but handing it note #{id} failed: {error}"))?;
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

    const GOAL: &str = r#"{"message":{"id":"21","channel":"agent-terminal","text":"Add Spanish to bookings","labels":{"goal":"21"},"task":{"state":"ready"}},"replies":[]}"#;
    const NOTE: &str = r#"{"message":{"id":"61","channel":"agent-terminal","text":"Spanish dates too","labels":{"note":"1","note.brought":"text"},"by":{"actor":"local:user:ada"}},"replies":[]}"#;
    const OK: (&str, &str, u16, &str) = ("*", "", 200, r#"{"ok":true}"#);

    fn channel() -> ChannelId {
        ChannelId("agent-terminal".into())
    }

    #[tokio::test]
    async fn the_canvas_carries_the_notes_and_thoughts_the_log_leaves_out() {
        let tasks = r#"{"tasks":[{"message":{"id":"21","channel":"agent-terminal","text":"Add Spanish to bookings","labels":{"goal":"21"},"task":{"state":"ready"}}}]}"#;
        let notes = r#"{"threads":[{"message":{"id":"61","channel":"agent-terminal","text":"Spanish dates too","labels":{"note":"1","note.brought":"text"},"by":{"actor":"local:user:ada"}}}]}"#;
        let thoughts = r#"{"threads":[{"message":{"id":"62","channel":"agent-terminal","text":"think #61","labels":{"think":"think"},"by":{"actor":"local:user:ada"}}}]}"#;
        let log = r#"{"messages":[
            {"id":"21","channel":"agent-terminal","text":"Add Spanish to bookings","labels":{"goal":"21"}},
            {"id":"61","channel":"agent-terminal","text":"Spanish dates too","labels":{"note":"1"}},
            {"id":"63","channel":"agent-terminal","text":"and months","re":"62"}]}"#;
        let (url, _) = recording_board(vec![
            ("GET", "/tasks", 200, tasks),
            ("GET", "/messages", 200, log),
            ("GET", "/threads?channel=agent-terminal&label=note&limit=100", 200, notes),
            ("GET", "/threads?channel=agent-terminal&label=think&limit=100", 200, thoughts),
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let canvas = host.canvas("agent-terminal").await.expect("a canvas");
        assert_eq!(canvas.goals.len(), 1);
        let suggested = canvas.notes[0].brought.as_ref().and_then(|brought| brought.suggested.clone());
        assert_eq!(suggested, Some(TaskId("21".into())));
        assert_eq!(canvas.thoughts[0].state, ThoughtState::Thinking);
        let entries = host.channel_log("agent-terminal").await.expect("the log").entries;
        assert!(matches!(entries.as_slice(), [ChannelEntry::Goal(goal)] if goal.id.0 == "21"), "{entries:?}");
    }

    #[tokio::test]
    async fn a_goal_gathered_from_notes_carries_their_files_and_leaves_what_did_not_fit_to_be_told() {
        const PHOTOS: &str = r#"{"message":{"id":"61","channel":"agent-terminal","text":"","labels":{"note":"1"},"attachments":[{"id":"a1"},{"id":"a2"}]},"replies":[]}"#;
        const MANY: &str = r#"{"message":{"id":"62","channel":"agent-terminal","text":"the rest","labels":{"note":"1"},"attachments":[{"id":"b1"},{"id":"b2"},{"id":"b3"},{"id":"b4"},{"id":"b5"},{"id":"b6"},{"id":"b7"},{"id":"b8"},{"id":"b9"}]},"replies":[]}"#;
        const PLAIN: &str = r#"{"message":{"id":"63","channel":"agent-terminal","text":"words","labels":{"note":"1"}},"replies":[]}"#;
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
        assert_eq!(goal, r#"POST /messages {"attachments":["a1","a2"],"channel":"agent-terminal","text":"New photos for the team page"}"#);
        for (line, note, told) in [(photos, "61", true), (many, "62", false), (plain, "63", true)] {
            let handed = format!(r#"POST /messages/{note}/labels {{"set":{{"note.began":"70","note.goal":"70""#);
            assert!(line.starts_with(&handed), "{line}");
            assert_eq!(line.contains("note.told"), told, "{line}");
        }
    }

    #[tokio::test]
    async fn the_notes_a_goal_began_from_leave_the_canvas_and_one_filed_later_stays() {
        let tasks = r#"{"tasks":[{"message":{"id":"21","channel":"agent-terminal","text":"Add Spanish to bookings","labels":{"goal":"21"},"task":{"state":"ready"}}}]}"#;
        let notes = r#"{"threads":[
            {"message":{"id":"61","channel":"agent-terminal","text":"Spanish dates too","labels":{"note":"1","note.goal":"21","note.began":"21","note.told":"9"}}},
            {"message":{"id":"63","channel":"agent-terminal","text":"and months","labels":{"note":"1","note.goal":"21"}}}]}"#;
        let (url, _) = recording_board(vec![
            ("GET", "/tasks", 200, tasks),
            ("GET", "/threads?channel=agent-terminal&label=note&limit=100", 200, notes),
            ("GET", "/threads?channel=agent-terminal&label=think&limit=100", 200, r#"{"threads":[]}"#),
        ])
        .await;
        let (host, _) = goal_host(&url, &[]).await;
        let canvas = host.canvas("agent-terminal").await.expect("a canvas");
        let drawn: Vec<&str> = canvas.notes.iter().map(|note| note.id.as_str()).collect();
        assert_eq!(drawn, ["63"]);
    }

    #[tokio::test]
    async fn a_note_is_posted_labelled_and_filed_in_an_open_goal_only() {
        let over = r#"{"message":{"id":"20","channel":"agent-terminal","text":"g","labels":{"goal":"20"},"task":{"state":"completed"}},"replies":[]}"#;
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
                r#"POST /messages {"channel":"agent-terminal","labels":{"note":"1"},"text":"dark mode"}"#,
                r#"POST /messages/61/labels {"set":{"note.goal":"21"}}"#,
            ]
        );
    }
}
