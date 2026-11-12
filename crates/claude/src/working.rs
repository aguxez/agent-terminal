//! Claude Code's working row: a spinner glyph, a verb ending in `…`, and in
//! brackets the clock and what it is doing (`✽ Topsy-turvying… (2s · ↓ 113
//! tokens · thought for 2s)`). The row hides while a reply streams in; the
//! footer still says `esc to interrupt` for as long as the turn runs.

use at_harness::{screen, text};
use at_proto::Busy;

pub(crate) fn read(screen_text: &str) -> Option<Busy> {
    let lines = crate::subagents::without_dock(screen::lines(screen_text));
    let footer = lines.iter().rposition(|line| !line.trim().is_empty())?;
    if !lines[footer].contains("esc to interrupt") {
        return None;
    }
    // The row sits just above the composer's upper rule, under at most a tip line or two.
    let composer = (0..footer).rev().filter(|&at| is_rule(&lines[at])).nth(1).unwrap_or(footer);
    let nearby = lines[..composer].iter().rev().filter(|line| !line.trim().is_empty()).take(ROWS_ABOVE);
    Some(nearby.into_iter().find_map(|line| spinner(line)).unwrap_or(Busy { verb: None, elapsed: None, extras: Vec::new() }))
}

const ROWS_ABOVE: usize = 4;

/// The glyphs Claude Code's spinner cycles through.
const SPINNER: [char; 7] = ['·', '✢', '✳', '✶', '✻', '✽', '*'];

fn is_rule(line: &str) -> bool {
    let text = line.trim();
    text.chars().count() >= 10 && text.chars().all(|c| c == '─')
}

fn spinner(line: &str) -> Option<Busy> {
    let mut chars = line.chars();
    let glyph = chars.next()?;
    if !SPINNER.contains(&glyph) || chars.next() != Some(' ') {
        return None;
    }
    let rest = chars.as_str();
    let (verb, details) = match rest.split_once("… (") {
        Some((verb, details)) => (verb, details.strip_suffix(')')?),
        None => (rest.strip_suffix('…')?, ""),
    };
    if verb.is_empty() || verb.contains("  ") {
        return None;
    }
    let mut parts = details.split(" · ").map(str::trim).filter(|part| !part.is_empty());
    let first = parts.next();
    let elapsed = first.and_then(text::seconds);
    let extras = first
        .filter(|_| elapsed.is_none())
        .into_iter()
        .chain(parts)
        .filter(|part| part.starts_with('↓') || part.starts_with('↑'))
        .map(str::to_owned)
        .collect();
    Some(Busy { verb: Some(format!("{verb}…")), elapsed, extras })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> String {
        std::fs::read_to_string(format!("{}/tests/fixtures/{name}.txt", env!("CARGO_MANIFEST_DIR"))).expect("fixture")
    }

    #[test]
    fn the_spinner_row_gives_verb_clock_and_tokens() {
        assert_eq!(
            read(&fixture("interrupted")),
            Some(Busy { verb: Some("Topsy-turvying…".into()), elapsed: Some(2), extras: vec!["↓ 113 tokens".into()] })
        );
        assert_eq!(read(&fixture("working-thinking")), Some(Busy { verb: Some("Smooshing…".into()), elapsed: Some(0), extras: vec![] }));
    }

    #[test]
    fn the_subagent_dock_under_the_footer_does_not_hide_a_running_turn() {
        assert!(read(&fixture("working-with-dock")).is_some());
        assert_eq!(read(&fixture("subagents-done")), None);
    }

    #[test]
    fn a_streaming_reply_is_still_working_without_a_row() {
        assert_eq!(read(&fixture("working-streaming")), Some(Busy { verb: None, elapsed: None, extras: vec![] }));
    }

    #[test]
    fn idle_screens_and_finished_rows_are_not_working() {
        for name in ["idle", "ask", "approval", "trust"] {
            assert_eq!(read(&fixture(name)), None, "{name}");
        }
        assert_eq!(spinner("✻ Cogitated for 5s · done 4:28 PM"), None);
        assert_eq!(spinner("● The command is running…"), None);
    }
}
