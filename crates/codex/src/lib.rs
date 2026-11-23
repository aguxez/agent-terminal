//! The Codex harness adapter. Codex's TUI (ratatui) draws every ask as a
//! cursor list (`›`) closed by a footer naming Esc (`Press enter to confirm or
//! esc to cancel`, `enter continue · esc quit`); while a turn runs it shows
//! `• Working (8s • esc to interrupt)` above the composer, except while a reply
//! streams in. The transcript is the thread's rollout JSONL, found through
//! Codex's thread index `~/.codex/state_5.sqlite`.

use at_harness::{Adapter, AnswerError, Attached, Interrupt, KeyAction, PaneView};
use at_proto::{Answer, Busy, Harness, PaneId, Processes, Question, Subagents, Turn};

mod ask;
mod background;
mod commands;
mod composer;
mod rollout;
mod subagents;
mod working;

pub use commands::slash_commands;
pub use rollout::turns_from_records;

pub struct Codex;

impl Adapter for Codex {
    fn harness(&self) -> Harness {
        Harness::Codex
    }

    fn agent(&self) -> &'static str {
        "codex"
    }

    fn launch_args(&self) -> &'static [&'static str] {
        &["--approve-for-me"]
    }

    /// `/clear`, not `/new`: in a git checkout `/new` first asks where the
    /// conversation should run, and a line typed then lands in that picker.
    fn fresh_command(&self) -> &'static str {
        "/clear"
    }

    fn models(&self, _home: &std::path::Path) -> Result<Vec<at_harness::models::Model>, at_harness::models::ModelsError> {
        Err(at_harness::models::ModelsError::NotListed(
            "`codex debug models` prints the catalog as JSON, but it is a debug command whose shape may change between versions",
        ))
    }

    fn model_args(&self, model: &at_harness::models::Model) -> Vec<String> {
        vec!["--model".to_owned(), model.id.clone()]
    }

    fn question(&self, view: &PaneView, episode: u64) -> Option<Question> {
        let asked = ask::read(view.screen)?;
        let kind = asked.kind();
        Some(Question { pane: PaneId(view.pane_id.to_owned()), episode, text: asked.text, kind })
    }

    fn answer(&self, view: &PaneView, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
        let asked = ask::read(view.screen).ok_or(AnswerError::NoQuestion)?;
        ask::actions(&asked, answer)
    }

    fn prompt(&self, text: &str) -> Vec<KeyAction> {
        ask::prompt(text)
    }

    /// Each photo's path pasted on its own (it becomes an `[Image #N]`
    /// placeholder and is logged with its path), then the caption; videos and
    /// files ride as path hints.
    fn prompt_with_media(&self, text: &str, media: &[Attached]) -> Vec<KeyAction> {
        at_harness::media::paste_then_caption(text, media)
    }

    fn unsent(&self, view: &PaneView, text: &str) -> Option<bool> {
        composer::unsent(view.screen, text)
    }

    fn interrupt(&self) -> Option<Interrupt> {
        Some(Interrupt { keys: vec![KeyAction::Keys(vec!["esc".to_owned()])], label: "Esc" })
    }

    fn working(&self, view: &PaneView) -> Option<Busy> {
        working::read(view.screen)
    }

    fn turns(&self, view: &PaneView) -> Option<Vec<Turn>> {
        Some(rollout::turns_from_records(&rollout::records_for(view)?))
    }

    /// Enter during a turn steers it (the text joins the running turn), so
    /// prompts sent from the phone never wait in a queue.
    fn queued(&self, _view: &PaneView) -> usize {
        0
    }

    /// Children the parent's rollout started and has not heard finish; Codex
    /// draws no list of them.
    fn subagents(&self, view: &PaneView) -> Subagents {
        let (Some(records), Some(db)) = (rollout::records_for(view), rollout::threads_db()) else {
            return Subagents::default();
        };
        subagents::subagents(&records, subagents::now(), |thread| {
            rollout::rollout_of(&db, thread).and_then(|path| subagents::last_tool(&path))
        })
    }

    /// The `N background terminals running` note, named from the rollout.
    fn processes(&self, view: &PaneView) -> Processes {
        background::read(view)
    }
}
