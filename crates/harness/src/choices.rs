//! A list's choices as the phone offers them: each label with the key that
//! picks it — the row Claude Code and Codex walk to, the number a Hermes panel
//! takes — so an answer never finds its line by its words. Two choices that
//! read the same (a label painted twice, two `Red`s) still answer apart.

use at_proto::QuestionKind;

/// The choices a list offers, in the order the screen draws them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Choices {
    labels: Vec<String>,
    /// The key that picks each label, next to it: a row index, or a number.
    picks: Vec<usize>,
}

impl Choices {
    /// Choices from each `(pick, label)` pair, in the order the screen draws them.
    pub fn new(choices: impl IntoIterator<Item = (usize, String)>) -> Self {
        let (picks, labels) = choices.into_iter().unzip();
        Self { labels, picks }
    }

    /// Every row of `labels`, each picked by its index.
    pub fn rows(labels: &[String]) -> Self {
        Self { picks: (0..labels.len()).collect(), labels: labels.to_vec() }
    }

    /// Every row of `labels` but those reading `skip`, each still picked by
    /// its own index.
    pub fn skipping(labels: &[String], skip: &str) -> Self {
        let kept = labels.iter().enumerate().filter(|(_, label)| label.as_str() != skip).map(|(at, label)| (at, label.clone()));
        Self::new(kept)
    }

    pub fn len(&self) -> usize {
        self.labels.len()
    }

    pub fn is_empty(&self) -> bool {
        self.labels.is_empty()
    }

    /// The labels as the phone shows them.
    pub fn labels(&self) -> &[String] {
        &self.labels
    }

    /// The label at `at` of the offered list, with the key that picks it.
    pub fn choice(&self, at: usize) -> Option<(usize, &str)> {
        Some((*self.picks.get(at)?, self.labels.get(at)?.as_str()))
    }

    /// The last label, with the key that picks it.
    pub fn last(&self) -> Option<(usize, &str)> {
        self.choice(self.labels.len().checked_sub(1)?)
    }

    /// The key that picks the first choice reading `label`.
    pub fn pick_of(&self, label: &str) -> Option<usize> {
        let at = self.labels.iter().position(|choice| choice == label)?;
        self.picks.get(at).copied()
    }

    pub fn kind(&self) -> QuestionKind {
        QuestionKind::Choose { options: self.labels.clone() }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn labels(rows: &[&str]) -> Vec<String> {
        rows.iter().map(|row| (*row).to_owned()).collect()
    }

    #[test]
    fn every_row_is_picked_by_its_index() {
        let choices = Choices::rows(&labels(&["Red", "Green"]));
        assert_eq!(choices.kind(), QuestionKind::Choose { options: labels(&["Red", "Green"]) });
        assert_eq!((choices.choice(1), choices.pick_of("Green")), (Some((1, "Green")), Some(1)));
    }

    /// The key is what the screen painted, so a list that skips a number or a
    /// row still answers each choice where it sits.
    #[test]
    fn keys_are_the_screens_and_need_not_count_from_zero() {
        let choices = Choices::new([(4, "Team".to_owned()), (9, "Team".to_owned())]);
        assert_eq!(choices.choice(0), Some((4, "Team")));
        assert_eq!(choices.choice(1), Some((9, "Team")));
        assert_eq!(choices.pick_of("Team"), Some(4));
        assert_eq!(choices.last(), Some((9, "Team")));
        assert_eq!(choices.choice(2), None);
    }

    #[test]
    fn a_skipped_row_keeps_the_pick_of_the_rows_around_it() {
        let choices = Choices::skipping(&labels(&["Red", "Chat about this", "Blue"]), "Chat about this");
        assert_eq!(choices.labels(), labels(&["Red", "Blue"]));
        assert_eq!(choices.choice(1), Some((2, "Blue")));
    }
}
