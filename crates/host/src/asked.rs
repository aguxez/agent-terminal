//! The question each pane last showed the phones.
//!
//! herdr keeps one blocked episode while a harness walks a batch of questions
//! (Hermes clarify, Claude's question tabs), so a pane's question is followed
//! by what its screen reads, not by its episode alone.

use std::collections::HashMap;
use std::time::{Duration, Instant};

use at_proto::{PaneId, Question, QuestionKind};

/// An answered question still on screen after this was not taken (the harness
/// dropped the keys): show it again.
pub const ASK_AGAIN: Duration = Duration::from_secs(3);

#[derive(Debug)]
struct Shown {
    question: Question,
    answered: Option<Instant>,
}

#[derive(Debug, Default)]
pub struct Asked {
    shown: HashMap<PaneId, Shown>,
}

impl Asked {
    /// Whether a question read off a pane is one the phones have not been shown.
    /// A question just answered is not new until `ASK_AGAIN` passes: the screen
    /// takes a moment to move on, and showing it again invites a second answer.
    pub fn is_new(&self, read: &Question, now: Instant) -> bool {
        let Some(shown) = self.shown.get(&read.pane) else { return true };
        if !same(&shown.question, read) {
            return true;
        }
        shown.answered.is_some_and(|at| now.saturating_duration_since(at) >= ASK_AGAIN)
    }

    pub fn show(&mut self, question: Question) {
        self.shown.insert(question.pane.clone(), Shown { question, answered: None });
    }

    pub fn answered(&mut self, pane: &PaneId, now: Instant) {
        if let Some(shown) = self.shown.get_mut(pane) {
            shown.answered = Some(now);
        }
    }

    /// The question the phones were last shown for a pane.
    pub fn current(&self, pane: &PaneId) -> Option<&Question> {
        self.shown.get(pane).map(|shown| &shown.question)
    }

    pub fn episodes(&self) -> impl Iterator<Item = (&PaneId, u64)> {
        self.shown.iter().map(|(pane, shown)| (pane, shown.question.episode))
    }

    pub fn remove(&mut self, pane: &PaneId) {
        self.shown.remove(pane);
    }
}

/// An unreadable prompt carries the pane's last lines, which a spinner or a
/// clock keeps changing: within one episode it is the same prompt.
fn same(shown: &Question, read: &Question) -> bool {
    match (&shown.kind, &read.kind) {
        (QuestionKind::Unreadable { .. }, QuestionKind::Unreadable { .. }) => shown.episode == read.episode,
        _ => shown == read,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn choose(text: &str, episode: u64) -> Question {
        Question {
            pane: PaneId("w1:p1".into()),
            episode,
            text: text.into(),
            kind: QuestionKind::Choose { options: vec!["red".into(), "blue".into()] },
        }
    }

    #[test]
    fn the_next_question_of_a_batch_is_new_in_the_same_episode() {
        let now = Instant::now();
        let mut asked = Asked::default();
        asked.show(choose("Which colour?", 3));
        asked.answered(&PaneId("w1:p1".into()), now);
        assert!(asked.is_new(&choose("Which size?", 3), now));
    }

    #[test]
    fn an_answered_question_still_on_screen_waits_before_it_shows_again() {
        let now = Instant::now();
        let mut asked = Asked::default();
        asked.show(choose("Which colour?", 3));
        assert!(!asked.is_new(&choose("Which colour?", 3), now), "already shown");
        asked.answered(&PaneId("w1:p1".into()), now);
        assert!(!asked.is_new(&choose("Which colour?", 3), now + Duration::from_millis(500)));
        assert!(asked.is_new(&choose("Which colour?", 3), now + ASK_AGAIN), "the answer was not taken");
    }

    #[test]
    fn a_question_that_changes_shape_is_new() {
        let mut asked = Asked::default();
        asked.show(choose("Which colour?", 3));
        let other = Question { kind: QuestionKind::Text, ..choose("Which colour?", 3) };
        assert!(asked.is_new(&other, Instant::now()), "Other opened a reply field");
        assert!(asked.is_new(&choose("Which colour?", 4), Instant::now()), "a new episode");
    }

    #[test]
    fn an_unreadable_prompt_whose_tail_ticks_is_not_new() {
        let unreadable = |tail: &str, episode| Question {
            kind: QuestionKind::Unreadable { tail: vec![tail.into()] },
            ..choose("", episode)
        };
        let mut asked = Asked::default();
        asked.show(unreadable("computing… 2s", 3));
        assert!(!asked.is_new(&unreadable("computing… 3s", 3), Instant::now()));
        assert!(asked.is_new(&unreadable("computing… 3s", 4), Instant::now()));
    }
}
