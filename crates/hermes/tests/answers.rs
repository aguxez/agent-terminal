//! Answers as the keys a live Hermes pane takes for them.

use at_hermes::{answer_actions, prompt_actions, AnswerError, KeyAction};
use at_proto::{Answer, PaneId, Question, QuestionKind};

fn question(kind: QuestionKind) -> Question {
    Question {
        pane: PaneId("w1:p1".to_owned()),
        episode: 3,
        text: "Which?".to_owned(),
        kind,
    }
}

fn choose(labels: &[&str]) -> Question {
    question(QuestionKind::Choose {
        options: labels.iter().map(|label| (*label).to_owned()).collect(),
    })
}

fn keys(values: &[&str]) -> Vec<KeyAction> {
    vec![KeyAction::Keys(values.iter().map(|value| (*value).to_owned()).collect())]
}

#[test]
fn picking_a_choice_sends_its_digit() {
    let asked = choose(&["staging", "production", "canary", "Other (type your answer)"]);
    assert_eq!(answer_actions(&asked, &Answer::Pick(0)), Ok(keys(&["1"])));
    assert_eq!(answer_actions(&asked, &Answer::Pick(2)), Ok(keys(&["3"])));
}

#[test]
fn the_tenth_choice_sends_zero() {
    let labels: Vec<&str> = vec!["a", "b", "c", "d", "e", "f", "g", "h", "i", "j"];
    assert_eq!(answer_actions(&choose(&labels), &Answer::Pick(9)), Ok(keys(&["0"])));
}

#[test]
fn a_pick_past_the_last_choice_is_refused() {
    let asked = choose(&["staging", "Other (type your answer)"]);
    assert_eq!(answer_actions(&asked, &Answer::Pick(2)), Err(AnswerError::Mismatch));
    assert_eq!(answer_actions(&asked, &Answer::Pick(10)), Err(AnswerError::Mismatch));
}

#[test]
fn allow_and_deny_send_the_first_two_digits() {
    let asked = question(QuestionKind::Approve { command: Some("rm -rf build".to_owned()) });
    assert_eq!(answer_actions(&asked, &Answer::Allow), Ok(keys(&["1"])));
    assert_eq!(answer_actions(&asked, &Answer::Deny), Ok(keys(&["2"])));
}

#[test]
fn a_free_text_answer_sends_the_text_then_enter() {
    let asked = question(QuestionKind::Text);
    assert_eq!(
        answer_actions(&asked, &Answer::Reply("nightly".to_owned())),
        Ok(vec![
            KeyAction::Text("nightly".to_owned()),
            KeyAction::Keys(vec!["enter".to_owned()]),
        ])
    );
}

#[test]
fn other_sends_its_digit_then_the_text() {
    let asked = choose(&["staging", "production", "Other (type your answer)"]);
    assert_eq!(
        answer_actions(&asked, &Answer::Reply("grad".to_owned())),
        Ok(vec![
            KeyAction::Keys(vec!["3".to_owned()]),
            KeyAction::Text("grad".to_owned()),
            KeyAction::Keys(vec!["enter".to_owned()]),
        ])
    );
}

#[test]
fn a_reply_needs_an_other_choice_last() {
    let asked = choose(&["staging", "production", "canary"]);
    assert_eq!(
        answer_actions(&asked, &Answer::Reply("grad".to_owned())),
        Err(AnswerError::Mismatch)
    );
}

#[test]
fn answers_that_do_not_fit_the_question_are_refused() {
    let approve = question(QuestionKind::Approve { command: None });
    let choose_question = choose(&["yes", "no"]);
    let text = question(QuestionKind::Text);
    let unreadable =
        question(QuestionKind::Unreadable { tail: vec!["…".to_owned()] });

    assert_eq!(answer_actions(&approve, &Answer::Pick(0)), Err(AnswerError::Mismatch));
    assert_eq!(answer_actions(&approve, &Answer::Reply("yes".to_owned())), Err(AnswerError::Mismatch));
    assert_eq!(answer_actions(&choose_question, &Answer::Allow), Err(AnswerError::Mismatch));
    assert_eq!(answer_actions(&choose_question, &Answer::Deny), Err(AnswerError::Mismatch));
    assert_eq!(answer_actions(&text, &Answer::Pick(0)), Err(AnswerError::Mismatch));
    assert_eq!(answer_actions(&text, &Answer::Allow), Err(AnswerError::Mismatch));
    assert_eq!(answer_actions(&unreadable, &Answer::Reply("x".to_owned())), Err(AnswerError::Mismatch));
}

#[test]
fn the_composer_sends_text_then_enter() {
    assert_eq!(
        prompt_actions("run the tests"),
        vec![
            KeyAction::Text("run the tests".to_owned()),
            KeyAction::Keys(vec!["enter".to_owned()]),
        ]
    );
}
