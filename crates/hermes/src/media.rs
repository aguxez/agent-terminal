//! Photos and videos in a Hermes message: the keys that hand them over, and
//! how a stored user row names them again.
//!
//! Hermes's composer turns a pasted image path into an `[[ Image N ]]` token
//! and, when the model takes images, files its own copy under `native-inputs/<sha256>/`,
//! storing the row as the caption plus one `[Image attached at: <path>]` and
//! one `[screenshot]` line per image (`@image:<path>` when it sends paths
//! instead). Hermes has no command for a video, so its path rides in the
//! prompt in the same hint style.

use std::time::Duration;

use at_proto::{is_media_id, Media, MediaKind};

use at_harness::KeyAction;

/// The caption Hermes stores for an image sent without one.
const DEFAULT_CAPTION: &str = "What do you see in this image?";

/// A pasted path is resolved through Hermes's gateway before its token lands;
/// anything typed meanwhile makes the composer drop the attachment.
const ATTACH_SETTLE: Duration = Duration::from_millis(500);

const IMAGE_HINT: &str = "[Image attached at: ";
const VIDEO_HINT: &str = "[Video attached at: ";
const IMAGE_REF: &str = "@image:";

/// Each photo is pasted on its own, not typed: `/image` only works on an
/// empty composer, and after the first token the next one would be text.
pub(crate) fn prompt(text: &str, media: &[(String, MediaKind)]) -> Vec<KeyAction> {
    let mut actions = Vec::new();
    for (path, kind) in media {
        if *kind == MediaKind::Photo {
            actions.push(KeyAction::Paste(path.clone()));
            actions.push(KeyAction::Wait(ATTACH_SETTLE));
        }
    }
    let videos = media
        .iter()
        .filter(|(_, kind)| *kind == MediaKind::Video)
        .map(|(path, _)| format!("{VIDEO_HINT}{path}]"));
    let text = text.trim();
    let body = std::iter::once(text.to_owned())
        .filter(|text| !text.is_empty())
        .chain(videos)
        .collect::<Vec<_>>()
        .join("\n\n");
    // An empty composer with an image attached still submits.
    if !body.is_empty() {
        actions.push(KeyAction::Text(body));
    }
    actions.push(KeyAction::Keys(vec!["enter".to_owned()]));
    actions
}

/// The caption and the media a stored user row names. Hint lines whose path
/// carries no media id are not the phone's or Hermes's copies; they stay text.
pub(crate) fn split(text: &str) -> (String, Vec<Media>) {
    let mut media = Vec::new();
    let mut kept = Vec::new();
    for line in text.lines() {
        match hinted(line.trim()) {
            Some(found) => media.push(found),
            None => kept.push(line),
        }
    }
    if media.is_empty() {
        return (text.to_owned(), media);
    }
    let caption = kept
        .into_iter()
        .filter(|line| !is_screenshot_marker(line.trim()))
        .collect::<Vec<_>>()
        .join("\n")
        .trim()
        .to_owned();
    let caption = if caption == DEFAULT_CAPTION { String::new() } else { caption };
    (caption, media)
}

fn hinted(line: &str) -> Option<Media> {
    let (path, kind) = if let Some(rest) = line.strip_prefix(IMAGE_HINT) {
        (rest.strip_suffix(']')?, MediaKind::Photo)
    } else if let Some(rest) = line.strip_prefix(VIDEO_HINT) {
        (rest.strip_suffix(']')?, MediaKind::Video)
    } else {
        let rest = line.strip_prefix(IMAGE_REF)?;
        (rest.trim_matches(|c| c == '"' || c == '`' || c == '\''), MediaKind::Photo)
    };
    Some(Media { id: media_id(path)?, kind })
}

/// The phone's uploads are named `<id>.<ext>`; Hermes's copies sit in a folder named after the id.
fn media_id(path: &str) -> Option<String> {
    let mut parts = path.rsplit('/');
    let file = parts.next()?;
    let stem = file.split_once('.').map_or(file, |(stem, _)| stem);
    if is_media_id(stem) {
        return Some(stem.to_owned());
    }
    parts.find(|part| is_media_id(part)).map(str::to_owned)
}

fn is_screenshot_marker(line: &str) -> bool {
    line == "[screenshot]" || (line.starts_with("[screenshot ") && line.ends_with(']'))
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: &str = "ca96adb50da6a5f6cbfe03c9c5eb8ad8f1a6c88f526b8a4b9d9d7d3b9ef90157";

    fn photo(id: &str) -> Media {
        Media { id: id.to_owned(), kind: MediaKind::Photo }
    }

    #[test]
    fn a_stored_native_image_row_is_its_caption_and_the_photo() {
        // As Hermes stored it on devbox for `/image` + a caption.
        let row = format!(
            "what colour is this square? one word\n\n[Image attached at: /home/u/.hermes/cache/documents/native-inputs/{ID}/edc8160f-35a1-4628-ac35-523cc56982e6.png]\n[screenshot]"
        );
        assert_eq!(split(&row), ("what colour is this square? one word".to_owned(), vec![photo(ID)]));
    }

    #[test]
    fn the_default_caption_of_an_image_sent_alone_is_dropped() {
        let row = format!("What do you see in this image?\n\n[Image attached at: /c/native-inputs/{ID}/x.png]\n[screenshot]");
        assert_eq!(split(&row), (String::new(), vec![photo(ID)]));
    }

    #[test]
    fn path_refs_videos_and_several_images_keep_their_order() {
        let other = "ab".repeat(32);
        let row = format!(
            "look\n@image:/s/uploads/{ID}.jpg\n[Video attached at: /s/uploads/{other}.mp4]"
        );
        let (caption, media) = split(&row);
        assert_eq!(caption, "look");
        assert_eq!(media, vec![photo(ID), Media { id: other, kind: MediaKind::Video }]);
    }

    #[test]
    fn a_hint_without_a_media_id_and_a_plain_message_stay_text() {
        let row = "see [Image attached at: /tmp/shot.png]\n[Image attached at: /tmp/shot.png]";
        assert_eq!(split(row), (row.to_owned(), Vec::new()));
        assert_eq!(split("[screenshot]"), ("[screenshot]".to_owned(), Vec::new()));
    }

    #[test]
    fn each_photo_is_pasted_then_a_video_rides_in_the_prompt() {
        let actions = prompt(
            " look ",
            &[
                ("/u/a.jpg".to_owned(), MediaKind::Photo),
                ("/u/b.mp4".to_owned(), MediaKind::Video),
                ("/u/c.jpg".to_owned(), MediaKind::Photo),
            ],
        );
        assert_eq!(
            actions,
            vec![
                KeyAction::Paste("/u/a.jpg".to_owned()),
                KeyAction::Wait(ATTACH_SETTLE),
                KeyAction::Paste("/u/c.jpg".to_owned()),
                KeyAction::Wait(ATTACH_SETTLE),
                KeyAction::Text("look\n\n[Video attached at: /u/b.mp4]".to_owned()),
                KeyAction::Keys(vec!["enter".to_owned()]),
            ]
        );
    }

    #[test]
    fn a_photo_without_a_caption_submits_its_token_alone() {
        let actions = prompt("", &[("/u/a.jpg".to_owned(), MediaKind::Photo)]);
        assert_eq!(
            actions,
            vec![
                KeyAction::Paste("/u/a.jpg".to_owned()),
                KeyAction::Wait(ATTACH_SETTLE),
                KeyAction::Keys(vec!["enter".to_owned()]),
            ]
        );
    }
}
