//! The TUI's composer: the rows under the status rule, the first one opening
//! with the profile and `❯`. Typed text wraps onto rows indented to its
//! column; a placeholder (`Ctrl+C to interrupt…`) draws in the same place, and
//! a prompt sent while a turn runs moves to the `queued` dock above the rule.
//!
//! ```text
//!  ─ ready │ opus 5.5 │ 41.3k/1M │ [░░░░░░░░░░] 4% │ 9m 59s                ─  Title
//!  atmedia ❯ [[ Image 1 ]]These three pictures are random noise tests from the
//!            app. Reply with only the word ok and nothing else.
//! ```

use at_harness::composer::Composer;

use crate::screen;

const COMPOSER: Composer = Composer {
    glyph: '❯',
    token: "[[Image",
    placeholders: &["Ctrl+C to interrupt", "Try \"/help\" for commands"],
};

/// Whether the composer still holds a message sent as `text` (see
/// [`Composer::holds`]). None when no status rule is on screen
/// (the classic CLI, or a pane too narrow to draw one).
pub(crate) fn unsent(screen_text: &str, text: &str) -> Option<bool> {
    Some(COMPOSER.holds(&rows(screen_text)?, text))
}

/// Whether the composer is empty (see [`Composer::empty`]). None when no
/// status rule is on screen.
pub(crate) fn empty(screen_text: &str) -> Option<bool> {
    Some(COMPOSER.empty(&rows(screen_text)?))
}

fn rows(screen_text: &str) -> Option<Vec<String>> {
    let lines = screen::lines(screen_text);
    let rule = top(screen_text)?;
    Some(lines[rule + 1..].to_vec())
}

/// The status rule, the first line of the chrome the composer sits under.
pub(crate) fn top(screen_text: &str) -> Option<usize> {
    screen::lines(screen_text).iter().rposition(|line| line.trim_start().starts_with("─ ") && line.contains(" │ "))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> String {
        let path = format!("{}/tests/fixtures/tui/{name}", env!("CARGO_MANIFEST_DIR"));
        std::fs::read_to_string(&path).unwrap_or_else(|error| panic!("{path}: {error}"))
    }

    const CAPTION: &str = "These three pictures are random noise tests from the app. Reply with only the word ok and nothing else, no tools please. This caption is deliberately long so it wraps.";

    #[test]
    fn the_composer_and_its_chrome_start_where_the_conversation_ends() {
        let screen = fixture("composer-empty.txt");
        let lines = screen::lines(&screen);
        let at = top(&screen).expect("a composer");
        assert!(lines[at].trim_start().starts_with("─ ready"), "{:?}", &lines[at..]);
        assert!(lines[..at].iter().any(|line| line.contains("ok")), "the reply is above it");
        assert_eq!(top("no composer on this screen"), None);
    }

    #[test]
    fn an_empty_composer_is_told_from_one_that_holds_a_draft_or_photos() {
        assert_eq!(empty(&fixture("composer-empty.txt")), Some(true));
        for name in ["composer-held.txt", "composer-draft-working.txt"] {
            assert_eq!(empty(&fixture(name)), Some(false), "{name}");
        }
        assert_eq!(empty("no status rule on this screen"), None, "the classic CLI");
    }

    #[test]
    fn a_wrapped_caption_left_in_the_composer_is_unsent() {
        let screen = fixture("composer-held.txt");
        assert_eq!(unsent(&screen, CAPTION), Some(true));
        assert_eq!(unsent(&screen, ""), Some(true), "its image token is still there");
    }

    #[test]
    fn an_empty_composer_holds_nothing_even_under_a_placeholder() {
        for name in ["composer-empty.txt", "composer-working.txt"] {
            let screen = fixture(name);
            assert_eq!(unsent(&screen, CAPTION), Some(false), "{name}");
            assert_eq!(unsent(&screen, ""), Some(false), "{name}");
            for short in ["to", "help", "or", "commands", "interrupt…"] {
                assert_eq!(unsent(&screen, short), Some(false), "{name}: its placeholder is not the draft {short}");
            }
        }
    }

    #[test]
    fn a_message_in_the_transcript_above_the_rule_is_not_in_the_composer() {
        // The screen shows "Run the shell command: sleep 15 …" as the turn that runs.
        let screen = fixture("composer-working.txt");
        assert_eq!(unsent(&screen, "Run the shell command: sleep 15 && echo done. Then reply with just ok."), Some(false));
    }

    #[test]
    fn another_draft_is_not_this_message() {
        let screen = fixture("composer-draft-working.txt");
        assert_eq!(unsent(&screen, "a draft typed while it works"), Some(true));
        assert_eq!(unsent(&screen, CAPTION), Some(false));
    }

    #[test]
    fn a_short_message_left_in_the_composer_is_unsent() {
        let screen = fixture("composer-draft-working.txt");
        assert_eq!(unsent(&screen, "works"), Some(true));
        assert_eq!(unsent(&screen, "a draft"), Some(false), "only its end is where the composer ends");
    }

    #[test]
    fn a_screen_without_the_rule_cannot_say() {
        assert_eq!(unsent("❯ hello\n", "hello"), None);
    }
}
