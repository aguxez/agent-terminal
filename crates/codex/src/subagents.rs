//! Codex's subagents. Codex draws no list of them: its transcript says
//! `Started /root/alpha` and later `Completed /root/alpha`. The parent's
//! rollout logs the same as `SubAgentActivity` items (`started`, then
//! `completed` or `interrupted`, keyed by the child's thread id), and each
//! child has a rollout of its own, whose last tool is its activity.

use std::path::Path;
#[cfg(test)]
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

use at_harness::transcript;
use at_proto::{Subagent, Subagents, Turn};
use serde_json::Value;

/// One child the parent started and has not heard finish.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Running {
    pub thread: String,
    /// The last part of its agent path (`/root/alpha` → `alpha`): the task name it was given.
    pub name: String,
    pub started: Option<i64>,
}

pub(crate) fn running(records: &[Value]) -> Vec<Running> {
    let mut live: Vec<Running> = Vec::new();
    for record in records {
        let Some(item) = record.get("payload").and_then(|payload| payload.get("item")) else { continue };
        if item.get("type").and_then(Value::as_str) != Some("SubAgentActivity") {
            continue;
        }
        let Some(thread) = item.get("agent_thread_id").and_then(Value::as_str) else { continue };
        match item.get("kind").and_then(Value::as_str) {
            Some("started") => {
                let path = item.get("agent_path").and_then(Value::as_str).unwrap_or(thread);
                let name = path.rsplit('/').next().unwrap_or(path).to_owned();
                let started = record.get("timestamp").and_then(Value::as_str).and_then(transcript::unix_seconds);
                live.retain(|child| child.thread != thread);
                live.push(Running { thread: thread.to_owned(), name, started });
            }
            Some("completed" | "interrupted") => live.retain(|child| child.thread != thread),
            _ => {}
        }
    }
    live
}

/// The children still running, with their clocks at `now` and each one's last
/// tool from `activity` (given the child's thread id).
pub(crate) fn subagents(records: &[Value], now: i64, activity: impl Fn(&str) -> Option<String>) -> Subagents {
    let shown: Vec<Subagent> = running(records)
        .into_iter()
        .map(|child| Subagent {
            elapsed: child.started.and_then(|started| u32::try_from(now - started).ok()),
            activity: activity(&child.thread),
            goal: child.name,
        })
        .collect();
    Subagents { live: u32::try_from(shown.len()).unwrap_or(u32::MAX), shown }
}

pub(crate) fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| i64::try_from(since.as_secs()).unwrap_or(0))
}

/// The child's last tool, from its own rollout. A command is logged as a
/// finished item only when it ends, so a call still running is read from the
/// script the child sent (`tools.exec_command({cmd:"…"})`).
pub(crate) fn last_tool(rollout: &Path) -> Option<String> {
    let records = transcript::records(rollout)?;
    records.iter().rev().find_map(|record| {
        let payload = record.get("payload")?;
        match payload.get("type").and_then(Value::as_str)? {
            "custom_tool_call" => payload.get("input").and_then(Value::as_str).and_then(exec_command).map(|cmd| format!("ran {cmd}")),
            "item_completed" => {
                let turns = crate::rollout::turns_from_records(std::slice::from_ref(record));
                turns.into_iter().find_map(|turn| match turn {
                    Turn::Tool { verb, title } if title.is_empty() => Some(verb),
                    Turn::Tool { verb, title } => Some(format!("{verb} {title}")),
                    _ => None,
                })
            }
            _ => None,
        }
    })
}

/// The command in `tools.exec_command({cmd:"…", …})`, unescaped and clipped.
fn exec_command(script: &str) -> Option<String> {
    exec_commands(script).into_iter().next().map(|cmd| at_harness::tool::title(&Value::String(cmd)))
}

/// Every `tools.exec_command({cmd:"…"})` in a script, unescaped, in order.
pub(crate) fn exec_commands(script: &str) -> Vec<String> {
    script.split("exec_command(").skip(1).filter_map(cmd_of).collect()
}

fn cmd_of(call: &str) -> Option<String> {
    let open = ["cmd:\"", "\"cmd\":\""].iter().filter_map(|key| Some(call.find(key)? + key.len())).min()?;
    let mut out = String::new();
    let mut chars = call[open..].chars();
    while let Some(c) = chars.next() {
        match c {
            '"' => return Some(out),
            '\\' => match chars.next()? {
                'n' => out.push('\n'),
                't' => out.push('\t'),
                other => out.push(other),
            },
            c => out.push(c),
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn records() -> Vec<Value> {
        let path = format!("{}/tests/fixtures/subagents.jsonl", env!("CARGO_MANIFEST_DIR"));
        transcript::tail(Path::new(&path), transcript::TAIL_BYTES).expect("fixture")
    }

    fn at_stamp(records: &[Value], stamp: &str) -> usize {
        records.iter().position(|record| record.get("timestamp").and_then(Value::as_str) == Some(stamp)).expect("stamp")
    }

    #[test]
    fn started_children_run_until_they_complete() {
        let all = records();
        // Both started; alpha completed at 17:27:14, beta at 17:27:25.
        let at = |stamp: &str| at_stamp(&all, stamp);
        let names = |records: &[Value]| running(records).into_iter().map(|child| child.name).collect::<Vec<_>>();
        assert_eq!(names(&all[..at("2026-11-12T17:27:14.000Z")]), ["alpha", "beta"]);
        assert_eq!(names(&all[..at("2026-11-12T17:27:25.000Z")]), ["beta"]);
        assert!(names(&all).is_empty());
    }

    #[test]
    fn a_running_child_has_a_clock_and_its_activity() {
        let all = records();
        let before_end = &all[..at_stamp(&all, "2026-11-12T17:27:14.000Z")];
        let start = transcript::unix_seconds("2026-11-12T17:26:27.000Z").expect("stamp");
        let found = subagents(before_end, start + 30, |thread| Some(format!("ran in {}", &thread[..8])));
        assert_eq!(found.live, 2);
        assert_eq!(found.shown[0], Subagent { goal: "alpha".into(), elapsed: Some(30), activity: Some("ran in 01a1d0cb".into()) });
    }

    #[test]
    fn a_running_command_is_read_from_the_script_the_child_sent() {
        let path = PathBuf::from(format!("{}/tests/fixtures/subagent-child.jsonl", env!("CARGO_MANIFEST_DIR")));
        assert_eq!(last_tool(&path), Some("ran sleep 35 && echo ok".into()));
        assert_eq!(exec_command(r#"text(await tools.exec_command({cmd:"grep -n \"a b\" x.rs",yield_time_ms:1000}));"#), Some(r#"grep -n "a b" x.rs"#.into()));
        assert_eq!(exec_command("text(await tools.write_stdin({session_id:1}));"), None);
    }

    #[test]
    fn an_interrupted_child_stops_counting() {
        let started = serde_json::json!({"timestamp": "2026-11-12T17:00:00.000Z", "payload": {"item": {"type": "SubAgentActivity", "kind": "started", "agent_thread_id": "t1", "agent_path": "/root/x"}}});
        let stopped = serde_json::json!({"payload": {"item": {"type": "SubAgentActivity", "kind": "interrupted", "agent_thread_id": "t1"}}});
        assert_eq!(running(std::slice::from_ref(&started)).len(), 1);
        assert!(running(&[started, stopped]).is_empty());
    }
}
