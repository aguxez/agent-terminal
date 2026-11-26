//! Codex's asks: a cursor list (`›`, numbered) with a footer that names Esc.
//! A digit confirms in the approval overlay but only moves the cursor in the
//! folder-trust picker, so answers walk the cursor and press Enter. Rows end
//! in their shortcut (`Yes, proceed (y)`), which the phone does not need.

use at_harness::approval::{Approval, Ask, Row};
use at_harness::choices::Choices;
use at_harness::list::{self, CursorList, REDRAW};
use at_harness::{screen, text, AnswerError, KeyAction};
use at_proto::{Answer, QuestionKind};

pub(crate) struct Asked {
    pub text: String,
    list: CursorList,
    /// What the screen asks, with the choices every answer lands on.
    ask: Ask,
}

impl Asked {
    pub fn kind(&self) -> QuestionKind {
        self.ask.kind()
    }
}

const CURSOR: [char; 1] = ['›'];

pub(crate) fn read(screen_text: &str) -> Option<Asked> {
    let lines = screen::lines(screen_text);
    let footer = footer(&lines)?;
    let Some(list) = list::read(&lines, 0, footer, &CURSOR) else {
        return Some(unreadable(&lines, footer));
    };
    let top = heading_top(&lines, list.first_line);
    let list = CursorList { rows: labels(&lines[list.first_line..footer], &list.rows), ..list };
    // The phone shows a row without its shortcut, and answers it by its row.
    let choices = Choices::new(list.rows.iter().enumerate().map(|(at, row)| (at, without_shortcut(row).to_owned())));
    let heading: Vec<&str> = lines[top..list.first_line].iter().map(String::as_str).collect();
    let command = command(&heading);
    let text = text::prose(&heading, text::width(&lines), 12);
    // The approval overlay asks `Would you like to …`; the trust and update pickers do not.
    let approval = if is_yes_no(choices.labels()) || text.starts_with("Would you like to") {
        Approval::read(choices.labels(), approval_row)
    } else {
        None
    };
    let ask = match approval {
        Some(approval) => Ask::Approve { approval, choices, command },
        None => Ask::Choose(choices),
    };
    Some(Asked { text, list, ask })
}

/// The first row of the footer, the screen's last paragraph, which names
/// Enter and Esc (`Press enter to confirm or esc to cancel`, `enter continue ·
/// esc quit`); on a narrow pane it wraps over two or three rows.
fn footer(lines: &[String]) -> Option<usize> {
    let last = lines.iter().rposition(|line| !line.trim().is_empty())?;
    let first = lines[..=last].iter().rposition(|line| line.trim().is_empty()).map_or(0, |blank| blank + 1);
    let hint = lines[first..=last].iter().map(|line| line.trim().to_lowercase()).collect::<Vec<_>>().join(" ");
    (last - first < 4 && hint.contains("enter") && hint.contains("esc ")).then_some(first)
}

/// Where the ask's heading starts: walking up from the list, past the blank
/// rows over it, until two blank rows (Codex's gap between the transcript and
/// its bottom pane) or a row at the left edge (a transcript entry: `• Ran …`,
/// `› your prompt`, `■ Conversation interrupted`).
fn heading_top(lines: &[String], first_row: usize) -> usize {
    let mut at = first_row;
    while at > 0 && lines[at - 1].trim().is_empty() {
        at -= 1;
    }
    while at > 0 {
        let above = &lines[at - 1];
        let gap = above.trim().is_empty() && at >= 2 && lines[at - 2].trim().is_empty();
        if gap || starts_entry(above) {
            break;
        }
        at -= 1;
    }
    while at < first_row && lines[at].trim().is_empty() {
        at += 1;
    }
    at
}

/// Each numbered row's label with the rows it wrapped onto. A label wraps
/// back to its own column; a picker's description sits two spaces after the
/// label and wraps to its own, deeper column, and is left out.
fn labels(lines: &[String], rows: &[String]) -> Vec<String> {
    let mut labels: Vec<(String, usize)> = Vec::new();
    for line in lines {
        let text = line.trim_start().trim_start_matches(CURSOR).trim_start();
        if text.is_empty() {
            continue;
        }
        if rows.get(labels.len()).is_some_and(|row| starts_row(text, row)) {
            let label = text.split_once(". ").map_or(text, |(_, label)| label);
            let column = line.chars().count() - label.chars().count();
            let label = label.split_once("  ").map_or(label, |(label, _)| label);
            labels.push((label.trim().to_owned(), column));
            continue;
        }
        match labels.last_mut() {
            Some((label, column)) if line.chars().take_while(|c| *c == ' ').count() == *column => {
                label.push(' ');
                label.push_str(text);
            }
            Some(_) => {}
            None => return rows.to_vec(),
        }
    }
    if labels.len() == rows.len() {
        labels.into_iter().map(|(label, _)| label).collect()
    } else {
        rows.to_vec()
    }
}

/// Whether `text` is `N. <row>`, the first row of that choice.
fn starts_row(text: &str, row: &str) -> bool {
    text.split_once(". ").is_some_and(|(number, label)| {
        !number.is_empty() && number.bytes().all(|byte| byte.is_ascii_digit()) && label.trim() == row.trim()
    })
}

/// The command after `$ `, with every row it runs over: a long one wraps
/// (mid-word when it must) and a script has a row per line. The approval is
/// for all of it, so the phone must show all of it.
fn command(heading: &[&str]) -> Option<String> {
    let start = heading.iter().position(|line| line.trim_start().starts_with("$ "))?;
    let indent = heading[start].chars().take_while(|c| *c == ' ').count();
    let rows: Vec<String> = heading[start..]
        .iter()
        .take_while(|line| !line.trim().is_empty())
        .enumerate()
        .map(|(index, line)| {
            let row: String = line.chars().skip(indent).collect();
            if index == 0 { row.strip_prefix("$ ").unwrap_or(&row).to_owned() } else { row.trim_end().to_owned() }
        })
        .collect();
    Some(rows.join("\n"))
}

fn unreadable(lines: &[String], footer: usize) -> Asked {
    let tail = text::tail(lines, footer, 8);
    let list = CursorList { rows: Vec::new(), cursor: 0, first_line: footer };
    Asked { text: String::new(), list, ask: Ask::Kind(QuestionKind::Unreadable { tail }) }
}

fn starts_entry(line: &str) -> bool {
    line.chars().next().is_some_and(|c| matches!(c, '•' | '›' | '■' | '╰' | '─' | '└'))
}

/// `Yes, proceed (y)` without ` (y)`.
fn without_shortcut(label: &str) -> &str {
    match label.rsplit_once(" (") {
        Some((head, key)) if key.len() <= 6 && key.ends_with(')') && key[..key.len() - 1].chars().all(|c| c.is_ascii_alphabetic()) => head,
        _ => label,
    }
}

fn is_yes_no(options: &[String]) -> bool {
    matches!(options, [yes, no] if yes.starts_with("Yes") && no.starts_with("No"))
}

/// An approval's rows (decision AM): `Yes, proceed`, the `Yes, and …` ways to
/// allow (don't ask again for commands that start with …), then `No, and tell
/// Codex what to do differently`.
fn approval_row(label: &str) -> Option<Row> {
    if label.starts_with("Yes, and ") {
        Some(Row::More)
    } else if label == "Yes" || label.starts_with("Yes, proceed") {
        Some(Row::Once)
    } else if label == "No" || label.starts_with("No, ") {
        Some(Row::Deny)
    } else {
        None
    }
}

pub(crate) fn actions(asked: &Asked, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
    match (&asked.ask, answer) {
        (Ask::Approve { approval, choices, .. }, _) => Ok(asked.list.choose(approval.pick(answer, choices)?)),
        (Ask::Choose(choices), Answer::Pick(index)) => {
            let (row, _) = choices.choice(usize::from(*index)).ok_or(AnswerError::Mismatch)?;
            Ok(asked.list.choose(row))
        }
        _ => Err(AnswerError::Mismatch),
    }
}

/// The text, a pause, then Enter; text with line breaks goes as one bracketed
/// paste, because a typed newline would submit its first line alone.
pub(crate) fn prompt(text: &str) -> Vec<KeyAction> {
    let body = if text.contains('\n') { KeyAction::Paste(text.to_owned()) } else { KeyAction::Text(text.to_owned()) };
    vec![body, KeyAction::Wait(REDRAW), KeyAction::Keys(vec!["enter".to_owned()])]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> String {
        std::fs::read_to_string(format!("{}/tests/fixtures/{name}.txt", env!("CARGO_MANIFEST_DIR"))).expect("fixture")
    }

    fn keys(names: &[&str]) -> KeyAction {
        KeyAction::Keys(names.iter().map(|name| (*name).to_owned()).collect())
    }

    #[test]
    fn a_command_approval_reads_its_reason_and_command() {
        let asked = read(&fixture("approval")).expect("an approval");
        assert_eq!(
            asked.kind(),
            QuestionKind::Approve {
                command: Some("curl -sI https://example.com | head -3".into()),
                more: vec!["Yes, and don't ask again for commands that start with `curl -sI https://example.com`".into()],
            }
        );
        assert_eq!(
            asked.text,
            "Would you like to run the following command?\n\nEnvironment: local\n\nReason: May I run the exact curl command with network access outside the sandbox?\n\n$ curl -sI https://example.com | head -3"
        );
        assert_eq!(actions(&asked, &Answer::Allow), Ok(vec![keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Pick(0)), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Deny), Ok(vec![keys(&["down", "down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Pick(1)), Err(AnswerError::Mismatch));
    }

    #[test]
    fn numbered_command_output_above_an_approval_is_not_part_of_it() {
        let asked = read(&fixture("approval-numbered-output")).expect("an approval");
        let QuestionKind::Approve { more, .. } = asked.kind() else { panic!("{:?}", asked.kind()) };
        assert_eq!(
            more,
            &["Yes, and don't ask again for commands that start with `git worktree add ../codexask-wt -b codexask-wt`".to_owned()]
        );
        assert!(asked.text.starts_with("Would you like to run the following command?"), "{}", asked.text);
        assert_eq!(actions(&asked, &Answer::Deny), Ok(vec![keys(&["down", "down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
    }

    #[test]
    fn folder_trust_is_a_choice() {
        let asked = read(&fixture("trust")).expect("the trust prompt");
        assert_eq!(asked.kind(), QuestionKind::Choose { options: vec!["Trust and continue".into(), "Quit".into()] });
        assert!(asked.text.starts_with("Folder access\n/home/aguxez/.hermes/cache/scratch/at-agents/proj\n\nTrust this folder? Codex can read, edit, and run files here, subject to your permission settings. Folder settings can run code"), "{}", asked.text);
    }

    #[test]
    fn the_update_prompt_at_start_is_a_choice() {
        let asked = read(&fixture("update")).expect("the update prompt");
        assert_eq!(
            asked.kind(),
            QuestionKind::Choose {
                options: vec!["Update now (runs `npm install -g @openai/codex`)".into(), "Skip".into(), "Skip until next version".into()]
            }
        );
        assert_eq!(asked.text, "Update available · 0.166.0 → 0.167.2\nRelease notes: https://github.com/openai/codex/releases/latest");
        assert_eq!(actions(&asked, &Answer::Pick(1)), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
    }

    /// Two choices painted with the same words each answer by their own row:
    /// a pick is a row, never a label the reader found again.
    #[test]
    fn a_choice_with_a_twin_label_answers_by_its_row() {
        let screen = "• Ran a command\n\n  Which colour?\n› 1. Blue\n  2. Blue\n\n  Press enter to confirm or esc to cancel";
        let asked = read(screen).expect("a question");
        assert_eq!(asked.kind(), QuestionKind::Choose { options: vec!["Blue".into(), "Blue".into()] });
        assert_eq!(actions(&asked, &Answer::Pick(1)), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Pick(0)), Ok(vec![keys(&["enter"])]));
    }

    #[test]
    fn a_two_way_yes_no_is_an_approval() {
        let screen = "• Running rm -rf build\n\n  Would you like to run the following command?\n\n  $ rm -rf build\n\n› 1. Yes, proceed (y)\n  2. No, and tell Codex what to do differently (esc)\n\n  Press enter to confirm or esc to cancel";
        let asked = read(screen).expect("an approval");
        assert_eq!(asked.kind(), QuestionKind::Approve { command: Some("rm -rf build".into()), more: Vec::new() });
        assert_eq!(actions(&asked, &Answer::Deny), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Allow), Ok(vec![keys(&["enter"])]));
    }

    #[test]
    fn idle_and_working_screens_ask_nothing() {
        for name in ["idle", "working", "working-streaming", "queued", "interrupted"] {
            assert!(read(&fixture(name)).is_none(), "{name}");
        }
    }

    /// Codex at 30 columns: the script wraps over six rows. The old reader
    /// kept only `for i in 1 2 3; do`, so the phone asked to allow a script
    /// it showed one line of.
    #[test]
    fn a_wrapped_script_approval_carries_every_row_of_the_script() {
        let asked = read(&fixture("approval-script-narrow")).expect("an approval");
        let QuestionKind::Approve { command: Some(command), .. } = asked.kind() else { panic!("{:?}", asked.kind()) };
        let squashed: String = command.split_whitespace().collect();
        assert_eq!(squashed, "foriin123;doecho«línea$i»—coste3€curl-sIhttps://example.com/$idone");
        assert_eq!(actions(&asked, &Answer::Deny), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
    }

    #[test]
    fn shortcuts_are_dropped_from_labels_only_when_they_are_keys() {
        assert_eq!(without_shortcut("Yes, proceed (y)"), "Yes, proceed");
        assert_eq!(without_shortcut("No (esc)"), "No");
        assert_eq!(without_shortcut("Use the default (recommended)"), "Use the default (recommended)");
    }
}
