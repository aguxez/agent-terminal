//! The photos and videos agents reply with, and the previews the phone asks
//! for (decision 71). The registry maps a media id (the SHA-256 of the file)
//! to where the host can read it: a file an agent's reply named, a download of
//! an http(s) image a reply linked, a phone upload in the uploads folder, a
//! board attachment. `FetchPreview` is answered only for an id in it, never
//! for a path the phone names.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime};

use at_harness::media::{image_ext_for_mime, MediaSource};
use at_harness::reply_media::{path_kind, Reading, Target};
use at_proto::{media_kind, Media, MediaKind, Turn, UPLOAD_MAX};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::process::Command;

use crate::uploads::Uploads;

/// A preview's long edge, in pixels.
const PREVIEW_EDGE: u32 = 1600;
/// How long one ffmpeg or ffprobe run may take.
const TOOL_TIMEOUT: Duration = Duration::from_secs(30);
/// How long a linked image may take to download.
const DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(10);
/// A link that failed is not tried again for this long.
const RETRY_AFTER: Duration = Duration::from_secs(60);
/// Previews made at once.
const PREVIEWS_AT_ONCE: usize = 2;
/// The extensions an upload `<id>.<ext>` may carry.
const UPLOAD_EXTENSIONS: [&str; 11] = ["jpg", "jpeg", "png", "webp", "heic", "gif", "mp4", "mov", "webm", "3gp", "mkv"];

/// A preview ready to send: a JPEG and the full frame's facts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Preview {
    pub width: u32,
    pub height: u32,
    pub seconds: Option<u32>,
    pub jpeg: Vec<u8>,
}

/// What is kept beside a cached preview's JPEG.
#[derive(Debug, Serialize, Deserialize)]
struct Facts {
    width: u32,
    height: u32,
    seconds: Option<u32>,
}

#[derive(Clone)]
pub struct MediaStore {
    inner: Arc<Inner>,
}

struct Inner {
    /// Downloads and previews live here, under the host's state folder.
    dir: PathBuf,
    uploads: Uploads,
    http: reqwest::Client,
    known: Mutex<Known>,
    making: tokio::sync::Semaphore,
    /// Bumped whenever a background URL download finishes so watched channels
    /// re-read and show the image without waiting for an unrelated board event.
    updates: tokio::sync::watch::Sender<u64>,
}

/// A linked image's download. Turns are read on the client's own loop, so a
/// download never holds a read up: it runs on its own and the next read of
/// the turns finds it.
#[derive(Clone)]
enum Link {
    Fetching,
    /// When it ended and the id it gave; None when it failed.
    Done(Instant, Option<String>),
}

#[derive(Default)]
struct Known {
    /// id -> the file an agent's reply named, or a download of a link.
    files: HashMap<String, PathBuf>,
    /// path -> its mtime, length and id, so a turn read again does not rehash.
    hashed: HashMap<PathBuf, (SystemTime, u64, String)>,
    /// url -> its download, under way or done.
    links: HashMap<String, Link>,
    /// id -> (board attachment id, the extension its name carries).
    attachments: HashMap<String, (String, String)>,
}

impl MediaStore {
    /// `uploads`' sibling folder `media` holds downloads and previews.
    pub fn new(uploads: Uploads) -> Self {
        let dir = uploads.dir().parent().unwrap_or_else(|| Path::new(".")).join("media");
        let http = reqwest::Client::builder().timeout(DOWNLOAD_TIMEOUT).build().unwrap_or_default();
        let (updates, _) = tokio::sync::watch::channel(0_u64);
        Self {
            inner: Arc::new(Inner {
                dir,
                uploads,
                http,
                known: Mutex::new(Known::default()),
                making: tokio::sync::Semaphore::new(PREVIEWS_AT_ONCE),
                updates,
            }),
        }
    }

    /// Fires when a background URL download finishes.
    pub fn updates(&self) -> tokio::sync::watch::Receiver<u64> {
        self.inner.updates.subscribe()
    }

    /// Registers media sources extracted from a harness transcript (on-disk
    /// files or embedded base64 bytes) so `FetchPreview` works after host
    /// restarts, upload sweeps and desktop sends.
    pub async fn register_sources(&self, sources: Vec<MediaSource>) {
        for source in sources {
            match source {
                MediaSource::File { id, path } => {
                    if !at_proto::is_media_id(&id) || !path.is_file() {
                        continue;
                    }
                    let mut known = self.known();
                    known.files.entry(id).or_insert(path);
                }
                MediaSource::Bytes { id, ext, bytes } => {
                    if !at_proto::is_media_id(&id) || bytes.is_empty() || media_kind(&ext).is_none() {
                        continue;
                    }
                    if self.known().files.contains_key(&id) {
                        continue;
                    }
                    let folder = self.inner.dir.join("downloads");
                    let path = folder.join(format!("{id}.{ext}"));
                    if !path.is_file() {
                        if tokio::fs::create_dir_all(&folder).await.is_err() {
                            continue;
                        }
                        let part = folder.join(format!("{id}.part"));
                        if tokio::fs::write(&part, &bytes).await.is_err() {
                            let _ = tokio::fs::remove_file(&part).await;
                            continue;
                        }
                        if tokio::fs::rename(&part, &path).await.is_err() {
                            let _ = tokio::fs::remove_file(&part).await;
                            continue;
                        }
                    }
                    self.known().files.insert(id, path);
                }
            }
        }
    }

    /// Pre-generates and caches the preview for `id` in the background so it
    /// survives the 7-day `uploads/` sweep even if the sending phone never
    /// fetched it back during that window.
    pub fn warm(&self, id: String) {
        if !at_proto::is_media_id(&id) {
            return;
        }
        let store = self.clone();
        tokio::spawn(async move {
            let _ = store
                .preview(&id, |_| async { Err("not a board attachment".to_owned()) })
                .await;
        });
    }

    fn known(&self) -> MutexGuard<'_, Known> {
        crate::state::lock(&self.inner.known)
    }

    /// Every complete agent turn with the photos and videos its text names.
    #[cfg(test)]
    pub async fn apply(&self, turns: Vec<Turn>) -> Vec<Turn> {
        self.apply_in(turns, &[]).await
    }

    /// Every complete agent turn with the photos and videos its text names,
    /// resolving relative paths against `base_dirs` in order.
    pub async fn apply_in(&self, turns: Vec<Turn>, base_dirs: &[PathBuf]) -> Vec<Turn> {
        let mut out = Vec::with_capacity(turns.len());
        for turn in turns {
            out.push(match turn {
                Turn::Agent { text, complete: true, mut media } => {
                    let (text, found) = self.read_text_in(&text, base_dirs).await;
                    append(&mut media, found);
                    Turn::Agent { text, complete: true, media }
                }
                other => other,
            });
        }
        out
    }

    /// `text` without the image syntax it showed, and what it named.
    #[cfg(test)]
    pub async fn read_text(&self, text: &str) -> (String, Vec<Media>) {
        self.read_text_in(text, &[]).await
    }

    /// `text` without the image syntax it showed, and what it named,
    /// resolving relative paths against `base_dirs` in order.
    pub async fn read_text_in(&self, text: &str, base_dirs: &[PathBuf]) -> (String, Vec<Media>) {
        let reading = Reading::scan(text);
        if reading.is_empty() {
            return (text.to_owned(), Vec::new());
        }
        let mut read: HashMap<Target, Option<Media>> = HashMap::new();
        for target in reading.targets() {
            let media = match &target {
                Target::Path(path) => {
                    let store = self.clone();
                    let path = path.clone();
                    let base_dirs = base_dirs.to_vec();
                    tokio::task::spawn_blocking(move || store.read_path(&path, &base_dirs)).await.ok().flatten()
                }
                Target::Url(url) => self.read_url(url).await,
            };
            read.insert(target, media);
        }
        reading.finish(|target| read.get(target).cloned().flatten())
    }

    /// A file on this host, when it is a regular photo or video file of at
    /// most `UPLOAD_MAX`; its id is the SHA-256 of its bytes.
    fn read_path(&self, raw: &str, base_dirs: &[PathBuf]) -> Option<Media> {
        let kind = path_kind(raw)?;
        let path = resolve_path(raw, base_dirs)?;
        let meta = std::fs::metadata(&path).ok().filter(|meta| meta.is_file() && meta.len() <= UPLOAD_MAX)?;
        let stamp = meta.modified().ok()?;
        let cached = self.known().hashed.get(&path).filter(|(at, len, _)| *at == stamp && *len == meta.len()).map(|(_, _, id)| id.clone());
        let id = match cached {
            Some(id) => id,
            None => {
                let id = hash_file(&path)?;
                self.known().hashed.insert(path.clone(), (stamp, meta.len(), id.clone()));
                id
            }
        };
        self.known().files.insert(id.clone(), path);
        Some(Media { id, kind, file: None })
    }

    /// An image a reply linked: downloaded once, keyed by its bytes' SHA-256.
    /// None until its download, started here, has ended.
    async fn read_url(&self, url: &str) -> Option<Media> {
        let cached = self.known().links.get(url).cloned();
        match cached {
            Some(Link::Fetching) => return None,
            Some(Link::Done(_, Some(id))) => {
                let path = self.known().files.get(&id).cloned()?;
                return path.is_file().then_some(Media { id, kind: MediaKind::Photo, file: None });
            }
            Some(Link::Done(at, None)) if at.elapsed() < RETRY_AFTER => return None,
            Some(Link::Done(_, None)) | None => {}
        }
        self.known().links.insert(url.to_owned(), Link::Fetching);
        let store = self.clone();
        let url = url.to_owned();
        tokio::spawn(async move {
            let answer = store.download(&url).await;
            store.known().links.insert(url, Link::Done(Instant::now(), answer));
        });
        None
    }

    async fn download(&self, url: &str) -> Option<String> {
        let mut response = match self.inner.http.get(url).send().await {
            Ok(response) if response.status().is_success() => response,
            Ok(response) => {
                eprintln!("media: {url} answered {}", response.status());
                return None;
            }
            Err(error) => {
                eprintln!("media: fetching {url} failed: {error}");
                return None;
            }
        };
        let ext = response
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            .and_then(image_extension)?;
        if response.content_length().is_some_and(|len| len > UPLOAD_MAX) {
            return None;
        }
        let mut bytes: Vec<u8> = Vec::new();
        while let Ok(Some(chunk)) = response.chunk().await {
            if bytes.len() as u64 + chunk.len() as u64 > UPLOAD_MAX {
                return None;
            }
            bytes.extend_from_slice(&chunk);
        }
        if bytes.is_empty() {
            return None;
        }
        let id = hex(&Sha256::digest(&bytes));
        let folder = self.inner.dir.join("downloads");
        let path = folder.join(format!("{id}.{ext}"));
        if !path.is_file() {
            tokio::fs::create_dir_all(&folder).await.ok()?;
            let part = folder.join(format!("{id}.part"));
            tokio::fs::write(&part, &bytes).await.ok()?;
            tokio::fs::rename(&part, &path).await.ok()?;
        }
        self.known().files.insert(id.clone(), path);
        self.inner.updates.send_modify(|seq| *seq = seq.wrapping_add(1));
        Some(id)
    }

    /// A board attachment the host turned into `media`: a preview of it is
    /// read back from the board when asked.
    pub fn attachment(&self, media: &Media, attachment: &str, name: &str) {
        if media.kind == MediaKind::File {
            return;
        }
        let ext = name.rsplit_once('.').map(|(_, ext)| ext.to_ascii_lowercase()).unwrap_or_default();
        self.known().attachments.insert(media.id.clone(), (attachment.to_owned(), ext));
    }

    /// The preview of media `id`, made once and kept on disk. `download` reads
    /// a board attachment's bytes; `Err` carries the reason the phone shows.
    pub async fn preview<F, Fut>(&self, id: &str, download: F) -> Result<Preview, String>
    where
        F: FnOnce(String) -> Fut,
        Fut: std::future::Future<Output = Result<Vec<u8>, String>>,
    {
        if !at_proto::is_media_id(id) {
            return Err("that is not a media id".to_owned());
        }
        if let Some(cached) = self.cached(id).await {
            return Ok(cached);
        }
        let source = self.source(id, download).await?;
        let kind = path_kind(&source.to_string_lossy()).ok_or_else(|| "this file is not a photo or a video".to_owned())?;
        let _slot = self.inner.making.acquire().await.map_err(|_| "the host is shutting down".to_owned())?;
        if let Some(cached) = self.cached(id).await {
            return Ok(cached);
        }
        let folder = self.inner.dir.join("previews");
        tokio::fs::create_dir_all(&folder).await.map_err(|error| format!("the preview folder could not be made: {error}"))?;
        let made = make_preview(&source, kind, &folder.join(format!("{id}.tmp.jpg"))).await?;
        let facts = Facts { width: made.width, height: made.height, seconds: made.seconds };
        let jpeg_path = folder.join(format!("{id}.jpg"));
        let tmp = folder.join(format!("{id}.tmp.jpg"));
        tokio::fs::rename(&tmp, &jpeg_path).await.map_err(|error| format!("the preview could not be kept: {error}"))?;
        if let Ok(json) = serde_json::to_vec(&facts) {
            let _ = tokio::fs::write(folder.join(format!("{id}.json")), json).await;
        }
        Ok(made)
    }

    async fn cached(&self, id: &str) -> Option<Preview> {
        let folder = self.inner.dir.join("previews");
        let jpeg = tokio::fs::read(folder.join(format!("{id}.jpg"))).await.ok()?;
        let facts: Facts = serde_json::from_slice(&tokio::fs::read(folder.join(format!("{id}.json"))).await.ok()?).ok()?;
        Some(Preview { width: facts.width, height: facts.height, seconds: facts.seconds, jpeg })
    }

    /// Where the file behind `id` is, or why there is none.
    async fn source<F, Fut>(&self, id: &str, download: F) -> Result<PathBuf, String>
    where
        F: FnOnce(String) -> Fut,
        Fut: std::future::Future<Output = Result<Vec<u8>, String>>,
    {
        let named = self.known().files.get(id).cloned();
        if let Some(path) = named.filter(|path| path.is_file()) {
            return Ok(path);
        }
        for ext in UPLOAD_EXTENSIONS {
            if let Ok((path, _)) = self.inner.uploads.resolve(&format!("{id}.{ext}")) {
                return Ok(PathBuf::from(path));
            }
            let downloaded = self.inner.dir.join("downloads").join(format!("{id}.{ext}"));
            if downloaded.is_file() {
                return Ok(downloaded);
            }
        }
        let attachment = self.known().attachments.get(id).cloned();
        let Some((attachment, ext)) = attachment else {
            return Err("the host does not know this file".to_owned());
        };
        if media_kind(&ext).is_none() {
            return Err("this file is not a photo or a video".to_owned());
        }
        let folder = self.inner.dir.join("downloads");
        let path = folder.join(format!("{id}.{ext}"));
        if !path.is_file() {
            let bytes = download(attachment).await?;
            tokio::fs::create_dir_all(&folder).await.map_err(|error| format!("the host could not keep the file: {error}"))?;
            let part = folder.join(format!("{id}.part"));
            tokio::fs::write(&part, bytes).await.map_err(|error| format!("the host could not keep the file: {error}"))?;
            tokio::fs::rename(&part, &path).await.map_err(|error| format!("the host could not keep the file: {error}"))?;
        }
        Ok(path)
    }
}

fn resolve_path(raw: &str, base_dirs: &[PathBuf]) -> Option<PathBuf> {
    if let Some(rest) = raw.strip_prefix("~/") {
        let home = std::env::var_os("HOME")?;
        return Some(PathBuf::from(home).join(rest));
    }
    let candidate = Path::new(raw);
    if candidate.is_absolute() {
        return Some(candidate.to_path_buf());
    }
    for base in base_dirs {
        let joined = base.join(candidate);
        if std::fs::metadata(&joined).is_ok_and(|meta| meta.is_file() && meta.len() <= UPLOAD_MAX) {
            return Some(joined);
        }
    }
    None
}

fn append(media: &mut Vec<Media>, found: Vec<Media>) {
    for item in found {
        if !media.iter().any(|kept| kept.id == item.id) {
            media.push(item);
        }
    }
}

fn hash_file(path: &Path) -> Option<String> {
    use std::io::Read;
    let mut file = std::fs::File::open(path).ok()?;
    let mut hasher = Sha256::new();
    let mut buffer = vec![0_u8; 64 * 1024];
    loop {
        let read = file.read(&mut buffer).ok()?;
        if read == 0 {
            return Some(hex(&hasher.finalize()));
        }
        hasher.update(&buffer[..read]);
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// The extension of an image content type the phone can be shown.
fn image_extension(content_type: &str) -> Option<&'static str> {
    image_ext_for_mime(content_type)
}

/// What ffprobe says of a file's first video stream.
#[derive(Debug, Deserialize)]
struct Probe {
    #[serde(default)]
    streams: Vec<ProbeStream>,
    format: Option<ProbeFormat>,
}

#[derive(Debug, Deserialize)]
struct ProbeStream {
    width: Option<u32>,
    height: Option<u32>,
    #[serde(default)]
    tags: HashMap<String, String>,
    #[serde(default)]
    side_data_list: Vec<HashMap<String, serde_json::Value>>,
}

#[derive(Debug, Deserialize)]
struct ProbeFormat {
    duration: Option<String>,
}

async fn run(program: &str, args: &[&std::ffi::OsStr]) -> Result<std::process::Output, String> {
    let mut command = Command::new(program);
    command.args(args).kill_on_drop(true).stdin(std::process::Stdio::null());
    match tokio::time::timeout(TOOL_TIMEOUT, command.output()).await {
        Err(_) => Err(format!("{program} took longer than {} s", TOOL_TIMEOUT.as_secs())),
        Ok(Err(error)) if error.kind() == std::io::ErrorKind::NotFound => {
            Err(format!("{program} is not installed on the host, so previews cannot be made"))
        }
        Ok(Err(error)) => Err(format!("{program} could not run: {error}")),
        Ok(Ok(output)) => Ok(output),
    }
}

async fn probe(source: &Path) -> Result<(u32, u32, Option<f64>), String> {
    let args: [&std::ffi::OsStr; 10] = [
        "-v".as_ref(),
        "error".as_ref(),
        "-select_streams".as_ref(),
        "v:0".as_ref(),
        "-show_entries".as_ref(),
        "stream=width,height:stream_tags=rotate:stream_side_data=rotation:format=duration".as_ref(),
        "-of".as_ref(),
        "json".as_ref(),
        "--".as_ref(),
        source.as_os_str(),
    ];
    let output = run("ffprobe", &args).await?;
    if !output.status.success() {
        return Err("the file could not be read as a photo or a video".to_owned());
    }
    let probe: Probe = serde_json::from_slice(&output.stdout).map_err(|_| "ffprobe answered something unreadable".to_owned())?;
    let stream = probe.streams.first().ok_or_else(|| "the file has no picture".to_owned())?;
    let (mut width, mut height) = (stream.width.ok_or("the file has no size")?, stream.height.ok_or("the file has no size")?);
    let turn = stream
        .tags
        .get("rotate")
        .and_then(|rotate| rotate.parse::<f64>().ok())
        .or_else(|| stream.side_data_list.iter().find_map(|data| data.get("rotation").and_then(serde_json::Value::as_f64)));
    if turn.is_some_and(|degrees| (degrees.abs().round() as i64) % 180 == 90) {
        std::mem::swap(&mut width, &mut height);
    }
    let seconds = probe.format.and_then(|format| format.duration).and_then(|duration| duration.parse::<f64>().ok());
    Ok((width, height, seconds))
}

async fn make_preview(source: &Path, kind: MediaKind, out: &Path) -> Result<Preview, String> {
    let (width, height, length) = probe(source).await?;
    let seconds = (kind == MediaKind::Video).then(|| length.map_or(1, |length| (length.ceil() as u32).max(1)));
    let scale = format!("scale=w=min({PREVIEW_EDGE}\\,iw):h=min({PREVIEW_EDGE}\\,ih):force_original_aspect_ratio=decrease");
    let mut all: Vec<&std::ffi::OsStr> = vec!["-nostdin".as_ref(), "-v".as_ref(), "error".as_ref(), "-y".as_ref()];
    if kind == MediaKind::Video && length.is_some_and(|length| length >= 1.0) {
        all.push("-ss".as_ref());
        all.push("1".as_ref());
    }
    all.extend([
        "-i".as_ref(),
        source.as_os_str(),
        "-frames:v".as_ref(),
        "1".as_ref(),
        "-update".as_ref(),
        "1".as_ref(),
        "-vf".as_ref(),
        scale.as_ref(),
        "-q:v".as_ref(),
        "3".as_ref(),
        "-f".as_ref(),
        "image2".as_ref(),
        out.as_os_str(),
    ]);
    let output = run("ffmpeg", &all).await?;
    if !output.status.success() {
        let _ = tokio::fs::remove_file(out).await;
        return Err("ffmpeg could not draw a frame of this file".to_owned());
    }
    let jpeg = tokio::fs::read(out).await.map_err(|_| "ffmpeg drew no frame".to_owned())?;
    if jpeg.is_empty() {
        return Err("ffmpeg drew no frame".to_owned());
    }
    Ok(Preview { width, height, seconds, jpeg })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ffmpeg_present() -> bool {
        std::process::Command::new("ffmpeg").arg("-version").output().is_ok_and(|output| output.status.success())
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-media-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("scratch folder");
        dir
    }

    fn store(dir: &Path) -> MediaStore {
        MediaStore::new(Uploads::new(dir.join("uploads")))
    }

    fn make(args: &[&str]) {
        let output = std::process::Command::new("ffmpeg").args(["-v", "error", "-y"]).args(args).output().expect("ffmpeg");
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    }

    /// A one-request HTTP server on 127.0.0.1 that answers with `png` after
    /// `delay`, or never when `delay` is None.
    async fn serve_once(png: Vec<u8>, delay: Option<Duration>) -> String {
        use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let url = format!("http://{}/shot.png", listener.local_addr().expect("addr"));
        tokio::spawn(async move {
            let mut socket = loop {
                let Ok((mut socket, _)) = listener.accept().await else { return };
                let mut request = [0_u8; 1024];
                let read = socket.read(&mut request).await.unwrap_or(0);
                if !crate::testing::is_port_probe(&String::from_utf8_lossy(&request[..read])) {
                    break socket;
                }
            };
            let Some(delay) = delay else {
                tokio::time::sleep(Duration::from_secs(3600)).await;
                return;
            };
            tokio::time::sleep(delay).await;
            let head = format!("HTTP/1.1 200 OK\r\ncontent-type: image/png\r\ncontent-length: {}\r\nconnection: close\r\n\r\n", png.len());
            let _ = socket.write_all(head.as_bytes()).await;
            let _ = socket.write_all(&png).await;
        });
        url
    }

    #[tokio::test]
    async fn a_linked_image_never_holds_up_reading_the_turns() {
        let dir = scratch("link");
        let store = store(&dir);
        let stuck = serve_once(Vec::new(), None).await;
        let started = Instant::now();
        let (text, media) = store.read_text(&format!("look ![shot]({stuck})")).await;
        assert!(started.elapsed() < Duration::from_secs(1), "the read waited for the download");
        assert!(media.is_empty());
        assert_eq!(text, format!("look ![shot]({stuck})"), "a link not read yet stays as the agent wrote it");

        let png = b"\x89PNG\r\n\x1a\nnot really".to_vec();
        let slow = serve_once(png.clone(), Some(Duration::from_millis(200))).await;
        let reply = format!("![shot]({slow})");
        assert!(store.read_text(&reply).await.1.is_empty());
        let deadline = Instant::now() + Duration::from_secs(5);
        let media = loop {
            let (_, media) = store.read_text(&reply).await;
            if !media.is_empty() || Instant::now() > deadline {
                break media;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        };
        assert_eq!(media, vec![Media { id: hex(&Sha256::digest(&png)), kind: MediaKind::Photo, file: None }]);
    }

    async fn no_download(_: String) -> Result<Vec<u8>, String> {
        Err("no board".to_owned())
    }

    fn jpeg_size(bytes: &[u8]) -> (u32, u32) {
        let mut at = 2;
        while at + 9 < bytes.len() {
            if bytes[at] != 0xff {
                at += 1;
                continue;
            }
            let marker = bytes[at + 1];
            if (0xc0..=0xc3).contains(&marker) {
                let height = u32::from(bytes[at + 5]) << 8 | u32::from(bytes[at + 6]);
                let width = u32::from(bytes[at + 7]) << 8 | u32::from(bytes[at + 8]);
                return (width, height);
            }
            at += 2 + (usize::from(bytes[at + 2]) << 8 | usize::from(bytes[at + 3]));
        }
        panic!("no frame header");
    }

    #[tokio::test]
    async fn a_reply_names_a_file_and_the_preview_is_scaled_to_1600() {
        if !ffmpeg_present() {
            return;
        }
        let dir = scratch("photo");
        let big = dir.join("big.png");
        make(&["-f", "lavfi", "-i", "color=c=red:s=3200x1600", "-frames:v", "1", big.to_str().expect("utf8")]);
        let store = store(&dir);
        let text = format!("Here: ![shot]({})\nand again {}", big.display(), big.display());
        let turns = store.apply(vec![Turn::Agent { text, complete: true, media: Vec::new() }]).await;
        let Turn::Agent { text, media, .. } = &turns[0] else { panic!("an agent turn") };
        assert_eq!(media.len(), 1, "one file named twice is one media");
        assert_eq!(media[0].kind, MediaKind::Photo);
        assert_eq!(media[0].id, hash_file(&big).expect("hash"));
        assert!(!text.contains("!["), "{text}");
        let preview = store.preview(&media[0].id, no_download).await.expect("preview");
        assert_eq!((preview.width, preview.height, preview.seconds), (3200, 1600, None));
        assert_eq!(jpeg_size(&preview.jpeg), (1600, 800));
        let again = store.preview(&media[0].id, no_download).await.expect("cached");
        assert_eq!(again, preview);
        assert!(dir.join("media/previews").join(format!("{}.jpg", media[0].id)).is_file());
    }

    #[tokio::test]
    async fn a_jpeg_photo_produces_a_valid_preview() {
        if !ffmpeg_present() {
            return;
        }
        let dir = scratch("jpeg");
        let photo = dir.join("photo.jpg");
        make(&["-f", "lavfi", "-i", "color=c=orange:s=640x480", "-frames:v", "1", photo.to_str().expect("utf8")]);
        let store = store(&dir);
        let (_, media) = store.read_text(&format!("![shot]({})", photo.display())).await;
        assert_eq!(media.len(), 1);
        assert_eq!(media[0].kind, MediaKind::Photo);
        let preview = store.preview(&media[0].id, no_download).await.expect("jpeg preview");
        assert_eq!((preview.width, preview.height, preview.seconds), (640, 480, None));
        assert!(!preview.jpeg.is_empty());
        assert_eq!(&preview.jpeg[..2], [0xff, 0xd8]);
        assert_eq!(jpeg_size(&preview.jpeg), (640, 480));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_video_gets_its_frame_and_its_length_and_a_gif_its_first_frame() {
        if !ffmpeg_present() {
            return;
        }
        let dir = scratch("video");
        let clip = dir.join("clip.mp4");
        make(&["-f", "lavfi", "-i", "testsrc=s=320x240:d=2.5:r=10", "-pix_fmt", "yuv420p", clip.to_str().expect("utf8")]);
        let short = dir.join("short.mp4");
        make(&["-f", "lavfi", "-i", "testsrc=s=64x48:d=0.4:r=10", "-pix_fmt", "yuv420p", short.to_str().expect("utf8")]);
        let gif = dir.join("loop.gif");
        make(&["-f", "lavfi", "-i", "testsrc=s=80x60:d=1:r=5", gif.to_str().expect("utf8")]);
        let store = store(&dir);
        let text = format!("{}\n{}\n{}", clip.display(), short.display(), gif.display());
        let (_, media) = store.read_text(&text).await;
        assert_eq!(media.iter().map(|item| item.kind).collect::<Vec<_>>(), [MediaKind::Video, MediaKind::Video, MediaKind::Photo]);
        let clip = store.preview(&media[0].id, no_download).await.expect("clip");
        assert_eq!((clip.width, clip.height, clip.seconds), (320, 240, Some(3)));
        let short = store.preview(&media[1].id, no_download).await.expect("short");
        assert_eq!((short.width, short.height, short.seconds), (64, 48, Some(1)));
        let gif = store.preview(&media[2].id, no_download).await.expect("gif");
        assert_eq!((gif.width, gif.height, gif.seconds), (80, 60, None));
        assert_eq!(&gif.jpeg[..2], [0xff, 0xd8]);
    }

    #[tokio::test]
    async fn only_ids_the_host_holds_are_answered() {
        let dir = scratch("unknown");
        let store = store(&dir);
        let stranger = "ab".repeat(32);
        assert_eq!(store.preview(&stranger, no_download).await, Err("the host does not know this file".to_owned()));
        assert!(store.preview("../etc/passwd", no_download).await.is_err());
    }

    #[tokio::test]
    async fn a_phone_upload_and_a_board_attachment_are_served_by_id() {
        if !ffmpeg_present() {
            return;
        }
        let dir = scratch("sources");
        let store = store(&dir);
        let uploads = dir.join("uploads");
        std::fs::create_dir_all(&uploads).expect("uploads");
        let staged = dir.join("staged.png");
        make(&["-f", "lavfi", "-i", "color=c=blue:s=40x30", "-frames:v", "1", staged.to_str().expect("utf8")]);
        let id = hash_file(&staged).expect("hash");
        std::fs::copy(&staged, uploads.join(format!("{id}.png"))).expect("upload");
        let preview = store.preview(&id, no_download).await.expect("upload preview");
        assert_eq!((preview.width, preview.height), (40, 30));

        let other = dir.join("other.png");
        make(&["-f", "lavfi", "-i", "color=c=green:s=20x10", "-frames:v", "1", other.to_str().expect("utf8")]);
        let bytes = std::fs::read(&other).expect("bytes");
        let media = Media { id: hash_file(&other).expect("hash"), kind: MediaKind::Photo, file: None };
        store.attachment(&media, "att-1", "pic.png");
        let preview = store
            .preview(&media.id, |attachment| async move {
                assert_eq!(attachment, "att-1");
                Ok(bytes)
            })
            .await
            .expect("attachment preview");
        assert_eq!((preview.width, preview.height), (20, 10));
    }

    #[tokio::test]
    async fn files_that_are_not_media_stay_as_text() {
        let dir = scratch("refused");
        let store = store(&dir);
        let missing = dir.join("missing.png");
        let folder = dir.join("folder.png");
        std::fs::create_dir_all(&folder).expect("folder");
        let text = format!("![a]({}) ![b]({})", missing.display(), folder.display());
        let (shown, media) = store.read_text(&text).await;
        assert_eq!(shown, text);
        assert!(media.is_empty());
    }

    #[test]
    fn content_types_map_to_image_extensions_only() {
        assert_eq!(image_extension("image/PNG; charset=binary"), Some("png"));
        assert_eq!(image_extension("text/html"), None);
        assert_eq!(image_extension("image/svg+xml"), None);
    }

    #[tokio::test]
    async fn transcript_sources_and_downloads_survive_a_host_restart() {
        if !ffmpeg_present() {
            return;
        }
        let dir = scratch("durable");
        let media = store(&dir);
        let embedded = dir.join("embedded.png");
        make(&["-f", "lavfi", "-i", "color=c=yellow:s=32x24", "-frames:v", "1", embedded.to_str().expect("utf8")]);
        let bytes = std::fs::read(&embedded).expect("bytes");
        let embedded_id = hash_file(&embedded).expect("hash");

        let external = dir.join("external.png");
        make(&["-f", "lavfi", "-i", "color=c=cyan:s=24x16", "-frames:v", "1", external.to_str().expect("utf8")]);
        let external_id = hash_file(&external).expect("hash");

        media
            .register_sources(vec![
                MediaSource::Bytes { id: embedded_id.clone(), ext: "png".to_owned(), bytes },
                MediaSource::File { id: external_id.clone(), path: external.clone() },
            ])
            .await;

        let external_preview = media.preview(&external_id, no_download).await.expect("file source");
        assert_eq!((external_preview.width, external_preview.height), (24, 16));

        // Fresh MediaStore (simulating host restart with empty in-memory maps):
        // embedded_id was materialized under media/downloads/ and still resolves.
        let restarted = store(&dir);
        let embedded_preview = restarted.preview(&embedded_id, no_download).await.expect("restarted download");
        assert_eq!((embedded_preview.width, embedded_preview.height), (32, 24));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn relative_paths_resolve_against_base_dirs_in_order() {
        let dir = scratch("rel");
        let first = dir.join("first");
        let second = dir.join("second");
        std::fs::create_dir_all(first.join("sub")).expect("first");
        std::fs::create_dir_all(&second).expect("second");
        let in_first = first.join("sub/a.png");
        let in_both_first = first.join("dup.png");
        let in_both_second = second.join("dup.png");
        let only_second = second.join("b.png");
        std::fs::write(&in_first, b"first-sub").expect("in_first");
        std::fs::write(&in_both_first, b"from-first").expect("in_both_first");
        std::fs::write(&in_both_second, b"from-second").expect("in_both_second");
        std::fs::write(&only_second, b"only-second").expect("only_second");

        let store = store(&dir);
        let bases = vec![first.clone(), second.clone()];
        let (shown, media) = store
            .read_text_in("![a](./sub/a.png) ![d](dup.png) [b](b.png) ![m](missing.png)", &bases)
            .await;
        assert_eq!(shown, "  [b](b.png) ![m](missing.png)");
        assert_eq!(media.len(), 3);
        assert_eq!(media[0].id, hash_file(&in_first).expect("hash"));
        assert_eq!(media[1].id, hash_file(&in_both_first).expect("hash"));
        assert_eq!(media[2].id, hash_file(&only_second).expect("hash"));

        // Without base_dirs, relative paths stay untouched in text.
        let (untouched, none) = store.read_text("![a](./sub/a.png)").await;
        assert_eq!(untouched, "![a](./sub/a.png)");
        assert!(none.is_empty());

        // apply_in resolves relative paths on complete agent turns.
        let turns = store
            .apply_in(
                vec![Turn::Agent { text: "see ./sub/a.png".into(), complete: true, media: Vec::new() }],
                &bases,
            )
            .await;
        let Turn::Agent { media, .. } = &turns[0] else { panic!("agent turn") };
        assert_eq!(media.len(), 1);
        assert_eq!(media[0].id, hash_file(&in_first).expect("hash"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn tilde_paths_expand_against_home_when_present() {
        let Some(home) = std::env::var_os("HOME") else { return };
        let dir = PathBuf::from(home).join(format!(".at-tilde-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("home scratch");
        let shot = dir.join("shot.png");
        std::fs::write(&shot, b"tilde-bytes").expect("shot");
        let rel_to_home = format!("~/.at-tilde-test-{}/shot.png", std::process::id());
        let store = store(&dir);
        let (shown, media) = store.read_text(&format!("![shot]({rel_to_home})")).await;
        assert!(shown.is_empty(), "{shown:?}");
        assert_eq!(media.len(), 1);
        assert_eq!(media[0].id, hash_file(&shot).expect("hash"));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
