use at_harness::{composer::Composer, screen};

const COMPOSER: Composer = Composer { glyph: '>', token: "[Image", placeholders: &["Auto mode: edits & safe commands auto-approved (shift+tab to cycle)"] };

pub(crate) fn unsent(value: &str, text: &str) -> Option<bool> {
    if super::ask::read(value).is_some() { return None; }
    let lines = screen::lines(value);
    let start = lines.iter().enumerate().rfind(|(at, line)| *at > 0 && line.starts_with('>') && is_rule(&lines[at - 1]))?.0;
    let end = (start + 1..lines.len()).find(|at| is_rule(&lines[*at]))?;
    let rows = &lines[start..end];
    if text.trim().is_empty() && lines[..start].iter().rev().take(8).any(|line| line.contains("📎") && line.contains("media attached")) {
        return Some(true);
    }
    Some(COMPOSER.holds(rows, text))
}

fn is_rule(line: &str) -> bool { line.chars().count() >= 8 && line.chars().all(|c| c == '─') }

pub(crate) fn queued(value: &str) -> Vec<String> {
    screen::lines(value).iter().filter_map(|line| {
        line.strip_prefix("▸ ")?.strip_suffix(" (alt+m to send immediately)").map(str::to_owned)
    }).collect()
}
