use at_harness::{screen, text};
use at_proto::{Subagent, Subagents};

pub(crate) fn read(value: &str) -> Subagents {
    let lines = screen::lines(value);
    let footer = lines.iter().rev().find(|line| !line.trim().is_empty()).map(String::as_str).unwrap_or("");
    let live = footer.split(" · ").find_map(|part| part.trim().strip_suffix(" subagent(s)")?.parse::<u32>().ok()).unwrap_or(0);
    let shown: Vec<Subagent> = lines.iter().filter_map(|line| {
        let row = line.trim().strip_prefix("● Agent(")?;
        let (goal, tail) = row.split_once(") · ")?;
        let goal = goal.split_once(": ").map_or(goal, |(_, title)| title).to_owned();
        let (body, clock) = tail.rsplit_once(" · ")?;
        let activity = body.split_once("  ").map(|(_, activity)| activity.trim().to_owned()).filter(|value| !value.is_empty());
        Some(Subagent { goal, elapsed: text::seconds(clock), activity })
    }).collect();
    Subagents { live: live.max(u32::try_from(shown.len()).unwrap_or(u32::MAX)), shown }
}
