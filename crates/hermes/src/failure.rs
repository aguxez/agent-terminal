//! A turn the TUI gave up on. Whatever the provider or the cause (no key, no
//! endpoint, a refused key, a provider error), Hermes's gateway ends a failed
//! reply with one of its own closing notices, so the notice, not the reason,
//! marks the failure. The reason is the provider's or the resolver's sentence
//! and differs every time:
//!
//! ```text
//!  ❯ say hi
//!
//!  ┊  ⚠️ No usable credentials found for provider 'zai'.
//!     Set GLM_API_KEY, ZAI_API_KEY, Z_AI_API_KEY.
//!
//!     Your request was not processed. Send it again if
//!     you still want me to carry it out.
//!
//!  ─ ready │ glm 4.6         ─ …/work
//! ```
//!
//! A failure before the turn starts (credentials, endpoint) leaves nothing in
//! `state.db`; a later one leaves your row and the bare notice. Either way the
//! reason exists only on screen. The classic CLI prints failures without a
//! notice, so it is not read here.

use at_harness::Failure;

use crate::screen;

/// `agent/turn_failure_copy.py`: the gateway appends one to every failed reply.
const NOTICES: [&str; 2] = [
    "Your request was not processed. Send it again if you still want me to carry it out.",
    "This turn did not complete. Some actions may already have run; verify their effects before resending.",
];

const PROMPT: &str = "❯ ";
const PHOTO_OPEN: &str = "[[ Image ";
const PHOTO_CLOSE: &str = " ]]";

pub(crate) fn read(screen_text: &str) -> Option<Failure> {
    let lines: Vec<String> = screen::lines(screen_text).iter().map(|line| without_scrollbar(line)).collect();
    let rule = lines.iter().rposition(|line| is_status_rule(line))?;
    let echo = lines[..rule].iter().rposition(|line| line.trim_start().starts_with(PROMPT))?;
    let mut prompt = vec![lines[echo].trim_start()[PROMPT.len()..].trim()];
    let mut next = echo + 1;
    while let Some(line) = lines[..rule].get(next).filter(|line| is_echo_continuation(line)) {
        prompt.push(line.trim());
        next += 1;
    }
    let reply = &lines[next..rule];
    let (notice, start) = last_notice(reply)?;
    let from = reply[..start].iter().rposition(|line| is_gutter(line)).unwrap_or(0);
    let reason = paragraphs(&reply[from..start]);
    let text = if reason.is_empty() { notice.to_owned() } else { format!("{reason}\n\n{notice}") };
    let (prompt, photos) = without_photos(&prompt.join(" "));
    Some(Failure { prompt, photos, text, notice: notice.to_owned() })
}

/// The scroll indicator the TUI draws down the right edge.
fn without_scrollbar(line: &str) -> String {
    let line = line.trim_end();
    line.strip_suffix('┃').unwrap_or(line).trim_end().to_owned()
}

fn is_status_rule(line: &str) -> bool {
    line.trim_start().starts_with("─ ") && line.contains(" │ ")
}

/// A wrapped prompt continues under its text, three columns in.
fn is_echo_continuation(line: &str) -> bool {
    line.starts_with("   ") && !line.starts_with("    ") && !line.trim().is_empty()
}

/// A reply or tool line opens with the skin's gutter glyph in the second
/// column; the reply's own wrapped lines are indented past it.
fn is_gutter(line: &str) -> bool {
    let mut chars = line.chars();
    chars.next() == Some(' ') && chars.next().is_some_and(|c| !c.is_whitespace()) && chars.next() == Some(' ')
}

/// The notice of the last paragraph that is exactly one (the gateway writes
/// it as its own paragraph), and the line that paragraph starts on.
fn last_notice(reply: &[String]) -> Option<(&'static str, usize)> {
    let mut paragraphs = Vec::new();
    let mut start = None;
    for (index, line) in reply.iter().enumerate() {
        match (line.trim().is_empty(), start) {
            (true, Some(first)) => {
                paragraphs.push(first..index);
                start = None;
            }
            (false, None) => start = Some(index),
            _ => {}
        }
    }
    if let Some(first) = start {
        paragraphs.push(first..reply.len());
    }
    paragraphs.into_iter().rev().find_map(|range| {
        let text = squash(&reply[range.clone()].join(" "));
        NOTICES.into_iter().find(|notice| text == *notice).map(|notice| (notice, range.start))
    })
}

/// Lines joined into paragraphs: wrapped lines with a space, blank lines kept,
/// the gutter glyph dropped.
fn paragraphs(lines: &[String]) -> String {
    let mut out: Vec<String> = Vec::new();
    let mut current: Vec<&str> = Vec::new();
    for (index, line) in lines.iter().enumerate() {
        let text = match line.trim_start().char_indices().nth(1) {
            Some((at, _)) if index == 0 && is_gutter(line) => &line.trim_start()[at..],
            _ => line.as_str(),
        };
        let text = text.trim();
        if text.is_empty() {
            if !current.is_empty() {
                out.push(current.join(" "));
                current.clear();
            }
        } else {
            current.push(text);
        }
    }
    if !current.is_empty() {
        out.push(current.join(" "));
    }
    out.join("\n\n")
}

fn squash(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The echo with its `[[ Image N ]]` tokens taken out and counted.
fn without_photos(echo: &str) -> (String, usize) {
    let mut rest = echo;
    let mut text = String::new();
    let mut photos = 0;
    while let Some(open) = rest.find(PHOTO_OPEN) {
        let after = &rest[open + PHOTO_OPEN.len()..];
        let Some(close) = after.find(PHOTO_CLOSE) else { break };
        if close == 0 || !after[..close].chars().all(|c| c.is_ascii_digit()) {
            break;
        }
        text.push_str(&rest[..open]);
        text.push(' ');
        photos += 1;
        rest = &after[close + PHOTO_CLOSE.len()..];
    }
    text.push_str(rest);
    (squash(&text), photos)
}

#[cfg(test)]
mod tests {
    use super::*;

    const RULE: &str = " ─ ready │ glm 4.6         ─ …/work\n attf ❯\n";

    #[test]
    fn a_reply_that_quotes_the_notice_mid_paragraph_is_no_failure() {
        let screen = format!(
            " ❯ what does it say?\n\n ┊  It says \"{}\" and then stops.\n\n{RULE}",
            NOTICES[0]
        );
        assert_eq!(read(&screen), None);
    }

    #[test]
    fn a_failure_followed_by_a_new_prompt_is_over() {
        let screen = format!(
            " ❯ say hi\n\n ┊  ⚠️ No key.\n\n    {}\n\n ❯ say hi again\n\n ┊  Hi!\n\n{RULE}",
            NOTICES[0]
        );
        assert_eq!(read(&screen), None);
    }

    #[test]
    fn tool_lines_above_the_reason_stay_out_of_it() {
        let screen = format!(
            " ❯ fix it\n\n ┊ terminal  cargo test\n ┊ patch  src/lib.rs\n\n ┊  ⚠️ Provider said: 529 overloaded.\n\n    {}\n\n{RULE}",
            NOTICES[1]
        );
        let failure = read(&screen).expect("a failure");
        assert_eq!(failure.text, format!("⚠️ Provider said: 529 overloaded.\n\n{}", NOTICES[1]));
    }

    #[test]
    fn photo_tokens_are_counted_and_left_out_of_the_prompt() {
        assert_eq!(without_photos("[[ Image 1 ]] [[ Image 2 ]] what is this?"), ("what is this?".to_owned(), 2));
        assert_eq!(without_photos("a [[ Image x ]] b"), ("a [[ Image x ]] b".to_owned(), 0));
    }
}
