//! When Miguel has finished saying something. The phone ends a segment at a
//! short pause, and people pause mid-sentence; Parakeet punctuates what it
//! hears, so a transcript with no closing mark is held for a moment in case
//! the rest is on its way, and joined to it when it comes.

use std::time::Duration;

use tokio::sync::mpsc;
use tokio::time::{sleep_until, Instant};

use crate::conductor::Input;
use crate::log;

/// How long a sentence left open waits for the rest once Miguel is quiet.
pub const GRACE: Duration = Duration::from_millis(700);

/// What the ears pass on, in the order Miguel spoke.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Heard {
    /// The phone heard speech start; a transcript follows.
    Start,
    /// A segment's transcript, possibly empty, with the acoustic turn
    /// detector's verdict when available (`None` falls back to punctuation).
    Text { text: String, complete: Option<bool> },
    /// A segment long enough to hold words came back with none: Miguel said
    /// something the ears missed (a bare "sí" often comes back empty).
    Unclear,
}

/// Whether a transcript reads as said to the end. Parakeet writes a voice
/// that trails off as an ellipsis.
pub fn finished(text: &str) -> bool {
    let text = text.trim_end();
    text.ends_with(['.', '?', '!']) && !text.ends_with("...") && !text.ends_with('…')
}

/// The open sentence, and whether more of it is being spoken now.
#[derive(Debug, Default)]
pub struct Utterance {
    open: Option<String>,
    speaking: bool,
}

impl Utterance {
    pub fn started(&mut self) {
        self.speaking = true;
    }

    /// The sentence to answer, if this transcript closes it.
    pub fn heard(&mut self, text: &str, complete: Option<bool>) -> Option<String> {
        self.speaking = false;
        let text = text.trim();
        let joined = match (self.open.take(), text.is_empty()) {
            (None, true) => return None,
            (Some(open), true) => {
                self.open = Some(open);
                return None;
            }
            (None, false) => text.to_owned(),
            (Some(open), false) => format!("{open} {text}"),
        };
        if complete.unwrap_or_else(|| finished(&joined)) {
            Some(joined)
        } else {
            self.open = Some(joined);
            None
        }
    }

    pub fn is_open(&self) -> bool {
        self.open.is_some()
    }

    /// Whether the open sentence waits on the clock rather than on speech.
    pub fn waiting(&self) -> bool {
        self.open.is_some() && !self.speaking
    }

    /// The open sentence, as it stands.
    pub fn close(&mut self) -> Option<String> {
        self.open.take()
    }
}

/// Transcripts to utterances: a closed sentence goes at once, an open one when
/// Miguel has been quiet for `grace` or the ears stop.
pub async fn join(mut heard: mpsc::Receiver<Heard>, inputs: mpsc::Sender<Input>, grace: Duration) {
    let mut utterance = Utterance::default();
    let mut deadline = Instant::now();
    loop {
        let next = if utterance.waiting() {
            tokio::select! {
                next = heard.recv() => next,
                () = sleep_until(deadline) => {
                    if let Some(text) = utterance.close() {
                        log::line(format!("[ear] left open, sent after {} ms ({} chars)", grace.as_millis(), text.chars().count()));
                        if inputs.send(Input::Utterance(text)).await.is_err() {
                            return;
                        }
                    }
                    continue;
                }
            }
        } else {
            heard.recv().await
        };
        let ready = match next {
            None => {
                if let Some(text) = utterance.close() {
                    let _ = inputs.send(Input::Utterance(text)).await;
                }
                return;
            }
            Some(Heard::Start) => {
                utterance.started();
                None
            }
            // Missed words inside a sentence keep it open, like a silent segment.
            Some(Heard::Unclear) if !utterance.is_open() => {
                utterance.heard("", None);
                eprintln!("[ear] heard speech but no words");
                if inputs.send(Input::Unclear).await.is_err() {
                    return;
                }
                None
            }
            Some(Heard::Unclear) => {
                utterance.heard("", None);
                if utterance.waiting() {
                    deadline = Instant::now() + grace;
                }
                None
            }
            Some(Heard::Text { text, complete }) => {
                let ready = utterance.heard(&text, complete);
                if let Some(joined) = ready.as_deref().filter(|joined| *joined != text.trim()) {
                    log::line(format!("[ear] joined: {} chars", joined.chars().count()));
                }
                if utterance.waiting() {
                    deadline = Instant::now() + grace;
                }
                ready
            }
        };
        if let Some(text) = ready {
            if inputs.send(Input::Utterance(text)).await.is_err() {
                return;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn said(input: Option<Input>) -> String {
        match input {
            Some(Input::Utterance(text)) => text,
            other => panic!("expected an utterance, got {other:?}"),
        }
    }

    #[test]
    fn punctuation_closes_a_sentence() {
        assert!(finished("Who needs my attention?"));
        assert!(finished("Actually. "));
        assert!(!finished("Ask that agent to"));
        assert!(!finished("Será porque"));
        assert!(!finished("Dile a la gente de notas que..."));
        assert!(!finished("y luego…"));
        assert!(!finished(""));
    }

    #[test]
    fn halves_join_into_one_sentence() {
        let mut utterance = Utterance::default();
        assert_eq!(utterance.heard("me gustaría que le mandaras un mensaje para", None), None);
        utterance.started();
        assert!(!utterance.waiting(), "more is being said");
        assert_eq!(utterance.heard("", None), None, "a segment with no words keeps it open");
        assert!(utterance.waiting());
        assert_eq!(utterance.heard("compactar la conversación.", None), Some("me gustaría que le mandaras un mensaje para compactar la conversación.".to_owned()));
        assert!(!utterance.waiting());
    }

    #[test]
    fn acoustic_turn_verdict_overrides_punctuation() {
        let mut utterance = Utterance::default();
        // Complete turn without trailing period sends immediately (no 1s grace wait).
        assert_eq!(
            utterance.heard("quisiera también ver", Some(true)),
            Some("quisiera también ver".to_owned())
        );
        // Incomplete mid-thought filler with a period stays open for the continuation.
        assert_eq!(utterance.heard("Sí.", Some(false)), None);
        assert!(utterance.waiting());
        assert_eq!(
            utterance.heard("cambia el límite", Some(true)),
            Some("Sí. cambia el límite".to_owned())
        );
    }

    #[tokio::test(start_paused = true)]
    async fn a_closed_sentence_goes_at_once() {
        let (tx, rx) = mpsc::channel(8);
        let (inputs, mut out) = mpsc::channel(8);
        tokio::spawn(join(rx, inputs, GRACE));
        tx.send(Heard::Start).await.unwrap();
        tx.send(Heard::Text { text: "Who needs my attention?".into(), complete: None }).await.unwrap();
        let at = Instant::now();
        assert_eq!(said(out.recv().await), "Who needs my attention?");
        assert_eq!(at.elapsed(), Duration::ZERO);
    }

    #[tokio::test(start_paused = true)]
    async fn the_rest_spoken_in_time_joins_the_open_half() {
        let (tx, rx) = mpsc::channel(8);
        let (inputs, mut out) = mpsc::channel(8);
        tokio::spawn(join(rx, inputs, GRACE));
        tx.send(Heard::Text { text: "Ask that agent to".into(), complete: None }).await.unwrap();
        tokio::time::sleep(Duration::from_millis(600)).await;
        tx.send(Heard::Start).await.unwrap();
        // the rest takes longer than the grace to say; speech holds the clock
        tokio::time::sleep(Duration::from_secs(3)).await;
        assert!(out.try_recv().is_err(), "nothing goes while Miguel is still talking");
        tx.send(Heard::Text { text: "run the tests.".into(), complete: None }).await.unwrap();
        assert_eq!(said(out.recv().await), "Ask that agent to run the tests.");
    }

    #[tokio::test(start_paused = true)]
    async fn an_open_half_goes_alone_after_the_grace() {
        let (tx, rx) = mpsc::channel(8);
        let (inputs, mut out) = mpsc::channel(8);
        tokio::spawn(join(rx, inputs, GRACE));
        tx.send(Heard::Text { text: "Bueno".into(), complete: None }).await.unwrap();
        let at = Instant::now();
        assert_eq!(said(out.recv().await), "Bueno");
        assert_eq!(at.elapsed(), GRACE);
    }

    #[tokio::test(start_paused = true)]
    async fn words_the_ears_missed_are_said_to_be_missed_unless_a_sentence_is_open() {
        let (tx, rx) = mpsc::channel(8);
        let (inputs, mut out) = mpsc::channel(8);
        tokio::spawn(join(rx, inputs, GRACE));
        tx.send(Heard::Start).await.unwrap();
        tx.send(Heard::Unclear).await.unwrap();
        assert_eq!(out.recv().await, Some(Input::Unclear));

        tx.send(Heard::Text { text: "Dile al hermes que".into(), complete: None }).await.unwrap();
        tx.send(Heard::Unclear).await.unwrap();
        assert_eq!(said(out.recv().await), "Dile al hermes que", "the open half goes after the grace, the miss adds nothing");
    }

    #[tokio::test(start_paused = true)]
    async fn the_ears_stopping_sends_what_is_open() {
        let (tx, rx) = mpsc::channel(8);
        let (inputs, mut out) = mpsc::channel(8);
        tokio::spawn(join(rx, inputs, GRACE));
        tx.send(Heard::Text { text: "Para".into(), complete: None }).await.unwrap();
        tx.send(Heard::Start).await.unwrap();
        drop(tx);
        assert_eq!(said(out.recv().await), "Para");
    }
}
