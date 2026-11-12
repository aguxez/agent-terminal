//! What Hermes's status rule says while a turn runs. The TUI draws it right
//! above the input, segments joined by ` │ `:
//!
//! ```text
//!  ─ (⊙_⊙) contemplating… · 10m 1s │ opus 5.5 │ 223.4k/1M │ [██░░░░░░░░] 22% │ 88h 10m      ─  Title
//!  ─ ٩(๑❛ᴗ❛๑)۶ musing…        · 28s │ opus 5.5 │ 63.1k tok
//!  ─ ready │ opus 5.5 │ 28s │ ✓ 2s │ voice off │ 34 sessions                                 ─  Title
//! ```
//!
//! Only a running turn has a `· <clock>` slot (the FaceTicker); idle shows a
//! status word instead. The face is dropped; the verb, the clock, the model
//! and the context are kept. Medium panes drop the bar and show `318.1k/1M`,
//! narrow ones `63.1k tok`. The last segment also carries the right-hand
//! label after a run of spaces and a `─`.

use at_proto::Busy;

use crate::screen;

pub(crate) fn read(screen_text: &str) -> Option<Busy> {
    let lines = screen::lines(screen_text);
    let rule = lines.iter().rev().find(|line| line.trim_start().starts_with("─ ") && line.contains(" │ "))?;
    let segments: Vec<&str> = rule
        .trim_start()
        .trim_start_matches("─ ")
        .split(" │ ")
        .map(|segment| segment.split("  ─").next().unwrap_or(segment).trim())
        .collect();
    let (at, verb, elapsed) = segments.iter().enumerate().find_map(|(at, segment)| {
        let (face, clock) = segment.rsplit_once(" · ")?;
        Some((at, verb(face), seconds(clock.trim())?))
    })?;
    let mut extras = Vec::new();
    if let Some(model) = segments.get(at + 1).filter(|segment| is_model(segment)) {
        extras.push((*model).to_owned());
    }
    if let Some(context) = context(&segments[at + 1..]) {
        extras.push(context);
    }
    Some(Busy { verb, elapsed: Some(elapsed), extras })
}

/// The last word before the clock; a face alone (the `unicode` indicator) has none.
fn verb(face: &str) -> Option<String> {
    let word = face.split_whitespace().last()?;
    let letters = word.trim_end_matches('…');
    (!letters.is_empty() && letters.chars().all(char::is_alphabetic)).then(|| word.to_owned())
}

/// `5s`, `10m 1s`, `1h 2m`.
fn seconds(clock: &str) -> Option<u32> {
    let mut total = 0u32;
    for part in clock.split(' ') {
        let unit = part.chars().last()?;
        let value: u32 = part[..part.len() - unit.len_utf8()].parse().ok()?;
        total += value
            * match unit {
                'h' => 3600,
                'm' => 60,
                's' => 1,
                _ => return None,
            };
    }
    Some(total)
}

fn is_model(segment: &str) -> bool {
    !segment.is_empty() && context(&[segment]).is_none() && seconds(segment).is_none()
}

/// The fill bar's percentage when the pane is wide enough, else used/max as a
/// percentage, else the bare token count.
fn context(segments: &[&str]) -> Option<String> {
    let percent = segments.iter().find_map(|segment| {
        let (_, rest) = segment.strip_prefix('[')?.split_once("] ")?;
        let number = rest.trim().trim_start_matches('~').strip_suffix('%')?;
        number.parse::<u32>().ok().map(|number| format!("{number}% context"))
    });
    let ratio = || {
        segments.iter().find_map(|segment| {
            let (used, max) = segment.trim_start_matches('~').split_once('/')?;
            let (used, max) = (compact(used)?, compact(max)?);
            (max > 0.0).then(|| format!("{}% context", (used / max * 100.0).round()))
        })
    };
    percent.or_else(ratio).or_else(|| {
        segments.iter().find_map(|segment| {
            let count = segment.trim_start_matches('~').strip_suffix(" tok")?;
            (!count.contains(' ')).then(|| format!("{count} tokens"))
        })
    })
}

/// `318.1k`, `1M`, `950` as a number.
fn compact(text: &str) -> Option<f64> {
    let (number, scale) = match text.chars().last()? {
        'k' => (&text[..text.len() - 1], 1e3),
        'M' => (&text[..text.len() - 1], 1e6),
        'B' => (&text[..text.len() - 1], 1e9),
        _ => (text, 1.0),
    };
    number.parse::<f64>().ok().filter(|n| n.is_finite() && *n >= 0.0).map(|n| n * scale)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn busy(verb: Option<&str>, elapsed: u32, extras: &[&str]) -> Option<Busy> {
        Some(Busy {
            verb: verb.map(str::to_owned),
            elapsed: Some(elapsed),
            extras: extras.iter().map(|extra| (*extra).to_owned()).collect(),
        })
    }

    #[test]
    fn reads_a_wide_rule_with_the_fill_bar() {
        let screen = " ⚙ cd ~/x && python3 -m http.server · 0s · starting\n\n ─ (⊙_⊙) contemplating… · 10m 1s │ opus 5.5 │ 223.4k/1M │ [██░░░░░░░░] 22% │ 88h 10m             ─  Two-way content creation app concept\n nails ✦ Ctrl+C to interrupt…\n";
        assert_eq!(read(screen), busy(Some("contemplating…"), 601, &["opus 5.5", "22% context"]));
    }

    #[test]
    fn reads_a_narrow_rule_with_a_token_count() {
        let screen = "    two\n\n ─ ٩(๑❛ᴗ❛๑)۶ musing…        · 28s │ opus 5.5 │ 63.1k tok\n ❯ Ctrl+C to interrupt…\n";
        assert_eq!(read(screen), busy(Some("musing…"), 28, &["opus 5.5", "63.1k tokens"]));
    }

    #[test]
    fn reads_a_medium_rule_with_used_over_max() {
        let screen = " ─ (⌐■_■) formulating…   · 15m 42s │ opus 5.5 │ 318.1k/1M    ─  Add agent status bar to ze…\n ❯ \n";
        assert_eq!(read(screen), busy(Some("formulating…"), 942, &["opus 5.5", "32% context"]));
    }

    #[test]
    fn a_face_with_a_space_still_yields_its_verb() {
        let screen = " ─ ( ˘⌣˘)♡ pondering…     · 15s │ opus 5.5 │ 25s │ voice off │ 34 sessions                 ─  Count 1 to 400 in words\n ❯ Ctrl+C to interrupt…\n";
        assert_eq!(read(screen), busy(Some("pondering…"), 15, &["opus 5.5"]));
    }

    #[test]
    fn the_unicode_indicator_has_a_clock_but_no_word() {
        let screen = " ─ ⠋ · 1h 2m │ opus 5.5\n ❯ \n";
        assert_eq!(read(screen), busy(None, 3720, &["opus 5.5"]));
    }

    #[test]
    fn an_idle_rule_is_not_a_running_turn() {
        let screen = " ─ ready │ opus 5.5 │ 28s │ ✓ 2s │ voice off │ 34 sessions                                 ─  Count 1 to 400 in words\n ❯\n";
        assert_eq!(read(screen), None);
        assert_eq!(read("no rule on this screen\n"), None);
    }

    #[test]
    fn a_tool_line_with_a_clock_is_not_the_rule() {
        let screen = " ⚙ python3 bridge/herdr_bridge.… · 361s · starting\n ─ ready │ opus 5.5\n";
        assert_eq!(read(screen), None);
    }
}
