//! Whether a composer still holds a message after Enter, for
//! [`crate::Adapter::unsent`]. Each adapter finds its own composer rows and
//! describes its composer with a [`Composer`]; the match is the same for all.

/// How much of a long message's start must still show to call it unsent;
/// longer than any placeholder, so none matches by chance.
const MARK: usize = 24;

/// What one harness's composer draws besides what was typed.
pub struct Composer {
    /// The prompt glyph the first row opens with (`❯`, `›`).
    pub glyph: char,
    /// The start of an attachment placeholder with its spaces removed (`[Image#`).
    pub token: &'static str,
    /// How the placeholders an empty composer shows begin.
    pub placeholders: &'static [&'static str],
}

impl Composer {
    /// Whether `rows`, the composer as drawn, still hold a message sent as
    /// `text`, or an attachment when it had no text. Whitespace is ignored on
    /// both sides, because composers wrap where they like. A draft ends where
    /// the composer does, which a placeholder that merely contains a short
    /// message (`to`) does not; a long message also counts by its start, in
    /// case the composer clips its end.
    pub fn holds(&self, rows: &[String], text: &str) -> bool {
        let joined = rows.concat();
        let typed = joined.split_once(self.glyph).map_or(joined.as_str(), |(_, after)| after);
        let held = squash(typed);
        if self.placeholders.iter().any(|placeholder| held.starts_with(&squash(placeholder))) {
            return false;
        }
        let sent = squash(text);
        if sent.is_empty() {
            return held.contains(self.token);
        }
        let head: String = sent.chars().take(MARK).collect();
        held.ends_with(&sent) || (head.chars().count() == MARK && held.contains(&head))
    }
}

impl Composer {
    /// Whether `rows` show an empty composer: nothing after the glyph on its
    /// row, or only a placeholder. Only the glyph's row counts, since a draft
    /// starts there and some harnesses draw their footer right under it. No
    /// glyph is not empty: a composer that cannot be found may hold anything.
    pub fn empty(&self, rows: &[String]) -> bool {
        let Some(after) = rows.iter().find_map(|row| row.split_once(self.glyph).map(|(_, after)| after)) else {
            return false;
        };
        let held = squash(after);
        held.is_empty() || self.placeholders.iter().any(|placeholder| held.starts_with(&squash(placeholder)))
    }
}

fn squash(text: &str) -> String {
    text.split_whitespace().collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const CODEX_LIKE: Composer = Composer { glyph: '›', token: "[Image#", placeholders: &["Ask Codex to do anything"] };

    fn rows(text: &str) -> Vec<String> {
        text.lines().map(str::to_owned).collect()
    }

    #[test]
    fn a_wrapped_draft_is_held_by_its_end_or_its_start() {
        let box_ = rows("› [Image #1] look at this picture, the colours are off and the\n  margins too");
        assert!(CODEX_LIKE.holds(&box_, "look at this picture, the colours are off and the margins too"));
        assert!(CODEX_LIKE.holds(&box_, "look at this picture, the colours are off and the margins too and more"));
        assert!(CODEX_LIKE.holds(&box_, ""));
        assert!(!CODEX_LIKE.holds(&box_, "margins"), "a short message must end the draft whole");
    }

    #[test]
    fn a_composer_is_empty_with_nothing_or_a_placeholder_on_its_glyph_row() {
        assert!(CODEX_LIKE.empty(&rows("› Ask Codex to do anything\n  GPT-6 medium · ~/src")), "the footer under it is not a draft");
        assert!(CODEX_LIKE.empty(&rows("›\n  ? for shortcuts")));
        assert!(!CODEX_LIKE.empty(&rows("› half a thought\n  GPT-6 medium")));
        assert!(!CODEX_LIKE.empty(&rows("› [Image #1]")), "an attachment is held");
        assert!(!CODEX_LIKE.empty(&rows("no composer here")), "a composer not found may hold anything");
    }

    #[test]
    fn a_placeholder_holds_nothing() {
        let box_ = rows("› Ask Codex to do anything");
        for text in ["to", "do anything", "Ask Codex to do anything", ""] {
            assert!(!CODEX_LIKE.holds(&box_, text), "{text}");
        }
    }
}
