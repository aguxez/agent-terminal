//! Codex's background terminals: an `exec_command` that is still running when
//! its yield time ends keeps going as a session, and Codex says how many under
//! the composer (`2 background terminals running · /ps to view · /stop to
//! close`) or in its working row. It lists them only on `/ps`, so the commands
//! come from the rollout: the script Codex ran (`tools.exec_command({cmd:"…"})`)
//! and its output, whose results carry a `session_id` while the command runs;
//! the command's `CommandExecution` item, with that id as `process_id`, is
//! logged when it ends. Output is logged only then too, so there is no
//! activity line.

use std::collections::HashSet;

use at_harness::background::{self, Started};
use at_harness::{screen, transcript, PaneView};
use at_proto::Processes;
use serde_json::Value;

use crate::rollout;
use crate::subagents::exec_commands;

pub(crate) fn read(view: &PaneView) -> Processes {
    let live = terminals(view.screen);
    if live == 0 {
        return Processes::default();
    }
    let started = rollout::records_for(view).map(|records| started(&records)).unwrap_or_default();
    background::processes(live, started, background::now())
}

/// The `N background terminal(s) running` note, bottom up.
pub(crate) fn terminals(screen_text: &str) -> u32 {
    screen::lines(screen_text)
        .iter()
        .rev()
        .find_map(|line| {
            line.split(" · ").find_map(|part| {
                let (count, rest) = part.trim().split_once(' ')?;
                matches!(rest, "background terminal running" | "background terminals running").then(|| count.parse().ok()).flatten()
            })
        })
        .unwrap_or(0)
}

/// Sessions the rollout started and has not seen end, oldest first.
pub(crate) fn started(records: &[Value]) -> Vec<Started> {
    let mut scripts: Vec<(&str, Vec<String>)> = Vec::new();
    let mut found: Vec<(String, Started)> = Vec::new();
    let mut ended: HashSet<String> = HashSet::new();
    for record in records {
        let Some(payload) = record.get("payload") else { continue };
        match payload.get("type").and_then(Value::as_str) {
            Some("custom_tool_call") if payload.get("name").and_then(Value::as_str) == Some("exec") => {
                let (Some(call), Some(input)) =
                    (payload.get("call_id").and_then(Value::as_str), payload.get("input").and_then(Value::as_str))
                else {
                    continue;
                };
                // Results pair with calls by order, so only scripts whose every call is an exec_command we read.
                let commands = exec_commands(input);
                if !input.contains("write_stdin(") && commands.len() == input.matches("exec_command(").count() {
                    scripts.push((call, commands));
                }
            }
            Some("custom_tool_call_output") => {
                let Some(call) = payload.get("call_id").and_then(Value::as_str) else { continue };
                let Some(at) = scripts.iter().position(|(id, _)| *id == call) else { continue };
                let (_, commands) = scripts.swap_remove(at);
                let results = results(payload);
                if results.len() != commands.len() {
                    continue;
                }
                let logged = record.get("timestamp").and_then(Value::as_str).and_then(transcript::unix_seconds);
                for (command, result) in commands.into_iter().zip(results) {
                    let Some(session) = result.get("session_id").and_then(Value::as_u64) else { continue };
                    let waited = result.get("wall_time_seconds").and_then(Value::as_f64).unwrap_or(0.0);
                    let started = logged.map(|at| at - waited.round() as i64);
                    found.push((session.to_string(), Started { command, started, activity: None }));
                }
            }
            Some("item_completed") => {
                let item = payload.get("item");
                if item.and_then(|item| item.get("type")).and_then(Value::as_str) == Some("CommandExecution") {
                    if let Some(id) = item.and_then(|item| item.get("process_id")).and_then(Value::as_str) {
                        ended.insert(id.to_owned());
                    }
                }
            }
            _ => {}
        }
    }
    found.into_iter().filter(|(session, _)| !ended.contains(session)).map(|(_, process)| process).collect()
}

/// The exec_command results a script printed (`{"chunk_id":…}`), each as it
/// is or inside `Promise.allSettled`'s `{"status":…,"value":…}`.
fn results(payload: &Value) -> Vec<Value> {
    let Some(items) = payload.get("output").and_then(Value::as_array) else { return Vec::new() };
    items
        .iter()
        .filter_map(|item| item.get("text").and_then(Value::as_str))
        .filter_map(|text| serde_json::from_str::<Value>(text.trim()).ok())
        .map(|value| value.get("value").cloned().unwrap_or(value))
        .filter(|value| value.get("chunk_id").is_some())
        .collect()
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
    fn the_note_counts_the_live_terminals() {
        assert_eq!(terminals(&fixture("background-two.txt")), 2);
        assert_eq!(terminals(&fixture("working.txt")), 1);
        for name in ["idle.txt", "composer-empty.txt", "working-streaming.txt"] {
            assert_eq!(terminals(&fixture(name)), 0, "{name}");
        }
    }

    #[test]
    fn a_session_runs_until_its_command_execution_is_logged() {
        let all = records();
        let commands = |records: &[Value]| started(records).into_iter().map(|process| process.command).collect::<Vec<_>>();
        // The nohup script ended at once (no session_id); the next started two sessions.
        assert_eq!(commands(&all[..5]), ["for i in $(seq 1 200); do echo tick $i; sleep 1; done", "sleep 240"]);
        assert_eq!(commands(&all[..6]), ["sleep 240"]);
        assert!(commands(&all).is_empty());
    }

    #[test]
    fn a_running_session_has_its_clock() {
        let all = records();
        let start = transcript::unix_seconds("2026-11-19T20:51:26.000Z").expect("stamp");
        assert_eq!(
            background::processes(terminals(&fixture("background-two.txt")), started(&all[..5]), start + 30),
            Processes {
                live: 2,
                shown: vec![
                    Process { command: "for i in $(seq 1 200); do echo tick $i; sleep 1; done".into(), elapsed: Some(30), activity: None },
                    Process { command: "sleep 240".into(), elapsed: Some(30), activity: None },
                ],
            }
        );
    }

    #[test]
    fn scripts_that_mix_other_calls_are_not_paired() {
        let call = serde_json::json!({"payload": {"type": "custom_tool_call", "name": "exec", "call_id": "c1",
            "input": "tools.exec_command({cmd:\"sleep 9\"}); tools.write_stdin({session_id:3})"}});
        let output = serde_json::json!({"timestamp": "2026-11-19T20:51:27.827Z", "payload": {"type": "custom_tool_call_output", "call_id": "c1",
            "output": [{"type": "input_text", "text": "{\"chunk_id\":\"a\",\"wall_time_seconds\":1.0,\"session_id\":3,\"output\":\"\"}"}]}});
        assert!(started(&[call, output]).is_empty());
    }
}
