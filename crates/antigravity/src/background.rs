use at_harness::{background::{self, Started}, screen};
use at_proto::Processes;

pub(crate) fn read(value: &str) -> Processes {
    let lines = screen::lines(value);
    let footer = lines.iter().rev().find(|line| !line.trim().is_empty()).map(String::as_str).unwrap_or("");
    let live = footer.split(" · ").find_map(|part| part.trim().strip_suffix(" task(s)")?.parse::<u32>().ok()).unwrap_or(0);
    let started = lines.iter().filter_map(|line| {
        let row = line.trim().strip_prefix("● [")?;
        let (clock, command) = row.split_once("] ")?;
        if clock.len() != 8 || !clock.bytes().enumerate().all(|(at, byte)| if at == 2 || at == 5 { byte == b':' } else { byte.is_ascii_digit() }) { return None; }
        Some(Started { command: command.strip_suffix(" running")?.to_owned(), started: None, activity: None })
    }).collect();
    background::processes(live, started, background::now())
}
