//! The audio stream between the phone and the conductor, port 7463: one TCP
//! connection, length-prefixed frames. A frame is one byte of kind, a
//! big-endian u32 payload length and the payload: JSON for the control frames
//! that carry fields, raw Opus packets for audio, nothing for the rest.
//!
//! The Dart side mirrors these shapes in `app/lib/voice/`. Kinds from the phone
//! are below 0x80 and kinds from the host at 0x80 or above, so a frame sent the
//! wrong way is a protocol error, not a misread.

use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

/// The audio protocol's version, sent in `hello`.
pub const PROTO: u32 = 1;

/// The phone's microphone audio: Opus, 16 kHz mono, 20 ms packets.
pub const MIC_RATE: u32 = 16_000;
/// The conductor's voice: Opus, 24 kHz mono, 20 ms packets.
pub const SPEAKER_RATE: u32 = 24_000;
/// Samples in one 20 ms packet of the conductor's voice.
pub const SPEAKER_PACKET: usize = (SPEAKER_RATE / 50) as usize;

/// No frame is near this; past it the stream is broken, not big.
const MAX_PAYLOAD: u32 = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Hello {
    pub proto: u32,
    /// The paired device's label, for the log only.
    pub device: String,
    /// How `audio` frames are encoded, both ways. Absent means Opus.
    #[serde(default)]
    pub codec: Codec,
    /// The phone armed a recording of this session (`serve --capture-dir`). A
    /// host that records answers `capturing` before `ready`; one that does not
    /// answers `ready` alone, and the phone then records nothing.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub capture: bool,
}

/// The audio frames' encoding for one connection. Opus is what the plan
/// specified; raw PCM is what a phone without an Opus encoder can send (the
/// app's minSdk 26 predates Android's Opus encoder, API 29).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Codec {
    /// One Opus packet per frame: 16 kHz from the phone, 24 kHz from the host.
    #[default]
    Opus,
    /// 20 ms of signed 16-bit little-endian mono samples per frame, at the
    /// same rates: 640 bytes from the phone, 960 from the host.
    Pcm16,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct About {
    /// The pane the conductor is talking about now, as the gateway names it.
    pub pane: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct SayMark {
    /// Counts the conductor's runs of speech in this connection, from 1.
    pub turn: u64,
}

/// The recording this session goes into, named so the phone's own files can
/// follow it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Capturing {
    pub session: String,
}

/// One of the phone's recorded files on its way to a recording's folder.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Upload {
    pub proto: u32,
    pub session: String,
    pub name: String,
    pub bytes: u64,
}

/// What the host holds of an uploaded file, for the phone to check before it
/// deletes its copy.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Stored {
    pub name: String,
    pub bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Failure {
    pub reason: String,
}

/// phone → host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FromPhone {
    Hello(Hello),
    /// The phone's VAD heard speech start; audio follows.
    SpeechStart,
    Audio(Vec<u8>),
    /// The segment is over: transcribe what came since `SpeechStart`.
    SpeechEnd,
    /// Miguel started talking over the answer: stop speaking now.
    BargeIn,
    /// Voice is off.
    Bye,
    /// First frame of a connection that carries a recorded file instead of a
    /// voice session; `UploadData` frames and one `UploadEnd` follow.
    Upload(Upload),
    UploadData(Vec<u8>),
    UploadEnd,
}

/// host → phone.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FromHost {
    /// Models loaded and the fleet connected: voice is on.
    Ready,
    /// A turn started; an answer is coming.
    Thinking,
    SayStart(SayMark),
    Audio(Vec<u8>),
    SayEnd(SayMark),
    Error(Failure),
    /// What is said now is about this agent: its row takes the light (decision AS).
    About(About),
    /// This session is being recorded; sent before `ready`, and only to a
    /// phone whose hello asked for it.
    Capturing(Capturing),
    /// An uploaded file is on disk.
    Stored(Stored),
}

#[derive(Debug)]
pub enum FrameError {
    Closed,
    Io(std::io::Error),
    Kind(u8),
    TooLong { len: u32 },
    Json { kind: u8, error: serde_json::Error },
}

impl std::fmt::Display for FrameError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Closed => write!(f, "the connection closed"),
            Self::Io(error) => write!(f, "reading the stream: {error}"),
            Self::Kind(kind) => write!(f, "frame kind {kind:#04x} is not one this side reads"),
            Self::TooLong { len } => write!(f, "a {len}-byte frame is over the {MAX_PAYLOAD}-byte limit"),
            Self::Json { kind, error } => write!(f, "frame {kind:#04x} carries bad JSON: {error}"),
        }
    }
}

impl std::error::Error for FrameError {}

impl From<std::io::Error> for FrameError {
    fn from(error: std::io::Error) -> Self {
        Self::Io(error)
    }
}

mod kind {
    pub const HELLO: u8 = 0x01;
    pub const SPEECH_START: u8 = 0x02;
    pub const AUDIO_IN: u8 = 0x03;
    pub const SPEECH_END: u8 = 0x04;
    pub const BARGE_IN: u8 = 0x05;
    pub const BYE: u8 = 0x06;
    pub const UPLOAD: u8 = 0x07;
    pub const UPLOAD_DATA: u8 = 0x08;
    pub const UPLOAD_END: u8 = 0x09;
    pub const READY: u8 = 0x81;
    pub const THINKING: u8 = 0x82;
    pub const SAY_START: u8 = 0x83;
    pub const AUDIO_OUT: u8 = 0x84;
    pub const SAY_END: u8 = 0x85;
    pub const ERROR: u8 = 0x86;
    pub const ABOUT: u8 = 0x87;
    pub const CAPTURING: u8 = 0x88;
    pub const STORED: u8 = 0x89;
}

impl FromPhone {
    /// The frame's kind, for a log line: never its payload, which can be speech.
    pub fn name(&self) -> &'static str {
        match self {
            Self::Hello(_) => "hello",
            Self::SpeechStart => "speech_start",
            Self::Audio(_) => "audio",
            Self::SpeechEnd => "speech_end",
            Self::BargeIn => "barge_in",
            Self::Bye => "bye",
            Self::Upload(_) => "upload",
            Self::UploadData(_) => "upload_data",
            Self::UploadEnd => "upload_end",
        }
    }

    #[cfg(test)]
    pub fn encode(&self) -> Vec<u8> {
        match self {
            Self::Hello(hello) => frame(kind::HELLO, &json(hello)),
            Self::SpeechStart => frame(kind::SPEECH_START, &[]),
            Self::Audio(packet) => frame(kind::AUDIO_IN, packet),
            Self::SpeechEnd => frame(kind::SPEECH_END, &[]),
            Self::BargeIn => frame(kind::BARGE_IN, &[]),
            Self::Bye => frame(kind::BYE, &[]),
            Self::Upload(upload) => frame(kind::UPLOAD, &json(upload)),
            Self::UploadData(bytes) => frame(kind::UPLOAD_DATA, bytes),
            Self::UploadEnd => frame(kind::UPLOAD_END, &[]),
        }
    }

    fn decode(kind: u8, payload: Vec<u8>) -> Result<Self, FrameError> {
        Ok(match kind {
            kind::HELLO => Self::Hello(parse(kind, &payload)?),
            kind::SPEECH_START => Self::SpeechStart,
            kind::AUDIO_IN => Self::Audio(payload),
            kind::SPEECH_END => Self::SpeechEnd,
            kind::BARGE_IN => Self::BargeIn,
            kind::BYE => Self::Bye,
            kind::UPLOAD => Self::Upload(parse(kind, &payload)?),
            kind::UPLOAD_DATA => Self::UploadData(payload),
            kind::UPLOAD_END => Self::UploadEnd,
            other => return Err(FrameError::Kind(other)),
        })
    }

    pub async fn read<R: AsyncRead + Unpin>(reader: &mut R) -> Result<Self, FrameError> {
        let (kind, payload) = read_raw(reader).await?;
        Self::decode(kind, payload)
    }
}

impl FromHost {
    pub fn encode(&self) -> Vec<u8> {
        match self {
            Self::Ready => frame(kind::READY, &[]),
            Self::Thinking => frame(kind::THINKING, &[]),
            Self::SayStart(mark) => frame(kind::SAY_START, &json(mark)),
            Self::Audio(packet) => frame(kind::AUDIO_OUT, packet),
            Self::SayEnd(mark) => frame(kind::SAY_END, &json(mark)),
            Self::Error(failure) => frame(kind::ERROR, &json(failure)),
            Self::About(about) => frame(kind::ABOUT, &json(about)),
            Self::Capturing(capturing) => frame(kind::CAPTURING, &json(capturing)),
            Self::Stored(stored) => frame(kind::STORED, &json(stored)),
        }
    }

    #[cfg(test)]
    fn decode(kind: u8, payload: Vec<u8>) -> Result<Self, FrameError> {
        Ok(match kind {
            kind::READY => Self::Ready,
            kind::THINKING => Self::Thinking,
            kind::SAY_START => Self::SayStart(parse(kind, &payload)?),
            kind::AUDIO_OUT => Self::Audio(payload),
            kind::SAY_END => Self::SayEnd(parse(kind, &payload)?),
            kind::ERROR => Self::Error(parse(kind, &payload)?),
            kind::ABOUT => Self::About(parse(kind, &payload)?),
            kind::CAPTURING => Self::Capturing(parse(kind, &payload)?),
            kind::STORED => Self::Stored(parse(kind, &payload)?),
            other => return Err(FrameError::Kind(other)),
        })
    }

    #[cfg(test)]
    pub async fn read<R: AsyncRead + Unpin>(reader: &mut R) -> Result<Self, FrameError> {
        let (kind, payload) = read_raw(reader).await?;
        Self::decode(kind, payload)
    }

    pub async fn write<W: AsyncWrite + Unpin>(&self, writer: &mut W) -> std::io::Result<()> {
        writer.write_all(&self.encode()).await
    }
}

fn frame(kind: u8, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(5 + payload.len());
    out.push(kind);
    // Every payload is a JSON object or one Opus packet, far below u32::MAX.
    out.extend_from_slice(&u32::try_from(payload.len()).unwrap_or(u32::MAX).to_be_bytes());
    out.extend_from_slice(payload);
    out
}

fn json<T: Serialize>(value: &T) -> Vec<u8> {
    serde_json::to_vec(value).unwrap_or_default()
}

fn parse<T: for<'de> Deserialize<'de>>(kind: u8, payload: &[u8]) -> Result<T, FrameError> {
    serde_json::from_slice(payload).map_err(|error| FrameError::Json { kind, error })
}

async fn read_raw<R: AsyncRead + Unpin>(reader: &mut R) -> Result<(u8, Vec<u8>), FrameError> {
    let mut head = [0u8; 5];
    match reader.read_exact(&mut head).await {
        Ok(_) => {}
        Err(error) if error.kind() == std::io::ErrorKind::UnexpectedEof => return Err(FrameError::Closed),
        Err(error) => return Err(error.into()),
    }
    let len = u32::from_be_bytes([head[1], head[2], head[3], head[4]]);
    if len > MAX_PAYLOAD {
        return Err(FrameError::TooLong { len });
    }
    let mut payload = vec![0u8; len as usize];
    reader.read_exact(&mut payload).await?;
    Ok((head[0], payload))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn every_frame_reads_back_as_itself() {
        let phone = [
            FromPhone::Hello(Hello { proto: PROTO, device: "pixel".into(), codec: Codec::Pcm16, capture: true }),
            FromPhone::Upload(Upload { proto: PROTO, session: "cap-1".into(), name: "mic.pcm".into(), bytes: 3 }),
            FromPhone::UploadData(vec![7, 8, 9]),
            FromPhone::UploadEnd,
            FromPhone::SpeechStart,
            FromPhone::Audio(vec![1, 2, 3]),
            FromPhone::SpeechEnd,
            FromPhone::BargeIn,
            FromPhone::Bye,
        ];
        let host = [
            FromHost::Ready,
            FromHost::Thinking,
            FromHost::SayStart(SayMark { turn: 4 }),
            FromHost::Audio(vec![9; 60]),
            FromHost::SayEnd(SayMark { turn: 4 }),
            FromHost::Error(Failure { reason: "no models".into() }),
            FromHost::About(About { pane: "w1:p2".into() }),
            FromHost::Capturing(Capturing { session: "cap-1".into() }),
            FromHost::Stored(Stored { name: "mic.pcm".into(), bytes: 3 }),
        ];
        let bytes: Vec<u8> = phone.iter().flat_map(FromPhone::encode).collect();
        let mut reader = bytes.as_slice();
        for want in &phone {
            assert_eq!(&FromPhone::read(&mut reader).await.ok().unwrap_or(FromPhone::Bye), want);
        }
        assert!(matches!(FromPhone::read(&mut reader).await, Err(FrameError::Closed)));
        let bytes: Vec<u8> = host.iter().flat_map(FromHost::encode).collect();
        let mut reader = bytes.as_slice();
        for want in &host {
            assert_eq!(&FromHost::read(&mut reader).await.ok().unwrap_or(FromHost::Ready), want);
        }
    }

    #[tokio::test]
    async fn a_hello_without_a_codec_means_opus() {
        let bare = [&[0x01, 0, 0, 0, 26][..], br#"{"proto":1,"device":"old"}"#].concat();
        assert!(matches!(FromPhone::read(&mut bare.as_slice()).await, Ok(FromPhone::Hello(Hello { codec: Codec::Opus, .. }))));
        let pcm = FromPhone::Hello(Hello { proto: 1, device: "p".into(), codec: Codec::Pcm16, capture: false }).encode();
        assert!(String::from_utf8_lossy(&pcm).contains(r#""codec":"pcm16""#));
        assert!(!String::from_utf8_lossy(&pcm).contains("capture"), "a hello that records nothing is the hello older hosts know");
        assert!(matches!(FromPhone::read(&mut bare.as_slice()).await, Ok(FromPhone::Hello(Hello { capture: false, .. }))));
    }

    #[tokio::test]
    async fn the_wire_bytes_are_the_documented_ones() {
        assert_eq!(FromPhone::SpeechEnd.encode(), [0x04, 0, 0, 0, 0]);
        assert_eq!(FromHost::SayStart(SayMark { turn: 2 }).encode(), [&[0x83, 0, 0, 0, 10][..], br#"{"turn":2}"#].concat());
    }

    #[tokio::test]
    async fn a_host_frame_from_the_phone_or_a_huge_one_is_refused() {
        let bytes = FromHost::Ready.encode();
        assert!(matches!(FromPhone::read(&mut bytes.as_slice()).await, Err(FrameError::Kind(0x81))));
        let huge = [0x03, 0xff, 0xff, 0xff, 0xff];
        assert!(matches!(FromPhone::read(&mut huge.as_slice()).await, Err(FrameError::TooLong { .. })));
        let bad = [&[0x01, 0, 0, 0, 2][..], b"{x"].concat();
        assert!(matches!(FromPhone::read(&mut bad.as_slice()).await, Err(FrameError::Json { kind: 0x01, .. })));
    }
}
