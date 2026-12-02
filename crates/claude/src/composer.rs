//! Claude Code's composer: the rows between the last two full-width rules,
//! the first opening with `❯`. Messages sent while a turn runs wait above the
//! top rule, and an empty composer shows a suggestion (`Try "fix lint
//! errors"`) or, with messages queued, `Press up to edit queued messages`.
//!
//! ```text
//! ────────────────────────────────────────────────────────────────────────
//! ❯ [Image #1][Image #2] These two pictures are random noise tests from the
//!   app. Reply with only the word ok and nothing else.
//! ────────────────────────────────────────────────────────────────────────
//!   ⏵⏵ auto mode on (shift+tab to cycle)
//! ```

use at_harness::composer::Composer;
use at_harness::screen;

use crate::subagents::without_dock;

const COMPOSER: Composer = Composer {
    glyph: '❯',
    token: "[Image#",
    placeholders: &["Try \"", "Press up to edit queued messages"],
};

/// Whether the composer still holds a message sent as `text` (see
/// [`Composer::holds`]). None when the screen shows no ruled composer.
pub(crate) fn unsent(screen_text: &str, text: &str) -> Option<bool> {
    Some(COMPOSER.holds(&rows(screen_text)?, text))
}

/// Whether the composer is empty (see [`Composer::empty`]). None when the
/// screen shows no ruled composer.
pub(crate) fn empty(screen_text: &str) -> Option<bool> {
    Some(COMPOSER.empty(&rows(screen_text)?))
}

fn rows(screen_text: &str) -> Option<Vec<String>> {
    let lines = without_dock(screen::lines(screen_text));
    let (top, bottom) = rules(&lines)?;
    Some(lines[top + 1..bottom].to_vec())
}

/// The composer's top rule, the first line of its chrome.
pub(crate) fn top(screen_text: &str) -> Option<usize> {
    rules(&without_dock(screen::lines(screen_text))).map(|(top, _)| top)
}

fn rules(lines: &[String]) -> Option<(usize, usize)> {
    let mut rules = lines.iter().enumerate().rev().filter(|(_, line)| is_rule(line)).map(|(at, _)| at);
    let bottom = rules.next()?;
    let top = rules.next()?;
    Some((top, bottom))
}

fn is_rule(line: &str) -> bool {
    let line = line.trim();
    line.chars().count() > 10 && line.chars().all(|c| c == '─')
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> String {
        std::fs::read_to_string(format!("{}/tests/fixtures/{name}.txt", env!("CARGO_MANIFEST_DIR"))).expect("fixture")
    }

    const CAPTION: &str = "These two pictures are random noise tests from the app. Reply with only the word ok and nothing else, no tools please. This caption is deliberately long so it wraps.";

    #[test]
    fn the_composer_and_its_chrome_start_where_the_conversation_ends() {
        let screen = fixture("composer-empty");
        let lines = screen::lines(&screen);
        let at = top(&screen).expect("a composer");
        assert!(lines[at].trim_start().starts_with('─') && lines[at + 1].trim_start().starts_with('❯'), "{:?}", &lines[at..]);
        assert!(lines[..at].iter().any(|line| line.contains("ok")), "the reply is above it");
        assert_eq!(top("no composer on this screen"), None);
    }

    #[test]
    fn an_empty_composer_is_told_from_one_that_holds_a_draft_or_photos() {
        assert_eq!(empty(&fixture("composer-empty")), Some(true));
        for name in ["composer-held", "composer-draft-working"] {
            assert_eq!(empty(&fixture(name)), Some(false), "{name}");
        }
        assert_eq!(empty("no composer on this screen"), None);
    }

    #[test]
    fn photos_and_a_wrapped_caption_left_in_the_composer_are_unsent() {
        let screen = fixture("composer-held");
        assert_eq!(unsent(&screen, CAPTION), Some(true));
        assert_eq!(unsent(&screen, ""), Some(true), "its image placeholders are still there");
    }

    #[test]
    fn a_sent_message_in_the_transcript_is_not_in_the_composer() {
        // The same caption and photos sit above, as the turn that ran.
        let screen = fixture("composer-empty");
        assert_eq!(unsent(&screen, CAPTION), Some(false));
        assert_eq!(unsent(&screen, ""), Some(false));
    }

    #[test]
    fn a_queued_message_and_the_placeholder_are_not_the_draft() {
        let screen = fixture("composer-queued");
        assert_eq!(unsent(&screen, "Mid-turn photos, reply only ok, no tools please, this caption wraps a little."), Some(false));
        assert_eq!(unsent(&screen, "messages"), Some(false), "the placeholder ends in it");
    }

    #[test]
    fn a_working_pane_with_a_draft_holds_only_that_draft() {
        assert_eq!(unsent(&fixture("composer-working"), "works"), Some(false));
        let screen = fixture("composer-draft-working");
        assert_eq!(unsent(&screen, "a draft typed while it works"), Some(true));
        assert_eq!(unsent(&screen, CAPTION), Some(false));
    }

    #[test]
    fn the_subagent_dock_under_the_footer_does_not_hide_the_composer() {
        assert_eq!(unsent(&fixture("working-with-dock"), "alpha"), Some(false));
    }

    #[test]
    fn a_screen_without_the_ruled_composer_cannot_say() {
        assert_eq!(unsent(&fixture("trust"), "hello"), None);
    }
}
