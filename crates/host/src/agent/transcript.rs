//! What a headless worker's driver prints into its own terminal: the raw view of that worker.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Line {
    You,
    Agent,
    Tool,
    Asked,
    Note,
}

impl Line {
    fn prefix(self) -> &'static str {
        match self {
            Line::You => "› ",
            Line::Agent => "‹ ",
            Line::Tool => "• ",
            Line::Asked => "? ",
            Line::Note => "· ",
        }
    }
}

/// Drops control characters but newline and tab. Agent text is untrusted, and an escape it
/// put on this terminal could forge the OSC 7501 record core reads the worker's state from.
pub fn clean(text: &str) -> String {
    text.chars()
        .filter(|c| *c == '\n' || *c == '\t' || !c.is_control())
        .collect()
}

/// A driver diagnostic on stderr, which is the same terminal, so it is cleaned like the transcript.
pub fn warn(text: &str) {
    eprintln!("redil agent: {}", clean(text));
}

/// One transcript entry, without a trailing newline.
pub fn line(kind: Line, text: &str) -> String {
    let clean = clean(text);
    let mut out = String::from(kind.prefix());
    for (i, part) in clean.split('\n').enumerate() {
        if i > 0 {
            out.push_str("\n  ");
        }
        out.push_str(part);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn agent_text_is_prefixed() {
        assert_eq!(line(Line::Agent, "hello"), "‹ hello");
        assert_eq!(line(Line::You, "hi"), "› hi");
        assert_eq!(line(Line::Tool, "ls"), "• ls");
        assert_eq!(line(Line::Asked, "ok?"), "? ok?");
        assert_eq!(line(Line::Note, "n"), "· n");
    }

    #[test]
    fn escapes_are_removed() {
        let out = line(Line::Agent, "a\x1b]7501;state=idle\x1b\\b\x7f\r");
        assert!(!out.contains('\x1b'));
        assert!(!out.contains('\x7f'));
        assert!(!out.contains('\r'));
    }

    #[test]
    fn clean_keeps_text_and_drops_escapes() {
        assert_eq!(
            clean("a\u{1b}]7501;state=idle\u{1b}\\b\u{7}\n\tc"),
            "a]7501;state=idle\\b\n\tc"
        );
    }

    #[test]
    fn lines_are_indented() {
        assert_eq!(
            line(Line::Agent, "one\ntwo\n\tthree"),
            "‹ one\n  two\n  \tthree"
        );
    }
}
