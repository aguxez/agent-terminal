//! The photos the host pasted into each pane, so a transcript that keeps the
//! images but not their files (Claude Code stores a re-encoded copy) still
//! names them by the phone's ids. Kept in memory: after a host restart such a
//! message shows its photos as plain tiles until it is sent again.

use std::collections::HashMap;

use at_proto::{Media, MediaKind, PaneId, Turn};

/// How many sent messages per pane are remembered.
const KEPT: usize = 64;

#[derive(Default)]
pub struct SentMedia {
    panes: HashMap<PaneId, Vec<Sent>>,
}

struct Sent {
    caption: String,
    photos: Vec<Media>,
}

impl SentMedia {
    /// A message that went out with photos; videos name themselves in the text.
    pub fn sent(&mut self, pane: &PaneId, caption: &str, media: &[Media]) {
        let photos: Vec<Media> = media.iter().filter(|media| media.kind == MediaKind::Photo).cloned().collect();
        if photos.is_empty() {
            return;
        }
        let sent = self.panes.entry(pane.clone()).or_default();
        sent.push(Sent { caption: caption.trim().to_owned(), photos });
        let extra = sent.len().saturating_sub(KEPT);
        sent.drain(..extra);
    }

    /// Each remembered message, oldest first, claims the first later `You` turn
    /// with its caption and as many photos, and gives it the sent ids.
    pub fn apply(&self, pane: &PaneId, mut turns: Vec<Turn>) -> Vec<Turn> {
        let Some(sent) = self.panes.get(pane) else { return turns };
        let mut from = 0;
        for message in sent {
            let found = turns[from..].iter().position(|turn| match turn {
                Turn::You { text, queued: false, media, .. } => {
                    text.trim() == message.caption && photos(media) == message.photos.len()
                }
                _ => false,
            });
            let Some(offset) = found else { continue };
            let at = from + offset;
            if let Turn::You { media, .. } = &mut turns[at] {
                let mut ids = message.photos.iter();
                for item in media.iter_mut().filter(|item| item.kind == MediaKind::Photo) {
                    if let Some(sent) = ids.next() {
                        item.id.clone_from(&sent.id);
                    }
                }
            }
            from = at + 1;
        }
        turns
    }
}

fn photos(media: &[Media]) -> usize {
    media.iter().filter(|media| media.kind == MediaKind::Photo).count()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn photo(id: &str) -> Media {
        Media { id: id.repeat(64), kind: MediaKind::Photo, file: None }
    }

    fn you(text: &str, media: Vec<Media>) -> Turn {
        Turn::You { text: text.into(), at: Some(1), answered: true, queued: false, media }
    }

    #[test]
    fn a_sent_message_gives_its_ids_to_the_matching_turn() {
        let pane = PaneId("w1:p1".into());
        let mut sent = SentMedia::default();
        sent.sent(&pane, " look ", &[photo("a"), photo("b"), Media { id: "c".repeat(64), kind: MediaKind::Video, file: None }]);
        let turns = vec![you("look", vec![photo("x")]), you("look", vec![photo("x"), photo("y")])];
        assert_eq!(sent.apply(&pane, turns), vec![you("look", vec![photo("x")]), you("look", vec![photo("a"), photo("b")])]);
    }

    #[test]
    fn repeated_captions_match_in_order_and_other_panes_are_untouched() {
        let pane = PaneId("w1:p1".into());
        let mut sent = SentMedia::default();
        sent.sent(&pane, "again", &[photo("a")]);
        sent.sent(&pane, "again", &[photo("b")]);
        let turns = vec![you("again", vec![photo("x")]), you("again", vec![photo("y")])];
        assert_eq!(sent.apply(&pane, turns.clone()), vec![you("again", vec![photo("a")]), you("again", vec![photo("b")])]);
        assert_eq!(sent.apply(&PaneId("w1:p2".into()), turns.clone()), turns);
    }

    #[test]
    fn messages_without_photos_are_not_remembered() {
        let pane = PaneId("w1:p1".into());
        let mut sent = SentMedia::default();
        sent.sent(&pane, "clip", &[Media { id: "c".repeat(64), kind: MediaKind::Video, file: None }]);
        let turns = vec![you("clip", vec![])];
        assert_eq!(sent.apply(&pane, turns.clone()), turns);
    }

    #[test]
    fn an_empty_caption_photo_maps_its_id_to_an_empty_turn() {
        let pane = PaneId("w1:p1".into());
        let mut sent = SentMedia::default();
        sent.sent(&pane, "", &[photo("a")]);
        let turns = vec![you("", vec![photo("x")])];
        assert_eq!(sent.apply(&pane, turns), vec![you("", vec![photo("a")])]);
    }
}
