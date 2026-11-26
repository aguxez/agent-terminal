//! Whether a pane's zen turns keep up with its agent. Every turn an agent
//! runs adds to the log or store its adapter reads, so a turn of some length
//! that ends with the turns exactly as they were means the adapter reads the
//! wrong place (a session that moved on, a store it cannot see), and the chat
//! would sit still while the terminal moves. The host then says so in the chat
//! and in its log, instead of leaving it to be noticed by comparing views.

use std::collections::HashMap;
use std::time::{Duration, Instant};

use at_proto::{PaneId, Turn};

/// A working spell shorter than this may have written nothing (an Esc right
/// after Enter), so it proves nothing.
pub const MIN_WORK: Duration = Duration::from_secs(10);

/// How long after a turn ends its last records may take to land.
pub const GRACE: Duration = Duration::from_secs(15);

pub const NOTE: &str = "This chat is behind the agent: its last turn never reached what the host reads. The terminal view has it.";

/// One stretch of the agent working.
struct Spell {
    /// The turns when it started.
    turns: Vec<Turn>,
    since: Instant,
    /// Whether the turns changed at any read during it.
    moved: bool,
}

#[derive(Default)]
struct PaneFollow {
    started: Option<Spell>,
    /// When a long enough spell ended with the turns unchanged.
    ended: Option<(Vec<Turn>, Instant)>,
    /// The turns the chat was found behind on; any change clears it.
    behind: Option<Vec<Turn>>,
}

#[derive(Default)]
pub struct Follow {
    panes: HashMap<PaneId, PaneFollow>,
}

impl Follow {
    /// The turns, with a note before the queued entries while the chat is
    /// behind. `turns` is what the adapter read; `queued` entries at its end
    /// come from the queue, not the log. Returns whether this read found the
    /// chat newly behind, for the host's log.
    pub fn apply(&mut self, pane: &PaneId, mut turns: Vec<Turn>, queued: usize, working: bool, now: Instant) -> (Vec<Turn>, bool) {
        let stored = turns.len().saturating_sub(queued);
        let logged = &turns[..stored];
        let follow = self.panes.entry(pane.clone()).or_default();
        if follow.behind.as_deref().is_some_and(|behind| behind != logged) {
            follow.behind = None;
        }
        if let Some(spell) = follow.started.as_mut() {
            spell.moved |= spell.turns != logged;
        }
        if follow.ended.as_ref().is_some_and(|(at_end, _)| at_end != logged) {
            follow.ended = None;
        }
        let mut newly = false;
        if working {
            follow.ended = None;
            if follow.started.is_none() {
                follow.started = Some(Spell { turns: logged.to_vec(), since: now, moved: false });
            }
        } else if let Some(spell) = follow.started.take() {
            if !spell.moved && now.duration_since(spell.since) >= MIN_WORK {
                follow.ended = Some((spell.turns, now));
            }
        }
        if let Some((at_end, since)) = follow.ended.as_ref() {
            if now.duration_since(*since) >= GRACE {
                follow.behind = Some(at_end.clone());
                follow.ended = None;
                newly = true;
            }
        }
        if follow.behind.is_some() {
            turns.insert(stored, Turn::Note { text: NOTE.to_owned() });
        }
        (turns, newly)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn you(text: &str) -> Turn {
        Turn::You { text: text.into(), at: Some(1), answered: false, queued: false, media: vec![] }
    }

    fn agent(text: &str) -> Turn {
        Turn::Agent { text: text.into(), complete: true, media: Vec::new() }
    }

    fn queued(text: &str) -> Turn {
        Turn::You { text: text.into(), at: None, answered: false, queued: true, media: vec![] }
    }

    fn note() -> Turn {
        Turn::Note { text: NOTE.into() }
    }

    struct Clock(Instant);

    impl Clock {
        fn at(&self, seconds: u64) -> Instant {
            self.0 + Duration::from_secs(seconds)
        }
    }

    #[test]
    fn a_turn_that_adds_to_the_log_is_followed() {
        let (mut follow, pane, clock) = (Follow::default(), PaneId("w1:p1".into()), Clock(Instant::now()));
        let before = vec![you("hi"), agent("hello")];
        let after = vec![you("hi"), agent("hello"), you("run it"), agent("done")];
        follow.apply(&pane, before.clone(), 0, true, clock.at(0));
        follow.apply(&pane, before, 0, true, clock.at(30));
        assert_eq!(follow.apply(&pane, after.clone(), 0, false, clock.at(31)), (after.clone(), false));
        assert_eq!(follow.apply(&pane, after.clone(), 0, false, clock.at(120)), (after, false));
    }

    #[test]
    fn a_long_turn_that_leaves_the_log_as_it_was_is_behind_until_the_log_moves() {
        let (mut follow, pane, clock) = (Follow::default(), PaneId("w1:p1".into()), Clock(Instant::now()));
        let frozen = vec![you("hi"), agent("hello")];
        follow.apply(&pane, frozen.clone(), 0, true, clock.at(0));
        assert_eq!(follow.apply(&pane, frozen.clone(), 0, false, clock.at(40)), (frozen.clone(), false), "records may still land");
        assert_eq!(follow.apply(&pane, frozen.clone(), 0, false, clock.at(54)), (frozen.clone(), false));
        assert_eq!(follow.apply(&pane, frozen.clone(), 0, false, clock.at(55)), (vec![you("hi"), agent("hello"), note()], true));
        assert_eq!(follow.apply(&pane, frozen.clone(), 0, false, clock.at(56)), (vec![you("hi"), agent("hello"), note()], false), "logged once");
        let mut waiting = frozen.clone();
        waiting.push(queued("next"));
        assert_eq!(follow.apply(&pane, waiting, 1, false, clock.at(57)).0, vec![you("hi"), agent("hello"), note(), queued("next")], "the queue stays last");
        let moved = vec![you("hi"), agent("hello"), you("again")];
        assert_eq!(follow.apply(&pane, moved.clone(), 0, false, clock.at(58)), (moved, false));
    }

    #[test]
    fn a_short_spell_or_a_late_record_proves_nothing() {
        let (mut follow, pane, clock) = (Follow::default(), PaneId("w1:p1".into()), Clock(Instant::now()));
        let frozen = vec![you("hi")];
        follow.apply(&pane, frozen.clone(), 0, true, clock.at(0));
        follow.apply(&pane, frozen.clone(), 0, false, clock.at(5));
        assert_eq!(follow.apply(&pane, frozen.clone(), 0, false, clock.at(60)), (frozen.clone(), false), "an Esc right after Enter");
        follow.apply(&pane, frozen.clone(), 0, true, clock.at(100));
        follow.apply(&pane, frozen.clone(), 0, false, clock.at(130));
        let landed = vec![you("hi"), agent("late")];
        assert_eq!(follow.apply(&pane, landed.clone(), 0, false, clock.at(140)), (landed.clone(), false));
        assert_eq!(follow.apply(&pane, landed.clone(), 0, false, clock.at(200)), (landed, false));
    }

    #[test]
    fn working_again_before_the_grace_ends_starts_over() {
        let (mut follow, pane, clock) = (Follow::default(), PaneId("w1:p1".into()), Clock(Instant::now()));
        let frozen = vec![you("hi")];
        follow.apply(&pane, frozen.clone(), 0, true, clock.at(0));
        follow.apply(&pane, frozen.clone(), 0, false, clock.at(20));
        follow.apply(&pane, frozen.clone(), 0, true, clock.at(25));
        assert!(!follow.apply(&pane, frozen.clone(), 0, true, clock.at(60)).1);
        follow.apply(&pane, frozen.clone(), 0, false, clock.at(61));
        assert_eq!(follow.apply(&pane, frozen.clone(), 0, false, clock.at(76)), (vec![you("hi"), note()], true));
    }
}
