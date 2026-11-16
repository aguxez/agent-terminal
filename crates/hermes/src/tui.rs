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

use at_harness::approval::Ask;
use at_harness::choices::Choices;
use at_proto::QuestionKind;

use crate::panel::{approval_box, choices, join, option_start};
use crate::{Asked, Front};

pub(crate) fn approval(lines: &[String]) -> Option<Asked> {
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
    let choices = choices(&rows);
    if choices.len() < 2 {
        return None;
    }
    let first_choice = rows.iter().position(|row| option_start(row).is_some())?;
    let command: Vec<&str> = rows[1..first_choice].iter().map(|row| row.trim()).filter(|row| !row.is_empty()).collect();
    let command = (!command.is_empty()).then(|| join(&command));
    let text = match &command {
        Some(command) => format!("Run this command?\n\n{command}"),
        None => "Run this command?".to_owned(),
    };
    Some(approval_box(text, choices, command, Front::Tui { multi: false }))
}

/// Reads the ask by column, never by what its words look like: question text
/// can hold anything (`·`, `1.`, `>`, blank lines), and a wrap that lands on
/// the last column carries its space over, so a question row starts at the
/// heading's column or one past it. Everything a question holds (choices,
/// the text field, a locked answer) sits two columns further in, and an
/// unpicked choice two more after the cursor's `▸ `. A screen that does not
/// fit this shape is not read as a question: a wrong kind would send keys
/// that answer something else (typed text then Enter picks the cursor row).
pub(crate) fn clarify(lines: &[String]) -> Option<Asked> {
    let footer = lines.iter().rposition(|line| footer_count(line).is_some())?;
    let base = indent_of(&lines[footer]);
    let count = footer_count(&lines[footer])?;
    // A row of question text can read `ask 2 questions` too; the real heading
    // is the nearest one whose count and rows fit.
    (0..footer)
        .rev()
        .filter(|&heading| indent_of(&lines[heading]) == base && heading_count(&lines[heading]) == Some(count))
        .find_map(|heading| ask(&lines[heading + 1..footer], base, count))
}

/// The active question of the rows between the heading and the footer.
fn ask(block: &[String], base: usize, count: u16) -> Option<Asked> {
    // A first word too long for the row leaves the marker alone on it.
    let is_marker = |line: &String, markers: &[char]| {
        let row = line.trim_start();
        indent_of(line) == base && markers.iter().any(|marker| row.strip_prefix(*marker).is_some_and(|rest| rest.is_empty() || rest.starts_with(' ')))
    };
    if !is_marker(block.first()?, &['▸', '✓', '·']) {
        return None;
    }
    let (start, field) = field(block, base)?;
    // The active question is `▸`, or `✓` when revisited after answering; a
    // wrap can start a row of its text with either, so `▸` wins.
    let marked = |marker: char| block[..start].iter().rposition(|line| is_marker(line, &[marker]));
    let marker = match count {
        1 if block[0].trim_start().starts_with('·') => return None,
        1 => 0,
        _ => marked('▸').or_else(|| marked('✓'))?,
    };
    if marker >= start {
        return None;
    }
    let first = block[marker].trim();
    // A locked answer sits under a revisited question, between it and the field.
    let answered = first.starts_with('✓');
    let rest = block[marker + 1..start]
        .iter()
        .take_while(|line| !answered || indent_of(line) < base + 2)
        .map(|line| line.trim());
    let first = first.strip_prefix('▸').or_else(|| first.strip_prefix('✓')).unwrap_or(first).trim_start();
    let text = paragraphs(std::iter::once(first).chain(rest));
    if text.is_empty() {
        return None;
    }
    let (ask, multi) = match field {
        Field::Typing => (Ask::Kind(QuestionKind::Text), false),
        Field::Choices { choices, multi } => (Ask::Choose(choices), multi),
    };
    Some(Asked { text, front: Front::Tui { multi }, ask })
}

enum Field {
    Typing,
    Choices { choices: Choices, multi: bool },
}

/// Where the active question's field starts, and what it is: its numbered
/// choices (`Other` last), or the `>` text field when it has none or the
/// `Other` row was opened.
fn field(block: &[String], base: usize) -> Option<(usize, Field)> {
    let runs = choice_runs(block, base);
    let typing = block.iter().rposition(|line| indent_of(line) == base + 2 && is_text_field(line.trim()));
    let other = runs.iter().rposition(|run| run.options.last().is_some_and(|(_, label)| is_other(label)));
    // Without an `Other` row, a numbered list in the question can look like
    // choices; the field is whatever comes last under it.
    let at = match other {
        Some(at) => Some(at),
        None => runs.len().checked_sub(1).filter(|&at| typing.is_none_or(|typing| runs[at].start > typing)),
    };
    let Some(at) = at else { return Some((typing?, Field::Typing)) };
    let run = runs.into_iter().nth(at)?;
    let choices = Choices::new(run.options.into_iter().map(|(number, label)| (usize::from(number), label)));
    Some((run.start, Field::Choices { choices, multi: run.multi }))
}

struct Run {
    start: usize,
    /// Each choice's label with the number Ink painted beside it.
    options: Vec<(u16, String)>,
    multi: bool,
}

/// Every run of rows numbered from 1 at a choice's columns, wrapped labels
/// folded back. Question text can hold such a run too; the caller picks.
fn choice_runs(block: &[String], base: usize) -> Vec<Run> {
    let mut runs: Vec<Run> = Vec::new();
    let mut open = false;
    for (index, line) in block.iter().enumerate() {
        let next = runs.last().filter(|_| open).map(|run| run.options.len() + 1);
        let row = choice(line, base);
        match row {
            Some(Choice { number, label, checkbox, .. }) if next == Some(usize::from(number)) => {
                if let Some(run) = runs.last_mut() {
                    run.options.push((number, label.to_owned()));
                    run.multi |= checkbox;
                }
            }
            // Inside a run a `1.` is a wrapped label's text, unless the cursor is on it.
            Some(Choice { number: 1, label, checkbox, cursor }) if !open || cursor => {
                runs.push(Run { start: index, options: vec![(1, label.to_owned())], multi: checkbox });
                open = true;
            }
            // Ink can leave a blank row inside a label it cut mid-word.
            _ if open && line.trim().is_empty() => {}
            _ if open && indent_of(line) >= base + 2 => {
                if let Some((_, label)) = runs.last_mut().and_then(|run| run.options.last_mut()) {
                    if !label.is_empty() {
                        label.push(' ');
                    }
                    label.push_str(line.trim());
                }
            }
            _ => open = false,
        }
    }
    runs
}

struct Choice<'a> {
    number: u16,
    label: &'a str,
    checkbox: bool,
    cursor: bool,
}

/// A choice's first row: `▸ 2. label` at the field's column (the cursor),
/// `2. label` two further in, either with a `[ ] `/`[x] ` box before the
/// number.
fn choice(line: &str, base: usize) -> Option<Choice<'_>> {
    let (body, cursor) = match indent_of(line) {
        indent if indent == base + 2 => (line.trim_start().strip_prefix("▸ ")?, true),
        indent if indent == base + 4 => (line.trim_start(), false),
        _ => return None,
    };
    let (body, checkbox) = match body.strip_prefix("[ ] ").or_else(|| body.strip_prefix("[x] ")) {
        Some(rest) => (rest, true),
        None => (body, false),
    };
    // A label too long for the row starts on the next one, leaving `▸ 1.`.
    let (number, label) = body.split_once('.')?;
    if number.is_empty() || !number.bytes().all(|byte| byte.is_ascii_digit()) || !(label.is_empty() || label.starts_with(' ')) {
        return None;
    }
    Some(Choice { number: number.parse().ok()?, label: label.trim(), checkbox, cursor })
}

/// The open field: `>` alone or with what is typed so far.
fn is_text_field(row: &str) -> bool {
    row == ">" || row.starts_with("> ")
}

fn is_other(label: &str) -> bool {
    label.trim().to_lowercase().starts_with("other (")
}

/// Rows rejoined into the text they wrapped, keeping blank-line paragraphs.
fn paragraphs<'a>(rows: impl Iterator<Item = &'a str>) -> String {
    let mut out = String::new();
    let mut gap = false;
    for row in rows {
        if row.is_empty() {
            gap = !out.is_empty();
            continue;
        }
        if gap {
            out.push_str("\n\n");
        } else if !out.is_empty() {
            out.push(' ');
        }
        gap = false;
        out.push_str(row);
    }
    out
}

/// `ask 1 question`, `ask 3 questions`: the count.
fn heading_count(line: &str) -> Option<u16> {
    let rest = line.trim().strip_prefix("ask ")?;
    let mut words = rest.split(' ');
    let count = words.next()?.parse::<u16>().ok()?;
    (matches!(words.next(), Some("question" | "questions")) && words.next().is_none()).then_some(count)
}

/// `0/1 answered · …` (the hint can wrap to the next row): the count of questions.
fn footer_count(line: &str) -> Option<u16> {
    let row = line.trim();
    let (count, hint) = row.split_once(" answered")?;
    if !(hint.is_empty() || hint.starts_with(" · ")) {
        return None;
    }
    let (done, all) = count.split_once('/')?;
    done.parse::<u16>().ok()?;
    all.parse::<u16>().ok()
}

fn indent_of(line: &str) -> usize {
    line.len() - line.trim_start_matches(' ').len()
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
        let lines = screen::lines(screen_text);
        approval(&lines).or_else(|| clarify(&lines))
    }

    #[test]
    fn a_batch_reads_the_active_question_only() {
        let screen = " ask 2 questions\n ✓ Which branch?\n   main\n ▸ Which checks should run\n before the merge?\n   ▸ [ ] 1. lint\n     [x] 2. test\n     3. Other (type your answer)\n 1/2 answered · Space toggle · ↑/↓ select\n";
        let asked = read_screen(screen).expect("a question");
        assert_eq!(asked.text, "Which checks should run before the merge?");
        assert_eq!(asked.front, Front::Tui { multi: true });
        assert_eq!(
            asked.kind(),
            QuestionKind::Choose {
                options: vec!["lint".to_owned(), "test".to_owned(), "Other (type your answer)".to_owned()]
            }
        );
    }

    #[test]
    fn an_open_question_is_text() {
        let screen = " ask 1 question\n ▸ Name the release?\n   >\n 0/1 answered · Enter confirm and continue · Esc/Ctrl+C cancel\n";
        let asked = read_screen(screen).expect("a question");
        assert_eq!(asked.kind(), QuestionKind::Text);
    }

    #[test]
    fn a_confirm_box_without_choices_is_not_an_approval() {
        let screen = " ╔══════════╗\n ║ ⚠ Clear the session? ║\n ║ ▸ Cancel ║\n ║   Confirm ║\n ╚══════════╝\n";
        assert!(read_screen(screen).is_none());
    }
}
