//! Holds an ask back until herdr's view of the pane settles.
//!
//! A Hermes approval is often read off the screen while herdr still calls the
//! pane working (the host's waiting fallback), and a moment later herdr marks
//! it blocked under a new `state_change_seq`. The gateway then says resolved
//! for the first episode and asked for the second within half a second, for
//! the same question. Sent as it comes, that buzzes the phone twice. So an ask
//! goes out only once its pane has stayed asked for [`SETTLE`], and a
//! resolution of a notified ask waits as long, so the same question asked
//! again under a new episode replaces the notification instead of clearing and
//! re-raising it. Pure: the caller passes the time in.

use std::collections::HashMap;
use std::time::{Duration, Instant};

use at_proto::{PaneId, PushNote, Question};

use crate::push::Event;

/// Longer than herdr's blocked → working → blocked flicker (about 0.4 s seen
/// on devbox), short enough that a notification still feels immediate.
pub const SETTLE: Duration = Duration::from_millis(1500);

enum Held {
    /// Not told to anyone yet.
    Ask { note: PushNote, until: Instant },
    /// The phones were told `shown`; this is its resolution, waiting.
    Resolution { note: PushNote, until: Instant },
}

impl Held {
    fn until(&self) -> Instant {
        match self {
            Held::Ask { until, .. } | Held::Resolution { until, .. } => *until,
        }
    }
}

pub struct Settle {
    wait: Duration,
    held: HashMap<PaneId, Held>,
    /// the question each pane's notification shows now
    shown: HashMap<PaneId, Question>,
}

impl Default for Settle {
    fn default() -> Self {
        Self::new(SETTLE)
    }
}

impl Settle {
    pub fn new(wait: Duration) -> Self {
        Self { wait, held: HashMap::new(), shown: HashMap::new() }
    }

    /// What may go to the notifier now, given one more event.
    pub fn push(&mut self, event: Event, now: Instant) -> Vec<Event> {
        match event {
            Event::Asked(note) => self.asked(note, now),
            Event::Resolved(note) => self.resolved(note, now),
            other => vec![other],
        }
    }

    fn asked(&mut self, note: PushNote, now: Instant) -> Vec<Event> {
        let PushNote::Asked { question, .. } = &note else { return Vec::new() };
        let pane = question.pane.clone();
        match self.held.remove(&pane) {
            // Still settling: the newest read wins, the first deadline stands,
            // so a pane that keeps flickering still notifies on time.
            Some(Held::Ask { until, .. }) => {
                self.held.insert(pane, Held::Ask { note, until });
                Vec::new()
            }
            Some(Held::Resolution { note: resolution, until }) => {
                if self.shown.get(&pane).is_some_and(|shown| shown == question) {
                    // The host read the answered screen once more before herdr
                    // moved on: the phones already show exactly this, so keep
                    // waiting for the resolution that follows.
                    self.held.insert(pane, Held::Resolution { note: resolution, until });
                    Vec::new()
                } else if self.shown.get(&pane).is_some_and(|shown| same_question(shown, question)) {
                    self.shown.insert(pane, question.clone());
                    vec![Event::Replaced { resolved: Box::new(resolution), asked: Box::new(note) }]
                } else {
                    self.shown.remove(&pane);
                    self.held.insert(pane, Held::Ask { note, until: now + self.wait });
                    vec![Event::Resolved(resolution)]
                }
            }
            None => {
                self.held.insert(pane, Held::Ask { note, until: now + self.wait });
                Vec::new()
            }
        }
    }

    fn resolved(&mut self, note: PushNote, now: Instant) -> Vec<Event> {
        let PushNote::Resolved { pane, episode, .. } = &note else { return Vec::new() };
        if let Some(Held::Ask { note: asked, .. }) = self.held.get(pane) {
            if note_episode(asked) == Some(*episode) {
                // answered or gone before anyone was told: nothing to send
                self.held.remove(pane);
                return Vec::new();
            }
            return vec![Event::Resolved(note)];
        }
        if self.shown.get(pane).is_some_and(|shown| shown.episode == *episode) {
            let pane = pane.clone();
            self.held.insert(pane, Held::Resolution { note, until: now + self.wait });
            return Vec::new();
        }
        vec![Event::Resolved(note)]
    }

    /// Everything whose wait is over.
    pub fn due(&mut self, now: Instant) -> Vec<Event> {
        let ready: Vec<PaneId> =
            self.held.iter().filter(|(_, held)| held.until() <= now).map(|(pane, _)| pane.clone()).collect();
        let mut out = Vec::with_capacity(ready.len());
        for pane in ready {
            match self.held.remove(&pane) {
                Some(Held::Ask { note, .. }) => {
                    if let PushNote::Asked { question, .. } = &note {
                        self.shown.insert(pane, question.clone());
                    }
                    out.push(Event::Asked(note));
                }
                Some(Held::Resolution { note, .. }) => {
                    self.shown.remove(&pane);
                    out.push(Event::Resolved(note));
                }
                None => {}
            }
        }
        out
    }

    /// When [`Settle::due`] next has something, if ever.
    pub fn next(&self) -> Option<Instant> {
        self.held.values().map(Held::until).min()
    }
}

fn note_episode(note: &PushNote) -> Option<u64> {
    match note {
        PushNote::Asked { question, .. } => Some(question.episode),
        _ => None,
    }
}

fn same_question(a: &Question, b: &Question) -> bool {
    a.pane == b.pane && a.text == b.text && a.kind == b.kind
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::{Harness, QuestionKind};

    fn pane() -> PaneId {
        PaneId("w1:p1".into())
    }

    fn asked(episode: u64, text: &str) -> Event {
        Event::Asked(PushNote::Asked {
            host: "devbox".into(),
            session: "pi".into(),
            at: 1,
            harness: Harness::Hermes,
            agent: "hermes 01".into(),
            place: "work › tab 1".into(),
            question: Question {
                pane: pane(),
                episode,
                text: text.into(),
                kind: QuestionKind::Approve { command: Some("chmod -R 755 ./dist".into()), more: Vec::new() },
            },
        })
    }

    fn resolved(episode: u64) -> Event {
        Event::Resolved(PushNote::Resolved { host: "devbox".into(), session: "pi".into(), at: 1, pane: pane(), episode })
    }

    fn names(events: &[Event]) -> Vec<String> {
        events
            .iter()
            .map(|event| match event {
                Event::Asked(PushNote::Asked { question, .. }) => format!("asked {}", question.episode),
                Event::Resolved(PushNote::Resolved { episode, .. }) => format!("resolved {episode}"),
                Event::Replaced { asked, .. } => match &**asked {
                    PushNote::Asked { question, .. } => format!("replaced by {}", question.episode),
                    _ => "other".into(),
                },
                _ => "other".into(),
            })
            .collect()
    }

    /// Feeds `steps` (milliseconds from the start, event) and returns what came
    /// out at each step and every 100 ms in between, up to `until` ms.
    fn run(steps: Vec<(u64, Event)>, until: u64) -> Vec<String> {
        let start = Instant::now();
        let mut settle = Settle::default();
        let mut out = Vec::new();
        let mut steps = steps.into_iter().peekable();
        for ms in (0..=until).step_by(50) {
            let now = start + Duration::from_millis(ms);
            while steps.peek().is_some_and(|(at, _)| *at <= ms) {
                if let Some((_, event)) = steps.next() {
                    out.extend(names(&settle.push(event, now)));
                }
            }
            out.extend(names(&settle.due(now)));
        }
        out
    }

    #[test]
    fn the_flicker_seen_on_devbox_alerts_once() {
        // asked 5 (screen read), resolved 5 and asked 6 (herdr blocked) 0.4 s later
        let out = run(vec![(0, asked(5, "Run this command?")), (400, resolved(5)), (400, asked(6, "Run this command?"))], 4000);
        assert_eq!(out, ["asked 6"]);
    }

    #[test]
    fn a_question_answered_before_it_settles_notifies_nothing() {
        let out = run(vec![(0, asked(5, "Run this command?")), (800, resolved(5))], 4000);
        assert!(out.is_empty(), "{out:?}");
    }

    #[test]
    fn a_settled_ask_goes_out_once_its_wait_is_over() {
        let out = run(vec![(0, asked(5, "Run this command?"))], 1400);
        assert!(out.is_empty(), "too early: {out:?}");
        let out = run(vec![(0, asked(5, "Run this command?"))], 1600);
        assert_eq!(out, ["asked 5"]);
    }

    #[test]
    fn a_flicker_after_the_ask_went_out_replaces_it_silently() {
        let out = run(vec![(0, asked(5, "Run this command?")), (3000, resolved(5)), (3300, asked(6, "Run this command?"))], 6000);
        assert_eq!(out, ["asked 5", "replaced by 6"]);
    }

    #[test]
    fn the_answered_screen_read_once_more_sends_nothing_but_the_clear() {
        // seen on devbox after Deny: resolved 3, asked 3 again, resolved 3
        let steps = vec![(0, asked(3, "Run this command?")), (3000, resolved(3)), (3100, asked(3, "Run this command?")), (3300, resolved(3))];
        assert_eq!(run(steps, 7000), ["asked 3", "resolved 3"]);
    }

    #[test]
    fn an_answered_ask_clears_after_the_wait() {
        let out = run(vec![(0, asked(5, "Run this command?")), (3000, resolved(5))], 6000);
        assert_eq!(out, ["asked 5", "resolved 5"]);
    }

    #[test]
    fn a_different_question_right_after_clears_the_old_one_and_settles_the_new() {
        let out = run(vec![(0, asked(5, "Run this command?")), (3000, resolved(5)), (3300, asked(6, "Which branch?"))], 6000);
        assert_eq!(out, ["asked 5", "resolved 5", "asked 6"]);
    }

    #[test]
    fn a_pane_that_keeps_flickering_still_notifies_on_its_first_deadline() {
        let steps = (0..10).flat_map(|n| [(n * 300, asked(5 + n, "Run this command?")), (n * 300 + 150, resolved(5 + n))]).collect::<Vec<_>>();
        let mut steps = steps;
        steps.push((3000, asked(20, "Run this command?")));
        let out = run(steps, 6000);
        assert_eq!(out.first().map(String::as_str), Some("asked 20"), "{out:?}");
    }
}
