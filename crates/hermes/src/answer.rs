//! An answer as the keys Hermes takes for it.
//!
//! Hermes confirms a numbered choice the moment its digit arrives — approval
//! (`_tui_make_approval_number_handler`) and clarify
//! (`_tui_make_clarify_number_handler`) both act on the key press — so a pick is
//! the digit alone, never a digit plus Enter. `1`-`9` pick items 1-9 and `0`
//! picks the tenth (`_num_prefix`).

use at_proto::{Answer, QuestionKind};

use crate::{AnswerError, KeyAction};

pub(crate) fn actions(kind: &QuestionKind, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
    match (kind, answer) {
        (QuestionKind::Approve { .. }, Answer::Allow) => Ok(keys(digit(0).ok_or(AnswerError::Mismatch)?)),
        (QuestionKind::Approve { .. }, Answer::Deny) => Ok(keys(digit(1).ok_or(AnswerError::Mismatch)?)),
        (QuestionKind::Choose { options }, Answer::Pick(index)) => {
            let index = usize::from(*index);
            if index >= options.len() {
                return Err(AnswerError::Mismatch);
            }
            Ok(keys(digit(index).ok_or(AnswerError::Mismatch)?))
        }
        // The last clarify option is always the `Other` row, which switches the
        // composer to free text instead of submitting: the digit, the text, Enter.
        (QuestionKind::Choose { options }, Answer::Reply(text)) => {
            if !options.last().is_some_and(|label| is_other(label)) {
                return Err(AnswerError::Mismatch);
            }
            let key = digit(options.len() - 1).ok_or(AnswerError::Mismatch)?;
            let mut actions = keys(key);
            actions.extend(prompt(text));
            Ok(actions)
        }
        (QuestionKind::Text, Answer::Reply(text)) => Ok(prompt(text)),
        _ => Err(AnswerError::Mismatch),
    }
}

/// Composer text sent as a prompt.
///
/// Two actions on purpose: the host sends the text, then the key. Sending them
/// as one write raced on a live pane (the text arrived after the Enter and was
/// left unsent), and a second Enter would submit an empty prompt.
pub(crate) fn prompt(text: &str) -> Vec<KeyAction> {
    vec![KeyAction::Text(text.to_owned()), KeyAction::Keys(vec!["enter".to_owned()])]
}

fn keys(key: &str) -> Vec<KeyAction> {
    vec![KeyAction::Keys(vec![key.to_owned()])]
}

/// The key that picks `index`, as the panel labels it.
fn digit(index: usize) -> Option<&'static str> {
    match index {
        0 => Some("1"),
        1 => Some("2"),
        2 => Some("3"),
        3 => Some("4"),
        4 => Some("5"),
        5 => Some("6"),
        6 => Some("7"),
        7 => Some("8"),
        8 => Some("9"),
        9 => Some("0"),
        _ => None,
    }
}

fn is_other(label: &str) -> bool {
    let text = label.trim().to_lowercase();
    text.starts_with("other (") || text.starts_with("other:") || text == "other"
}
