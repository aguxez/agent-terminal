use at_harness::{composer::Composer, screen};

const COMPOSER: Composer = Composer { glyph: '>', token: "[Image", placeholders: &["Auto mode: edits & safe commands auto-approved (shift+tab to cycle)"] };

pub(crate) fn unsent(value: &str, text: &str) -> Option<bool> {
    let (rows, attached) = rows(value)?;
    if text.trim().is_empty() && attached {
        return Some(true);
    }
    Some(COMPOSER.holds(&rows, text))
}

/// Whether the composer is empty: no text on its row, nor media attached
/// above it. None on a question or with no composer on screen.
pub(crate) fn empty(value: &str) -> Option<bool> {
    let (rows, attached) = rows(value)?;
    Some(!attached && COMPOSER.empty(&rows))
}

/// The rule above the composer, the first line of its chrome.
pub(crate) fn top(value: &str) -> Option<usize> {
    if super::ask::read(value).is_some() { return None; }
    start(&screen::lines(value)).map(|start| start - 1)
}

fn start(lines: &[String]) -> Option<usize> {
    lines.iter().enumerate().rfind(|(at, line)| *at > 0 && line.starts_with('>') && is_rule(&lines[at - 1])).map(|(at, _)| at)
}

/// The composer's rows, and whether media waits attached above them.
fn rows(value: &str) -> Option<(Vec<String>, bool)> {
    if super::ask::read(value).is_some() { return None; }
    let lines = screen::lines(value);
    let start = start(&lines)?;
    let end = (start + 1..lines.len()).find(|at| is_rule(&lines[*at]))?;
    let attached = lines[..start].iter().rev().take(8).any(|line| line.contains("📎") && line.contains("media attached"));
    Some((lines[start..end].to_vec(), attached))
}

fn is_rule(line: &str) -> bool { line.chars().count() >= 8 && line.chars().all(|c| c == '─') }

pub(crate) fn queued(value: &str) -> Vec<String> {
    screen::lines(value).iter().filter_map(|line| {
        line.strip_prefix("▸ ")?.strip_suffix(" (alt+m to send immediately)").map(str::to_owned)
    }).collect()
}
