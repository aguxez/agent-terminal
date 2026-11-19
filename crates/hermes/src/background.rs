//! Background processes Hermes started (`terminal(background=true)`). Every
//! Hermes keeps a checkpoint of the processes it runs in `processes.json`
//! beside its profile's `state.db`, rewritten whenever one starts or ends: the
//! command (credentials masked), its pid and starttime, when it started, and
//! the session that owns it (`owner_task_id`). The TUI's own dock rows
//! (`▾ Processes · 1 running`, `⚙ <command> · 0s · starting`) are not read:
//! their clock does not move and their redraws leave stray cells behind.
//! Hermes keeps their output in memory, so there is no activity line.

use at_harness::background::{self, Started};
use at_harness::PaneView;
use at_proto::Processes;
use serde_json::Value;

use crate::process;
use crate::store::Store;

const CHECKPOINT: &str = "processes.json";

pub(crate) fn read(view: &PaneView) -> Processes {
    let Some(store) = Store::for_pane(view) else { return Processes::default() };
    let (Some(session), Some(home)) = (store.session_id(view), store.path().parent()) else {
        return Processes::default();
    };
    let Ok(text) = std::fs::read_to_string(home.join(CHECKPOINT)) else { return Processes::default() };
    of_session(&text, &session, background::now(), |pid, ticks| process::start_ticks(pid) == Some(ticks))
}

/// The session's processes in a checkpoint, oldest first. An entry whose
/// process is gone (`alive` given its pid and starttime) is one a Hermes that
/// died never took out.
pub(crate) fn of_session(text: &str, session: &str, now: i64, alive: impl Fn(u32, u64) -> bool) -> Processes {
    let Ok(Value::Array(entries)) = serde_json::from_str::<Value>(text) else { return Processes::default() };
    let mut started: Vec<(f64, Started)> = entries
        .iter()
        .filter(|entry| entry.get("owner_task_id").and_then(Value::as_str) == Some(session))
        .filter(|entry| {
            let pid = entry.get("pid").and_then(Value::as_u64).and_then(|pid| u32::try_from(pid).ok());
            let ticks = entry.get("host_start_time").and_then(Value::as_u64);
            pid.zip(ticks).is_some_and(|(pid, ticks)| alive(pid, ticks))
        })
        .map(|entry| {
            let at = entry.get("started_at").and_then(Value::as_f64);
            let command = entry.get("command").and_then(Value::as_str).unwrap_or_default().to_owned();
            (at.unwrap_or(0.0), Started { command, started: at.map(|at| at as i64), activity: None })
        })
        .collect();
    started.sort_by(|a, b| a.0.total_cmp(&b.0));
    let started: Vec<Started> = started.into_iter().map(|(_, process)| process).collect();
    background::processes(u32::try_from(started.len()).unwrap_or(u32::MAX), started, now)
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::Process;

    const SESSION: &str = "local-dee88cb91f5f0b9f684963a806b6cf77c1f3540f2df41137988ed96a8f89d1dd";

    fn fixture() -> String {
        std::fs::read_to_string(format!("{}/tests/fixtures/processes.json", env!("CARGO_MANIFEST_DIR"))).expect("fixture")
    }

    #[test]
    fn the_session_s_live_processes_with_their_clocks() {
        let found = of_session(&fixture(), SESSION, 1_795_121_489, |_, _| true);
        assert_eq!(
            found,
            Processes {
                live: 2,
                shown: vec![
                    Process { command: "for i in $(seq 1 200); do echo tick $i; sleep 1; done".into(), elapsed: Some(60), activity: None },
                    Process { command: "sleep 240".into(), elapsed: Some(60), activity: None },
                ],
            }
        );
    }

    #[test]
    fn another_session_s_and_dead_processes_are_left_out() {
        assert_eq!(of_session(&fixture(), "local-someone-else", 0, |_, _| true), Processes::default());
        let found = of_session(&fixture(), SESSION, 0, |pid, _| pid != 3_141_046);
        assert_eq!(found.shown.iter().map(|process| process.command.as_str()).collect::<Vec<_>>(), ["sleep 240"]);
    }

    #[test]
    fn an_unreadable_checkpoint_is_no_processes() {
        assert_eq!(of_session("", SESSION, 0, |_, _| true), Processes::default());
        assert_eq!(of_session("[]", SESSION, 0, |_, _| true), Processes::default());
    }
}
