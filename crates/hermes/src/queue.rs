//! What a Hermes pane holds for its next turns. Hermes keeps the queue in
//! process memory, so the store never has it; the session dock above the input
//! draws it live and drops it the moment the queue drains:
//!
//! ```text
//!  Queue · 2 queued · /queue list · Ctrl+R collapse
//!   1. first prompt
//!   2. second prompt, clipped to the pane width…
//!   +1 more
//! ```

use at_proto::Turn;

use crate::screen;

pub(crate) fn turns(screen_text: &str) -> Vec<Turn> {
    let lines = screen::lines(screen_text);
    let Some(heading) = lines.iter().rposition(|line| is_heading(line)) else {
        return Vec::new();
    };
    let mut turns = Vec::new();
    for line in &lines[heading + 1..] {
        let line = line.trim();
        if let Some(text) = item(line) {
            turns.push(Turn::You { text: text.to_owned(), at: None, answered: false, queued: true, media: Vec::new() });
        } else if let Some(more) = line.strip_prefix('+').filter(|rest| rest.ends_with(" more")) {
            turns.push(Turn::Note { text: format!("+{more} queued") });
            break;
        } else {
            break;
        }
    }
    turns
}

fn is_heading(line: &str) -> bool {
    let line = line.trim();
    line.starts_with("Queue · ") && line.contains(" queued")
}

fn item(line: &str) -> Option<&str> {
    let (number, text) = line.split_once(". ")?;
    (!number.is_empty() && number.chars().all(|c| c.is_ascii_digit())).then_some(text.trim())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn queued(text: &str) -> Turn {
        Turn::You { text: text.to_owned(), at: None, answered: false, queued: true, media: Vec::new() }
    }

    #[test]
    fn reads_the_dock_queue_above_the_input() {
        let screen = "  agent output\n  1. not a queue item\n Queue · 3 queued · /queue list · Ctrl+R collapse\n   1. deploy to staging\n   2. then run the smoke tests…\n   +1 more\n───── title ─\n❯ \n";
        assert_eq!(
            turns(screen),
            vec![
                queued("deploy to staging"),
                queued("then run the smoke tests…"),
                Turn::Note { text: "+1 more queued".to_owned() },
            ]
        );
    }

    #[test]
    fn no_dock_means_nothing_queued() {
        assert!(turns("  1. a numbered list in a reply\n❯ \n").is_empty());
    }
}
