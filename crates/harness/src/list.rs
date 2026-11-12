//! A cursor list: the picker Claude Code and Codex draw for approvals, trust
//! prompts and questions. One row carries the cursor glyph (`❯`, `›`), the
//! others line up under it, numbered (`2. Yes, proceed`) or not. Some pickers
//! confirm on a digit and some only move the cursor on one, so an answer walks
//! the cursor with arrows, which only ever move it, and then presses Enter.

use std::time::Duration;

use crate::KeyAction;

/// The rows of one list, top to bottom, and where the cursor sits.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CursorList {
    /// Each row's label, without the cursor glyph or its number.
    pub rows: Vec<String>,
    pub cursor: usize,
    /// Screen line of the first row, so a reader can take the lines above it as the question.
    pub first_line: usize,
}

impl CursorList {
    /// Arrows from the cursor to `row`, a pause for the harness to redraw, then Enter.
    pub fn choose(&self, row: usize) -> Vec<KeyAction> {
        let mut actions = self.walk(row);
        actions.push(KeyAction::Keys(vec!["enter".to_owned()]));
        actions
    }

    /// Arrows from the cursor to `row`, then the pause; no Enter.
    pub fn walk(&self, row: usize) -> Vec<KeyAction> {
        let (key, steps) = if row >= self.cursor { ("down", row - self.cursor) } else { ("up", self.cursor - row) };
        let mut actions = Vec::new();
        if steps > 0 {
            actions.push(KeyAction::Keys(vec![key.to_owned(); steps]));
            actions.push(KeyAction::Wait(REDRAW));
        }
        actions
    }
}

/// Long enough for an Ink or ratatui list to move its cursor before Enter lands.
pub const REDRAW: Duration = Duration::from_millis(250);

/// The list whose cursor row is the last line in `lines[top..bottom]` that
/// starts with one of `glyphs` and a space. Numbered rows are every line in
/// the range whose text starts `N. `; unnumbered rows are the unbroken run of
/// lines around the cursor that start at the cursor row's label column.
pub fn read(lines: &[String], top: usize, bottom: usize, glyphs: &[char]) -> Option<CursorList> {
    let bottom = bottom.min(lines.len());
    let cursor_line = (top..bottom).rev().find(|&at| cursor_label(&lines[at], glyphs).is_some())?;
    let (column, label) = cursor_label(&lines[cursor_line], glyphs)?;
    if numbered(label).is_some() {
        let rows: Vec<(usize, String)> = (top..bottom)
            .filter_map(|at| {
                let text = row_text(&lines[at], glyphs);
                numbered(text).map(|label| (at, label.to_owned()))
            })
            .collect();
        let cursor = rows.iter().position(|(at, _)| *at == cursor_line)?;
        let first_line = rows.first()?.0;
        return Some(CursorList { rows: rows.into_iter().map(|(_, label)| label).collect(), cursor, first_line });
    }
    let in_run = |at: usize| {
        let line = &lines[at];
        let starts = line.chars().take(column).all(|c| c == ' ' || glyphs.contains(&c));
        let rest: String = line.chars().skip(column).collect();
        starts && rest.chars().next().is_some_and(|c| c != ' ')
    };
    let first_line = (top..cursor_line).rev().take_while(|&at| in_run(at)).last().unwrap_or(cursor_line);
    let last_line = (cursor_line + 1..bottom).take_while(|&at| in_run(at)).last().unwrap_or(cursor_line);
    let rows: Vec<String> =
        (first_line..=last_line).map(|at| lines[at].chars().skip(column).collect::<String>().trim().to_owned()).collect();
    Some(CursorList { rows, cursor: cursor_line - first_line, first_line })
}

/// The label column and text of a line that starts with a cursor glyph.
fn cursor_label<'a>(line: &'a str, glyphs: &[char]) -> Option<(usize, &'a str)> {
    let trimmed = line.trim_start();
    let glyph = trimmed.chars().next().filter(|c| glyphs.contains(c))?;
    let after = trimmed[glyph.len_utf8()..].strip_prefix(' ')?;
    let label = after.trim_start();
    if label.is_empty() {
        return None;
    }
    let column = line.chars().count() - label.chars().count();
    Some((column, label))
}

/// A line's text without leading blanks or a cursor glyph.
fn row_text<'a>(line: &'a str, glyphs: &[char]) -> &'a str {
    let trimmed = line.trim_start();
    match trimmed.chars().next() {
        Some(glyph) if glyphs.contains(&glyph) => trimmed[glyph.len_utf8()..].trim_start(),
        _ => trimmed,
    }
}

/// `label` of a `N. label` row.
fn numbered(text: &str) -> Option<&str> {
    let digits = text.chars().take_while(char::is_ascii_digit).count();
    if digits == 0 {
        return None;
    }
    let label = text[digits..].strip_prefix(". ")?.trim();
    (!label.is_empty()).then_some(label)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lines(text: &str) -> Vec<String> {
        text.lines().map(str::to_owned).collect()
    }

    #[test]
    fn numbered_rows_skip_their_description_lines() {
        let screen = lines("Which?\n❯ 1. Red\n     The colour red\n  2. Green\n     The colour green\n  3. Type something.");
        let list = read(&screen, 0, screen.len(), &['❯']).expect("a list");
        assert_eq!(list.rows, ["Red", "Green", "Type something."]);
        assert_eq!((list.cursor, list.first_line), (0, 1));
    }

    #[test]
    fn unnumbered_rows_are_the_run_around_the_cursor() {
        let screen = lines(" Security guide\n\n ❯ No, exit\n   Yes, I trust this folder\n\n Enter to confirm");
        let list = read(&screen, 0, screen.len(), &['❯']).expect("a list");
        assert_eq!(list.rows, ["No, exit", "Yes, I trust this folder"]);
        assert_eq!((list.cursor, list.first_line), (0, 2));
    }

    #[test]
    fn a_bare_glyph_is_not_a_cursor_row() {
        let screen = lines("❯\n  1. not a list");
        assert!(read(&screen, 0, screen.len(), &['❯']).is_none());
    }

    #[test]
    fn walking_moves_by_arrows_then_enters() {
        let list = CursorList { rows: vec!["a".into(), "b".into(), "c".into()], cursor: 2, first_line: 0 };
        assert_eq!(
            list.choose(0),
            vec![KeyAction::Keys(vec!["up".into(), "up".into()]), KeyAction::Wait(REDRAW), KeyAction::Keys(vec!["enter".into()])]
        );
        assert_eq!(list.choose(2), vec![KeyAction::Keys(vec!["enter".into()])]);
    }
}
