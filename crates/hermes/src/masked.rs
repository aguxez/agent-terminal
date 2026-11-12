//! Prompts the phone must not answer: the sudo password, a secret for an env
//! var, a password manager's master password, a saved login, a one-time code.
//! The TUI draws each as an icon line, an optional hint, and a masked field
//! (`MaskedPrompt` in `ui-tui/.../maskedPrompt.tsx`):
//!
//! ```text
//!  🔐 sudo password required
//!  >
//! ```
//!
//! The classic CLI swaps its prompt symbol for the icon instead (`🔐 ❯`). Both
//! read as `Unreadable` with the prompt's own lines, so the phone points at
//! the raw view and a secret never crosses the gateway.

use at_proto::QuestionKind;

use crate::{Asked, Front};

const ICONS: [char; 3] = ['🔐', '🔑', '🔢'];

pub(crate) fn read(lines: &[String]) -> Option<Asked> {
    tui(lines).or_else(|| cli(lines))
}

fn tui(lines: &[String]) -> Option<Asked> {
    let field = lines.iter().rposition(|line| line.trim() == ">" || line.trim_start().starts_with("> "))?;
    let label = (field.saturating_sub(2)..field).find(|at| starts_with_icon(&lines[*at]))?;
    let tail: Vec<String> = lines[label..field].iter().map(|line| line.trim().to_owned()).collect();
    Some(unreadable(tail, Front::Tui { multi: false }))
}

fn cli(lines: &[String]) -> Option<Asked> {
    let prompt = lines.iter().rposition(|line| {
        let text = line.trim();
        starts_with_icon(text) && text.trim_start_matches(ICONS).trim_start_matches(['\u{fe0f}', ' ']) == "❯"
    })?;
    let mut tail: Vec<String> = lines[..=prompt]
        .iter()
        .rev()
        .map(|line| line.trim())
        .filter(|line| !line.is_empty())
        .take(4)
        .map(str::to_owned)
        .collect();
    tail.reverse();
    Some(unreadable(tail, Front::Cli))
}

fn unreadable(tail: Vec<String>, front: Front) -> Asked {
    let text = tail.first().map(|line| line.trim_start_matches(ICONS).trim().to_owned()).unwrap_or_default();
    Asked { text, kind: QuestionKind::Unreadable { tail }, front }
}

fn starts_with_icon(line: &str) -> bool {
    line.trim_start().starts_with(ICONS)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::screen;

    #[test]
    fn a_secret_prompt_keeps_its_hint() {
        let screen = " 🔑 OpenRouter API key\n  for OPENROUTER_API_KEY\n >\n\n ─ ready │ opus 5.5\n";
        let asked = read(&screen::lines(screen)).expect("a masked prompt");
        assert_eq!(asked.text, "OpenRouter API key");
        assert_eq!(
            asked.kind,
            QuestionKind::Unreadable { tail: vec!["🔑 OpenRouter API key".to_owned(), "for OPENROUTER_API_KEY".to_owned()] }
        );
    }

    #[test]
    fn the_cli_icon_prompt_is_unreadable() {
        let screen = "  $ sudo -v\n\n🔐 ❯\n";
        let asked = read(&screen::lines(screen)).expect("a masked prompt");
        assert!(matches!(asked.kind, QuestionKind::Unreadable { .. }));
        assert_eq!(asked.front, Front::Cli);
    }

    #[test]
    fn a_clarify_text_field_is_not_masked() {
        let screen = " ask 1 question\n ▸ Name the release?\n   >\n 0/1 answered · Esc back\n";
        assert!(read(&screen::lines(screen)).is_none());
    }
}
