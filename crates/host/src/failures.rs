//! The zen view's record of turns the harness gave up on. The harness draws
//! why on screen, but its store keeps the turn only as a bare notice, or not
//! at all when it failed before it started (no key, no endpoint). The host
//! remembers each failure per pane from the screen and lays it into the turns,
//! so it stays once the screen has scrolled on (lost on a host restart), and
//! forgets them when the pane moves to another session.

use std::collections::HashMap;

use at_harness::Failure;
use at_proto::{Media, MediaKind, PaneId, Turn};

#[derive(Default)]
struct PaneFailures {
    /// (number of store turns when it was seen, when, the failure)
    placed: Vec<(usize, i64, Failure)>,
    /// the failure on screen at the last read: one failure stays on screen for many reads
    showing: Option<Failure>,
    /// store turns at the last read; fewer means a new session (`/clear`)
    last_len: usize,
    session: Option<String>,
}

/// One read of a pane, beside its turns.
pub struct Read {
    /// The harness session it runs, when the adapter can tell.
    pub session: Option<String>,
    /// The failure the screen shows.
    pub failure: Option<Failure>,
    /// Unix seconds.
    pub at: i64,
}

#[derive(Default)]
pub struct Failures {
    panes: HashMap<PaneId, PaneFailures>,
}

impl Failures {
    /// The turns with this pane's failures laid in. `queued` entries at the
    /// end come from the queue dock, not the store, and always stay last.
    pub fn apply(&mut self, pane: &PaneId, mut turns: Vec<Turn>, queued: usize, read: Read) -> Vec<Turn> {
        let stored = turns.len().saturating_sub(queued);
        let failures = self.panes.entry(pane.clone()).or_default();
        if read.session.is_some() && read.session != failures.session {
            *failures = PaneFailures { session: read.session, ..PaneFailures::default() };
        }
        if stored < failures.last_len {
            failures.placed.clear();
        }
        failures.last_len = stored;
        if let Some(failure) = read.failure.as_ref().filter(|failure| failures.showing.as_ref() != Some(failure)) {
            failures.placed.push((stored, read.at, failure.clone()));
        }
        failures.showing = read.failure;
        let mut shift = 0;
        for (at, seen_at, failure) in &failures.placed {
            shift += lay_in(&mut turns, (*at).min(stored) + shift, *seen_at, failure);
        }
        turns
    }
}

/// Gives the store's bare notice its reason, or adds the whole turn when the
/// store has none of it. Returns how many turns it added.
fn lay_in(turns: &mut Vec<Turn>, at: usize, seen_at: i64, failure: &Failure) -> usize {
    // The store caught up after the read: its notice is just past `at`.
    let stored = [at.checked_sub(1), Some(at + 1)]
        .into_iter()
        .flatten()
        .find(|&index| is_stored_notice(turns, index, failure));
    if let Some(index) = stored {
        turns[index] = Turn::Agent { text: failure.text.clone(), complete: true, media: Vec::new() };
        return 0;
    }
    // The echo carries its files and videos as hint lines; the turn names them as media.
    let (prompt, hinted) = at_harness::media::caption(&failure.prompt);
    let mut media = vec![Media { id: String::new(), kind: MediaKind::Photo, file: None }; failure.photos];
    media.extend(hinted);
    turns.insert(at, Turn::You { text: prompt, at: Some(seen_at), answered: true, queued: false, media });
    turns.insert(at + 1, Turn::Agent { text: failure.text.clone(), complete: true, media: Vec::new() });
    2
}

/// The store's own record of this failure: the bare notice, after the
/// failure's prompt with only tool lines between.
fn is_stored_notice(turns: &[Turn], index: usize, failure: &Failure) -> bool {
    let Some(Turn::Agent { text, .. }) = turns.get(index) else { return false };
    if squash(text) != squash(&failure.notice) {
        return false;
    }
    let (prompt, _) = at_harness::media::caption(&failure.prompt);
    let you = turns[..index].iter().rev().find(|turn| !matches!(turn, Turn::Tool { .. }));
    matches!(you, Some(Turn::You { text, .. }) if compact(text) == compact(&prompt))
}

fn squash(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The screen wraps a prompt where it likes; compare without any whitespace.
pub(crate) fn compact(text: &str) -> String {
    text.chars().filter(|c| !c.is_whitespace()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOTICE: &str = "Your request was not processed. Send it again if you still want me to carry it out.";

    fn failure(prompt: &str, reason: &str) -> Failure {
        Failure { prompt: prompt.into(), photos: 0, text: format!("{reason}\n\n{NOTICE}"), notice: NOTICE.into() }
    }

    fn you(text: &str, at: i64) -> Turn {
        Turn::You { text: text.into(), at: Some(at), answered: true, queued: false, media: Vec::new() }
    }

    fn agent(text: &str) -> Turn {
        Turn::Agent { text: text.into(), complete: true, media: Vec::new() }
    }

    fn queued(text: &str) -> Turn {
        Turn::You { text: text.into(), at: None, answered: false, queued: true, media: Vec::new() }
    }

    fn pane() -> PaneId {
        PaneId("w1:p1".into())
    }

    fn read(failure: Option<Failure>, at: i64) -> Read {
        Read { session: Some("s1".into()), failure, at }
    }

    #[test]
    fn a_turn_the_store_never_saw_shows_with_its_reason_before_the_queue() {
        let mut failures = Failures::default();
        let turns = vec![you("hi", 1), agent("Hello"), queued("next")];
        let out = failures.apply(&pane(), turns, 1, read(Some(failure("change the role", "⚠️ No key.")), 50));
        assert_eq!(
            out,
            vec![
                you("hi", 1),
                agent("Hello"),
                you("change the role", 50),
                agent(&format!("⚠️ No key.\n\n{NOTICE}")),
                queued("next"),
            ]
        );
    }

    #[test]
    fn a_stored_notice_gets_its_reason_whenever_the_store_writes_it() {
        let reason = format!("⚠️ Provider said 401.\n\n{NOTICE}");
        let mut failures = Failures::default();
        let before = vec![you("hi", 1), agent(NOTICE)];
        assert_eq!(failures.apply(&pane(), before.clone(), 0, read(Some(failure("hi", "⚠️ Provider said 401.")), 9)), vec![you("hi", 1), agent(&reason)]);

        let mut late = Failures::default();
        assert_eq!(late.apply(&pane(), Vec::new(), 0, read(Some(failure("hi", "⚠️ Provider said 401.")), 9)), vec![you("hi", 9), agent(&reason)]);
        assert_eq!(late.apply(&pane(), before, 0, read(Some(failure("hi", "⚠️ Provider said 401.")), 10)), vec![you("hi", 1), agent(&reason)]);
    }

    #[test]
    fn a_failed_message_of_only_a_file_names_the_file_as_media() {
        let id = "ca96adb50da6a5f6cbfe03c9c5eb8ad8f1a6c88f526b8a4b9d9d7d3b9ef90157";
        let hint = format!("[File \"crash.log\" (3 bytes) attached at: /s/uploads/{id}.log]");
        let file = Media { id: id.into(), kind: MediaKind::File, file: Some(at_proto::FileInfo { name: "crash.log".into(), bytes: 3 }) };
        let mut failures = Failures::default();
        let out = failures.apply(&pane(), Vec::new(), 0, read(Some(failure(&hint, "⚠️ No key.")), 9));
        assert_eq!(out.len(), 2);
        assert_eq!(out[0], Turn::You { text: String::new(), at: Some(9), answered: true, queued: false, media: vec![file.clone()] });

        // The store kept the message as a row with the file in it: only the notice changes.
        let stored = vec![Turn::You { text: String::new(), at: Some(1), answered: false, queued: false, media: vec![file] }, agent(NOTICE)];
        let mut late = Failures::default();
        let out = late.apply(&pane(), stored, 0, read(Some(failure(&hint, "⚠️ No key.")), 10));
        assert_eq!(out.len(), 2);
        assert_eq!(out[1], agent(&format!("⚠️ No key.\n\n{NOTICE}")));
    }

    #[test]
    fn a_notice_left_by_an_earlier_unseen_failure_is_not_taken() {
        let mut failures = Failures::default();
        let turns = vec![you("first", 1), agent(NOTICE)];
        let out = failures.apply(&pane(), turns, 0, read(Some(failure("second", "⚠️ No key.")), 9));
        assert_eq!(out.len(), 4);
        assert_eq!(out[1], agent(NOTICE));
        assert_eq!(out[2], you("second", 9));
    }

    #[test]
    fn a_failure_stays_after_the_screen_moves_on_and_counts_once() {
        let mut failures = Failures::default();
        let seen = Some(failure("go", "⚠️ No key."));
        failures.apply(&pane(), Vec::new(), 0, read(seen.clone(), 5));
        assert_eq!(failures.apply(&pane(), Vec::new(), 0, read(seen, 6)).len(), 2);
        let later = failures.apply(&pane(), vec![you("go", 7), agent("done")], 0, read(None, 8));
        assert_eq!(later, vec![you("go", 5), agent(&format!("⚠️ No key.\n\n{NOTICE}")), you("go", 7), agent("done")]);
    }

    #[test]
    fn the_same_failure_again_after_a_retry_is_a_second_one() {
        let mut failures = Failures::default();
        let seen = Some(failure("go", "⚠️ No key."));
        failures.apply(&pane(), Vec::new(), 0, read(seen.clone(), 5));
        failures.apply(&pane(), Vec::new(), 0, read(None, 6));
        assert_eq!(failures.apply(&pane(), Vec::new(), 0, read(seen, 7)).len(), 4);
    }

    #[test]
    fn a_new_session_forgets_the_old_failures() {
        let mut failures = Failures::default();
        failures.apply(&pane(), vec![you("a", 1), agent("b")], 0, read(Some(failure("go", "⚠️ No key.")), 5));
        assert_eq!(failures.apply(&pane(), Vec::new(), 0, read(None, 6)), Vec::new());
    }

    #[test]
    fn another_session_in_the_pane_drops_the_old_failures() {
        let mut failures = Failures::default();
        let first = Read { session: Some("s1".into()), failure: Some(failure("go", "⚠️ No key.")), at: 5 };
        assert_eq!(failures.apply(&pane(), Vec::new(), 0, first).len(), 2);
        let unknown = Read { session: None, failure: None, at: 6 };
        assert_eq!(failures.apply(&pane(), Vec::new(), 0, unknown).len(), 2);
        let next = Read { session: Some("s2".into()), failure: None, at: 7 };
        assert_eq!(failures.apply(&pane(), Vec::new(), 0, next), Vec::new());
    }
}
