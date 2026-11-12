//! Codex's asks: a cursor list (`›`, numbered) with a footer that names Esc.
//! A digit confirms in the approval overlay but only moves the cursor in the
//! folder-trust picker, so answers walk the cursor and press Enter. Rows end
//! in their shortcut (`Yes, proceed (y)`), which the phone does not need.

use at_harness::list::{self, CursorList, REDRAW};
use at_harness::{screen, text, AnswerError, KeyAction};
use at_proto::{Answer, QuestionKind};

pub(crate) struct Asked {
    pub text: String,
    pub kind: QuestionKind,
    list: CursorList,
}

const CURSOR: [char; 1] = ['›'];

pub(crate) fn read(screen_text: &str) -> Option<Asked> {
    let lines = screen::lines(screen_text);
    let footer = lines.iter().rposition(|line| !line.trim().is_empty())?;
    // `Press enter to confirm or esc to cancel`, `enter continue · esc quit`, `enter continue · esc skip`.
    let hint = lines[footer].to_lowercase();
    if !(hint.contains("enter") && hint.contains("esc ")) {
        return None;
    }
    let Some(first) = list::read(&lines, 0, footer, &CURSOR) else {
        return Some(unreadable(&lines, footer));
    };
    // Transcript entries start at the left edge (`• Ran …`, `› your prompt`); the ask starts below the last one.
    let top = (0..first.first_line).rev().find(|&at| starts_entry(&lines[at])).map_or(0, |at| at + 1);
    let list = list::read(&lines, top, footer, &CURSOR)?;
    let options: Vec<String> = list.rows.iter().map(|row| without_shortcut(row).to_owned()).collect();
    let heading: Vec<&str> = lines[top..list.first_line].iter().map(String::as_str).collect();
    let command = heading.iter().find_map(|line| line.trim().strip_prefix("$ ")).map(str::to_owned);
    let text = text::prose(&heading, text::width(&lines), 12);
    let kind = if is_yes_no(&options) { QuestionKind::Approve { command } } else { QuestionKind::Choose { options } };
    Some(Asked { text, kind, list })
}

fn unreadable(lines: &[String], footer: usize) -> Asked {
    let tail = text::tail(lines, footer, 8);
    let list = CursorList { rows: Vec::new(), cursor: 0, first_line: footer };
    Asked { text: String::new(), kind: QuestionKind::Unreadable { tail }, list }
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

pub(crate) fn actions(asked: &Asked, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
    let rows = &asked.list.rows;
    let starting = |prefix: &str| rows.iter().position(|row| row.starts_with(prefix)).ok_or(AnswerError::Mismatch);
    match (&asked.kind, answer) {
        (QuestionKind::Approve { .. }, Answer::Allow) => Ok(asked.list.choose(starting("Yes")?)),
        (QuestionKind::Approve { .. }, Answer::Deny) => Ok(asked.list.choose(starting("No")?)),
        (QuestionKind::Choose { options }, Answer::Pick(index)) if usize::from(*index) < options.len() => {
            Ok(asked.list.choose(usize::from(*index)))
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
            asked.kind,
            QuestionKind::Choose {
                options: vec![
                    "Yes, proceed".into(),
                    "Yes, and don't ask again for commands that start with `curl -sI https://example.com`".into(),
                    "No, and tell Codex what to do differently".into(),
                ]
            }
        );
        assert_eq!(
            asked.text,
            "Would you like to run the following command?\n\nEnvironment: local\n\nReason: May I run the exact curl command with network access outside the sandbox?\n\n$ curl -sI https://example.com | head -3"
        );
        assert_eq!(actions(&asked, &Answer::Pick(0)), Ok(vec![keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Pick(2)), Ok(vec![keys(&["down", "down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Pick(3)), Err(AnswerError::Mismatch));
    }

    #[test]
    fn numbered_command_output_above_an_approval_is_not_part_of_it() {
        let asked = read(&fixture("approval-numbered-output")).expect("an approval");
        assert_eq!(
            asked.kind,
            QuestionKind::Choose {
                options: vec![
                    "Yes, proceed".into(),
                    "Yes, and don't ask again for commands that start with `git worktree add ../codexask-wt -b codexask-wt`".into(),
                    "No, and tell Codex what to do differently".into(),
                ]
            }
        );
        assert!(asked.text.starts_with("Would you like to run the following command?"), "{}", asked.text);
        assert_eq!(actions(&asked, &Answer::Pick(2)), Ok(vec![keys(&["down", "down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
    }

    #[test]
    fn folder_trust_is_a_choice() {
        let asked = read(&fixture("trust")).expect("the trust prompt");
        assert_eq!(asked.kind, QuestionKind::Choose { options: vec!["Trust and continue".into(), "Quit".into()] });
        assert!(asked.text.starts_with("Folder access\n/home/aguxez/.hermes/cache/scratch/at-agents/proj\n\nTrust this folder? Codex can read, edit, and run files here, subject to your permission settings. Folder settings can run code"), "{}", asked.text);
    }

    #[test]
    fn the_update_prompt_at_start_is_a_choice() {
        let asked = read(&fixture("update")).expect("the update prompt");
        assert_eq!(
            asked.kind,
            QuestionKind::Choose {
                options: vec!["Update now (runs `npm install -g @openai/codex`)".into(), "Skip".into(), "Skip until next version".into()]
            }
        );
        assert_eq!(asked.text, "Update available · 0.166.0 → 0.167.2\nRelease notes: https://github.com/openai/codex/releases/latest");
        assert_eq!(actions(&asked, &Answer::Pick(1)), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
    }

    #[test]
    fn a_two_way_yes_no_is_an_approval() {
        let screen = "• Running rm -rf build\n\n  Would you like to run the following command?\n\n  $ rm -rf build\n\n› 1. Yes, proceed (y)\n  2. No, and tell Codex what to do differently (esc)\n\n  Press enter to confirm or esc to cancel";
        let asked = read(screen).expect("an approval");
        assert_eq!(asked.kind, QuestionKind::Approve { command: Some("rm -rf build".into()) });
        assert_eq!(actions(&asked, &Answer::Deny), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Allow), Ok(vec![keys(&["enter"])]));
    }

    #[test]
    fn idle_and_working_screens_ask_nothing() {
        for name in ["idle", "working", "working-streaming", "queued", "interrupted"] {
            assert!(read(&fixture(name)).is_none(), "{name}");
        }
    }

    #[test]
    fn shortcuts_are_dropped_from_labels_only_when_they_are_keys() {
        assert_eq!(without_shortcut("Yes, proceed (y)"), "Yes, proceed");
        assert_eq!(without_shortcut("No (esc)"), "No");
        assert_eq!(without_shortcut("Use the default (recommended)"), "Use the default (recommended)");
    }
}
