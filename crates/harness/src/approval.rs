//! The one shape every harness's approval takes (decision AM).
//!
//! Harnesses draw approvals as a list: one way to allow once, perhaps more
//! ways to allow (for this session, always, for commands like this one), and
//! one way to deny. Each adapter only says what each of its rows means
//! ([`Row`]); [`Approval`] marks which of the list's choices allows once,
//! denies, and allows another way, [`Ask`] shows that as
//! `QuestionKind::Approve`, and `Approval::pick` maps an answer back to the
//! choice to press, so the phone's Allow / Deny, the extra ways it folds
//! behind "More ways to allow", and the notification's buttons mean the same
//! thing for every harness. A list with any other row (`Show full command`, a
//! free-text row) is not an approval and stays a choice, so nothing on the
//! screen is hidden from the phone.

use at_proto::{Answer, QuestionKind};

use crate::choices::Choices;
use crate::list::{CursorList, REDRAW};
use crate::{text, AnswerError, KeyAction};

/// What one row of a harness's approval list does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Row {
    /// Allow this one time: the phone's Allow.
    Once,
    /// Another way to allow (this session, always, commands like this one).
    More,
    /// Deny: the phone's Deny.
    Deny,
}

/// Which row of a list's choices does what, by its place in those choices.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Approval {
    once: usize,
    more: Vec<usize>,
    deny: usize,
}

impl Approval {
    /// An approval when every row is one of [`Row`], with exactly one way to
    /// allow once and one to deny; `None` keeps the list a choice.
    pub fn read(labels: &[String], row: impl Fn(&str) -> Option<Row>) -> Option<Self> {
        let (mut once, mut deny, mut more) = (None, None, Vec::new());
        for (at, label) in labels.iter().enumerate() {
            match row(label)? {
                Row::Once if once.is_none() => once = Some(at),
                Row::Deny if deny.is_none() => deny = Some(at),
                Row::More => more.push(at),
                Row::Once | Row::Deny => return None,
            }
        }
        Some(Self { once: once?, more, deny: deny? })
    }

    /// The other ways to allow, as `choices` names them.
    pub fn more(&self, choices: &Choices) -> Vec<String> {
        self.more.iter().filter_map(|at| choices.choice(*at)).map(|(_, label)| label.trim().to_owned()).collect()
    }

    /// The key that answers `answer` among the choices it was read over.
    pub fn pick(&self, answer: &Answer, choices: &Choices) -> Result<usize, AnswerError> {
        let at = match answer {
            Answer::Allow => Some(self.once),
            Answer::Deny => Some(self.deny),
            Answer::Pick(index) => self.more.get(usize::from(*index)).copied(),
            Answer::Reply(_) => None,
        }
        .ok_or(AnswerError::Mismatch)?;
        choices.choice(at).map(|(pick, _)| pick).ok_or(AnswerError::Mismatch)
    }
}

/// What a list asks, in one field: the choices it offers, an approval over
/// them, or a kind no list answers. The choices travel with the ask, so the
/// label the phone shows and the key its answer presses cannot drift apart.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Ask {
    /// The phone picks one of the choices.
    Choose(Choices),
    /// Allow / Deny over the choices the approval was read over, and the
    /// command it is for.
    Approve {
        approval: Approval,
        choices: Choices,
        command: Option<String>,
    },
    /// Text, a secret, an unreadable ask: nothing on the list to pick.
    Kind(QuestionKind),
}

impl Ask {
    /// The question the phone shows.
    pub fn kind(&self) -> QuestionKind {
        match self {
            Self::Choose(choices) => choices.kind(),
            Self::Approve { approval, choices, command } => {
                QuestionKind::Approve { command: command.clone(), more: approval.more(choices) }
            }
            Self::Kind(kind) => kind.clone(),
        }
    }
}

/// A cursor-list ask read off a screen: its heading text, the list, and what
/// the screen asks.
pub struct Asked {
    pub text: String,
    pub list: CursorList,
    pub ask: Ask,
}

impl Asked {
    pub fn kind(&self) -> QuestionKind {
        self.ask.kind()
    }

    /// A footer with no list above it the reader knows: the user answers in raw.
    pub fn unreadable(lines: &[String], footer: usize) -> Self {
        let tail = text::tail(lines, footer, 8);
        let list = CursorList { rows: Vec::new(), cursor: 0, first_line: footer };
        Self { text: String::new(), list, ask: Ask::Kind(QuestionKind::Unreadable { tail }) }
    }

    /// The keys for an approval's answer, or a pick of one of the choices.
    pub fn answer(&self, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
        match (&self.ask, answer) {
            (Ask::Approve { approval, choices, .. }, _) => Ok(self.list.choose(approval.pick(answer, choices)?)),
            (Ask::Choose(choices), Answer::Pick(index)) => {
                let (row, _) = choices.choice(usize::from(*index)).ok_or(AnswerError::Mismatch)?;
                Ok(self.list.choose(row))
            }
            _ => Err(AnswerError::Mismatch),
        }
    }
}

/// The text, a pause, then Enter; text with line breaks goes as one bracketed
/// paste, because a typed newline would submit its first line alone.
pub fn prompt(text: &str) -> Vec<KeyAction> {
    let body = if text.contains('\n') { KeyAction::Paste(text.to_owned()) } else { KeyAction::Text(text.to_owned()) };
    vec![body, KeyAction::Wait(REDRAW), KeyAction::Keys(vec!["enter".to_owned()])]
}

/// The first row of the screen's last paragraph, the footer that closes an
/// ask: at most four rows, which a narrow pane wraps it over.
pub fn footer(lines: &[String]) -> Option<usize> {
    let last = lines.iter().rposition(|line| !line.trim().is_empty())?;
    let first = lines[..=last].iter().rposition(|line| line.trim().is_empty()).map_or(0, |blank| blank + 1);
    (last - first < 4).then_some(first)
}

/// The rows `first..` up to the next blank one, trimmed and joined by spaces.
pub fn paragraph(lines: &[String], first: usize) -> String {
    lines[first..].iter().take_while(|line| !line.trim().is_empty()).map(|line| line.trim()).collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn choices(rows: &[&str]) -> Choices {
        Choices::rows(&rows.iter().map(|row| (*row).to_owned()).collect::<Vec<_>>())
    }

    fn claude_like(label: &str) -> Option<Row> {
        match label {
            "Yes" => Some(Row::Once),
            "No" => Some(Row::Deny),
            other if other.starts_with("Yes, ") => Some(Row::More),
            _ => None,
        }
    }

    fn approval(rows: &[&str]) -> Approval {
        Approval::read(choices(rows).labels(), claude_like).expect("an approval")
    }

    #[test]
    fn ways_to_allow_between_once_and_deny_become_more() {
        let rows = ["Yes", "Yes, and don't ask again for: curl", "Yes, and switch to auto mode", "No"];
        let approval = approval(&rows);
        let choices = choices(&rows);
        assert_eq!(
            Ask::Approve { approval: approval.clone(), choices: choices.clone(), command: Some("curl -sI x".into()) }.kind(),
            QuestionKind::Approve {
                command: Some("curl -sI x".into()),
                more: vec!["Yes, and don't ask again for: curl".into(), "Yes, and switch to auto mode".into()],
            }
        );
        assert_eq!(approval.pick(&Answer::Allow, &choices), Ok(0));
        assert_eq!(approval.pick(&Answer::Pick(1), &choices), Ok(2));
        assert_eq!(approval.pick(&Answer::Deny, &choices), Ok(3));
        assert_eq!(approval.pick(&Answer::Pick(2), &choices), Err(AnswerError::Mismatch));
        assert_eq!(approval.pick(&Answer::Reply("x".into()), &choices), Err(AnswerError::Mismatch));
    }

    #[test]
    fn rows_answer_by_position_whatever_their_order() {
        let approval = approval(&["No", "Yes"]);
        let choices = choices(&["No", "Yes"]);
        assert_eq!((approval.pick(&Answer::Allow, &choices), approval.pick(&Answer::Deny, &choices)), (Ok(1), Ok(0)));
    }

    /// The list a panel painted may pick by number rather than by row.
    #[test]
    fn picks_are_the_choices_own_keys() {
        let rows = ["Allow once", "Deny"];
        let approval = Approval::read(&rows.map(str::to_owned), |label| match label {
            "Allow once" => Some(Row::Once),
            _ => Some(Row::Deny),
        })
        .expect("an approval");
        let numbered = Choices::new([(1, "Allow once".to_owned()), (3, "Deny".to_owned())]);
        assert_eq!(approval.pick(&Answer::Deny, &numbered), Ok(3));
    }

    #[test]
    fn a_row_that_is_none_of_the_three_keeps_it_a_choice() {
        assert_eq!(Approval::read(choices(&["Yes", "No", "Show full command"]).labels(), claude_like), None);
    }

    #[test]
    fn it_needs_exactly_one_way_to_allow_once_and_one_to_deny() {
        for rows in [
            &["Yes, and always", "No"][..],
            &["Yes", "Yes, and always"],
            &["Yes", "Yes", "No"],
            &["Yes", "No", "No"],
            &[],
        ] {
            assert_eq!(Approval::read(choices(rows).labels(), claude_like), None, "{rows:?}");
        }
    }
}
