//! Claude Code's background subagents. While any runs, a dock sits under the
//! footer: `● main`, then one row per subagent, `◯ <agent type>  <name>` and
//! on the right its clock and tokens (`11s · ↓ 39.3k tokens`). The dock
//! outlives the turn that started them, and goes once every one has finished.
//! Each subagent also logs to `<session>/subagents/agent-*.jsonl`, with its
//! name in the `.meta.json` beside it; the last tool there is its activity.

use std::path::{Path, PathBuf};

use at_harness::{screen, text, tool, transcript, PaneView};
use at_proto::{Subagent, Subagents};
use serde_json::Value;

use crate::transcript::{current_session, project_dir};

pub(crate) fn read(view: &PaneView) -> Subagents {
    let mut found = dock(view.screen);
    if found.shown.is_empty() {
        return found;
    }
    if let Some(dir) = logs_dir(view) {
        for subagent in &mut found.shown {
            subagent.activity = last_tool(&dir, &subagent.goal);
        }
    }
    found
}

/// The screen above the dock: the dock sits under the footer, and the ask and
/// working readers look for the footer as the last line.
pub(crate) fn without_dock(mut lines: Vec<String>) -> Vec<String> {
    if let Some(main) = lines.iter().rposition(|line| line.trim() == "● main") {
        lines.truncate(main);
    }
    lines
}

/// The rows under `● main`, as the dock draws them.
pub(crate) fn dock(screen_text: &str) -> Subagents {
    let lines = screen::lines(screen_text);
    let Some(main) = lines.iter().rposition(|line| line.trim() == "● main") else {
        return Subagents::default();
    };
    let shown: Vec<Subagent> = lines[main + 1..].iter().map_while(|line| row(line)).collect();
    Subagents { live: u32::try_from(shown.len()).unwrap_or(u32::MAX), shown }
}

/// `◯ general-purpose  alpha      9s · ↓ 39.7k tokens`: fields apart by two or more spaces.
fn row(line: &str) -> Option<Subagent> {
    let text = line.trim();
    let glyph = text.chars().next().filter(|c| !c.is_alphanumeric())?;
    let fields: Vec<&str> =
        text[glyph.len_utf8()..].split("  ").map(str::trim).filter(|field| !field.is_empty()).collect();
    let (name, right) = match fields.as_slice() {
        [_kind, name, right] => (*name, Some(*right)),
        [_kind, name] => (*name, None),
        _ => return None,
    };
    let elapsed = right.and_then(|right| text::seconds(right.split(" · ").next().unwrap_or_default()));
    Some(Subagent { goal: name.to_owned(), elapsed, activity: None })
}

fn logs_dir(view: &PaneView) -> Option<PathBuf> {
    let session = current_session(view)?;
    let home = std::env::var_os("HOME")?;
    Some(project_dir(Path::new(&home), view.cwd).join(session).join("subagents"))
}

const HANDBACK: [&str; 1] = ["SubagentHandback"];

/// The last tool the newest subagent called `name` used.
pub(crate) fn last_tool(dir: &Path, name: &str) -> Option<String> {
    let newest = std::fs::read_dir(dir)
        .ok()?
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| path.to_string_lossy().ends_with(".meta.json"))
        .filter(|path| {
            std::fs::read(path)
                .ok()
                .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
                .is_some_and(|meta| meta.get("description").and_then(Value::as_str) == Some(name))
        })
        .filter_map(|path| Some((path.metadata().ok()?.modified().ok()?, path)))
        .max_by_key(|(modified, _)| *modified)?
        .1;
    let log = PathBuf::from(newest.to_string_lossy().trim_end_matches(".meta.json").to_owned() + ".jsonl");
    let records = transcript::records(&log)?;
    records.iter().rev().find_map(|record| {
        let blocks = record.get("message")?.get("content")?.as_array()?;
        blocks.iter().rev().find_map(|block| {
            if block.get("type").and_then(Value::as_str) != Some("tool_use") {
                return None;
            }
            let name = block.get("name")?.as_str()?;
            // The subagent reporting back to the main agent, not work it does.
            if HANDBACK.contains(&name) {
                return None;
            }
            let title = tool::title(block.get("input").unwrap_or(&Value::Null));
            Some(if title.is_empty() { tool::verb(name) } else { format!("{} {title}", tool::verb(name)) })
        })
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> String {
        std::fs::read_to_string(format!("{}/tests/fixtures/{name}", env!("CARGO_MANIFEST_DIR"))).expect("fixture")
    }

    #[test]
    fn the_dock_lists_each_subagent_with_its_clock() {
        assert_eq!(
            dock(&fixture("subagents-two.txt")),
            Subagents {
                live: 2,
                shown: vec![
                    Subagent { goal: "alpha".into(), elapsed: Some(9), activity: None },
                    Subagent { goal: "beta".into(), elapsed: Some(10), activity: None },
                ],
            }
        );
    }

    #[test]
    fn a_row_reads_longer_clocks_and_one_still_starting() {
        assert_eq!(row("  ◯ general-purpose  beta        1m 4s · ↓ 40.4k tokens").and_then(|s| s.elapsed), Some(64));
        assert_eq!(row("  ◯ Explore  look around the repo").map(|s| s.goal), Some("look around the repo".into()));
    }

    #[test]
    fn no_dock_no_subagents() {
        for name in ["subagents-done.txt", "idle.txt", "working-thinking.txt", "approval.txt"] {
            assert_eq!(dock(&fixture(name)), Subagents::default(), "{name}");
        }
    }

    #[test]
    fn activity_is_the_last_tool_of_the_newest_log_with_that_name() {
        let dir = PathBuf::from(format!("{}/tests/fixtures/subagents", env!("CARGO_MANIFEST_DIR")));
        assert_eq!(last_tool(&dir, "gamma"), Some("ran sleep 30 && echo gamma".into()));
        assert_eq!(last_tool(&dir, "nobody"), None);
    }
}
