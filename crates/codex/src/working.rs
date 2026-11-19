//! Codex's status row while a turn runs: `• Working (8s • esc to interrupt) ·
//! 1 background terminal running · /ps to view`. The model sits in the footer
//! under the composer (`GPT-6.1-Sol medium · ~/cwd · title`). The row hides
//! while a reply streams in.

use at_harness::{screen, text};
use at_proto::Busy;

const MARK: &str = " • esc to interrupt)";

pub(crate) fn read(screen_text: &str) -> Option<Busy> {
    let lines = screen::lines(screen_text);
    let row = lines.iter().rev().find(|line| line.starts_with("• ") && line.contains(MARK))?;
    let body = &row["• ".len()..];
    let (verb, rest) = body.split_once(" (")?;
    let (clock, after) = rest.split_once(MARK)?;
    // Background terminals have their own strip in zen, so the bar does not say them twice.
    let notes = after
        .split(" · ")
        .map(str::trim)
        .filter(|part| !part.is_empty() && !part.starts_with('/') && !part.contains(" background terminal"));
    let extras = model(&lines).into_iter().chain(notes.map(str::to_owned)).collect();
    Some(Busy { verb: Some(verb.trim().to_owned()), elapsed: text::seconds(clock), extras })
}

/// The first field of the footer line under the composer.
fn model(lines: &[String]) -> Option<String> {
    let composer = lines.iter().rposition(|line| line.starts_with("› "))?;
    let footer = lines[composer + 1..].iter().find(|line| !line.trim().is_empty())?;
    let first = footer.trim().split(" · ").next()?.trim();
    (!first.is_empty() && !first.starts_with('?')).then(|| first.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> String {
        std::fs::read_to_string(format!("{}/tests/fixtures/{name}.txt", env!("CARGO_MANIFEST_DIR"))).expect("fixture")
    }

    #[test]
    fn the_status_row_gives_verb_clock_model_and_notes() {
        assert_eq!(
            read(&fixture("working")),
            Some(Busy {
                verb: Some("Working".into()),
                elapsed: Some(8),
                extras: vec!["GPT-6.1-Sol medium".into()],
            })
        );
    }

    #[test]
    fn longer_clocks_and_other_verbs_read_too() {
        let screen = "• Planning the edit (1m 05s • esc to interrupt)\n\n› Ask Codex to do anything\n\n  GPT-6.1-Sol high · ~/src\n  ? for shortcuts";
        assert_eq!(
            read(screen),
            Some(Busy { verb: Some("Planning the edit".into()), elapsed: Some(65), extras: vec!["GPT-6.1-Sol high".into()] })
        );
    }

    #[test]
    fn idle_streaming_and_asking_screens_show_no_row() {
        for name in ["idle", "working-streaming", "approval", "trust", "interrupted"] {
            assert_eq!(read(&fixture(name)), None, "{name}");
        }
    }
}
