//! Photos for harnesses whose composer turns a pasted image path into an
//! `[Image #N]` placeholder (Claude Code, Codex): the keys that hand them
//! over, and how a stored message names them again. Neither harness can attach
//! a video or a file, so their paths ride in the text as hint lines (see
//! [`hint`]), which is also how a stored message names them.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime};

use at_proto::{is_media_id, FileInfo, Media, MediaKind, UPLOAD_MAX};
use sha2::{Digest, Sha256};

use crate::list::REDRAW;
use crate::{Attached, KeyAction};

/// Where the host can read the bytes of a media item named by a transcript
/// turn, so previews survive host restarts, upload sweeps and desktop sends.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MediaSource {
    /// A photo or video file on disk, keyed by the media id the turn carries.
    File { id: String, path: PathBuf },
    /// Embedded image bytes from the transcript (e.g. Claude Code's base64 blocks).
    Bytes { id: String, ext: String, bytes: Vec<u8> },
}

const HASH_CACHE_MAX: usize = 512;

type HashCache = HashMap<PathBuf, (SystemTime, u64, String)>;

/// The SHA-256 of a regular file on disk up to `UPLOAD_MAX`, cached by its
/// path, mtime and length so repeated transcript polls do not re-hash it.
pub fn file_id(path: &Path) -> Option<String> {
    let meta = std::fs::metadata(path).ok().filter(|meta| meta.is_file() && meta.len() <= UPLOAD_MAX)?;
    let stamp = meta.modified().ok()?;
    let len = meta.len();
    static CACHE: OnceLock<Mutex<HashCache>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Some((_, _, id)) = cache
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .get(path)
        .filter(|(at, cached_len, _)| *at == stamp && *cached_len == len)
    {
        return Some(id.clone());
    }
    let id = hash_file(path)?;
    let mut guard = cache.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if guard.len() >= HASH_CACHE_MAX {
        guard.clear();
    }
    guard.insert(path.to_path_buf(), (stamp, len, id.clone()));
    Some(id)
}

fn hash_file(path: &Path) -> Option<String> {
    use std::io::Read;
    let mut file = std::fs::File::open(path).ok()?;
    let mut hasher = Sha256::new();
    let mut buffer = [0_u8; 64 * 1024];
    loop {
        let read = file.read(&mut buffer).ok()?;
        if read == 0 {
            return Some(hasher.finalize().iter().map(|byte| format!("{byte:02x}")).collect());
        }
        hasher.update(&buffer[..read]);
    }
}

/// The extension of an image MIME type the phone can be shown.
pub fn image_ext_for_mime(mime: &str) -> Option<&'static str> {
    match mime.split(';').next()?.trim().to_ascii_lowercase().as_str() {
        "image/jpeg" | "image/jpg" => Some("jpg"),
        "image/png" => Some("png"),
        "image/gif" => Some("gif"),
        "image/webp" => Some("webp"),
        "image/heic" => Some("heic"),
        _ => None,
    }
}

/// A pasted path is read and turned into its placeholder before the next
/// input lands; text typed meanwhile can split the token.
pub const ATTACH_SETTLE: Duration = Duration::from_millis(500);

const VIDEO_HINT: &str = "[Video attached at: ";
const FILE_HINT: &str = "[File \"";
/// The most characters of a file's name the hint line keeps.
const NAME_MAX: usize = 120;

/// The line a harness reads a photo, video or file's path from. A file's name
/// is cleaned by [`file_name`] so it cannot close the quotes around it.
pub fn hint(item: &Attached) -> String {
    match item.kind {
        MediaKind::Photo => format!("[Image attached at: {}]", item.path),
        MediaKind::Video => format!("{VIDEO_HINT}{}]", item.path),
        MediaKind::File => {
            let (name, bytes) = item.file.as_ref().map_or(("file".to_owned(), 0), |file| (file_name(&file.name), file.bytes));
            format!("{FILE_HINT}{name}\" ({bytes} bytes) attached at: {}]", item.path)
        }
    }
}

/// A picked file's name as the hint line carries it: `"`, `[`, `]`, control
/// characters, line and paragraph separators and direction marks become `_`,
/// so a name can neither leave its line nor read backwards. The ends are
/// trimmed, it is cut to 120 characters, and an empty name becomes `file`.
pub fn file_name(name: &str) -> String {
    let clean: String = name.chars().map(|c| if unsafe_in_hint(c) { '_' } else { c }).collect();
    let cut: String = clean.trim().chars().take(NAME_MAX).collect();
    let cut = cut.trim_end();
    if cut.is_empty() {
        "file".to_owned()
    } else {
        cut.to_owned()
    }
}

fn unsafe_in_hint(c: char) -> bool {
    matches!(c, '"' | '[' | ']' | '\u{2028}' | '\u{2029}' | '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        || c.is_control()
}

/// Each photo pasted on its own, the caption with one hint line per video or
/// file, then Enter. A caption with line breaks goes as one paste, because a
/// typed newline would submit its first line alone.
pub fn paste_then_caption(text: &str, media: &[Attached]) -> Vec<KeyAction> {
    let mut actions = Vec::new();
    for item in media {
        if item.kind == MediaKind::Photo {
            actions.push(KeyAction::Paste(item.path.clone()));
            actions.push(KeyAction::Wait(ATTACH_SETTLE));
        }
    }
    let hints = media.iter().filter(|item| item.kind != MediaKind::Photo).map(hint);
    let body = std::iter::once(text.trim().to_owned()).filter(|text| !text.is_empty()).chain(hints).collect::<Vec<_>>().join("\n");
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
/// video and file hint lines read out as media, in the order they appear.
pub fn caption(text: &str) -> (String, Vec<Media>) {
    let (caption, media, _) = caption_with_sources(text);
    (caption, media)
}

/// Like [`caption`], also returning the on-disk [`MediaSource::File`] for each
/// hinted video so the host can serve its preview even outside `uploads/`.
pub fn caption_with_sources(text: &str) -> (String, Vec<Media>, Vec<MediaSource>) {
    let mut hinted = Vec::new();
    let mut sources = Vec::new();
    let mut kept = Vec::new();
    for line in text.lines() {
        match read_hint_with_source(line.trim()) {
            Some((media, source)) => {
                hinted.push(media);
                if let Some(source) = source {
                    sources.push(source);
                }
            }
            None => kept.push(without_placeholders(line)),
        }
    }
    (kept.join("\n").trim().to_owned(), hinted, sources)
}

/// The video or file a hint line names; None for any other line, or a hint
/// whose path names no upload.
pub fn read_hint(line: &str) -> Option<Media> {
    read_hint_with_source(line).map(|(media, _)| media)
}

fn read_hint_with_source(line: &str) -> Option<(Media, Option<MediaSource>)> {
    if let Some((media, path)) = read_video_hint(line) {
        let source = MediaSource::File { id: media.id.clone(), path: PathBuf::from(path) };
        return Some((media, Some(source)));
    }
    read_file_hint(line).map(|media| (media, None))
}

fn read_video_hint(line: &str) -> Option<(Media, &str)> {
    let path = line.strip_prefix(VIDEO_HINT)?.strip_suffix(']')?;
    let id = media_id(path)?;
    Some((Media { id, kind: MediaKind::Video, file: None }, path))
}

/// `[File "<name>" (<bytes> bytes) attached at: <path>]`, as [`hint`] writes it.
pub fn read_file_hint(line: &str) -> Option<Media> {
    let rest = line.strip_prefix(FILE_HINT)?;
    let (name, rest) = rest.split_once('"')?;
    let (bytes, path) = rest.strip_prefix(" (")?.split_once(" bytes) attached at: ")?;
    let path = path.strip_suffix(']')?;
    let bytes = bytes.parse().ok()?;
    let file = FileInfo { name: name.to_owned(), bytes };
    Some(Media { id: media_id(path)?, kind: MediaKind::File, file: Some(file) })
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

    #[test]
    fn a_name_cannot_break_its_line_or_turn_around() {
        assert_eq!(file_name("a\u{2028}b\u{202e}gol.exe"), "a_b_gol.exe");
        assert_eq!(file_name("x\"] [File \"y"), "x__ _File _y");
    }

    const ID: &str = "ca96adb50da6a5f6cbfe03c9c5eb8ad8f1a6c88f526b8a4b9d9d7d3b9ef90157";

    #[test]
    fn photos_are_pasted_one_by_one_then_the_caption_and_video_hints() {
        let media = [
            photo(&format!("/u/{ID}.jpg")),
            video(&format!("/u/{}.mp4", "ab".repeat(32))),
            photo("/u/b.png"),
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
        let actions = paste_then_caption("  ", &[photo("/u/a.png")]);
        assert_eq!(actions.last(), Some(&KeyAction::Keys(vec!["enter".into()])));
        assert!(!actions.iter().any(|action| matches!(action, KeyAction::Text(_))));
    }

    #[test]
    fn a_file_rides_in_the_text_never_as_a_pasted_path() {
        let log = file(&format!("/u/{ID}.log"), "crash.log", 48_213);
        let actions = paste_then_caption("", std::slice::from_ref(&log));
        assert_eq!(
            actions,
            vec![
                KeyAction::Text(format!("[File \"crash.log\" (48213 bytes) attached at: /u/{ID}.log]")),
                KeyAction::Wait(REDRAW),
                KeyAction::Keys(vec!["enter".into()]),
            ]
        );
    }

    #[test]
    fn captions_lose_placeholders_and_keep_video_hints_as_media() {
        assert_eq!(caption("[Image #1][Image #2] what two colours?"), ("what two colours?".to_owned(), vec![]));
        assert_eq!(caption("[Image #1] [Image #2]  what two colours?"), ("what two colours?".to_owned(), vec![]));
        let other = "ab".repeat(32);
        assert_eq!(
            caption(&format!("look at [Image #3]\n[Video attached at: /s/uploads/{other}.mp4]")),
            ("look at".to_owned(), vec![Media { id: other, kind: MediaKind::Video, file: None }])
        );
        assert_eq!(caption("see [Image #x] and [Image #]"), ("see [Image #x] and [Image #]".to_owned(), vec![]));
    }

    #[test]
    fn a_file_hint_is_read_back_as_a_file_in_order_with_the_videos() {
        let video_id = "ab".repeat(32);
        let text = format!(
            "look\n[File \"crash.log\" (48213 bytes) attached at: /s/uploads/{ID}.log]\n[Video attached at: /s/uploads/{video_id}.mp4]\n[File \"x [y]\" (7 bytes) attached at: /s/uploads/{video_id}.txt]"
        );
        let (caption_text, media) = caption(&text);
        assert_eq!(caption_text, "look");
        assert_eq!(
            media,
            vec![
                Media { id: ID.to_owned(), kind: MediaKind::File, file: Some(FileInfo { name: "crash.log".into(), bytes: 48_213 }) },
                Media { id: video_id.clone(), kind: MediaKind::Video, file: None },
                Media { id: video_id, kind: MediaKind::File, file: Some(FileInfo { name: "x [y]".into(), bytes: 7 }) },
            ]
        );
    }

    #[test]
    fn a_file_hint_whose_path_names_no_upload_stays_text() {
        let line = "[File \"a.log\" (3 bytes) attached at: /tmp/a.log]";
        assert_eq!(caption(line), (line.to_owned(), vec![]));
        assert_eq!(read_file_hint("[File \"a.log\" three bytes attached at: /u/x]"), None);
    }

    #[test]
    fn a_hint_round_trips_through_its_reader() {
        let picked = file(&format!("/s/uploads/{ID}.log"), "  report \"final\" [2].log\n", 9);
        let line = hint(&picked);
        assert_eq!(line, format!("[File \"report _final_ _2_.log_\" (9 bytes) attached at: /s/uploads/{ID}.log]"));
        assert_eq!(read_file_hint(&line).map(|media| media.file), Some(Some(FileInfo { name: "report _final_ _2_.log_".into(), bytes: 9 })));
    }

    #[test]
    fn file_names_are_cleaned_for_the_hint_line() {
        assert_eq!(file_name("  a\"b[c]\td.log "), "a_b_c__d.log");
        assert_eq!(file_name("   "), "file");
        assert_eq!(file_name(""), "file");
        let long = "n".repeat(300);
        assert_eq!(file_name(&long).chars().count(), NAME_MAX);
        assert_eq!(file_name(&file_name(&long)), file_name(&long));
    }

    #[test]
    fn ids_come_from_the_file_or_its_folder() {
        assert_eq!(media_id(&format!("/s/uploads/{ID}.jpg")), Some(ID.to_owned()));
        assert_eq!(media_id(&format!("/c/native-inputs/{ID}/x.png")), Some(ID.to_owned()));
        assert_eq!(media_id("/tmp/shot.png"), None);
    }

    fn photo(path: &str) -> Attached {
        Attached { path: path.to_owned(), kind: MediaKind::Photo, file: None }
    }

    fn video(path: &str) -> Attached {
        Attached { path: path.to_owned(), kind: MediaKind::Video, file: None }
    }

    fn file(path: &str, name: &str, bytes: u64) -> Attached {
        Attached { path: path.to_owned(), kind: MediaKind::File, file: Some(FileInfo { name: name.to_owned(), bytes }) }
    }
}
