//! Reading a classic-CLI Hermes panel out of the bottom of a pane.
//!
//! The classic CLI draws a boxed overlay while it waits: the dangerous-command approval
//! (title row inside an all-dash box, then the command, then numbered choices)
//! and the clarify panel (title inlined in the top rule, `▸` question, numbered
//! choices plus an `Other` row). Both are repainted under a live prompt whose
//! icon names the state, so a box with no live icon or hint line under it is
//! history from an answered prompt, not a question.

use at_harness::approval::{Approval, Ask, Row};
use at_harness::choices::Choices;
use at_proto::QuestionKind;

use crate::{Asked, Front};

/// Icon Hermes puts on the prompt line while it waits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Icon {
    Approval,
    ClarifyChoice,
    ClarifyText,
}

/// Hint Hermes prints under the panel while it waits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Hint {
    Approval,
    ClarifyChoice,
    ClarifyText,
}

struct Panel {
    /// Box rows, left padding kept, right padding trimmed.
    rows: Vec<String>,
    /// Title inlined in the top rule; only the clarify panel has one.
    title: Option<String>,
    icon: Option<Icon>,
    hint: Option<Hint>,
}

/// The question of the last live panel on the screen, if any.
pub(crate) fn read(lines: &[String]) -> Option<Asked> {
    question(&find(lines)?)
}

fn find(lines: &[String]) -> Option<Panel> {
    let bottom = lines.iter().rposition(|line| line.trim_start().starts_with('╰'))?;
    let top = lines[..bottom].iter().rposition(|line| line.trim_start().starts_with('╭'))?;
    let rows: Vec<String> = lines[top + 1..bottom].iter().map(|line| cell(line).trim_end().to_owned()).collect();
    if rows.is_empty() {
        return None;
    }
    let (icon, hint, plain_prompt) = scan(&lines[bottom + 1..]);
    let live = match (icon, plain_prompt) {
        (Some(_), _) => true,
        // The normal prompt is back under the box: the panel is history.
        (None, true) => false,
        (None, false) => hint.is_some(),
    };
    if !live {
        return None;
    }
    Some(Panel {
        rows,
        title: inline_title(&lines[top]),
        icon,
        hint,
    })
}

fn question(panel: &Panel) -> Option<Asked> {
    match panel.title {
        Some(_) => clarify(panel),
        None => approval(panel),
    }
}

fn approval(panel: &Panel) -> Option<Asked> {
    let choices = choices(&panel.rows);
    if choices.len() < 2 {
        return None;
    }
    let command = command(panel);
    let text = match &command {
        Some(command) => format!("Run this command?\n\n{command}"),
        None => "Run this command?".to_owned(),
    };
    Some(approval_box(text, choices, command, Front::Cli))
}

fn clarify(panel: &Panel) -> Option<Asked> {
    let text = active_question(&panel.rows)?;
    let choices = choices(&panel.rows);
    let typing = matches!(panel.hint, Some(Hint::ClarifyText))
        || matches!(panel.icon, Some(Icon::ClarifyText))
        || choices.last().is_some_and(|(_, label)| is_other_typing(label));
    let ask = if typing || choices.is_empty() {
        Ask::Kind(QuestionKind::Text)
    } else {
        Ask::Choose(choices)
    };
    Some(Asked { text, front: Front::Cli, ask })
}

/// An approval box's rows in the shared approval shape (decision AM); `Show
/// full command` is none of them, so that box stays a choice.
pub(crate) fn approval_box(text: String, choices: Choices, command: Option<String>, front: Front) -> Asked {
    let ask = match Approval::read(choices.labels(), approval_row) {
        Some(approval) => Ask::Approve { approval, choices, command },
        None => Ask::Choose(choices),
    };
    Asked { text, front, ask }
}

pub(crate) fn approval_row(label: &str) -> Option<Row> {
    match choice_kind(label)? {
        ChoiceKind::AllowOnce => Some(Row::Once),
        ChoiceKind::AllowSession | ChoiceKind::AllowAlways => Some(Row::More),
        ChoiceKind::Deny => Some(Row::Deny),
        ChoiceKind::View | ChoiceKind::Other => None,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ChoiceKind {
    AllowOnce,
    AllowSession,
    AllowAlways,
    Deny,
    View,
    Other,
}

fn choice_kind(label: &str) -> Option<ChoiceKind> {
    let mut text = label.trim().to_lowercase();
    for suffix in [" (recommended)", " (default)"] {
        if let Some(stripped) = text.strip_suffix(suffix) {
            text = stripped.to_owned();
        }
    }
    let text = text.trim();
    if text.starts_with("allow once") {
        Some(ChoiceKind::AllowOnce)
    } else if text.starts_with("allow for this session") || text.starts_with("allow this session") {
        Some(ChoiceKind::AllowSession)
    } else if text.starts_with("add to permanent allowlist") || text.starts_with("always allow") {
        Some(ChoiceKind::AllowAlways)
    } else if text.starts_with("deny") {
        Some(ChoiceKind::Deny)
    } else if text.starts_with("show full command") {
        Some(ChoiceKind::View)
    } else if text.starts_with("other") {
        Some(ChoiceKind::Other)
    } else {
        None
    }
}

fn is_other_typing(label: &str) -> bool {
    label.to_lowercase().contains("type below")
}

/// The numbered rows, with wrapped continuations folded back onto their
/// label, each with the number the panel painted beside it.
pub(crate) fn choices(rows: &[String]) -> Choices {
    let mut out: Vec<(u16, String)> = Vec::new();
    let mut open = false;
    for row in rows {
        if let Some((number, label)) = option_start(row) {
            out.push((number, label.to_owned()));
            open = true;
            continue;
        }
        if !open {
            continue;
        }
        let trimmed = row.trim();
        if trimmed.is_empty() || question_marker(trimmed).is_some() {
            open = false;
            continue;
        }
        if let Some((_, last)) = out.last_mut() {
            last.push(' ');
            last.push_str(trimmed);
        }
    }
    Choices::new(out.into_iter().map(|(number, label)| (usize::from(number), label)))
}

/// The command rows of an approval panel, unwrapped, or nothing when absent.
fn command(panel: &Panel) -> Option<String> {
    let first_choice = panel.rows.iter().position(|row| option_start(row).is_some())?;
    let parts: Vec<&str> = panel.rows[1..first_choice]
        .iter()
        .map(|row| row.trim())
        .filter(|row| !row.is_empty())
        .collect();
    if parts.is_empty() {
        None
    } else {
        Some(join(&parts))
    }
}

/// Re-joins rows the panel wrapped.
///
/// Where a row broke is lost after the panel pads it, so this reads the break
/// from the text: a row ending on a hyphen or slash was cut inside a path or
/// flag (`hermes-` + `capture/appr/t`), anything else broke at a space.
pub(crate) fn join(rows: &[&str]) -> String {
    let mut out = String::new();
    for (index, row) in rows.iter().enumerate() {
        if index > 0 {
            let previous = rows[index - 1];
            if !(previous.ends_with('-') || previous.ends_with('/')) {
                out.push(' ');
            }
        }
        out.push_str(row);
    }
    out
}

fn active_question(rows: &[String]) -> Option<String> {
    let start = rows.iter().position(|row| row.trim_start().starts_with('▸'))?;
    let mut parts = vec![rows[start].trim().trim_start_matches('▸').trim()];
    for row in &rows[start + 1..] {
        if option_start(row).is_some() || !row.starts_with(' ') {
            break;
        }
        let trimmed = row.trim();
        if trimmed.is_empty() || question_marker(trimmed).is_some() || is_guidance(trimmed) {
            break;
        }
        parts.push(trimmed);
    }
    let text = parts.join(" ");
    if text.is_empty() {
        None
    } else {
        Some(text)
    }
}

/// The clarify panel's "type your answer below" row under an open question.
fn is_guidance(row: &str) -> bool {
    row.to_lowercase().starts_with("type your answer")
}

/// `▸` active, `✓` answered, `·` pending: a question block, not a choice.
fn question_marker(row: &str) -> Option<char> {
    ['▸', '✓', '·'].into_iter().find(|marker| row.starts_with(*marker))
}

/// The number and label of a numbered row: `❯ 1. Allow once`, `▸ 1. red`,
/// `[2] Yes`, `  3. Other`.
pub(crate) fn option_start(row: &str) -> Option<(u16, &str)> {
    let mut text = row.trim_start();
    if let Some(rest) = text.strip_prefix('❯').or_else(|| text.strip_prefix('▸')) {
        text = rest.trim_start();
    }
    for checkbox in ["[x] ", "[ ] "] {
        if let Some(rest) = text.strip_prefix(checkbox) {
            text = rest;
        }
    }
    if let Some(rest) = text.strip_prefix('[') {
        let (number, tail) = rest.split_once(']')?;
        let number = number.trim().parse::<u16>().ok()?;
        let label = tail.trim_start();
        return if label.is_empty() { None } else { Some((number, label.trim_end())) };
    }
    let digits = text.chars().take_while(char::is_ascii_digit).count();
    if digits == 0 || digits > 2 {
        return None;
    }
    let (number, tail) = text.split_at(digits);
    let number = number.parse::<u16>().ok()?;
    let rest = tail.strip_prefix('.')?;
    let label = rest.strip_prefix(' ').unwrap_or(rest);
    if label.is_empty() {
        None
    } else {
        Some((number, label.trim_end()))
    }
}

/// One box row without its borders and the single pad space inside them.
fn cell(line: &str) -> &str {
    let body = line.strip_prefix('│').unwrap_or(line);
    let body = body.strip_suffix('│').unwrap_or(body);
    body.strip_prefix(' ').unwrap_or(body)
}

fn inline_title(top: &str) -> Option<String> {
    let inner = top.trim_start().strip_prefix('╭')?;
    let inner = inner.strip_suffix('╮').unwrap_or(inner);
    let title: String = inner.chars().filter(|c| *c != '─').collect();
    let title = title.trim();
    if title.is_empty() {
        None
    } else {
        Some(title.to_owned())
    }
}

fn scan(after: &[String]) -> (Option<Icon>, Option<Hint>, bool) {
    let mut icon = None;
    let mut hint = None;
    let mut plain_prompt = false;
    for line in after.iter().take(8) {
        icon = icon.or_else(|| icon_of(line));
        hint = hint.or_else(|| hint_of(line));
        plain_prompt |= line.trim() == "❯";
    }
    (icon, hint, plain_prompt)
}

fn icon_of(line: &str) -> Option<Icon> {
    let text = line.trim();
    let (icon, rest) = if let Some(rest) = text.strip_prefix('⚠') {
        (Icon::Approval, rest)
    } else if let Some(rest) = text.strip_prefix('?') {
        (Icon::ClarifyChoice, rest)
    } else {
        (Icon::ClarifyText, text.strip_prefix('✎')?)
    };
    let rest = rest.trim_start_matches(['\u{fe0f}', ' ']);
    if rest.is_empty() || rest == "❯" {
        Some(icon)
    } else {
        None
    }
}

fn hint_of(line: &str) -> Option<Hint> {
    let text = line.trim().to_lowercase();
    if text.starts_with("↑/↓ to select, enter to confirm") {
        Some(Hint::Approval)
    } else if text.starts_with("↑/↓ to select, enter to lock") {
        Some(Hint::ClarifyChoice)
    } else if text.starts_with("type your answer") {
        Some(Hint::ClarifyText)
    } else {
        None
    }
}
