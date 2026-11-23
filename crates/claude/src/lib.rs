//! The Claude Code harness adapter. Claude Code is an Ink app: every ask
//! (tool approval, folder trust, `AskUserQuestion`) is a cursor list under a
//! rule, closed by a footer that says `Esc to cancel`; while a turn runs its
//! footer says `esc to interrupt`. The transcript is the session's JSONL log
//! under `~/.claude/projects/`.

use at_harness::{Adapter, AnswerError, Attached, Interrupt, KeyAction, PaneView};
use at_proto::{Answer, Busy, Harness, PaneId, Processes, Question, Subagents, Turn};

mod ask;
mod background;
mod commands;
mod composer;
mod subagents;
mod transcript;
mod working;

pub use commands::{slash_commands, CATALOG_ARGV, CATALOG_REQUEST, CATALOG_VERBOSE};
pub use transcript::{project_dir, turns_from_records};

pub struct Claude;

impl Adapter for Claude {
    fn harness(&self) -> Harness {
        Harness::Claude
    }

    fn agent(&self) -> &'static str {
        "claude"
    }

    /// None: the user's own settings decide the permission mode and model.
    fn launch_args(&self) -> &'static [&'static str] {
        &[]
    }

    fn fresh_command(&self) -> &'static str {
        "/clear"
    }

    fn models(&self, _home: &std::path::Path) -> Result<Vec<at_harness::models::Model>, at_harness::models::ModelsError> {
        Err(at_harness::models::ModelsError::NotListed(
            "Claude Code has no list command: `claude --help` names aliases that follow each family's newest model (`fable`, `opus`, `sonnet`) and takes a full model name",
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
    /// placeholder), then the caption; videos and files ride as path hints.
    fn prompt_with_media(&self, text: &str, media: &[Attached]) -> Vec<KeyAction> {
        at_harness::media::paste_then_caption(text, media)
    }

    fn unsent(&self, view: &PaneView, text: &str) -> Option<bool> {
        composer::unsent(view.screen, text)
    }

    /// One Esc stops a running turn. Not two: a double Esc on an idle Claude
    /// opens its rewind menu.
    fn interrupt(&self) -> Option<Interrupt> {
        Some(Interrupt { keys: vec![KeyAction::Keys(vec!["esc".to_owned()])], label: "Esc" })
    }

    fn working(&self, view: &PaneView) -> Option<Busy> {
        working::read(view.screen)
    }

    fn turns(&self, view: &PaneView) -> Option<Vec<Turn>> {
        let records = transcript::records_for(view)?;
        let mut turns = transcript::turns_from_records(&records);
        turns.extend(transcript::queued(&records));
        Some(turns)
    }

    fn queued(&self, view: &PaneView) -> usize {
        transcript::records_for(view).map_or(0, |records| transcript::queued(&records).len())
    }

    /// The dock under the footer, which outlives the turn that started them.
    fn subagents(&self, view: &PaneView) -> Subagents {
        subagents::read(view)
    }

    /// The footer's `N shells`, named from the session log.
    fn processes(&self, view: &PaneView) -> Processes {
        background::read(view)
    }

    fn session_id(&self, view: &PaneView) -> Option<String> {
        transcript::current_session(view)
    }
}
