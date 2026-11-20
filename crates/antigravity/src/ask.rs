use at_harness::approval::{Approval, Ask, Row};
use at_harness::choices::Choices;
use at_harness::list::{self, CursorList, REDRAW};
use at_harness::{screen, text, AnswerError, KeyAction};
use at_proto::{Answer, QuestionKind};

pub(crate) struct Asked {
    pub text: String,
    pub ask: Ask,
    list: CursorList,
}

impl Asked {
    pub fn answer(&self, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
        let row = match (&self.ask, answer) {
            (Ask::Approve { approval, choices, .. }, answer) => approval.pick(answer, choices)?,
            (Ask::Choose(choices), Answer::Pick(index)) => choices.choice(usize::from(*index)).map(|(row, _)| row).ok_or(AnswerError::Mismatch)?,
            (Ask::Kind(QuestionKind::Text), Answer::Reply(value)) => {
                return Ok(vec![KeyAction::Paste(value.clone()), KeyAction::Wait(REDRAW), KeyAction::Keys(vec!["enter".into()])]);
            }
            (Ask::Choose(_), Answer::Reply(value)) => {
                let row = self.list.rows.iter().position(|row| row == "Write-in...").ok_or(AnswerError::Mismatch)?;
                let mut keys = self.list.choose(row);
                keys.extend([KeyAction::Wait(REDRAW), KeyAction::Paste(value.clone()), KeyAction::Wait(REDRAW), KeyAction::Keys(vec!["enter".into()])]);
                return Ok(keys);
            }
            _ => return Err(AnswerError::Mismatch),
        };
        Ok(self.list.choose(row))
    }
}

pub(crate) fn read(value: &str) -> Option<Asked> {
    let lines = screen::lines(value);
    let footer = lines.iter().rposition(|line| line.contains("↑/↓ Navigate") || line.trim() == "enter Submit · esc Back")?;
    let trust = lines[..footer].iter().rposition(|line| line == "Do you trust the contents of this project?");
    let rule = lines[..footer].iter().rposition(|line| line.chars().count() >= 8 && line.chars().all(|c| c == '─'));
    let trust = trust.filter(|at| rule.is_none_or(|rule| *at > rule));
    let top = trust.or(rule).map(|row| row + 1)?;
    let list = list::read(&lines, top, footer, &['>'])?;
    let heading = lines[top..list.first_line].iter().map(String::as_str).collect::<Vec<_>>();
    let said = text::prose(&heading, text::width(&lines), 8);
    let text = if trust.is_some() { "Do you trust the contents of this project?".into() } else { said };
    if text.is_empty() { return None; }
    let choices = Choices::rows(&list.rows);
    let ask = if list.rows.iter().any(|row| row.starts_with("[ ] ") || row.starts_with("[x] ") || row.starts_with("[✓] ")) {
        Ask::Kind(QuestionKind::Unreadable { tail: text::tail(&lines, footer, 12) })
    } else if lines[list.first_line..footer].iter().any(|line| line.trim() == "Your answer:") {
        Ask::Kind(QuestionKind::Text)
    } else if let Some(approval) = Approval::read(&list.rows, approval_row) {
        let read = heading.iter().position(|line| line.trim_start().starts_with("Read:"));
        let file = read.map(|at| {
            let path = std::iter::once(heading[at].trim().trim_start_matches("Read:").trim())
                .chain(heading[at + 1..].iter().take_while(|line| !line.trim().is_empty()).map(|line| line.trim()))
                .collect::<String>();
            format!("Read: {path}")
        });
        let command = file.or_else(|| text.strip_prefix("Requesting permission for:").and_then(|text| text.strip_suffix("Run this command?"))
            .or_else(|| text.rsplit_once("\n\n").map(|(body, _)| body))
            .map(str::trim).filter(|text| !text.is_empty()).map(str::to_owned));
        Ask::Approve { approval, choices, command }
    } else {
        Ask::Choose(choices)
    };
    Some(Asked { text, ask, list })
}

fn approval_row(label: &str) -> Option<Row> {
    match label {
        "Yes, run command" | "Yes, allow access" => Some(Row::Once),
        "No, cancel" | "No, deny access" => Some(Row::Deny),
        _ => None,
    }
}
