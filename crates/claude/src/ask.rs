//! Claude Code's asks: a cursor list (`❯`) between a full-width rule and a
//! footer that ends in `Esc to cancel`. Tool approvals put the command between
//! dashed `╌` rules and end with `No`; `AskUserQuestion` lists the choices,
//! then `Type something.` (free text typed on that row), then, under a second
//! rule, `Chat about this`, which the phone does not offer. The folder trust
//! prompt is the same list without numbers.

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

const CURSOR: [char; 1] = ['❯'];
const TYPE_ROW: &str = "Type something.";
const CHAT_ROW: &str = "Chat about this";

pub(crate) fn read(screen_text: &str) -> Option<Asked> {
    let lines = crate::subagents::without_dock(screen::lines(screen_text));
    let (footer, said) = footer(&lines)?;
    let rules: Vec<usize> = (0..footer).filter(|&at| is_rule(&lines[at], '─')).collect();
    let tops = rules.iter().rev().map(|rule| rule + 1).chain(std::iter::once(0));
    let Some((top, list)) = tops.into_iter().find_map(|top| Some((top, list::read(&lines, top, footer, &CURSOR)?))) else {
        return Some(unreadable(&lines, footer));
    };
    // `AskUserQuestion` lists say `Enter to select`; approvals and the trust prompt do not.
    let not_a_question = !said.contains("Enter to select");
    // A multi-select ticks rows and confirms on a `Submit` row; the phone
    // cannot drive that, so the user answers it in raw.
    if list.rows.iter().any(|row| is_checkbox(row)) {
        return Some(unreadable(&lines, footer));
    }
    let mut list = list;
    if !is_numbered(&lines[list.first_line]) {
        list = unwrapped(list);
    }
    // Approval choices have no descriptions under them, so their wrapped rows
    // are the label's own; a question's description rows sit at the same
    // column and cannot be told apart, so its labels keep their first row.
    if not_a_question {
        list.rows = wrapped_labels(&lines[list.first_line..footer], &list.rows);
    }
    // The phone's choices are the rows it can pick; `Chat about this` moves
    // the ask along without answering it, so it is not one.
    let offered = Choices::skipping(&list.rows, CHAT_ROW);
    let (text, command) = heading(&lines[top..list.first_line], text::width(&lines));
    // Read over every row: one the reader does not know (`Chat about this`)
    // keeps the list a choice rather than hiding it behind Allow / Deny.
    let approval = if not_a_question && (is_yes_no(offered.labels()) || text.contains("Do you want to")) {
        Approval::read(&list.rows, approval_row)
    } else {
        None
    };
    // With the cursor on `Type something.` keys type into that row, so the
    // phone shows a reply field, as Hermes does once `Other` opens.
    let ask = if list.rows.get(list.cursor).is_some_and(|row| row == TYPE_ROW) {
        Ask::Kind(QuestionKind::Text)
    } else if let Some(approval) = approval {
        Ask::Approve { approval, choices: Choices::rows(&list.rows), command }
    } else {
        Ask::Choose(offered)
    };
    Some(Asked { text, list, ask })
}

/// The first row of the footer, the screen's last paragraph, which names
/// `Esc to cancel`, and what it says: below ~48 columns Ink wraps it over two
/// or three rows.
fn footer(lines: &[String]) -> Option<(usize, String)> {
    let last = lines.iter().rposition(|line| !line.trim().is_empty())?;
    let first = lines[..=last].iter().rposition(|line| line.trim().is_empty()).map_or(0, |blank| blank + 1);
    let said = paragraph(lines, first);
    (last - first < 4 && said.contains("Esc to cancel")).then_some((first, said))
}

/// The paragraph that starts at `first`, its rows joined by spaces.
fn paragraph(lines: &[String], first: usize) -> String {
    lines[first..].iter().take_while(|line| !line.trim().is_empty()).map(|line| line.trim()).collect::<Vec<_>>().join(" ")
}

fn is_checkbox(label: &str) -> bool {
    ["[ ] ", "[✔] ", "[x] ", "[X] "].iter().any(|box_| label.starts_with(box_))
}

/// Each numbered row's label with the rows it wrapped onto.
fn wrapped_labels(lines: &[String], rows: &[String]) -> Vec<String> {
    let mut labels: Vec<String> = Vec::new();
    for line in lines {
        let text = line.trim_start().trim_start_matches(CURSOR).trim();
        if text.is_empty() {
            continue;
        }
        match rows.get(labels.len()) {
            Some(row) if is_number_prefix(text, row) => labels.push(row.clone()),
            _ => match labels.last_mut() {
                Some(label) => {
                    // A path cut at the last column carries on without a space.
                    if !label.ends_with('/') {
                        label.push(' ');
                    }
                    label.push_str(text);
                }
                None => return rows.to_vec(),
            },
        }
    }
    if labels.len() == rows.len() {
        labels
    } else {
        rows.to_vec()
    }
}

/// Whether `text` is `N. <row>`.
fn is_number_prefix(text: &str, row: &str) -> bool {
    text.strip_suffix(row)
        .and_then(|prefix| prefix.trim_end().strip_suffix('.'))
        .is_some_and(|number| !number.is_empty() && number.bytes().all(|byte| byte.is_ascii_digit()))
}

fn is_numbered(line: &str) -> bool {
    let text = line.trim_start().trim_start_matches(CURSOR).trim_start();
    let digits = text.bytes().take_while(u8::is_ascii_digit).count();
    digits > 0 && text[digits..].starts_with(". ")
}

/// An unnumbered list (the trust prompt) wraps a label onto a row at the same
/// column, which reads as one more choice. Claude's labels there start with a
/// capital, so a row that starts in lower case continues the one above; the
/// cursor counts choices, not rows.
fn unwrapped(list: CursorList) -> CursorList {
    let mut rows: Vec<String> = Vec::new();
    let mut cursor = list.cursor;
    for (index, row) in list.rows.into_iter().enumerate() {
        match rows.last_mut() {
            Some(label) if row.chars().next().is_some_and(char::is_lowercase) => {
                label.push(' ');
                label.push_str(&row);
                if index < list.cursor {
                    cursor -= 1;
                }
            }
            _ => rows.push(row),
        }
    }
    CursorList { rows, cursor, first_line: list.first_line }
}

/// A footer with no list above it this reader knows: the user answers in raw.
fn unreadable(lines: &[String], footer: usize) -> Asked {
    let tail = text::tail(lines, footer, 8);
    let list = CursorList { rows: Vec::new(), cursor: 0, first_line: footer };
    Asked { text: String::new(), list, ask: Ask::Kind(QuestionKind::Unreadable { tail }) }
}

/// The lines above the list as the question, and the command between `╌` rules.
/// A question that wraps carries a `│ ` gutter on each row, and so does a
/// multi-line command; both are dropped with it.
fn heading(lines: &[String], width: usize) -> (String, Option<String>) {
    let lines: Vec<String> = lines.iter().map(|line| without_gutter(line)).collect();
    let dashed: Vec<usize> = (0..lines.len()).filter(|&at| is_rule(&lines[at], '╌')).collect();
    let command = match dashed.as_slice() {
        [open, close, ..] => {
            let body: Vec<&str> = lines[open + 1..*close].iter().map(|line| line.trim()).filter(|line| !line.is_empty()).collect();
            (!body.is_empty()).then(|| body.join("\n"))
        }
        _ => None,
    };
    let tip = tip_rows(&lines);
    let kept: Vec<&str> = lines
        .iter()
        .enumerate()
        .filter(|(at, line)| {
            let text = line.trim();
            !tip.contains(at) && !is_rule(line, '╌') && !text.starts_with('☐') && !text.starts_with('☒') && !is_tab_bar(text)
        })
        .map(|(_, line)| line.as_str())
        .collect();
    (text::prose(&kept, width, 12), command)
}

fn without_gutter(line: &str) -> String {
    let text = line.trim_start();
    match text.strip_prefix('│') {
        Some(rest) => format!(" {}", rest.strip_prefix(' ').unwrap_or(rest)),
        None => line.to_owned(),
    }
}

/// A batch's question tabs: `←  ☐ Branch  ☐ Checks  ✔ Submit  →`.
fn is_tab_bar(text: &str) -> bool {
    text.starts_with('←') && text.ends_with('→')
}

/// The rows of the `Tip:` paragraph, which wraps on narrow panes and ends on
/// `below` (`… choose "switch to auto mode" below`).
fn tip_rows(lines: &[String]) -> Vec<usize> {
    let Some(start) = lines.iter().position(|line| line.trim().starts_with("Tip:")) else { return Vec::new() };
    let mut joined = String::new();
    for (offset, line) in lines[start..].iter().take(4).enumerate() {
        joined.push_str(line.trim());
        if joined.ends_with("below") {
            return (start..=start + offset).collect();
        }
        joined.push(' ');
    }
    vec![start]
}

fn is_rule(line: &str, glyph: char) -> bool {
    let text = line.trim();
    text.chars().count() >= 10 && text.chars().all(|c| c == glyph)
}

fn is_yes_no(options: &[String]) -> bool {
    matches!(options, [yes, no] if yes == "Yes" && no == "No")
}

/// A tool approval's rows (decision AM): `Yes`, the `Yes, and …` ways to
/// allow (don't ask again for …, switch to auto mode), `No`.
fn approval_row(label: &str) -> Option<Row> {
    match label {
        "Yes" => Some(Row::Once),
        other if other.starts_with("Yes, and ") => Some(Row::More),
        other if denies(other) => Some(Row::Deny),
        _ => None,
    }
}

/// Claude's deny row and what a pane too narrow for the list leaves of it:
/// `No`, `No, …`, and a cut word painted over it (`Nor you`, `Nossion
/// (shift+tab)`). A row that opens a word of its own after `No` (`Not now`)
/// is a different row, so the list stays a choice and keeps showing it.
fn denies(label: &str) -> bool {
    let Some(rest) = label.strip_prefix("No") else { return false };
    rest.is_empty() || rest.starts_with(',') || !rest.starts_with("t ")
}

pub(crate) fn actions(asked: &Asked, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
    match (&asked.ask, answer) {
        (Ask::Approve { approval, choices, .. }, _) => Ok(asked.list.choose(approval.pick(answer, choices)?)),
        (Ask::Choose(choices), Answer::Pick(index)) => {
            let (row, label) = choices.choice(usize::from(*index)).ok_or(AnswerError::Mismatch)?;
            // The free-text row takes its answer as typing; picked bare, it only gets the cursor.
            if label == TYPE_ROW {
                return Ok(asked.list.walk(row));
            }
            Ok(asked.list.choose(row))
        }
        (Ask::Choose(choices), Answer::Reply(reply)) => {
            let row = choices.pick_of(TYPE_ROW).ok_or(AnswerError::Mismatch)?;
            let mut actions = asked.list.walk(row);
            actions.extend(prompt(reply));
            Ok(actions)
        }
        // The cursor sits on `Type something.` already, so keys type into it.
        (Ask::Kind(QuestionKind::Text), Answer::Reply(reply)) => Ok(prompt(reply)),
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
    fn a_tool_approval_is_an_approval_with_its_other_ways_to_allow() {
        let asked = read(&fixture("approval")).expect("an approval");
        let QuestionKind::Approve { command, more } = asked.kind() else { panic!("{:?}", asked.kind()) };
        assert_eq!(command, Some("curl -sI https://example.com | head -1".to_owned()));
        assert_eq!(more.len(), 2);
        assert!(more[0].starts_with("Yes, and don"), "{more:?}");
        assert!(more[1].starts_with("Yes, and switch to auto mode"), "{more:?}");
        assert_eq!(
            asked.text,
            "Bash command\nFetch HTTP status line from example.com\ncurl -sI https://example.com | head -1\nThis command requires approval\n\nDo you want to proceed?"
        );
        assert_eq!(actions(&asked, &Answer::Deny), Ok(vec![keys(&["down", "down", "down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Allow), Ok(vec![keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Pick(1)), Ok(vec![keys(&["down", "down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Pick(2)), Err(AnswerError::Mismatch));
    }

    #[test]
    fn ask_user_question_lists_choices_and_the_free_text_row_but_not_chat() {
        let asked = read(&fixture("ask")).expect("a question");
        assert_eq!(asked.text, "Which colour do you prefer?");
        assert_eq!(asked.kind(), QuestionKind::Choose { options: vec!["Red".into(), "Green".into(), "Blue".into(), TYPE_ROW.into()] });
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
        let asked = read(&fixture("ask-type-row").replace("  2. Pear", "❯ 2. Pear").replace("❯ 3. Type", "  3. Type")).expect("a question");
        assert_eq!(asked.list.cursor, 1);
        assert_eq!(actions(&asked, &Answer::Pick(0)), Ok(vec![keys(&["up"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
    }

    /// Picking `Type something.` only walks the cursor there; the next read
    /// must give the phone a field, or the user cannot type the answer.
    #[test]
    fn the_cursor_on_the_free_text_row_asks_for_text() {
        let choose = read(&fixture("ask")).expect("a question");
        assert_eq!(actions(&choose, &Answer::Pick(3)), Ok(vec![keys(&["down", "down", "down"]), KeyAction::Wait(REDRAW)]));

        let asked = read(&fixture("ask-type-row")).expect("a question");
        assert_eq!(asked.text, "Which fruit do you prefer?");
        assert_eq!(asked.kind(), QuestionKind::Text);
        assert_eq!(
            actions(&asked, &Answer::Reply("mango".into())),
            Ok(vec![KeyAction::Text("mango".into()), KeyAction::Wait(REDRAW), keys(&["enter"])])
        );
        assert_eq!(actions(&asked, &Answer::Pick(0)), Err(AnswerError::Mismatch));
    }

    #[test]
    fn folder_trust_is_an_unnumbered_list() {
        let asked = read(&fixture("trust")).expect("the trust prompt");
        assert_eq!(asked.kind(), QuestionKind::Choose { options: vec!["No, exit".into(), "Yes, I trust this folder".into()] });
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
        assert_eq!(asked.kind(), QuestionKind::Approve { command: None, more: Vec::new() });
        assert_eq!(actions(&asked, &Answer::Deny), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Allow), Ok(vec![keys(&["enter"])]));
    }

    /// Two options whose painted first row reads the same answer by their
    /// row, not by their words: a pick is the row it was read from.
    #[test]
    fn a_choice_with_a_twin_label_answers_by_its_row() {
        let screen = "────────────────────\n Which label?\n ❯ 1. Team\n   2. Team\n\n Esc to cancel";
        let asked = read(screen).expect("a question");
        assert_eq!(asked.kind(), QuestionKind::Choose { options: vec!["Team".into(), "Team".into()] });
        assert_eq!(actions(&asked, &Answer::Pick(1)), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
    }

    /// A row that merely starts with `No` is not a denial: only Claude's own
    /// deny wordings are, so a row the reader does not know keeps the list a
    /// choice and every row stays on the phone.
    #[test]
    fn a_no_row_that_is_not_claudes_own_keeps_the_list_a_choice() {
        let screen = "────────────────────\n Bash command\n Do you want to proceed?\n ❯ 1. Yes\n   2. Not now\n\n Esc to cancel";
        let asked = read(screen).expect("a question");
        assert_eq!(asked.kind(), QuestionKind::Choose { options: vec!["Yes".into(), "Not now".into()] });
        assert_eq!(actions(&asked, &Answer::Pick(1)), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
    }

    /// At 40 columns Claude paints a wrapped row over `No` (`4. Nor you`):
    /// the row still denies, and answers go by row.
    #[test]
    fn a_row_painted_over_no_still_denies() {
        let screen = "────────────────────\n Bash command\n Do you want to proceed?\n ❯ 1. Yes\n   2. Nor you\n\n Esc to cancel";
        let asked = read(screen).expect("an approval");
        assert_eq!(asked.kind(), QuestionKind::Approve { command: None, more: Vec::new() });
        assert_eq!(actions(&asked, &Answer::Deny), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
        assert_eq!(actions(&asked, &Answer::Allow), Ok(vec![keys(&["enter"])]));
    }

    #[test]
    fn an_ask_with_no_list_it_knows_goes_to_raw() {
        let asked = read("──────────\n Something new\n [ ] a\n\n Esc to cancel").expect("an ask");
        assert_eq!(asked.kind(), QuestionKind::Unreadable { tail: vec!["──────────".into(), " Something new".into(), " [ ] a".into(), " Esc to cancel".into()] });
        assert_eq!(actions(&asked, &Answer::Pick(0)), Err(AnswerError::Mismatch));
    }

    #[test]
    fn multi_line_prompts_go_as_one_paste() {
        assert_eq!(prompt("a\nb")[0], KeyAction::Paste("a\nb".into()));
        assert_eq!(prompt("ab")[0], KeyAction::Text("ab".into()));
    }

    /// Claude at 40 columns: the footer wraps to `… · Esc` / `to cancel`, and
    /// the question carries a `│ ` gutter on every row.
    #[test]
    fn a_question_on_a_phone_wide_pane_reads_whole() {
        let asked = read(&fixture("ask-narrow")).expect("a question");
        assert_eq!(
            asked.text,
            "Which database should the checkout service use for the new orders table in staging, given the 40 ms p99 budget?"
        );
        let QuestionKind::Choose { options } = asked.kind() else { panic!("{:?}", asked.kind()) };
        assert_eq!(options.len(), 5);
        assert_eq!(options[4], TYPE_ROW);
        assert_eq!(actions(&asked, &Answer::Pick(1)), Ok(vec![keys(&["down"]), KeyAction::Wait(REDRAW), keys(&["enter"])]));
    }

    /// Enter on a multi-select row only ticks it; answering means ticking rows
    /// and walking to `Submit`, so the ask goes to raw rather than taking a
    /// pick that would leave it open.
    #[test]
    fn a_multi_select_question_goes_to_raw() {
        let asked = read(&fixture("ask-multi")).expect("an ask");
        assert!(matches!(asked.kind(), QuestionKind::Unreadable { .. }), "{:?}", asked.kind());
        assert_eq!(actions(&asked, &Answer::Pick(0)), Err(AnswerError::Mismatch));
    }
}
