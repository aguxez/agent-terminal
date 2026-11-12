//! Photos and videos for harnesses whose composer turns a pasted image path
//! into an `[Image #N]` placeholder (Claude Code, Codex): the keys that hand
//! them over, and how a stored message names them again. Neither harness can
//! attach a video, so a video's path rides in the text as a hint line.

use std::time::Duration;

use at_proto::{is_media_id, Media, MediaKind};

use crate::list::REDRAW;
use crate::KeyAction;

/// A pasted path is read and turned into its placeholder before the next
/// input lands; text typed meanwhile can split the token.
pub const ATTACH_SETTLE: Duration = Duration::from_millis(500);

const VIDEO_HINT: &str = "[Video attached at: ";

/// Each photo pasted on its own, the caption with one hint line per video,
/// then Enter. A caption with line breaks goes as one paste, because a typed
/// newline would submit its first line alone.
pub fn paste_then_caption(text: &str, media: &[(String, MediaKind)]) -> Vec<KeyAction> {
    let mut actions = Vec::new();
    for (path, kind) in media {
        if *kind == MediaKind::Photo {
            actions.push(KeyAction::Paste(path.clone()));
            actions.push(KeyAction::Wait(ATTACH_SETTLE));
        }
    }
    let videos = media.iter().filter(|(_, kind)| *kind == MediaKind::Video).map(|(path, _)| format!("{VIDEO_HINT}{path}]"));
    let body = std::iter::once(text.trim().to_owned()).filter(|text| !text.is_empty()).chain(videos).collect::<Vec<_>>().join("\n");
    if body.contains('\n') {
        actions.push(KeyAction::Paste(body));
        actions.push(KeyAction::Wait(REDRAW));
    } else if !body.is_empty() {
        actions.push(KeyAction::Text(body));
        actions.push(KeyAction::Wait(REDRAW));
    }
    actions.push(KeyAction::Keys(vec!["enter".to_owned()]));
    actions
}

/// The media id a path names: its file stem (`<id>.<ext>` in the uploads
/// folder), else a folder named by one (`…/<id>/<file>`).
pub fn media_id(path: &str) -> Option<String> {
    let mut parts = path.rsplit('/');
    let file = parts.next()?;
    let stem = file.split_once('.').map_or(file, |(stem, _)| stem);
    if is_media_id(stem) {
        return Some(stem.to_owned());
    }
    parts.find(|part| is_media_id(part)).map(str::to_owned)
}

/// A stored message's text without its `[Image #N]` placeholders and with its
/// video hint lines read out as media, in the order they appear.
pub fn caption(text: &str) -> (String, Vec<Media>) {
    let mut videos = Vec::new();
    let mut kept = Vec::new();
    for line in text.lines() {
        let video = line.trim().strip_prefix(VIDEO_HINT).and_then(|rest| rest.strip_suffix(']')).and_then(media_id);
        match video {
            Some(id) => videos.push(Media { id, kind: MediaKind::Video }),
            None => kept.push(without_placeholders(line)),
        }
    }
    (kept.join("\n").trim().to_owned(), videos)
}

/// `[Image #1] [Image #2]  caption` → `caption`.
fn without_placeholders(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut rest = line;
    while let Some(start) = rest.find("[Image #") {
        let after = &rest[start + "[Image #".len()..];
        let digits = after.chars().take_while(char::is_ascii_digit).count();
        if digits > 0 && after[digits..].starts_with(']') {
            out.push_str(&rest[..start]);
            rest = &after[digits + 1..];
        } else {
            out.push_str(&rest[..start + 1]);
            rest = &rest[start + 1..];
        }
    }
    out.push_str(rest);
    let collapsed: Vec<&str> = out.split_whitespace().collect();
    if collapsed.is_empty() {
        String::new()
    } else {
        let lead = out.len() - out.trim_start().len();
        format!("{}{}", &out[..lead], collapsed.join(" "))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: &str = "ca96adb50da6a5f6cbfe03c9c5eb8ad8f1a6c88f526b8a4b9d9d7d3b9ef90157";

    #[test]
    fn photos_are_pasted_one_by_one_then_the_caption_and_video_hints() {
        let media = [
            (format!("/u/{ID}.jpg"), MediaKind::Photo),
            (format!("/u/{}.mp4", "ab".repeat(32)), MediaKind::Video),
            ("/u/b.png".to_owned(), MediaKind::Photo),
        ];
        let actions = paste_then_caption("look", &media);
        assert_eq!(
            actions,
            vec![
                KeyAction::Paste(format!("/u/{ID}.jpg")),
                KeyAction::Wait(ATTACH_SETTLE),
                KeyAction::Paste("/u/b.png".into()),
                KeyAction::Wait(ATTACH_SETTLE),
                KeyAction::Paste(format!("look\n[Video attached at: /u/{}.mp4]", "ab".repeat(32))),
                KeyAction::Wait(REDRAW),
                KeyAction::Keys(vec!["enter".into()]),
            ]
        );
    }

    #[test]
    fn a_photo_without_a_caption_still_submits() {
        let actions = paste_then_caption("  ", &[("/u/a.png".to_owned(), MediaKind::Photo)]);
        assert_eq!(actions.last(), Some(&KeyAction::Keys(vec!["enter".into()])));
        assert!(!actions.iter().any(|action| matches!(action, KeyAction::Text(_))));
    }

    #[test]
    fn captions_lose_placeholders_and_keep_video_hints_as_media() {
        assert_eq!(caption("[Image #1][Image #2] what two colours?"), ("what two colours?".to_owned(), vec![]));
        assert_eq!(caption("[Image #1] [Image #2]  what two colours?"), ("what two colours?".to_owned(), vec![]));
        let other = "ab".repeat(32);
        assert_eq!(
            caption(&format!("look at [Image #3]\n[Video attached at: /s/uploads/{other}.mp4]")),
            ("look at".to_owned(), vec![Media { id: other, kind: MediaKind::Video }])
        );
        assert_eq!(caption("see [Image #x] and [Image #]"), ("see [Image #x] and [Image #]".to_owned(), vec![]));
    }

    #[test]
    fn ids_come_from_the_file_or_its_folder() {
        assert_eq!(media_id(&format!("/s/uploads/{ID}.jpg")), Some(ID.to_owned()));
        assert_eq!(media_id(&format!("/c/native-inputs/{ID}/x.png")), Some(ID.to_owned()));
        assert_eq!(media_id("/tmp/shot.png"), None);
    }
}
