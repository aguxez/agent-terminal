//! The photos and videos an agent's reply names, for every harness alike: the
//! host reads each `Turn::Agent` and each agent-written channel message
//! through this one parser, so what a harness draws around its reply never
//! matters, only its markdown does.
//!
//! Four forms count, in order of appearance, each file once:
//! - a markdown image `![alt](<target>)` whose target is a local path
//!   (absolute, relative, or `~/...`), a `file://` path with a photo or video
//!   extension, or an http(s) URL. A found image's syntax leaves the text.
//! - a markdown link `[label](<target>)` whose target is a local path, a
//!   `file://` path, or an http(s) URL with a photo or video extension. The
//!   text keeps the link.
//! - a `MEDIA:<path>` line (Hermes' way of attaching a file to a reply). A
//!   found line leaves the text.
//! - a bare path (absolute, relative, `~/...`, or `file:///...`) with a photo
//!   or video extension in prose or inline code. The text keeps it.
//!
//! Fenced code blocks are skipped: a listing is not the agent showing a file.
//! The parser reads no file: [`Reading::scan`] lists what the text names and
//! [`Reading::finish`] takes what the caller could make of each, so a target
//! that cannot be read stays in the text as written.

use std::ops::Range;

use at_proto::{media_kind, Media, MediaKind};

/// What a reply points at.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum Target {
    /// An absolute path on the host, percent-decoded.
    Path(String),
    /// An http(s) URL.
    Url(String),
}

/// How a reference leaves the text once it is read.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Removal {
    /// The text keeps it.
    Keep,
    /// These bytes go: an image's syntax, or a whole `MEDIA:` line.
    Cut(Range<usize>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Found {
    target: Target,
    removal: Removal,
}

/// A reply's references, in order of appearance.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Reading<'a> {
    text: &'a str,
    found: Vec<Found>,
}

impl<'a> Reading<'a> {
    pub fn scan(text: &'a str) -> Self {
        let mut found = Vec::new();
        let mut fenced = false;
        let mut line_start = 0;
        for line in text.split_inclusive('\n') {
            let range = line_start..line_start + line.len();
            line_start = range.end;
            let trimmed = line.trim_start();
            if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
                fenced = !fenced;
                continue;
            }
            if !fenced {
                scan_line(text, range, &mut found);
            }
        }
        Self { text, found }
    }

    /// Each distinct target once, in order, for the caller to read.
    pub fn targets(&self) -> Vec<Target> {
        let mut seen = Vec::new();
        for found in &self.found {
            if !seen.contains(&found.target) {
                seen.push(found.target.clone());
            }
        }
        seen
    }

    pub fn is_empty(&self) -> bool {
        self.found.is_empty()
    }

    /// The text to show and the media, once the caller has read what it could:
    /// `read` answers for a target (None for one it could not read, which then
    /// stays in the text). Media is deduplicated by id, in order of appearance.
    pub fn finish(&self, mut read: impl FnMut(&Target) -> Option<Media>) -> (String, Vec<Media>) {
        let mut media: Vec<Media> = Vec::new();
        let mut cuts: Vec<Range<usize>> = Vec::new();
        let mut answers: Vec<(Target, Option<Media>)> = Vec::new();
        for found in &self.found {
            let answer = match answers.iter().find(|(target, _)| target == &found.target) {
                Some((_, answer)) => answer.clone(),
                None => {
                    let answer = read(&found.target);
                    answers.push((found.target.clone(), answer.clone()));
                    answer
                }
            };
            let Some(item) = answer else { continue };
            if !media.iter().any(|kept| kept.id == item.id) {
                media.push(item);
            }
            if let Removal::Cut(range) = &found.removal {
                cuts.push(range.clone());
            }
        }
        if cuts.is_empty() {
            return (self.text.to_owned(), media);
        }
        let mut shown = String::with_capacity(self.text.len());
        let mut at = 0;
        for cut in cuts {
            shown.push_str(&self.text[at..cut.start]);
            at = cut.end;
        }
        shown.push_str(&self.text[at..]);
        (shown.trim_end().to_owned(), media)
    }
}

/// The text to show and the media of `text` with every reference read by `read`.
pub fn read_reply(text: &str, read: impl FnMut(&Target) -> Option<Media>) -> (String, Vec<Media>) {
    Reading::scan(text).finish(read)
}

fn scan_line(text: &str, line: Range<usize>, found: &mut Vec<Found>) {
    let body = &text[line.clone()];
    if let Some(rest) = body.trim().strip_prefix("MEDIA:") {
        if let Some(path) = media_path(rest) {
            found.push(Found { target: Target::Path(path), removal: Removal::Cut(line) });
        }
        return;
    }
    let mut taken: Vec<Range<usize>> = Vec::new();
    let mut order: Vec<(usize, Found)> = Vec::new();
    let mut at = 0;
    while let Some(open) = body[at..].find("![") {
        let start = at + open;
        match link_at(body, start + 1, true) {
            Some((target, end)) => {
                taken.push(start..end);
                let removal = Removal::Cut(whole_line_if_alone(text, &line, line.start + start..line.start + end));
                order.push((start, Found { target, removal }));
                at = end;
            }
            None => at = start + 2,
        }
    }
    at = 0;
    while let Some(open) = body[at..].find('[') {
        let start = at + open;
        if taken.iter().any(|range| range.contains(&start)) || (start > 0 && body.as_bytes()[start - 1] == b'!') {
            at = start + 1;
            continue;
        }
        match link_at(body, start, false) {
            Some((target, end)) => {
                taken.push(start..end);
                order.push((start, Found { target, removal: Removal::Keep }));
                at = end;
            }
            None => at = start + 1,
        }
    }
    order.append(&mut bare_paths(body, &taken));
    order.sort_by_key(|(position, _)| *position);
    found.extend(order.into_iter().map(|(_, item)| item));
}

/// An image's cut: its line when nothing else is on it, else only its syntax.
fn whole_line_if_alone(text: &str, line: &Range<usize>, image: Range<usize>) -> Range<usize> {
    let alone = text[line.start..image.start].trim().is_empty() && text[image.end..line.end].trim().is_empty();
    if alone {
        line.clone()
    } else {
        image
    }
}

/// `[label](target)` (or the `[alt](target)` of `![alt](target)`) at
/// `bracket_start` (which holds `[`): its target and where it ends in `body`,
/// when the target is one a reply may show.
fn link_at(body: &str, bracket_start: usize, allow_any_http: bool) -> Option<(Target, usize)> {
    let alt_end = bracket_start + 1 + body[bracket_start + 1..].find(']')?;
    let rest = body[alt_end + 1..].strip_prefix('(')?;
    let open = alt_end + 2;
    let (raw, close) = if let Some(angled) = rest.strip_prefix('<') {
        let end = angled.find('>')?;
        let after = angled[end + 1..].find(')')?;
        if !angled[end + 1..end + 1 + after].trim().is_empty() && !is_title(&angled[end + 1..end + 1 + after]) {
            return None;
        }
        (&angled[..end], open + 1 + end + 1 + after)
    } else {
        let end = rest.find(')')?;
        let inside = &rest[..end];
        let target = inside.split_whitespace().next().unwrap_or("");
        let tail = inside[inside.find(target).map_or(0, |at| at + target.len())..].trim();
        if !tail.is_empty() && !is_title(tail) {
            return None;
        }
        (target, open + end)
    };
    let target = link_target(raw, allow_any_http)?;
    Some((target, close + 1))
}

fn is_title(tail: &str) -> bool {
    let tail = tail.trim();
    tail.len() >= 2
        && ((tail.starts_with('"') && tail.ends_with('"')) || (tail.starts_with('\'') && tail.ends_with('\'')))
}

fn is_http_url(raw: &str) -> bool {
    raw.starts_with("http://") || raw.starts_with("https://")
}

fn url_path(url: &str) -> &str {
    let without_scheme = url.strip_prefix("https://").or_else(|| url.strip_prefix("http://")).unwrap_or(url);
    let path_and_rest = match without_scheme.find('/') {
        Some(idx) => &without_scheme[idx..],
        None => "",
    };
    path_and_rest.split(['?', '#']).next().unwrap_or(path_and_rest)
}

fn link_target(raw: &str, allow_any_http: bool) -> Option<Target> {
    if is_http_url(raw) {
        return (allow_any_http || has_media_extension(url_path(raw))).then(|| Target::Url(raw.to_owned()));
    }
    let path = raw.strip_prefix("file://").unwrap_or(raw);
    let path = percent_decode(path)?;
    media_path_of(&path)
}

/// What follows `MEDIA:`: a path, maybe quoted.
fn media_path(rest: &str) -> Option<String> {
    let path = rest.trim().trim_matches(|c| matches!(c, '`' | '"' | '\''));
    let path = path.strip_prefix("file://").unwrap_or(path);
    let path = percent_decode(path)?;
    match media_path_of(&path)? {
        Target::Path(path) => Some(path),
        Target::Url(_) => None,
    }
}

fn has_scheme_or_drive(path: &str) -> bool {
    path.split('/').next().is_some_and(|first| first.contains(':'))
}

fn media_path_of(path: &str) -> Option<Target> {
    (!path.is_empty() && !has_scheme_or_drive(path) && has_media_extension(path)).then(|| Target::Path(path.to_owned()))
}

fn has_media_extension(path: &str) -> bool {
    let name = path.rsplit('/').next().unwrap_or("");
    name.rsplit_once('.').is_some_and(|(stem, ext)| !stem.is_empty() && media_kind(&ext.to_ascii_lowercase()).is_some())
}

/// The media paths in `body` outside `taken`, each starting at a boundary
/// (the line's start, a space or an opening quote, backtick or bracket).
/// URLs with non-`file://` schemes and drive-prefixed paths are skipped whole
/// so their path segments are never misparsed as bare paths.
fn bare_paths(body: &str, taken: &[Range<usize>]) -> Vec<(usize, Found)> {
    let mut out = Vec::new();
    let mut previous: Option<char> = None;
    let mut chars = body.char_indices().peekable();
    while let Some((at, c)) = chars.next() {
        let boundary = previous.is_none_or(|p| p.is_whitespace() || matches!(p, '`' | '"' | '\'' | '(' | '[' | '<'));
        previous = Some(c);
        if !boundary || taken.iter().any(|range| range.contains(&at)) {
            continue;
        }
        if !(c == '/' || c == '~' || c == '.' || c.is_alphanumeric() || c == '_') {
            continue;
        }
        let end = body[at..]
            .find(|c: char| c.is_whitespace() || matches!(c, '`' | '"' | '\'' | '(' | ')' | ']' | '>' | '<' | '*'))
            .map_or(body.len(), |len| at + len);
        let token = body[at..end].trim_end_matches(['.', ',', ';', ':', '!', '?']);
        if !token.is_empty() {
            let target = if let Some(rest) = token.strip_prefix("file://") {
                percent_decode(rest).and_then(|decoded| media_path_of(&decoded))
            } else if has_scheme_or_drive(token) {
                None
            } else {
                media_path_of(token)
            };
            if let Some(target) = target {
                out.push((at, Found { target, removal: Removal::Keep }));
            }
        }
        while chars.peek().is_some_and(|(next, _)| *next < at + token.len()) {
            chars.next();
        }
        previous = Some('x');
    }
    out
}

fn percent_decode(raw: &str) -> Option<String> {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut at = 0;
    while at < bytes.len() {
        if bytes[at] == b'%' {
            let hex = raw.get(at + 1..at + 3)?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            at += 3;
        } else {
            out.push(bytes[at]);
            at += 1;
        }
    }
    String::from_utf8(out).ok()
}

/// The kind of a photo or video path, for a caller that has only the path.
pub fn path_kind(path: &str) -> Option<MediaKind> {
    let ext = path.rsplit_once('.')?.1.to_ascii_lowercase();
    media_kind(&ext)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn media(id: char, kind: MediaKind) -> Media {
        Media { id: id.to_string().repeat(64), kind, file: None }
    }

    /// Every path is a photo whose id is its first letter after the last slash.
    fn read(text: &str) -> (String, Vec<Media>) {
        read_reply(text, |target| match target {
            Target::Path(path) => {
                let name = path.rsplit('/').next()?;
                Some(media(name.chars().next()?, path_kind(path)?))
            }
            Target::Url(url) => Some(media(url.rsplit('/').next()?.chars().next()?, MediaKind::Photo)),
        })
    }

    fn ids(media: &[Media]) -> String {
        media.iter().map(|item| item.id.chars().next().unwrap_or('?')).collect()
    }

    #[test]
    fn a_markdown_image_leaves_the_text_and_its_file_is_media() {
        let (text, found) = read("Here you go: ![shot](/tmp/a.png) enjoy");
        assert_eq!(text, "Here you go:  enjoy");
        assert_eq!(ids(&found), "a");
    }

    #[test]
    fn an_image_alone_on_its_line_takes_the_line() {
        let (text, found) = read("Done.\n\n![shot](/tmp/a.png)\n\nBye.");
        assert_eq!(text, "Done.\n\n\nBye.");
        assert_eq!(ids(&found), "a");
    }

    #[test]
    fn file_urls_titles_angle_brackets_and_percent_escapes_are_read() {
        let (text, found) = read("![a](file:///tmp/a.jpg) ![b](</tmp/my b.PNG> \"t\") ![c](/tmp/c%20d.mp4 'x')");
        assert_eq!(ids(&found), "amc");
        assert_eq!(found[1].kind, MediaKind::Photo);
        assert_eq!(found[2].kind, MediaKind::Video);
        assert!(text.trim().is_empty(), "{text:?}");
    }

    #[test]
    fn http_images_are_targets_and_a_failed_one_stays_as_text() {
        let text = "![x](https://example.com/p/x.png) and ![y](/tmp/y.png)";
        let reading = Reading::scan(text);
        assert_eq!(reading.targets(), [Target::Url("https://example.com/p/x.png".into()), Target::Path("/tmp/y.png".into())]);
        let (shown, found) = reading.finish(|target| matches!(target, Target::Path(_)).then(|| media('y', MediaKind::Photo)));
        assert_eq!(shown, "![x](https://example.com/p/x.png) and");
        assert_eq!(ids(&found), "y");
    }

    #[test]
    fn links_that_are_not_media_are_left_alone() {
        let text = "See [the docs](https://example.com/docs) and [log](/var/log/x.txt) and ![x](/etc/passwd) ![y](notes.txt)";
        let (shown, found) = read(text);
        assert_eq!(shown, text);
        assert!(found.is_empty());
    }

    #[test]
    fn a_media_line_is_removed() {
        let (text, found) = read("Rendered it.\nMEDIA:/tmp/out/v.mp4\nMEDIA: \"/tmp/out/p.webp\"\nMEDIA:/tmp/notes.txt\nDone");
        assert_eq!(text, "Rendered it.\nMEDIA:/tmp/notes.txt\nDone");
        assert_eq!(ids(&found), "vp");
        assert_eq!(found[0].kind, MediaKind::Video);
    }

    #[test]
    fn a_bare_path_stays_in_the_text_and_is_media() {
        let (text, found) = read("Saved the screenshot to /tmp/shot.png. Also `/home/me/clip.mov`, (/tmp/z.gif)");
        assert_eq!(text, "Saved the screenshot to /tmp/shot.png. Also `/home/me/clip.mov`, (/tmp/z.gif)");
        assert_eq!(ids(&found), "scz");
    }

    #[test]
    fn urls_and_drive_paths_are_not_misparsed_as_bare_paths() {
        let text = "see https://example.com/e.png and http://localhost:8080/a/b.mp4?x=1 and a:/f.png";
        let (shown, found) = read(text);
        assert_eq!(shown, text);
        assert!(found.is_empty(), "{found:?}");
    }

    #[test]
    fn relative_and_tilde_paths_work_in_images_media_lines_and_prose() {
        let text = "![a](./shot.png) ![b](~/Desktop/b.png) `app/build/screens/c.png` ../d.mp4 e.webp\nMEDIA:./f.png\nMEDIA:~/g.jpg\nMEDIA:h.mov";
        let reading = Reading::scan(text);
        assert_eq!(
            reading.targets(),
            [
                Target::Path("./shot.png".into()),
                Target::Path("~/Desktop/b.png".into()),
                Target::Path("app/build/screens/c.png".into()),
                Target::Path("../d.mp4".into()),
                Target::Path("e.webp".into()),
                Target::Path("./f.png".into()),
                Target::Path("~/g.jpg".into()),
                Target::Path("h.mov".into()),
            ]
        );
        let (shown, found) = read(text);
        assert_eq!(ids(&found), "sbcdefgh");
        assert_eq!(shown, "  `app/build/screens/c.png` ../d.mp4 e.webp");
    }

    #[test]
    fn markdown_links_to_media_keep_link_text_and_emit_targets() {
        let text = concat!(
            "See [abs](/tmp/a.png), ",
            "[file](file:///tmp/my%20b.jpg), ",
            "[tilde](~/c.webp), ",
            "[rel](<../d e.png> \"title\"), ",
            "[web](https://example.com/e.png?w=800#top), ",
            "and [docs](https://example.com/docs) and [log](/var/log/x.txt)."
        );
        let reading = Reading::scan(text);
        assert_eq!(
            reading.targets(),
            [
                Target::Path("/tmp/a.png".into()),
                Target::Path("/tmp/my b.jpg".into()),
                Target::Path("~/c.webp".into()),
                Target::Path("../d e.png".into()),
                Target::Url("https://example.com/e.png?w=800#top".into()),
            ]
        );
        let (shown, found) = read(text);
        assert_eq!(shown, text);
        assert_eq!(found.len(), 5);
    }

    #[test]
    fn bare_file_urls_are_percent_decoded_and_kept_in_text() {
        let text = "Open file:///tmp/my%20a.png and `file:///tmp/b%20c.mp4` and file:///etc/passwd.";
        let reading = Reading::scan(text);
        assert_eq!(
            reading.targets(),
            [Target::Path("/tmp/my a.png".into()), Target::Path("/tmp/b c.mp4".into())]
        );
        let (shown, found) = read(text);
        assert_eq!(shown, text);
        assert_eq!(found.len(), 2);
    }

    #[test]
    fn unresolved_relative_images_and_media_lines_stay_in_text() {
        let text = "![x](./missing.png)\nMEDIA:../missing.png";
        let (shown, found) = read_reply(text, |_| None);
        assert_eq!(shown, text);
        assert!(found.is_empty());
    }

    #[test]
    fn tilde_fenced_code_is_skipped() {
        let text = "~~~\n![a](/tmp/a.png)\n[b](~/b.png)\n./c.png\n~~~\n./d.png";
        let reading = Reading::scan(text);
        assert_eq!(reading.targets(), [Target::Path("./d.png".into())]);
    }

    #[test]
    fn each_file_counts_once_in_order_of_appearance() {
        let (text, found) = read("/tmp/a.png then ![a](/tmp/a.png) then /tmp/b.png then MEDIA:/tmp/a.png\nMEDIA:/tmp/a.png");
        assert_eq!(ids(&found), "ab");
        assert!(text.starts_with("/tmp/a.png then  then /tmp/b.png"), "{text:?}");
    }

    #[test]
    fn two_files_with_the_same_bytes_are_one_media() {
        let (_, found) = read_reply("/tmp/a.png /tmp/b.png", |_| Some(media('f', MediaKind::Photo)));
        assert_eq!(found.len(), 1);
    }

    #[test]
    fn fenced_code_is_not_a_reply_showing_a_file() {
        let text = "```sh\nconvert /tmp/a.png /tmp/b.png\n```\n![c](/tmp/c.png)";
        let (shown, found) = read(text);
        assert_eq!(ids(&found), "c");
        assert!(shown.contains("/tmp/a.png"));
    }

    #[test]
    fn a_bare_path_inside_an_image_is_read_once() {
        let reading = Reading::scan("![a](/tmp/a.png)");
        assert_eq!(reading.targets().len(), 1);
    }
}
