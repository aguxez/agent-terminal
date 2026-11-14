//! An answer as the keys Hermes takes for it.
//!
//! Both front ends confirm a numbered choice the moment its digit arrives, so a
//! pick is the digit alone, never a digit plus Enter. `1`-`9` pick items 1-9
//! and `0` picks the tenth (the CLI's `_num_prefix`). They differ on the
//! clarify `Other` row, always last: the CLI takes its digit and switches to
//! free text; the TUI ignores that digit, so the cursor walks down to it (it
//! stops on the last row) and Enter opens the text field. A TUI multi-select
//! question toggles on a digit and locks on Enter.

use std::time::Duration;

use at_harness::{AnswerError, KeyAction};
use at_proto::{Answer, QuestionKind};

use crate::{Asked, Front};

pub(crate) fn actions(asked: &Asked, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
    match (&asked.kind, answer) {
        (QuestionKind::Approve { .. }, Answer::Allow) => Ok(vec![key(digit(0)?)]),
        (QuestionKind::Approve { .. }, Answer::Deny) => Ok(vec![key(digit(1)?)]),
        (QuestionKind::Choose { options }, Answer::Pick(index)) => {
            let index = usize::from(*index);
            if index >= options.len() {
                return Err(AnswerError::Mismatch);
            }
            if index + 1 == options.len() && is_other(&options[index]) {
                return open_other(asked.front, options.len());
            }
            let mut actions = vec![key(digit(index)?)];
            if asked.front == (Front::Tui { multi: true }) {
                actions.push(key("enter"));
            }
            Ok(actions)
        }
        (QuestionKind::Choose { options }, Answer::Reply(text)) => {
            if !options.last().is_some_and(|label| is_other(label)) {
                return Err(AnswerError::Mismatch);
            }
            let mut actions = open_other(asked.front, options.len())?;
            actions.extend(prompt(text));
            Ok(actions)
        }
        (QuestionKind::Text, Answer::Reply(text)) => Ok(prompt(text)),
        // a line break would submit the field early with part of the secret
        (QuestionKind::Secret { .. }, Answer::Reply(secret)) if !secret.contains(['\n', '\r']) => Ok(prompt(secret)),
        _ => Err(AnswerError::Mismatch),
    }
}

/// Composer text sent as a prompt.
///
/// The text, a pause, then Enter. Sent as one write, or back to back, the
/// Enter can land before the TUI has taken in a long text, which is then
/// left unsent in the composer; a second Enter would submit an empty prompt.
pub(crate) fn prompt(text: &str) -> Vec<KeyAction> {
    vec![KeyAction::Text(text.to_owned()), KeyAction::Wait(REDRAW), key("enter")]
}

/// The keys that turn the `Other` row, the last of `rows`, into a text field.
fn open_other(front: Front, rows: usize) -> Result<Vec<KeyAction>, AnswerError> {
    match front {
        Front::Cli => Ok(vec![key(digit(rows - 1)?)]),
        Front::Tui { .. } => Ok((1..rows).map(|_| key("down")).chain([key("enter"), KeyAction::Wait(REDRAW)]).collect()),
    }
}

/// Long enough for the TUI to take in a text or mount a field a key opened.
pub(crate) const REDRAW: Duration = Duration::from_millis(300);

fn key(name: &str) -> KeyAction {
    KeyAction::Keys(vec![name.to_owned()])
}

/// The key that picks `index`, as the panel labels it.
fn digit(index: usize) -> Result<&'static str, AnswerError> {
    const DIGITS: [&str; 10] = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"];
    DIGITS.get(index).copied().ok_or(AnswerError::Mismatch)
}

fn is_other(label: &str) -> bool {
    let text = label.trim().to_lowercase();
    text.starts_with("other (") || text.starts_with("other:") || text == "other"
}

#[cfg(test)]
mod tests {
    use super::*;

    const TUI: Front = Front::Tui { multi: false };

    fn asked(kind: QuestionKind, front: Front) -> Asked {
        Asked { text: "Which?".to_owned(), kind, front }
    }

    fn choose(labels: &[&str], front: Front) -> Asked {
        let options = labels.iter().map(|label| (*label).to_owned()).collect();
        asked(QuestionKind::Choose { options }, front)
    }

    fn keys(names: &[&str]) -> Vec<KeyAction> {
        names.iter().map(|name| key(name)).collect()
    }

    fn reply(text: &str) -> Answer {
        Answer::Reply(text.to_owned())
    }

    #[test]
    fn picking_a_choice_sends_its_digit_in_both_front_ends() {
        for front in [Front::Cli, TUI] {
            let question = choose(&["staging", "production", "canary", "Other (type your answer)"], front);
            assert_eq!(actions(&question, &Answer::Pick(0)), Ok(keys(&["1"])));
            assert_eq!(actions(&question, &Answer::Pick(2)), Ok(keys(&["3"])));
        }
    }

    #[test]
    fn the_tenth_choice_sends_zero() {
        let labels = ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j"];
        assert_eq!(actions(&choose(&labels, Front::Cli), &Answer::Pick(9)), Ok(keys(&["0"])));
    }

    #[test]
    fn a_pick_past_the_last_choice_is_refused() {
        let question = choose(&["staging", "Other (type your answer)"], Front::Cli);
        assert_eq!(actions(&question, &Answer::Pick(2)), Err(AnswerError::Mismatch));
        assert_eq!(actions(&question, &Answer::Pick(10)), Err(AnswerError::Mismatch));
    }

    #[test]
    fn allow_and_deny_send_the_first_two_digits() {
        for front in [Front::Cli, TUI] {
            let question = asked(QuestionKind::Approve { command: Some("rm -rf build".to_owned()) }, front);
            assert_eq!(actions(&question, &Answer::Allow), Ok(keys(&["1"])));
            assert_eq!(actions(&question, &Answer::Deny), Ok(keys(&["2"])));
        }
    }

    #[test]
    fn a_free_text_answer_and_the_composer_send_the_text_then_enter() {
        let expected = vec![KeyAction::Text("nightly".to_owned()), KeyAction::Wait(REDRAW), key("enter")];
        assert_eq!(actions(&asked(QuestionKind::Text, TUI), &reply("nightly")), Ok(expected.clone()));
        assert_eq!(prompt("nightly"), expected);
    }

    #[test]
    fn the_cli_types_into_other_after_its_digit() {
        let question = choose(&["staging", "production", "Other (type your answer)"], Front::Cli);
        let mut expected = keys(&["3"]);
        expected.extend(prompt("grad"));
        assert_eq!(actions(&question, &reply("grad")), Ok(expected));
    }

    #[test]
    fn the_tui_walks_down_to_other_and_opens_it() {
        let question = choose(&["red", "blue", "Other (type your answer)"], TUI);
        let mut open = keys(&["down", "down", "enter"]);
        open.push(KeyAction::Wait(REDRAW));
        let mut typed = open.clone();
        typed.extend(prompt("green"));
        assert_eq!(actions(&question, &reply("green")), Ok(typed));
        assert_eq!(actions(&question, &Answer::Pick(2)), Ok(open));
    }

    #[test]
    fn a_tui_multi_select_locks_its_pick_with_enter() {
        let question = choose(&["lint", "test", "Other (type your answer)"], Front::Tui { multi: true });
        assert_eq!(actions(&question, &Answer::Pick(1)), Ok(keys(&["2", "enter"])));
    }

    #[test]
    fn a_reply_needs_an_other_choice_last() {
        let question = choose(&["staging", "production", "canary"], TUI);
        assert_eq!(actions(&question, &reply("grad")), Err(AnswerError::Mismatch));
    }

    #[test]
    fn answers_that_do_not_fit_the_question_are_refused() {
        let approve = asked(QuestionKind::Approve { command: None }, Front::Cli);
        let choose_question = choose(&["yes", "no"], Front::Cli);
        let text = asked(QuestionKind::Text, Front::Cli);
        let unreadable = asked(QuestionKind::Unreadable { tail: vec!["last line".to_owned()] }, TUI);
        let secret = asked(QuestionKind::Secret { need: "your sudo password".to_owned(), lines: Vec::new() }, TUI);

        assert_eq!(actions(&approve, &Answer::Pick(0)), Err(AnswerError::Mismatch));
        assert_eq!(actions(&approve, &reply("yes")), Err(AnswerError::Mismatch));
        assert_eq!(actions(&choose_question, &Answer::Allow), Err(AnswerError::Mismatch));
        assert_eq!(actions(&choose_question, &Answer::Deny), Err(AnswerError::Mismatch));
        assert_eq!(actions(&text, &Answer::Pick(0)), Err(AnswerError::Mismatch));
        assert_eq!(actions(&text, &Answer::Allow), Err(AnswerError::Mismatch));
        assert_eq!(actions(&unreadable, &reply("hunter2")), Err(AnswerError::Mismatch));
        assert_eq!(actions(&secret, &Answer::Allow), Err(AnswerError::Mismatch));
        assert_eq!(actions(&secret, &reply("hun\nter2")), Err(AnswerError::Mismatch));
    }
}
