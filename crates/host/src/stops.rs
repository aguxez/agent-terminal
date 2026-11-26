//! The zen view's record of a stop. The harness keeps no trace of an
//! interrupt in its store, so the host remembers each stop per pane and lays a
//! `stop` tool line into the turns at the point the turn ended.

use std::collections::HashMap;
use std::time::{Duration, Instant};

use at_proto::{Busy, PaneId, Turn};

#[derive(Default)]
struct PaneStops {
    /// sent, but the turn still runs: placed once the status rule says it ended
    pending: Option<Turn>,
    /// (number of store turns before it, the line)
    placed: Vec<(usize, Turn)>,
    /// store turns at the last read; fewer means a new session (`/clear`)
    last_len: usize,
}

#[derive(Default)]
pub struct Stops {
    panes: HashMap<PaneId, PaneStops>,
}

impl Stops {
    pub fn sent(&mut self, pane: &PaneId, keys: &str, elapsed: Option<u32>) {
        let title = match elapsed {
            Some(seconds) => format!("sent {keys} after {}", clock(seconds)),
            None => format!("sent {keys}"),
        };
        self.panes.entry(pane.clone()).or_default().pending = Some(Turn::Tool { verb: "stop".to_owned(), title });
    }

    /// The turns with this pane's stop lines laid in. `queued` entries at the
    /// end come from the queue dock, not the store, and always stay last.
    pub fn apply(&mut self, pane: &PaneId, mut turns: Vec<Turn>, queued: usize, busy: Option<&Busy>) -> Vec<Turn> {
        let Some(stops) = self.panes.get_mut(pane) else { return turns };
        let stored = turns.len().saturating_sub(queued);
        if stored < stops.last_len {
            stops.placed.clear();
        }
        stops.last_len = stored;
        if busy.is_none() {
            if let Some(line) = stops.pending.take() {
                stops.placed.push((stored, line));
            }
        }
        for (shift, (at, line)) in stops.placed.iter().enumerate() {
            turns.insert((*at).min(stored) + shift, line.clone());
        }
        turns
    }
}

/// When a pane's status rule is worth sending again. The clock is not: the
/// phone counts it on its own, so only a jump (a new turn, a stalled read) goes out.
pub fn working_changed(last: Option<&(Option<Busy>, Instant)>, now: &Option<Busy>, at: Instant) -> bool {
    let Some((before, read_at)) = last else { return true };
    match (before, now) {
        (None, None) => false,
        (Some(before), Some(now)) => {
            if before.verb != now.verb || before.extras != now.extras {
                return true;
            }
            match (before.elapsed, now.elapsed) {
                (Some(before), Some(now)) => {
                    let expected = u64::from(before) + at.saturating_duration_since(*read_at).as_secs();
                    expected.abs_diff(u64::from(now)) > CLOCK_SLACK.as_secs()
                }
                (before, now) => before != now,
            }
        }
        _ => true,
    }
}

/// The phone's clock may drift this far from the bar's before it is corrected.
const CLOCK_SLACK: Duration = Duration::from_secs(2);

/// Seconds into the turn now, from the last read of the bar.
pub fn elapsed_now(last: Option<&(Option<Busy>, Instant)>, at: Instant) -> Option<u32> {
    let (Some(busy), read_at) = last? else { return None };
    let since = u32::try_from(at.saturating_duration_since(*read_at).as_secs()).unwrap_or(u32::MAX);
    busy.elapsed.map(|elapsed| elapsed.saturating_add(since))
}

/// The same shape as Hermes's own clock: `14s`, `10m 3s`, `1h 2m`.
pub fn clock(seconds: u32) -> String {
    match seconds {
        0..=59 => format!("{seconds}s"),
        60..=3599 => format!("{}m {}s", seconds / 60, seconds % 60),
        _ => format!("{}h {}m", seconds / 3600, seconds / 60 % 60),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pane() -> PaneId {
        PaneId("w1:p1".into())
    }

    fn you(text: &str) -> Turn {
        Turn::You { text: text.into(), at: Some(1), answered: false, queued: false, media: Vec::new() }
    }

    fn queued(text: &str) -> Turn {
        Turn::You { text: text.into(), at: None, answered: false, queued: true, media: Vec::new() }
    }

    fn agent(text: &str) -> Turn {
        Turn::Agent { text: text.into(), complete: false, media: Vec::new() }
    }

    fn stop(title: &str) -> Turn {
        Turn::Tool { verb: "stop".into(), title: title.into() }
    }

    fn busy(elapsed: u32) -> Busy {
        Busy { verb: Some("musing…".into()), elapsed: Some(elapsed), extras: vec!["opus 5.5".into()] }
    }

    #[test]
    fn a_stop_shows_once_the_turn_ended_after_the_partial_reply() {
        let mut stops = Stops::default();
        stops.sent(&pane(), "Esc Esc", Some(14));
        let running = vec![you("count")];
        assert_eq!(stops.apply(&pane(), running.clone(), 0, Some(&busy(15))), running);
        let ended = vec![you("count"), agent("one two")];
        assert_eq!(stops.apply(&pane(), ended, 0, None), vec![you("count"), agent("one two"), stop("sent Esc Esc after 14s")]);
        let next = vec![you("count"), agent("one two"), you("again"), queued("later")];
        assert_eq!(
            stops.apply(&pane(), next, 1, None),
            vec![you("count"), agent("one two"), stop("sent Esc Esc after 14s"), you("again"), queued("later")]
        );
    }

    #[test]
    fn a_new_session_drops_the_old_stops() {
        let mut stops = Stops::default();
        stops.sent(&pane(), "Esc Esc", None);
        assert_eq!(stops.apply(&pane(), vec![you("a"), agent("b")], 0, None).len(), 3);
        assert_eq!(stops.apply(&pane(), Vec::new(), 0, None), Vec::new());
        assert_eq!(stops.apply(&pane(), vec![you("c"), agent("d"), you("e")], 0, None).len(), 3);
    }

    #[test]
    fn the_clock_alone_does_not_resend_the_bar() {
        let start = Instant::now();
        let last = (Some(busy(10)), start);
        assert!(!working_changed(Some(&last), &Some(busy(13)), start + Duration::from_secs(3)));
        assert!(working_changed(Some(&last), &Some(busy(2)), start + Duration::from_secs(3)));
        assert!(working_changed(Some(&last), &None, start));
        assert!(working_changed(None, &None, start));
        let mut word = busy(13);
        word.verb = Some("pondering…".into());
        assert!(working_changed(Some(&last), &Some(word), start + Duration::from_secs(3)));
        assert_eq!(elapsed_now(Some(&last), start + Duration::from_secs(4)), Some(14));
    }

    #[test]
    fn clock_matches_hermes() {
        assert_eq!(clock(14), "14s");
        assert_eq!(clock(603), "10m 3s");
        assert_eq!(clock(3720), "1h 2m");
    }
}
