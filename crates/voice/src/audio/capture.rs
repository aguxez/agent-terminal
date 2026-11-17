//! A recording of one voice session, for finding where speech gets lost.
//!
//! Off unless `serve --capture-dir` names a folder and the phone's hello asks
//! for it: the deployed unit has no such flag, so a normal session writes
//! nothing. A recording holds what was said, so its folder is 0700, its files
//! 0600, and it lives outside the repository until Miguel deletes it.
//!
//! One folder per session, `<capture-dir>/cap-<unix seconds>/`:
//! - `host.jsonl`: one event per line, `t` in ms since the session began.
//! - `segments/NNNN.wav`: each segment exactly as the transcriber got it.
//! - `speaker.pcm`: everything sent to the phone's speaker, 24 kHz PCM16.
//! - `phone/`: what the phone recorded (`mic.pcm`, `raw.pcm`, `phone.jsonl`),
//!   uploaded after the session.

use std::fs::{self, File, OpenOptions};
use std::io::Write as _;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use anyhow::{bail, Context, Result};
use serde_json::{json, Map, Value};

use super::frame::{Codec, Upload, MIC_RATE, SPEAKER_RATE};

/// The files a phone may upload into a recording.
const PHONE_FILES: [&str; 3] = ["mic.pcm", "raw.pcm", "phone.jsonl"];

/// An hour of two 48 kHz streams is under this; past it the upload is not a recording.
const MAX_UPLOAD: u64 = 2 * 1024 * 1024 * 1024;

/// Where recordings go.
pub struct Captures {
    root: PathBuf,
}

impl Captures {
    /// Makes the folder private when it creates it. One that exists keeps its
    /// mode: it is the operator's, and each recording inside is 0700 anyway.
    pub fn open(root: &Path) -> Result<Self> {
        if !root.is_dir() {
            private_dir(root)?;
        }
        Ok(Self { root: root.to_path_buf() })
    }

    /// Starts a recording and writes its first event.
    pub fn begin(&self, device: &str, codec: Codec, stt: &str) -> Result<Capture> {
        let unix = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
        let mut session = format!("cap-{}", unix.as_secs());
        let mut again = 1;
        while self.root.join(&session).exists() {
            again += 1;
            session = format!("cap-{}-{again}", unix.as_secs());
        }
        let dir = self.root.join(&session);
        private_dir(&dir.join("segments"))?;
        private_dir(&dir.join("phone"))?;
        let events = private_file(&dir.join("host.jsonl"))?;
        let speaker = private_file(&dir.join("speaker.pcm"))?;
        let capture = Capture(Some(Arc::new(Inner {
            dir,
            session,
            started: Instant::now(),
            events: Mutex::new(events),
            speaker: Mutex::new(Speaker { file: speaker, samples: 0 }),
            segments: Mutex::new(0),
        })));
        capture.event(
            "begin",
            json!({
                "unix_ms": u64::try_from(unix.as_millis()).unwrap_or(u64::MAX),
                "device": device,
                "codec": codec,
                "stt": stt,
                "mic_rate": MIC_RATE,
                "speaker_rate": SPEAKER_RATE,
                "version": env!("CARGO_PKG_VERSION"),
            }),
        );
        Ok(capture)
    }

    /// Opens the file an upload names, inside a recording that exists.
    pub fn receive(&self, upload: &Upload) -> Result<Receiving> {
        let named = upload.session.strip_prefix("cap-").is_some_and(|rest| !rest.is_empty() && rest.chars().all(|c| c.is_ascii_digit() || c == '-'));
        if !named {
            bail!("{:?} is not a recording's name", upload.session);
        }
        if !PHONE_FILES.contains(&upload.name.as_str()) {
            bail!("{:?} is not a file a phone records", upload.name);
        }
        if upload.bytes > MAX_UPLOAD {
            bail!("{} bytes is more than a recording holds", upload.bytes);
        }
        let dir = self.root.join(&upload.session).join("phone");
        if !dir.is_dir() {
            bail!("no recording named {}", upload.session);
        }
        let part = dir.join(format!("{}.part", upload.name));
        let file = private_file_fresh(&part)?;
        Ok(Receiving { file, part, done: dir.join(&upload.name), want: upload.bytes, got: 0 })
    }
}

/// One uploaded file on its way to disk.
pub struct Receiving {
    file: File,
    part: PathBuf,
    done: PathBuf,
    want: u64,
    got: u64,
}

impl Receiving {
    pub fn write(&mut self, bytes: &[u8]) -> Result<()> {
        self.got += bytes.len() as u64;
        if self.got > self.want {
            bail!("more bytes than the {} announced", self.want);
        }
        self.file.write_all(bytes).context("writing an uploaded recording")
    }

    /// The file takes its name only when every announced byte is on disk.
    pub fn finish(mut self) -> Result<u64> {
        if self.got != self.want {
            bail!("{} of {} bytes arrived", self.got, self.want);
        }
        self.file.flush().context("flushing an uploaded recording")?;
        self.file.sync_all().context("syncing an uploaded recording")?;
        fs::rename(&self.part, &self.done).with_context(|| format!("naming {}", self.done.display()))?;
        Ok(self.got)
    }
}

/// An upload that ends any other way than `finish` leaves no half file behind.
impl Drop for Receiving {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.part);
    }
}

struct Speaker {
    file: File,
    samples: u64,
}

struct Inner {
    dir: PathBuf,
    session: String,
    started: Instant,
    events: Mutex<File>,
    speaker: Mutex<Speaker>,
    segments: Mutex<u64>,
}

/// The recording of this session, or nothing: every call is a no-op when the
/// session is not being recorded.
#[derive(Clone, Default)]
pub struct Capture(Option<Arc<Inner>>);

impl Capture {
    pub fn off() -> Self {
        Self(None)
    }

    pub fn session(&self) -> Option<&str> {
        self.0.as_deref().map(|inner| inner.session.as_str())
    }

    /// Appends one event. `fields` must be a JSON object; its keys join `t`
    /// and `k` on the line.
    pub fn event(&self, kind: &str, fields: Value) {
        let Some(inner) = &self.0 else { return };
        let mut line = Map::new();
        line.insert("t".to_owned(), json!(u64::try_from(inner.started.elapsed().as_millis()).unwrap_or(u64::MAX)));
        line.insert("k".to_owned(), json!(kind));
        if let Value::Object(fields) = fields {
            line.extend(fields);
        }
        let mut file = inner.events.lock().unwrap_or_else(PoisonError::into_inner);
        let _ = writeln!(file, "{}", Value::Object(line));
    }

    /// The number the next segment is filed under, from 1.
    pub fn next_segment(&self) -> Option<u64> {
        let inner = self.0.as_ref()?;
        let mut segments = inner.segments.lock().unwrap_or_else(PoisonError::into_inner);
        *segments += 1;
        Some(*segments)
    }

    /// Writes a segment as the transcriber got it.
    pub fn segment(&self, n: u64, samples: &[f32]) {
        let Some(inner) = &self.0 else { return };
        let path = inner.dir.join("segments").join(format!("{n:04}.wav"));
        if let Err(error) = write_wav(&path, samples, MIC_RATE) {
            eprintln!("[capture] {error:#}");
        }
    }

    /// Appends what is sent to the phone's speaker; returns the sample it starts at.
    pub fn spoke(&self, samples: &[f32]) -> Option<u64> {
        let inner = self.0.as_ref()?;
        let mut speaker = inner.speaker.lock().unwrap_or_else(PoisonError::into_inner);
        let at = speaker.samples;
        if let Err(error) = speaker.file.write_all(&pcm16(samples)) {
            eprintln!("[capture] writing the speaker's audio: {error}");
        }
        speaker.samples += samples.len() as u64;
        Some(at)
    }
}

/// Samples in [-1, 1] as signed 16-bit little-endian, the inverse of how the
/// mic's PCM frames are read.
fn pcm16(samples: &[f32]) -> Vec<u8> {
    samples.iter().flat_map(|sample| ((sample * 32768.0).round().clamp(-32768.0, 32767.0) as i16).to_le_bytes()).collect()
}

fn write_wav(path: &Path, samples: &[f32], rate: u32) -> Result<()> {
    let data = pcm16(samples);
    let len = u32::try_from(data.len()).context("a segment too long for a wav")?;
    let mut out = Vec::with_capacity(44 + data.len());
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + len).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&rate.to_le_bytes());
    out.extend_from_slice(&(rate * 2).to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(&data);
    private_file_fresh(path)?.write_all(&out).with_context(|| format!("writing {}", path.display()))
}

fn private_dir(dir: &Path) -> Result<()> {
    fs::DirBuilder::new().recursive(true).mode(0o700).create(dir).with_context(|| format!("creating {}", dir.display()))?;
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).with_context(|| format!("closing {} to others", dir.display()))
}

fn private_file(path: &Path) -> Result<File> {
    OpenOptions::new().create(true).append(true).mode(0o600).open(path).with_context(|| format!("opening {}", path.display()))
}

fn private_file_fresh(path: &Path) -> Result<File> {
    OpenOptions::new().create(true).write(true).truncate(true).mode(0o600).open(path).with_context(|| format!("opening {}", path.display()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("redil-voice-capture-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        dir
    }

    fn lines(path: &Path) -> Vec<Value> {
        fs::read_to_string(path).expect("events").lines().map(|line| serde_json::from_str(line).expect("json")).collect()
    }

    #[test]
    fn a_recording_keeps_events_segments_and_the_speaker_in_a_private_folder() {
        let root = scratch("keeps");
        let captures = Captures::open(&root).expect("open");
        let capture = captures.begin("pixel", Codec::Pcm16, "parakeet").expect("begin");
        let session = capture.session().expect("a name").to_owned();
        let dir = root.join(&session);

        capture.event("speech_start", json!({}));
        let n = capture.next_segment().expect("a number");
        capture.segment(n, &[0.5, -0.5, 0.25]);
        assert_eq!(capture.spoke(&[0.5, -1.0]), Some(0));
        assert_eq!(capture.spoke(&[0.0]), Some(2), "the next run starts where the last ended");

        let events = lines(&dir.join("host.jsonl"));
        assert_eq!(events[0]["k"], "begin");
        assert_eq!(events[0]["device"], "pixel");
        assert_eq!(events[0]["codec"], "pcm16");
        assert_eq!(events[1]["k"], "speech_start");
        let wav = fs::read(dir.join("segments/0001.wav")).expect("the segment");
        assert_eq!(&wav[..4], b"RIFF");
        assert_eq!(&wav[24..28], &16000u32.to_le_bytes());
        assert_eq!(&wav[44..], &[0x00, 0x40, 0x00, 0xc0, 0x00, 0x20], "the samples the phone sent, bit for bit");
        assert_eq!(fs::read(dir.join("speaker.pcm")).expect("speaker"), [0x00, 0x40, 0x00, 0x80, 0x00, 0x00]);
        for path in [dir.clone(), dir.join("segments"), dir.join("phone")] {
            assert_eq!(fs::metadata(&path).expect("stat").permissions().mode() & 0o777, 0o700, "{}", path.display());
        }
        for file in ["host.jsonl", "speaker.pcm", "segments/0001.wav"] {
            assert_eq!(fs::metadata(dir.join(file)).expect("stat").permissions().mode() & 0o777, 0o600, "{file}");
        }
        fs::remove_dir_all(&root).expect("cleanup");
    }

    #[test]
    fn a_session_that_is_not_recorded_writes_nothing() {
        let capture = Capture::off();
        capture.event("speech_start", json!({}));
        assert_eq!(capture.next_segment(), None);
        assert_eq!(capture.spoke(&[0.1]), None);
        assert_eq!(capture.session(), None);
    }

    #[test]
    fn an_upload_lands_only_whole_and_only_inside_a_recording() {
        let root = scratch("upload");
        let captures = Captures::open(&root).expect("open");
        let capture = captures.begin("pixel", Codec::Pcm16, "parakeet").expect("begin");
        let session = capture.session().expect("a name").to_owned();
        let upload = |session: &str, name: &str, bytes: u64| Upload { proto: 1, session: session.to_owned(), name: name.to_owned(), bytes };

        let mut whole = captures.receive(&upload(&session, "mic.pcm", 4)).expect("a known file");
        whole.write(&[1, 2]).expect("write");
        whole.write(&[3, 4]).expect("write");
        assert_eq!(whole.finish().expect("finish"), 4);
        assert_eq!(fs::read(root.join(&session).join("phone/mic.pcm")).expect("stored"), [1, 2, 3, 4]);

        let mut short = captures.receive(&upload(&session, "raw.pcm", 4)).expect("a known file");
        short.write(&[1]).expect("write");
        assert!(short.finish().is_err(), "a cut upload is not a recording");
        assert!(!root.join(&session).join("phone/raw.pcm").exists());
        assert!(!root.join(&session).join("phone/raw.pcm.part").exists());

        let mut long = captures.receive(&upload(&session, "raw.pcm", 1)).expect("a known file");
        assert!(long.write(&[1, 2]).is_err());

        assert!(captures.receive(&upload(&session, "../host.jsonl", 1)).is_err(), "only the phone's own files");
        assert!(captures.receive(&upload("../etc", "mic.pcm", 1)).is_err(), "only a recording's name");
        assert!(captures.receive(&upload("cap-0", "mic.pcm", 1)).is_err(), "only a recording that exists");
        fs::remove_dir_all(&root).expect("cleanup");
    }
}
