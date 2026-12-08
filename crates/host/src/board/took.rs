//! Whether an agent took a line the host typed to it. An emptied composer is no
//! proof: a harness on a full disk takes Enter and keeps nothing. So a line is
//! owed until the agent's transcript holds it, or, where the transcript cannot
//! be read, until the agent starts a turn.

use std::collections::BTreeMap;

use at_harness::media;
use at_proto::Turn;

use crate::board::doorbell::Ring;

/// How long a typed line has to show before it counts as not taken.
pub const PATIENCE: u64 = 45;
/// The wait before a line that was not taken is typed again, doubled each time
/// up to [`LONGEST_BACKOFF`]: a harness that keeps nothing is not typed at in a
/// loop.
pub const BACKOFF: u64 = 180;
pub const LONGEST_BACKOFF: u64 = 3600;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Took {
    /// The transcript holds the line.
    Heard,
    /// The transcript cannot be read, and the agent is in a turn.
    Working,
    Not(&'static str),
}

/// `held` is whether the transcript holds the line, `None` when it cannot be
/// read; `busy` whether the agent is mid-turn or on a question.
pub fn judge(held: Option<bool>, busy: bool) -> Took {
    match held {
        Some(true) => Took::Heard,
        Some(false) => Took::Not("its transcript does not hold the line"),
        None if busy => Took::Working,
        None => Took::Not("its transcript cannot be read and it started no turn"),
    }
}

/// A line as a transcript reader gives back a message: without the lines it
/// reads as attachments, and whatever its whitespace became.
fn as_read(text: &str) -> String {
    media::caption_with_sources(text).0.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Whether one of the person's turns, queued ones included, holds `line`.
pub fn holds(turns: &[Turn], line: &str) -> bool {
    let line = as_read(line);
    !line.is_empty() && turns.iter().any(|turn| matches!(turn, Turn::You { text, .. } if as_read(text).contains(&line)))
}

/// What a typed line was for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Subject {
    /// A note handed to a goal.
    Note { goal: String },
    /// A linked-goal notice for `goal` naming `other`.
    Link { goal: String, other: String },
    /// A notice of a direct message, with the ring that types it.
    Direct(Box<Ring>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum State {
    /// Typed, and not yet seen taken.
    Awaiting { since: u64 },
    /// Not taken in time.
    Resting { until: u64 },
    /// May be typed again.
    Due,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Typed {
    pub pane: String,
    pub profile: String,
    pub line: String,
    pub subject: Subject,
    misses: u32,
    state: State,
}

/// What a look at a typed line calls for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// It was taken: record it, and it is owed no more.
    Told,
    /// It was not taken in time, for this reason: it stays owed.
    Missed(&'static str),
    /// Its backoff is over: type it again.
    Again,
    Wait,
}

/// The lines this run typed and has not seen taken, by the thread each is
/// about.
#[derive(Debug, Default)]
pub struct Owed(BTreeMap<String, Typed>);

impl Owed {
    pub fn typed(&mut self, key: &str, pane: &str, profile: &str, line: &str, subject: Subject, now: u64) {
        let misses = self.0.get(key).map_or(0, |typed| typed.misses);
        let typed = Typed {
            pane: pane.to_owned(),
            profile: profile.to_owned(),
            line: line.to_owned(),
            subject,
            misses,
            state: State::Awaiting { since: now },
        };
        self.0.insert(key.to_owned(), typed);
    }

    /// Whether `key` was typed and is not yet to be typed again.
    pub fn holds_back(&self, key: &str) -> bool {
        self.0.get(key).is_some_and(|typed| typed.state != State::Due)
    }

    pub fn all(&self) -> Vec<(String, Typed)> {
        self.0.iter().map(|(key, typed)| (key.clone(), typed.clone())).collect()
    }

    pub fn forget(&mut self, key: &str) {
        self.0.remove(key);
    }

    /// Apply one look at `key`'s line. A turn counts only inside the patience:
    /// one that starts later is about something else.
    pub fn step(&mut self, key: &str, took: &Took, now: u64) -> Step {
        let Some(typed) = self.0.get_mut(key) else { return Step::Wait };
        let step = match (took, typed.state) {
            (Took::Heard, _) | (Took::Working, State::Awaiting { .. }) => Step::Told,
            (Took::Not(why), State::Awaiting { since }) if now.saturating_sub(since) >= PATIENCE => {
                let rest = BACKOFF.saturating_mul(1 << typed.misses.min(16)).min(LONGEST_BACKOFF);
                typed.misses = typed.misses.saturating_add(1);
                typed.state = State::Resting { until: now + rest };
                Step::Missed(why)
            }
            (_, State::Resting { until }) if now >= until => {
                typed.state = State::Due;
                Step::Again
            }
            _ => Step::Wait,
        };
        if step == Step::Told {
            self.0.remove(key);
        }
        step
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn you(text: &str, queued: bool) -> Turn {
        Turn::You { text: text.to_owned(), at: None, answered: false, queued, media: Vec::new() }
    }

    fn owed_note() -> Owed {
        let mut owed = Owed::default();
        owed.typed("61", "w1:p1", "agy-2", "board: note #61 was added", Subject::Note { goal: "40".into() }, 1000);
        owed
    }

    #[test]
    fn the_line_is_found_in_a_person_turn_however_it_was_wrapped() {
        let line = "board: note #61 was added to your goal #40. Read each with: vb read <id>";
        let wrapped = "You are board profile agy-2. board: note #61 was added to your goal #40.\n Read each with:  vb read <id>";
        assert!(holds(&[you(wrapped, false)], line));
        assert!(holds(&[you(line, true)], line), "a queued line is the harness's to give");
        assert!(!holds(&[Turn::Agent { text: line.into(), complete: true, media: vec![] }], line), "an agent quoting it is not it");
        assert!(!holds(&[you("board: note #62 was added to your goal #40. Read each with: vb read <id>", false)], line));
        assert!(!holds(&[you("anything", false)], ""));
    }

    #[test]
    fn a_line_naming_an_upload_is_found_in_what_a_reader_leaves_of_it() {
        let id = "ca96adb50da6a5f6cbfe03c9c5eb8ad8f1a6c88f526b8a4b9d9d7d3b9ef90157";
        let line = format!("board: their words in full: \"see this\n[File \"a.log\" (3 bytes) attached at: /u/{id}.log]\nand fix it\". Replan");
        let read = media::caption_with_sources(&line).0;
        assert!(!read.contains("attached at"), "the reader drops the hint: {read}");
        assert!(holds(&[you(&read, false)], &line));
    }

    #[test]
    fn a_transcript_outranks_the_status() {
        assert_eq!(judge(Some(true), false), Took::Heard);
        assert!(matches!(judge(Some(false), true), Took::Not(_)), "a turn the line is not in");
        assert_eq!(judge(None, true), Took::Working);
        assert!(matches!(judge(None, false), Took::Not(_)));
    }

    #[test]
    fn a_line_the_transcript_shows_is_told_and_owed_no_more() {
        let mut owed = owed_note();
        assert_eq!(owed.step("61", &Took::Not("no"), 1001), Step::Wait);
        assert_eq!(owed.step("61", &Took::Heard, 1002), Step::Told);
        assert!(owed.all().is_empty());
    }

    #[test]
    fn a_turn_started_in_time_tells_a_line_whose_transcript_cannot_be_read() {
        assert_eq!(owed_note().step("61", &Took::Working, 1010), Step::Told);
    }

    #[test]
    fn a_line_nobody_took_is_owed_and_typed_again_after_a_growing_backoff() {
        let mut owed = owed_note();
        let missed = 1000 + PATIENCE;
        assert_eq!(owed.step("61", &Took::Not("no"), missed), Step::Missed("no"));
        assert!(owed.holds_back("61"));
        assert_eq!(owed.step("61", &Took::Working, missed + 5), Step::Wait, "a later turn is about something else");
        assert_eq!(owed.step("61", &Took::Not("no"), missed + BACKOFF - 1), Step::Wait);
        assert_eq!(owed.step("61", &Took::Not("no"), missed + BACKOFF), Step::Again);
        assert!(!owed.holds_back("61"));
        assert_eq!(owed.step("61", &Took::Not("no"), missed + BACKOFF + 1), Step::Wait, "asked for once");

        let again = 5000;
        owed.typed("61", "w1:p1", "agy-2", "line", Subject::Note { goal: "40".into() }, again);
        assert_eq!(owed.step("61", &Took::Not("no"), again + PATIENCE), Step::Missed("no"));
        assert_eq!(owed.step("61", &Took::Not("no"), again + PATIENCE + BACKOFF), Step::Wait);
        assert_eq!(owed.step("61", &Took::Not("no"), again + PATIENCE + 2 * BACKOFF), Step::Again);
    }

    #[test]
    fn a_line_that_shows_during_its_backoff_is_told_and_not_typed_twice() {
        let mut owed = owed_note();
        owed.step("61", &Took::Not("no"), 1000 + PATIENCE);
        assert_eq!(owed.step("61", &Took::Heard, 1000 + PATIENCE + 10), Step::Told);
        assert!(owed.all().is_empty());
    }
}
