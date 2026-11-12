//! Reading a TUI (`hermes --tui`) ask out of the prompt zone, which sits
//! between the transcript and the composer while Hermes waits.
//!
//! Approval is a double-ruled box (`approvalPrompt` in `ui-tui/.../prompts.tsx`):
//!
//! ```text
//!  ╔══════════════════════════════════════════════════╗
//!  ║ ⚠ approval required · world/other-writable perms ║
//!  ║  chmod -R 777 /tmp/t                              ║
//!  ║ ▸ 1. Allow once                                   ║
//!  ║   4. Deny                                         ║
//!  ║ ↑/↓ select · Enter confirm · 1-4 quick pick · …   ║
//!  ╚══════════════════════════════════════════════════╝
//! ```
//!
//! Clarify has no box: an `ask N question(s)` heading, one row per question
//! (`▸` active, `✓` answered, `·` pending), the active question's choices with
//! an `Other (type your answer)` row last, or a `>` text field, and a footer
//! `0/1 answered · …`. A settled ask leaves neither shape in the transcript.

use at_proto::QuestionKind;

use crate::panel::{choices, is_plain_approval, join, option_start};
use crate::{Asked, Front};

pub(crate) fn read(lines: &[String]) -> Option<Asked> {
    approval(lines).or_else(|| clarify(lines))
}

fn approval(lines: &[String]) -> Option<Asked> {
    let bottom = lines.iter().rposition(|line| line.trim_start().starts_with('╚'))?;
    let top = lines[..bottom].iter().rposition(|line| line.trim_start().starts_with('╔'))?;
    // The key hint closes the box; read as a choice row it would wrap onto the last label.
    let rows: Vec<String> = lines[top + 1..bottom]
        .iter()
        .map(|line| cell(line))
        .take_while(|row| !row.trim_start().starts_with("↑/↓"))
        .collect();
    if !rows.first()?.trim_start().starts_with('⚠') {
        return None;
    }
    let options = choices(&rows);
    if options.len() < 2 {
        return None;
    }
    let first_choice = rows.iter().position(|row| option_start(row).is_some())?;
    let command: Vec<&str> = rows[1..first_choice].iter().map(|row| row.trim()).filter(|row| !row.is_empty()).collect();
    let command = (!command.is_empty()).then(|| join(&command));
    let text = match &command {
        Some(command) => format!("Run this command?\n\n{command}"),
        None => "Run this command?".to_owned(),
    };
    let kind = if is_plain_approval(&options) {
        QuestionKind::Approve { command }
    } else {
        QuestionKind::Choose { options }
    };
    Some(Asked { text, kind, front: Front::Tui { multi: false } })
}

fn clarify(lines: &[String]) -> Option<Asked> {
    let footer = lines.iter().rposition(|line| is_footer(line))?;
    let heading = lines[..footer].iter().rposition(|line| is_heading(line))?;
    let block = &lines[heading + 1..footer];
    let active = block.iter().position(|line| is_active_question(line))?;
    let indent = indent_of(&block[active]);
    let mut text = vec![block[active].trim().trim_start_matches('▸').trim()];
    let mut rest = block[active + 1..].iter();
    let mut below = Vec::new();
    for line in rest.by_ref() {
        if indent_of(line) != indent || line.trim().is_empty() || is_marked(line.trim()) {
            below.push(line.clone());
            break;
        }
        text.push(line.trim());
    }
    below.extend(rest.take_while(|line| indent_of(line) > indent).cloned());
    let typing = below.iter().any(|line| line.trim().starts_with('>'));
    let options = choices(&below);
    let multi = below.iter().any(|line| is_checkbox_row(line));
    let kind = if typing || options.is_empty() {
        QuestionKind::Text
    } else {
        QuestionKind::Choose { options }
    };
    Some(Asked { text: text.join(" "), kind, front: Front::Tui { multi } })
}

/// `ask 1 question`, `ask 3 questions`.
fn is_heading(line: &str) -> bool {
    let Some(rest) = line.trim().strip_prefix("ask ") else { return false };
    let mut words = rest.split(' ');
    let count = words.next().is_some_and(|word| word.parse::<u16>().is_ok());
    count && matches!(words.next(), Some("question" | "questions")) && words.next().is_none()
}

/// `0/1 answered · …`.
fn is_footer(line: &str) -> bool {
    let Some((count, _)) = line.trim().split_once(" answered") else { return false };
    count.split_once('/').is_some_and(|(done, all)| done.parse::<u16>().is_ok() && all.parse::<u16>().is_ok())
}

fn is_active_question(line: &str) -> bool {
    line.trim_start().starts_with('▸') && option_start(line).is_none()
}

fn is_marked(row: &str) -> bool {
    ['▸', '✓', '·'].iter().any(|marker| row.starts_with(*marker))
}

fn is_checkbox_row(line: &str) -> bool {
    let text = line.trim_start().trim_start_matches('▸').trim_start();
    text.starts_with("[ ] ") || text.starts_with("[x] ")
}

fn indent_of(line: &str) -> usize {
    line.len() - line.trim_start().len()
}

/// One box row without its borders and the pad space inside them.
fn cell(line: &str) -> String {
    let body = line.trim_start();
    let body = body.strip_prefix('║').unwrap_or(body);
    let body = body.trim_end().strip_suffix('║').unwrap_or(body);
    body.strip_prefix(' ').unwrap_or(body).trim_end().to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::screen;

    fn read_screen(screen_text: &str) -> Option<Asked> {
        read(&screen::lines(screen_text))
    }

    #[test]
    fn a_batch_reads_the_active_question_only() {
        let screen = " ask 2 questions\n ✓ Which branch?\n   main\n ▸ Which checks should run\n before the merge?\n   ▸ [ ] 1. lint\n     [x] 2. test\n     3. Other (type your answer)\n 1/2 answered · Space toggle · ↑/↓ select\n";
        let asked = read_screen(screen).expect("a question");
        assert_eq!(asked.text, "Which checks should run before the merge?");
        assert_eq!(asked.front, Front::Tui { multi: true });
        assert_eq!(
            asked.kind,
            QuestionKind::Choose {
                options: vec!["lint".to_owned(), "test".to_owned(), "Other (type your answer)".to_owned()]
            }
        );
    }

    #[test]
    fn an_open_question_is_text() {
        let screen = " ask 1 question\n ▸ Name the release?\n   >\n 0/1 answered · Enter confirm and continue · Esc/Ctrl+C cancel\n";
        let asked = read_screen(screen).expect("a question");
        assert_eq!(asked.kind, QuestionKind::Text);
    }

    #[test]
    fn a_confirm_box_without_choices_is_not_an_approval() {
        let screen = " ╔══════════╗\n ║ ⚠ Clear the session? ║\n ║ ▸ Cancel ║\n ║   Confirm ║\n ╚══════════╝\n";
        assert!(read_screen(screen).is_none());
    }
}
