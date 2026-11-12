//! The TUI's subagent dock, above the status rule while delegated agents run.
//! Delegations run in the background, so the dock stays up while the parent
//! sits idle; it goes away once every child has reported.
//!
//! ```text
//!  ▾ 2 live agents · Ctrl+T expand · Ctrl+R collapse
//!  ● Run the shell command 'sleep 45 && echo A' and report its output. 27s
//!    ↳ terminal
//!  ▸ 2 live agents · terminal · Ctrl+T expand · Ctrl+R restore       (collapsed)
//! ```
//!
//! Row glyphs follow `subagentGlyph.ts`; the dock lists only running and
//! queued children. The classic CLI draws a different dock this adapter does
//! not read.

use at_harness::{Subagent, Subagents};

use crate::screen;

const GLYPHS: [char; 4] = ['●', '○', '◐', '·'];

pub(crate) fn read(screen_text: &str) -> Subagents {
    let lines = screen::lines(screen_text);
    let Some((heading, live)) = lines.iter().enumerate().rev().find_map(|(at, line)| Some((at, live_count(line)?)))
    else {
        return Subagents::default();
    };
    let mut shown: Vec<Subagent> = Vec::new();
    for line in &lines[heading + 1..] {
        let text = line.trim();
        if let Some(activity) = text.strip_prefix('↳') {
            if let Some(last) = shown.last_mut() {
                last.activity = Some(activity.trim().to_owned()).filter(|activity| !activity.is_empty());
            }
        } else if let Some(row) = text.strip_prefix(GLYPHS) {
            shown.push(row_of(row.trim()));
        } else {
            break;
        }
    }
    Subagents { live, shown }
}

/// `▾ 2 live agents · …` or `▸ 2 live agents · …`.
fn live_count(line: &str) -> Option<u32> {
    let rest = line.trim().strip_prefix(['▾', '▸'])?.trim_start();
    let (count, rest) = rest.split_once(' ')?;
    rest.starts_with("live agent").then(|| count.parse().ok()).flatten()
}

/// `<goal> <elapsed>`; the clock is absent until the child reports a start.
fn row_of(row: &str) -> Subagent {
    let words: Vec<&str> = row.split(' ').collect();
    let clock = |count: usize| {
        let at = words.len().checked_sub(count).filter(|at| *at > 0)?;
        Some((words[..at].join(" "), seconds(&words[at..])?))
    };
    match clock(2).or_else(|| clock(1)) {
        Some((goal, elapsed)) => Subagent { goal: goal.trim_end().to_owned(), elapsed: Some(elapsed), activity: None },
        None => Subagent { goal: row.to_owned(), elapsed: None, activity: None },
    }
}

/// `fmtDuration` in `subagentTree.ts`: `27s`, `3m`, `3m 5s`.
fn seconds(parts: &[&str]) -> Option<u32> {
    let value = |part: &str, unit: char| part.strip_suffix(unit)?.parse::<u32>().ok();
    match parts {
        [single] => value(single, 's').or_else(|| value(single, 'm').map(|minutes| minutes * 60)),
        [minutes, secs] => Some(value(minutes, 'm')? * 60 + value(secs, 's')?),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_clock_of_minutes_and_seconds_is_split_off_the_goal() {
        let row = row_of("Lint the repo 2m 5s");
        assert_eq!(row.goal, "Lint the repo");
        assert_eq!(row.elapsed, Some(125));
        assert_eq!(row_of("Lint the repo").elapsed, None);
        assert_eq!(row_of("Wait 3m").elapsed, Some(180));
    }

    #[test]
    fn no_dock_means_no_subagents() {
        assert_eq!(read(" ─ ready │ opus 5.5\n ❯\n"), Subagents::default());
    }
}
