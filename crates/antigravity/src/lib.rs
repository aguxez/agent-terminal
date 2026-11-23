//! Antigravity CLI (`agy`): cursor-list questions and its conversation's JSONL log.

use std::time::Duration;

use at_harness::{Adapter, AnswerError, Attached, Interrupt, KeyAction, PaneView};
use at_proto::{Answer, Busy, Harness, PaneId, Processes, Question, Subagents, Turn};

mod ask;
mod composer;
mod transcript;
mod working;
mod subagents;
mod commands;
mod background;

pub use commands::slash_commands;

pub struct Antigravity;

impl Adapter for Antigravity {
    fn harness(&self) -> Harness { Harness::Antigravity }
    fn agent(&self) -> &'static str { "agy" }
    fn launch_args(&self) -> &'static [&'static str] { &[] }
    fn fresh_command(&self) -> &'static str { "/clear" }

    fn models(&self, _home: &std::path::Path) -> Result<Vec<at_harness::models::Model>, at_harness::models::ModelsError> {
        Err(at_harness::models::ModelsError::NotListed(
            "`agy models` prints `id<TAB>name` lines; reading it waits on Hermes going first (#211)",
        ))
    }

    fn model_args(&self, model: &at_harness::models::Model) -> Vec<String> {
        vec!["--model".to_owned(), model.id.clone()]
    }

    fn question(&self, view: &PaneView, episode: u64) -> Option<Question> {
        let asked = ask::read(view.screen)?;
        Some(Question { pane: PaneId(view.pane_id.to_owned()), episode, text: asked.text, kind: asked.ask.kind() })
    }

    fn answer(&self, view: &PaneView, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
        ask::read(view.screen).ok_or(AnswerError::NoQuestion)?.answer(answer)
    }

    fn prompt(&self, text: &str) -> Vec<KeyAction> {
        vec![KeyAction::Paste(text.to_owned()), KeyAction::Wait(Duration::from_millis(300)), KeyAction::Keys(vec!["enter".into()])]
    }

    fn prompt_with_media(&self, text: &str, media: &[Attached]) -> Vec<KeyAction> {
        at_harness::media::paste_then_caption(text, media)
    }

    fn unsent(&self, view: &PaneView, text: &str) -> Option<bool> { composer::unsent(view.screen, text) }

    fn interrupt(&self) -> Option<Interrupt> {
        Some(Interrupt { keys: vec![KeyAction::Keys(vec!["esc".into()])], label: "Esc" })
    }

    fn working(&self, view: &PaneView) -> Option<Busy> { working::read(view.screen) }
    fn turns(&self, view: &PaneView) -> Option<Vec<Turn>> { transcript::turns(view) }
    fn queued(&self, view: &PaneView) -> usize { composer::queued(view.screen).len() }
    fn subagents(&self, view: &PaneView) -> Subagents { subagents::read(view.screen) }
    fn processes(&self, view: &PaneView) -> Processes { background::read(view.screen) }
    fn session_id(&self, view: &PaneView) -> Option<String> { transcript::session_id(view) }
}
