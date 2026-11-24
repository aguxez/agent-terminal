//! The Hermes harness adapter. Hermes has two front ends that draw the same
//! asks differently: the classic CLI (`hermes`, prompt_toolkit boxes over a
//! prompt state icon) and the TUI (`hermes --tui`, Ink panels in the prompt
//! zone). The adapter reads both and answers each with its own keys. Pure: the
//! host does all I/O (herdr calls) and hands this crate what it read.

use at_harness::approval::Ask;
use at_harness::{Adapter, AnswerError, Attached, Failure, Interrupt, KeyAction, PaneView};
use at_proto::{Answer, Busy, Harness, PaneId, Processes, Question, QuestionKind, Subagents, Turn};

mod answer;
mod background;
mod commands;
mod composer;
mod failure;
mod masked;
mod media;
mod models;
mod panel;
mod process;
mod queue;
pub(crate) use at_harness::screen;
mod store;
mod subagents;
mod tui;
mod turns;
mod working;

pub use commands::{catalog_argv, slash_commands, RUNTIME_MODULE};
pub use store::Store;
pub use turns::StoredMessage;

pub struct Hermes;

/// A question as one front end drew it; the front end decides the keys.
pub(crate) struct Asked {
    pub text: String,
    pub front: Front,
    /// What the panel asks, with the number each choice is drawn with.
    pub ask: Ask,
}

impl Asked {
    pub fn kind(&self) -> QuestionKind {
        self.ask.kind()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Front {
    Cli,
    /// `multi`: a clarify question that takes several choices before Enter.
    Tui { multi: bool },
}

/// A clarify's heading and footer frame it whole, so it goes first: its
/// question text can hold a `🔐` line over its `>` field, which alone reads
/// as a masked prompt.
fn asked(screen_text: &str) -> Option<Asked> {
    let lines = screen::lines(screen_text);
    tui::clarify(&lines)
        .or_else(|| masked::read(&lines))
        .or_else(|| tui::approval(&lines))
        .or_else(|| panel::read(&lines))
}

impl Adapter for Hermes {
    fn harness(&self) -> Harness {
        Harness::Hermes
    }

    fn agent(&self) -> &'static str {
        "hermes"
    }

    fn launch_args(&self) -> &'static [&'static str] {
        &["--tui"]
    }

    fn fresh_command(&self) -> &'static str {
        "/new"
    }

    fn models(&self, home: &std::path::Path) -> Result<Vec<at_harness::models::Model>, at_harness::models::ModelsError> {
        models::read(home)
    }

    fn model_args(&self, model: &at_harness::models::Model) -> Vec<String> {
        models::args(model)
    }

    fn model_needs_provider(&self) -> bool {
        true
    }

    fn question(&self, view: &PaneView, episode: u64) -> Option<Question> {
        let asked = asked(view.screen)?;
        let kind = asked.kind();
        Some(Question { pane: PaneId(view.pane_id.to_owned()), episode, text: asked.text, kind })
    }

    fn answer(&self, view: &PaneView, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
        let asked = asked(view.screen).ok_or(AnswerError::NoQuestion)?;
        answer::actions(&asked, answer)
    }

    fn prompt(&self, text: &str) -> Vec<KeyAction> {
        answer::prompt(text)
    }

    fn prompt_with_media(&self, text: &str, media: &[Attached]) -> Vec<KeyAction> {
        media::prompt(text, media)
    }

    fn unsent(&self, view: &PaneView, text: &str) -> Option<bool> {
        composer::unsent(view.screen, text)
    }

    /// Not Ctrl+C: on an idle Hermes that exits the TUI, and with a draft in
    /// its composer it only clears the draft. A double Esc interrupts a running
    /// turn and does nothing when none runs.
    fn interrupt(&self) -> Option<Interrupt> {
        Some(Interrupt {
            keys: vec![KeyAction::Keys(vec!["esc".to_owned(), "esc".to_owned()])],
            label: "Esc Esc",
        })
    }

    fn working(&self, view: &PaneView) -> Option<Busy> {
        working::read(view.screen)
    }

    /// Your messages, agent replies, tool titles, then whatever Hermes has
    /// queued for its next turns.
    fn turns(&self, view: &PaneView) -> Option<Vec<Turn>> {
        let mut turns = Store::for_pane(view)?.turns_for(view)?;
        turns.extend(queue::turns(view.screen));
        Some(turns)
    }

    fn queued(&self, view: &PaneView) -> usize {
        queue::turns(view.screen).len()
    }

    fn subagents(&self, view: &PaneView) -> Subagents {
        subagents::read(view.screen)
    }

    fn processes(&self, view: &PaneView) -> Processes {
        background::read(view)
    }

    fn failure(&self, view: &PaneView) -> Option<Failure> {
        failure::read(view.screen)
    }

    fn session_id(&self, view: &PaneView) -> Option<String> {
        Store::for_pane(view)?.session_id(view)
    }
}

/// The zen view of a stored transcript, without I/O.
pub fn turns_from_messages(messages: &[StoredMessage]) -> Vec<Turn> {
    turns::from_messages(messages)
}
