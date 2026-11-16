//! The one way a log line leaves this process.
//!
//! What goes to stderr is sizes, timings, ids and tool names: never what Miguel
//! said, what an agent wrote, or the sentence that was spoken. The deployed
//! unit's `OnFailure` sends the journal's tail to Telegram, so a transcript in a
//! log line is a transcript on a phone. Tests capture these lines instead of
//! printing them, which is how that rule is checked.

use std::cell::RefCell;

thread_local! {
    static SINK: RefCell<Option<Vec<String>>> = const { RefCell::new(None) };
}

/// One line, never with a newline of its own.
pub fn line(text: impl AsRef<str>) {
    let text = text.as_ref();
    let captured = SINK.with(|sink| match sink.borrow_mut().as_mut() {
        Some(lines) => {
            lines.push(text.to_owned());
            true
        }
        None => false,
    });
    if !captured {
        eprintln!("{text}");
    }
}

/// Keeps every line this thread logs from now on (a conductor's tasks run on
/// the test's own runtime thread).
#[cfg(test)]
pub fn capture() {
    SINK.with(|sink| *sink.borrow_mut() = Some(Vec::new()));
}

#[cfg(test)]
pub fn captured() -> Vec<String> {
    SINK.with(|sink| sink.borrow_mut().take()).unwrap_or_default()
}

#[cfg(test)]
pub fn stop() {
    SINK.with(|sink| *sink.borrow_mut() = None);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_captured_line_does_not_reach_stderr() {
        capture();
        line("» 62 chars");
        line(format!("[tool] {} pane=w1:p2 (3 chars)", "mcp__fleet__tell"));
        let lines = captured();
        assert_eq!(lines, ["» 62 chars", "[tool] mcp__fleet__tell pane=w1:p2 (3 chars)"]);
        stop();
    }
}
