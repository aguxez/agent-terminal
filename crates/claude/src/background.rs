//! Claude Code's background shells (`Bash` with `run_in_background`). The
//! footer counts the live ones (`⏵⏵ auto mode on · 2 shells · ↓ to manage`) and
//! draws no list unless you open it, so the commands come from the session
//! log: each start is a `Bash` call whose result carries `backgroundTaskId`
//! and the file its output goes to, and each end is a `<task-notification>`
//! naming that task (queued, then delivered as a user record). The activity is
//! the last line of the output file.

use std::collections::{HashMap, HashSet};
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

use at_harness::background::{self, Started};
use at_harness::{screen, transcript, PaneView};
use at_proto::Processes;
use serde_json::Value;

use crate::subagents::without_dock;

/// Bytes read from the end of an output file for its last line.
const OUTPUT_TAIL: u64 = 4096;
const OUTPUT_AT: &str = "Output is being written to: ";

pub(crate) fn read(view: &PaneView) -> Processes {
    let live = shells(view.screen);
    if live == 0 {
        return Processes::default();
    }
    let started = crate::transcript::records_for(view).map(|records| started(&records, last_output)).unwrap_or_default();
    background::processes(live, started, background::now())
}

/// `N shell` or `N shells` among the footer's ` · ` parts.
pub(crate) fn shells(screen_text: &str) -> u32 {
    let lines = without_dock(screen::lines(screen_text));
    let Some(footer) = lines.iter().rev().find(|line| !line.trim().is_empty()) else { return 0 };
    footer
        .split(" · ")
        .find_map(|part| {
            let (count, word) = part.trim().split_once(' ')?;
            matches!(word, "shell" | "shells").then(|| count.parse().ok()).flatten()
        })
        .unwrap_or(0)
}

/// Background shells the log started and has not heard end, oldest first;
/// `output` gives the last line of an output file.
pub(crate) fn started(records: &[Value], output: impl Fn(&Path) -> Option<String>) -> Vec<Started> {
    let mut commands: HashMap<&str, &str> = HashMap::new();
    let mut ended: HashSet<String> = HashSet::new();
    let mut found: Vec<(String, Started)> = Vec::new();
    for record in records {
        for block in blocks(record) {
            match block.get("type").and_then(Value::as_str) {
                Some("tool_use") if block.get("name").and_then(Value::as_str) == Some("Bash") => {
                    let input = block.get("input");
                    let background = input.and_then(|input| input.get("run_in_background")).and_then(Value::as_bool) == Some(true);
                    let (Some(id), Some(command)) =
                        (block.get("id").and_then(Value::as_str), input.and_then(|input| input.get("command")).and_then(Value::as_str))
                    else {
                        continue;
                    };
                    if background {
                        commands.insert(id, command);
                    }
                }
                Some("tool_result") => {
                    let Some(task) = record.get("toolUseResult").and_then(|result| result.get("backgroundTaskId")).and_then(Value::as_str)
                    else {
                        continue;
                    };
                    let Some(command) = block.get("tool_use_id").and_then(Value::as_str).and_then(|id| commands.get(id)) else { continue };
                    let started = record.get("timestamp").and_then(Value::as_str).and_then(transcript::unix_seconds);
                    let activity = output_file(block).and_then(|path| output(Path::new(path)));
                    found.push((task.to_owned(), Started { command: (*command).to_owned(), started, activity }));
                }
                _ => {}
            }
        }
        for text in texts(record) {
            ended.extend(task_ids(text));
        }
    }
    found.into_iter().filter(|(task, _)| !ended.contains(task)).map(|(_, process)| process).collect()
}

fn blocks(record: &Value) -> &[Value] {
    record.get("message").and_then(|message| message.get("content")).and_then(Value::as_array).map_or(&[], Vec::as_slice)
}

/// Where a notification can sit: a user record's text, a queued prompt, an
/// attachment Claude absorbed into a running turn.
fn texts(record: &Value) -> Vec<&str> {
    let message = record.get("message").and_then(|message| message.get("content"));
    let prompt = record.get("attachment").and_then(|attachment| attachment.get("prompt"));
    [message, record.get("content"), prompt]
        .into_iter()
        .flatten()
        .flat_map(|value| match value {
            Value::String(text) => vec![text.as_str()],
            Value::Array(items) => items.iter().filter_map(|item| item.get("text").and_then(Value::as_str)).collect(),
            _ => Vec::new(),
        })
        .filter(|text| text.contains("<task-notification>"))
        .collect()
}

fn task_ids(text: &str) -> impl Iterator<Item = String> + '_ {
    text.split("<task-id>").skip(1).filter_map(|rest| rest.split_once("</task-id>").map(|(id, _)| id.trim().to_owned()))
}

/// `… Output is being written to: <path>. You will be notified …`
fn output_file(block: &Value) -> Option<&str> {
    let text = match block.get("content")? {
        Value::String(text) => text.as_str(),
        Value::Array(items) => items.iter().find_map(|item| item.get("text").and_then(Value::as_str))?,
        _ => return None,
    };
    let rest = &text[text.find(OUTPUT_AT)? + OUTPUT_AT.len()..];
    let end = rest.find(". ").unwrap_or(rest.len());
    Some(rest[..end].trim_end_matches('.'))
}

fn last_output(path: &Path) -> Option<String> {
    let mut file = std::fs::File::open(path).ok()?;
    let length = file.metadata().ok()?.len();
    file.seek(SeekFrom::Start(length.saturating_sub(OUTPUT_TAIL))).ok()?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).ok()?;
    background::last_line(&String::from_utf8_lossy(&bytes))
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::Process;

    fn fixture(name: &str) -> String {
        std::fs::read_to_string(format!("{}/tests/fixtures/{name}", env!("CARGO_MANIFEST_DIR"))).expect("fixture")
    }

    fn records() -> Vec<Value> {
        fixture("background.jsonl").lines().map(|line| serde_json::from_str(line).expect("record")).collect()
    }

    #[test]
    fn the_footer_counts_the_live_shells() {
        assert_eq!(shells(&fixture("shells-two.txt")), 2);
        assert_eq!(shells(&fixture("shells-one.txt")), 1);
        // The footer sits above the subagent dock; those subagents ran two shells.
        assert_eq!(shells(&fixture("subagents-two.txt")), 2);
        for name in ["idle.txt", "working-thinking.txt", "working-with-dock.txt"] {
            assert_eq!(shells(&fixture(name)), 0, "{name}");
        }
    }

    #[test]
    fn shells_end_with_their_task_notification() {
        let all = records();
        let commands = |records: &[Value]| started(records, |_| None).into_iter().map(|process| process.command).collect::<Vec<_>>();
        // Both started; the tick loop's notification is the fifth record, sleep's the seventh.
        assert_eq!(commands(&all[..4]), ["for i in $(seq 1 200); do echo tick $i; sleep 1; done", "sleep 240"]);
        assert_eq!(commands(&all[..5]), ["sleep 240"]);
        assert_eq!(commands(&all), ["for i in $(seq 1 120); do echo line $i; sleep 1; done"]);
    }

    #[test]
    fn a_shell_has_its_clock_and_the_last_line_of_its_output() {
        let all = records();
        let found = started(&all, |path| path.ends_with("borhxtd2b.output").then(|| "line 29".to_owned()));
        let start = transcript::unix_seconds("2026-11-19T20:57:27.942Z").expect("stamp");
        assert_eq!(
            background::processes(shells(&fixture("shells-one.txt")), found, start + 29),
            Processes {
                live: 1,
                shown: vec![Process {
                    command: "for i in $(seq 1 120); do echo line $i; sleep 1; done".into(),
                    elapsed: Some(29),
                    activity: Some("line 29".into()),
                }],
            }
        );
    }
}
