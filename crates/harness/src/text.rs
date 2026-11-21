//! Small readings of screen text every adapter needs.

/// Seconds of a harness clock: `8s`, `1m 05s`, `2h 3m`, `1m5s`.
pub fn seconds(clock: &str) -> Option<u32> {
    let mut total: u32 = 0;
    let mut number = String::new();
    let mut any = false;
    for c in clock.trim().chars() {
        match c {
            '0'..='9' => number.push(c),
            'h' | 'm' | 's' => {
                let value: u32 = number.parse().ok()?;
                number.clear();
                let unit = match c {
                    'h' => 3_600,
                    'm' => 60,
                    _ => 1,
                };
                total = total.checked_add(value.checked_mul(unit)?)?;
                any = true;
            }
            ' ' => {}
            _ => return None,
        }
    }
    (any && number.is_empty()).then_some(total)
}

/// Screen lines as prose: blank lines split paragraphs, and a line the
/// terminal wrapped (it reached within `slack` columns of `width`) runs on
/// into the next with a space; other lines keep their break.
pub fn prose(lines: &[&str], width: usize, slack: usize) -> String {
    let mut out = String::new();
    let mut wrapped = false;
    for line in lines {
        let text = line.trim();
        if text.is_empty() {
            if !out.is_empty() && !out.ends_with("\n\n") {
                out.push_str("\n\n");
            }
            wrapped = false;
            continue;
        }
        if !out.is_empty() && !out.ends_with('\n') {
            out.push(if wrapped { ' ' } else { '\n' });
        }
        out.push_str(text);
        wrapped = line.chars().count() + slack >= width;
    }
    out.trim_end().to_owned()
}

/// The widest line: the pane's width as far as the screen shows it.
pub fn width(lines: &[String]) -> usize {
    lines.iter().map(|line| line.chars().count()).max().unwrap_or(0)
}

/// The last `count` non-blank lines up to and including `end`: what a phone
/// shows of an ask no reader understood.
pub fn tail(lines: &[String], end: usize, count: usize) -> Vec<String> {
    let mut kept: Vec<String> =
        lines[..=end.min(lines.len().saturating_sub(1))].iter().rev().filter(|line| !line.trim().is_empty()).take(count).cloned().collect();
    kept.reverse();
    kept
}

/// herdr's own status marks: a finished turn's check, a working spinner.
const STATUS_GLYPHS: [char; 18] =
    ['✓', '✔', '✗', '✘', '✳', '✻', '✽', '✶', '●', '○', '◐', '◓', '◑', '◒', '◔', '⚡', '⏺', '⚙'];

/// A status mark a program draws in front of its terminal title: herdr's own
/// glyphs, any braille spinner (Codex spins the title itself), or one bare
/// ASCII mark left by an older title. Anything else is the title.
pub fn strip_status_glyph(title: &str) -> &str {
    let mut rest = title.trim_start();
    loop {
        let Some(first) = rest.chars().next() else { return rest };
        let after = &rest[first.len_utf8()..];
        let mark = STATUS_GLYPHS.contains(&first)
            || ('\u{2800}'..='\u{28ff}').contains(&first)
            || (first.is_ascii_punctuation() && after.starts_with(char::is_whitespace));
        if !mark {
            return rest;
        }
        rest = after.trim_start();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clocks_read_as_seconds() {
        assert_eq!(seconds("8s"), Some(8));
        assert_eq!(seconds("1m 05s"), Some(65));
        assert_eq!(seconds("2h 3m"), Some(7_380));
        assert_eq!(seconds("thinking"), None);
        assert_eq!(seconds("12"), None);
    }

    #[test]
    fn a_tail_skips_blanks_and_keeps_order() {
        let lines: Vec<String> = ["a", "", "b", "c", "after"].iter().map(|line| (*line).to_owned()).collect();
        assert_eq!(tail(&lines, 3, 2), ["b", "c"]);
        assert_eq!(tail(&lines, 3, 9), ["a", "b", "c"]);
    }

    #[test]
    fn wrapped_lines_run_on_and_short_ones_keep_their_break() {
        let lines = ["Trust this folder? Codex can read and", "run files here.", "", "Reason: network", "$ curl x"];
        assert_eq!(prose(&lines, 40, 4), "Trust this folder? Codex can read and run files here.\n\nReason: network\n$ curl x");
    }

    #[test]
    fn a_status_mark_comes_off_a_title() {
        assert_eq!(strip_status_glyph("✓ Two-way content"), "Two-way content");
        assert_eq!(strip_status_glyph("✳ Screenshots pipeline"), "Screenshots pipeline");
        assert_eq!(strip_status_glyph("⠹ Fix landscape tablet underline | agent-terminal"), "Fix landscape tablet underline | agent-terminal");
        assert_eq!(strip_status_glyph("✓ ⠼ two marks"), "two marks");
        assert_eq!(strip_status_glyph("aguxez@devbox: /tmp"), "aguxez@devbox: /tmp");
        assert_eq!(strip_status_glyph("  ✓  spaced"), "spaced");
        assert_eq!(strip_status_glyph("(2) the bracket stays"), "(2) the bracket stays");
        assert_eq!(strip_status_glyph(""), "");
    }
}
