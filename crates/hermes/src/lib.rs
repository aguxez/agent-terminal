//! The Hermes harness adapter: reads a Hermes pane into a question and zen
//! turns, and turns an answer back into herdr input. Pure: the host does all
//! I/O (herdr calls) and hands this crate what it read.

use at_proto::{Answer, Busy, PaneId, Question, Turn};

mod answer;
mod commands;
mod panel;
mod queue;
mod screen;
mod store;
mod turns;
mod working;

pub use commands::{catalog_argv, slash_commands, RUNTIME_MODULE};
pub use store::Store;
pub use turns::StoredMessage;

/// What the host read about one Hermes pane.
pub struct PaneView<'a> {
    pub pane_id: &'a str,
    pub cwd: &'a str,
    /// herdr's agent name, e.g. `hermes-93150` (the trailing number is the Hermes pid).
    pub agent_name: Option<&'a str>,
    pub title: &'a str,
    /// `pane.read` of the visible screen, plain text.
    pub screen: &'a str,
}

/// One step of input for herdr: literal text (`pane.send_text`) or named keys (`pane.send_keys`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KeyAction {
    Text(String),
    Keys(Vec<String>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AnswerError {
    /// The answer does not fit the question's kind (e.g. Pick on an Approve).
    Mismatch,
}

/// The question a blocked Hermes pane is asking, if this adapter can read it.
pub fn read_question(view: &PaneView, episode: u64) -> Option<Question> {
    let lines = screen::lines(view.screen);
    let found = panel::find(&lines)?;
    let asked = panel::question(&found)?;
    Some(Question {
        pane: PaneId(view.pane_id.to_owned()),
        episode,
        text: asked.text,
        kind: asked.kind,
    })
}

pub fn answer_actions(question: &Question, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
    answer::actions(&question.kind, answer)
}

/// Composer text sent as a prompt.
pub fn prompt_actions(text: &str) -> Vec<KeyAction> {
    answer::prompt(text)
}

/// The interrupt for a running turn. Not Ctrl+C: on an idle Hermes that exits
/// the TUI, and with a draft in its composer it only clears the draft. A double
/// Esc interrupts a running turn and does nothing when none runs.
pub fn stop_actions() -> Vec<KeyAction> {
    vec![KeyAction::Keys(vec!["esc".to_owned(), "esc".to_owned()])]
}

/// Hermes's status rule while a turn runs; None when the rule shows no running turn.
pub fn working(view: &PaneView) -> Option<Busy> {
    working::read(view.screen)
}

/// How many entries at the end of [`turns`] are the queue dock, not the store.
pub fn queued_count(view: &PaneView) -> usize {
    queue::turns(view.screen).len()
}

/// The zen view of the pane: your messages, agent replies, tool titles, then
/// whatever Hermes has queued for its next turns. None when the store could
/// not be read, so a passing lock is not mistaken for an emptied chat.
pub fn turns(view: &PaneView) -> Option<Vec<Turn>> {
    let mut turns = Store::open_default()?.turns_for(view)?;
    turns.extend(queue::turns(view.screen));
    Some(turns)
}

/// The zen view of a stored transcript, without I/O.
pub fn turns_from_messages(messages: &[StoredMessage]) -> Vec<Turn> {
    turns::from_messages(messages)
}
