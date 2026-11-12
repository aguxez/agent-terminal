//! Claude Code's asks: a cursor list (`❯`) between a full-width rule and a
//! footer that ends in `Esc to cancel`. Tool approvals put the command between
//! dashed `╌` rules and end with `No`; `AskUserQuestion` lists the choices,
//! then `Type something.` (free text typed on that row), then, under a second
//! rule, `Chat about this`, which the phone does not offer. The folder trust
//! prompt is the same list without numbers.

use at_harness::list::{self, CursorList, REDRAW};
use at_harness::{screen, text, AnswerError, KeyAction};
use at_proto::{Answer, QuestionKind};

pub(crate) struct Asked {
    pub text: String,
    pub kind: QuestionKind,
    list: CursorList,
}

const CURSOR: [char; 1] = ['❯'];
const TYPE_ROW: &str = "Type something.";
const CHAT_ROW: &str = "Chat about this";

pub(crate) fn read(screen_text: &str) -> Option<Asked> {
    let lines = crate::subagents::without_dock(screen::lines(screen_text));
    let footer = lines.iter().rposition(|line| !line.trim().is_empty())?;
    if !lines[footer].contains("Esc to cancel") {
        return None;
    }
    let rules: Vec<usize> = (0..footer).filter(|&at| is_rule(&lines[at], '─')).collect();
    let tops = rules.iter().rev().map(|rule| rule + 1).chain(std::iter::once(0));
    let Some((top, list)) = tops.into_iter().find_map(|top| Some((top, list::read(&lines, top, footer, &CURSOR)?))) else {
        return Some(unreadable(&lines, footer));
    };
    let options: Vec<String> = list.rows.iter().filter(|row| row.as_str() != CHAT_ROW).cloned().collect();
    let (text, command) = heading(&lines[top..list.first_line], text::width(&lines));
    let kind = if is_yes_no(&options) { QuestionKind::Approve { command } } else { QuestionKind::Choose { options } };
    Some(Asked { text, kind, list })
}

/// A footer with no list above it this reader knows: the user answers in raw.
fn unreadable(lines: &[String], footer: usize) -> Asked {
    let tail = text::tail(lines, footer, 8);
    let list = CursorList { rows: Vec::new(), cursor: 0, first_line: footer };
    Asked { text: String::new(), kind: QuestionKind::Unreadable { tail }, list }
}

/// The lines above the list as the question, and the command between `╌` rules.
fn heading(lines: &[String], width: usize) -> (String, Option<String>) {
    let dashed: Vec<usize> = (0..lines.len()).filter(|&at| is_rule(&lines[at], '╌')).collect();
    let command = match dashed.as_slice() {
        [open, close, ..] => {
            let body: Vec<&str> = lines[open + 1..*close].iter().map(|line| line.trim()).filter(|line| !line.is_empty()).collect();
            (!body.is_empty()).then(|| body.join("\n"))
        }
        _ => None,
    };
    let kept: Vec<&str> = lines
        .iter()
        .map(String::as_str)
        .filter(|line| {
            let text = line.trim();
            !is_rule(line, '╌') && !text.starts_with("Tip:") && !text.starts_with('☐') && !text.starts_with('☒')
        })
        .collect();
    (text::prose(&kept, width, 12), command)
}

fn is_rule(line: &str, glyph: char) -> bool {
    let text = line.trim();
    text.chars().count() >= 10 && text.chars().all(|c| c == glyph)
}

fn is_yes_no(options: &[String]) -> bool {
    matches!(options, [yes, no] if yes == "Yes" && no == "No")
}

pub(crate) fn actions(asked: &Asked, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
    let rows = &asked.list.rows;
    let row_of = |label: &str| rows.iter().position(|row| row == label);
    match (&asked.kind, answer) {
        (QuestionKind::Approve { .. }, Answer::Allow) => Ok(asked.list.choose(row_of("Yes").ok_or(AnswerError::Mismatch)?)),
        (QuestionKind::Approve { .. }, Answer::Deny) => Ok(asked.list.choose(row_of("No").ok_or(AnswerError::Mismatch)?)),
        (QuestionKind::Choose { options }, Answer::Pick(index)) => {
            let label = options.get(usize::from(*index)).ok_or(AnswerError::Mismatch)?;
            let row = row_of(label).ok_or(AnswerError::Mismatch)?;
            // The free-text row takes its answer as typing; picked bare, it only gets the cursor.
            if label == TYPE_ROW {
                return Ok(asked.list.walk(row));
            }
            Ok(asked.list.choose(row))
        }
        (QuestionKind::Choose { .. }, Answer::Reply(reply)) => {
            let row = row_of(TYPE_ROW).ok_or(AnswerError::Mismatch)?;
            let mut actions = asked.list.walk(row);
            actions.extend(prompt(reply));
            Ok(actions)
        }
        _ => Err(AnswerError::Mismatch),
    }
}

/// Composer text sent as a prompt: the text, a pause so Ink takes it all in,
/// then Enter. Text with line breaks goes as one bracketed paste, because a
/// typed newline would submit the first line on its own.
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
    fn a_tool_approval_is_a_choice_with_the_command_in_its_text() {
        let asked = read(&fixture("approval")).expect("an approval");
        let QuestionKind::Choose { options } = &asked.kind else { panic!("{:?}", asked.kind) };
        assert_eq!(options.len(), 4);
        assert_eq!(options[0], "Yes");
        assert_eq!(options[3], "No");
        assert_eq!(
            asked.text,
            "Bash command\nFetch HTTP status line from example.com\ncurl -sI https://example.com | head -1\nThis command requires approval\n\nDo you want to proceed?"
        );
        assert_eq!(actions(&asked, &Answer::Pick(3)), Ok(vec![keys(&["down", "down", "down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Pick(0)), Ok(vec![keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Allow), Err(AnswerError::Mismatch));
    }

    #[test]
    fn ask_user_question_lists_choices_and_the_free_text_row_but_not_chat() {
        let asked = read(&fixture("ask")).expect("a question");
        assert_eq!(asked.text, "Which colour do you prefer?");
        assert_eq!(asked.kind, QuestionKind::Choose { options: vec!["Red".into(), "Green".into(), "Blue".into(), TYPE_ROW.into()] });
        assert_eq!(actions(&asked, &Answer::Pick(1)), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(
            actions(&asked, &Answer::Reply("mango".into())),
            Ok(vec![
                keys(&["down", "down", "down"]),
                KeyAction::Wait(REDRAW),
                KeyAction::Text("mango".into()),
                KeyAction::Wait(REDRAW),
                keys(&["enter"]),
            ])
        );
    }

    #[test]
    fn walking_starts_from_where_the_cursor_is() {
        let asked = read(&fixture("ask-type-row")).expect("a question");
        assert_eq!(asked.list.cursor, 2);
        assert_eq!(actions(&asked, &Answer::Pick(0)), Ok(vec![keys(&["up", "up"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
    }

    #[test]
    fn folder_trust_is_an_unnumbered_list() {
        let asked = read(&fixture("trust")).expect("the trust prompt");
        assert_eq!(asked.kind, QuestionKind::Choose { options: vec!["No, exit".into(), "Yes, I trust this folder".into()] });
        assert!(asked.text.starts_with("Accessing workspace:\n\n/home/aguxez/.hermes/cache/scratch/at-agents/proj\n\nQuick safety check: Is this a project you created or one you trust? (Like your own code, a well-known open source project,"), "{}", asked.text);
        assert_eq!(actions(&asked, &Answer::Pick(1)), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
    }

    #[test]
    fn idle_and_working_screens_ask_nothing() {
        for name in ["idle", "queued", "interrupted", "working-thinking", "working-streaming", "working-with-dock", "subagents-two"] {
            assert!(read(&fixture(name)).is_none(), "{name}");
        }
    }

    #[test]
    fn a_plain_yes_no_is_an_approval() {
        let screen = "────────────────────\n Edit file\n Do you want to make this edit?\n ❯ 1. Yes\n   2. No\n\n Esc to cancel";
        let asked = read(screen).expect("an approval");
        assert_eq!(asked.kind, QuestionKind::Approve { command: None });
        assert_eq!(actions(&asked, &Answer::Deny), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Allow), Ok(vec![keys(&["enter"])]));
    }

    #[test]
    fn an_ask_with_no_list_it_knows_goes_to_raw() {
        let asked = read("──────────\n Something new\n [ ] a\n\n Esc to cancel").expect("an ask");
        assert_eq!(asked.kind, QuestionKind::Unreadable { tail: vec!["──────────".into(), " Something new".into(), " [ ] a".into(), " Esc to cancel".into()] });
        assert_eq!(actions(&asked, &Answer::Pick(0)), Err(AnswerError::Mismatch));
    }

    #[test]
    fn multi_line_prompts_go_as_one_paste() {
        assert_eq!(prompt("a\nb")[0], KeyAction::Paste("a\nb".into()));
        assert_eq!(prompt("ab")[0], KeyAction::Text("ab".into()));
    }
}
