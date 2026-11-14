//! Codex's composer: the last row opening with `›` and the rows wrapped
//! under it, down to the blank row over the footer. Messages already sent
//! open with the same `›` higher up, and an empty composer shows `Ask Codex
//! to do anything`.
//!
//! ```text
//! › [Image #1] [Image #2] These two pictures are random noise tests from the
//!   app. Reply with only the word ok and nothing else.
//!
//!   GPT-6.1-Sol medium · ~/proj
//! ```

use at_harness::composer::Composer;
use at_harness::screen;

const COMPOSER: Composer = Composer { glyph: '›', token: "[Image#", placeholders: &["Ask Codex to do anything"] };

/// Whether the composer still holds a message sent as `text` (see
/// [`Composer::holds`]). None when no `›` row is on screen.
pub(crate) fn unsent(screen_text: &str, text: &str) -> Option<bool> {
    let lines = screen::lines(screen_text);
    let start = lines.iter().rposition(|line| line.starts_with('›'))?;
    let rows: Vec<String> = lines[start..].iter().take_while(|line| !line.trim().is_empty()).cloned().collect();
    Some(COMPOSER.holds(&rows, text))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> String {
        std::fs::read_to_string(format!("{}/tests/fixtures/{name}.txt", env!("CARGO_MANIFEST_DIR"))).expect("fixture")
    }

    const CAPTION: &str = "These two pictures are random noise tests from the app. Reply with only the word ok and nothing else, no tools please. This caption is deliberately long so it wraps.";

    #[test]
    fn photos_and_a_wrapped_caption_left_in_the_composer_are_unsent() {
        let screen = fixture("composer-held");
        assert_eq!(unsent(&screen, CAPTION), Some(true));
        assert_eq!(unsent(&screen, ""), Some(true), "its image placeholders are still there");
    }

    #[test]
    fn a_sent_message_above_is_not_the_empty_composer() {
        let screen = fixture("composer-empty");
        assert_eq!(unsent(&screen, CAPTION), Some(false));
        assert_eq!(unsent(&screen, ""), Some(false));
        assert_eq!(unsent(&screen, "do anything"), Some(false), "the placeholder ends in it");
    }

    #[test]
    fn a_message_steered_into_a_running_turn_left_the_composer() {
        let screen = fixture("composer-steered");
        assert_eq!(unsent(&screen, "Mid-turn photos, reply only ok, no tools please, this caption wraps a little."), Some(false));
    }

    #[test]
    fn a_working_pane_with_a_draft_holds_only_that_draft() {
        assert_eq!(unsent(&fixture("composer-working"), "works"), Some(false));
        let screen = fixture("composer-draft-working");
        assert_eq!(unsent(&screen, "a draft typed while it works"), Some(true));
        assert_eq!(unsent(&screen, CAPTION), Some(false));
    }
}
