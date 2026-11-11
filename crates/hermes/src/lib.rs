//! The Hermes harness adapter: reads a Hermes pane into a question and zen
//! turns, and turns an answer back into herdr input. Pure: the host does all
//! I/O (herdr calls) and hands this crate what it read.

use at_proto::{Answer, Question, Turn};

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
    let _ = (view, episode);
    None
}

pub fn answer_actions(question: &Question, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
    let _ = question;
    match answer {
        Answer::Reply(text) => Ok(prompt_actions(text)),
        _ => Err(AnswerError::Mismatch),
    }
}

/// Composer text sent as a prompt.
pub fn prompt_actions(text: &str) -> Vec<KeyAction> {
    vec![KeyAction::Text(text.to_owned()), KeyAction::Keys(vec!["Enter".to_owned()])]
}

/// The zen view of the pane: your messages, agent replies, tool titles.
pub fn turns(view: &PaneView) -> Vec<Turn> {
    let _ = view;
    Vec::new()
}
