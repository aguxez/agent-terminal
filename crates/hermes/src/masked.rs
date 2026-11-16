//! Masked prompts: the sudo password, a secret for an env var, a password
//! manager's master password, a saved login, a one-time code. The TUI draws
//! each as an icon line, an optional hint, and a masked field (`MaskedPrompt`
//! in `ui-tui/.../maskedPrompt.tsx`, wording from `i18n/en/secure.ts`):
//!
//! ```text
//!  🔐 sudo password required
//!  >
//! ```
//!
//! The classic CLI swaps its prompt symbol for the icon instead (`🔐 ❯`). Both
//! read as `Secret`, naming what is needed where the wording says it. The
//! answer is typed into the field like any reply; it is never echoed.

use at_harness::approval::Ask;
use at_proto::QuestionKind;

use crate::{Asked, Front};

const ICONS: [char; 3] = ['🔐', '🔑', '🔢'];

pub(crate) fn read(lines: &[String]) -> Option<Asked> {
    tui(lines).or_else(|| cli(lines))
}

fn tui(lines: &[String]) -> Option<Asked> {
    let field = lines.iter().rposition(|line| line.trim() == ">" || line.trim_start().starts_with("> "))?;
    let label = (field.saturating_sub(2)..field).find(|at| starts_with_icon(&lines[*at]))?;
    let prompt: Vec<String> = lines[label..field].iter().map(|line| line.trim().to_owned()).collect();
    Some(secret(prompt, Front::Tui { multi: false }))
}

fn cli(lines: &[String]) -> Option<Asked> {
    let at = lines.iter().rposition(|line| {
        let text = line.trim();
        starts_with_icon(text) && without_icon(text) == "❯"
    })?;
    Some(secret(vec![lines[at].trim().to_owned()], Front::Cli))
}

fn secret(lines: Vec<String>, front: Front) -> Asked {
    let first = lines.first().map(String::as_str).unwrap_or_default();
    let label = without_icon(first);
    let hint = lines.get(1).map(String::as_str).unwrap_or_default();
    let need = need(first, label, hint);
    let text = if front == Front::Cli { need.clone() } else { label.to_owned() };
    Asked { text, front, ask: Ask::Kind(QuestionKind::Secret { need, lines }) }
}

/// What the prompt asks for, as a title says it: `hermes needs <need>`.
fn need(first: &str, label: &str, hint: &str) -> String {
    let after = |prefix: &str| label.strip_prefix(prefix).map(str::trim);
    if label == "sudo password required" {
        return "your sudo password".to_owned();
    }
    if let Some(manager) = after("Unlock ").and_then(|rest| rest.strip_suffix(" for this session")) {
        return format!("your {manager} master password");
    }
    if let Some(site) = after("Save your ").and_then(|rest| rest.strip_suffix(" login")) {
        return format!("your {site} login");
    }
    if let Some(identifier) = after("Password for ") {
        return format!("the password for {identifier}");
    }
    if let Some(site) = after("Verification code for ") {
        return format!("the verification code for {site}");
    }
    if let Some(var) = hint.strip_prefix("for ").filter(|var| !var.contains(' ')) {
        return format!("a secret for {var}");
    }
    match first.trim_start().chars().next() {
        Some('🔢') => "a code",
        Some('🔑') => "a secret",
        _ => "a password",
    }
    .to_owned()
}

fn without_icon(line: &str) -> &str {
    line.trim().trim_start_matches(ICONS).trim_start_matches(['\u{fe0f}', ' '])
}

fn starts_with_icon(line: &str) -> bool {
    line.trim_start().starts_with(ICONS)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::screen;

    fn needs(screen_text: &str) -> String {
        match read(&screen::lines(screen_text)).expect("a masked prompt").kind() {
            QuestionKind::Secret { need, .. } => need,
            other => panic!("not a secret: {other:?}"),
        }
    }

    #[test]
    fn a_secret_prompt_keeps_its_hint() {
        let screen = " 🔑 OpenRouter API key\n  for OPENROUTER_API_KEY\n >\n\n ─ ready │ opus 5.5\n";
        let asked = read(&screen::lines(screen)).expect("a masked prompt");
        assert_eq!(asked.text, "OpenRouter API key");
        assert_eq!(
            asked.kind(),
            QuestionKind::Secret {
                need: "a secret for OPENROUTER_API_KEY".to_owned(),
                lines: vec!["🔑 OpenRouter API key".to_owned(), "for OPENROUTER_API_KEY".to_owned()],
            }
        );
    }

    #[test]
    fn each_prompt_names_what_it_needs() {
        assert_eq!(needs(" 🔐 sudo password required\n >\n"), "your sudo password");
        assert_eq!(needs(" 🔐 Unlock Bitwarden for this session\n  master password · hidden\n >\n"), "your Bitwarden master password");
        assert_eq!(needs(" 🔑 Save your github.com login\n  email or username\n >\n"), "your github.com login");
        assert_eq!(needs(" 🔑 Password for me@x.dev\n  hidden\n >\n"), "the password for me@x.dev");
        assert_eq!(needs(" 🔢 Verification code for github.com\n  typed into the page only\n >\n"), "the verification code for github.com");
        assert_eq!(needs(" 🔐 Contraseña de sudo\n >\n"), "a password");
    }

    #[test]
    fn the_cli_icon_prompt_is_a_secret() {
        let screen = "  $ sudo -v\n\n🔐 ❯\n";
        let asked = read(&screen::lines(screen)).expect("a masked prompt");
        assert_eq!(asked.kind(), QuestionKind::Secret { need: "a password".to_owned(), lines: vec!["🔐 ❯".to_owned()] });
        assert_eq!(asked.front, Front::Cli);
    }

    #[test]
    fn a_clarify_text_field_is_not_masked() {
        let screen = " ask 1 question\n ▸ Name the release?\n   >\n 0/1 answered · Esc back\n";
        assert!(read(&screen::lines(screen)).is_none());
    }
}
