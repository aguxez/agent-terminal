//! The audio server: one phone at a time on 127.0.0.1:7463, each connection a
//! voice session with its own conductor, brain and gateway connection.
//!
//! Four tasks per connection: the mic reader (frames in, segments out, barge-in
//! at once), the transcriber (segments to text, in order), the joiner (text to
//! utterances, holding a sentence left open; see `ending`) and the speaker
//! (sentences to Opus, cut short by a barge-in). The conductor's loop runs on
//! the connection's own task and is the same one `chat` drives from a terminal.

use std::collections::VecDeque;
use std::future::Future;
use std::io::Write as _;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt, BufWriter};
use tokio::net::TcpStream;
use tokio::net::TcpListener;
use tokio::sync::{broadcast, mpsc, oneshot, Notify};
use tokio::time::timeout;

use serde_json::json;

use super::capture::{Capture, Captures};
use super::ending::{join, Heard, GRACE};
use super::frame::{About, Capturing, Codec, Failure, FrameError, FromHost, FromPhone, Hello, SayMark, Stored, Upload, PROTO};
use super::speech::{clauses, language, Lang, Intake, MicDecoder, Synthesizer, Transcriber, VoiceEncoder, MAX_SEGMENT_SECONDS, STT};
use super::turn::TurnDetector;
use crate::brain::Brain;
use crate::conductor::{Conductor, Input, Note, Voice};
use crate::fleet::FleetEvent;
use crate::gateway::Gateway;
use crate::log;
use crate::session::SessionDir;

/// What turns text into the conductor's samples; Piper in the server, a tone in tests.
pub trait Speak: Send + Sync + 'static {
    fn speak(&self, sentence: &str, lang: Lang) -> Result<Vec<f32>>;
}

impl Speak for Synthesizer {
    fn speak(&self, sentence: &str, lang: Lang) -> Result<Vec<f32>> {
        Synthesizer::speak(self, sentence, lang)
    }
}

/// The models, loaded once for every connection.
pub struct Speech<S> {
    pub ears: Arc<Transcriber>,
    pub mouth: Arc<S>,
    pub turn: Option<Arc<TurnDetector>>,
}

impl<S> Clone for Speech<S> {
    fn clone(&self) -> Self {
        Self { ears: Arc::clone(&self.ears), mouth: Arc::clone(&self.mouth), turn: self.turn.as_ref().map(Arc::clone) }
    }
}

pub struct ServeConfig {
    pub gateway: String,
    pub session_dir: PathBuf,
    /// Where what was heard and said may be written, when a flag asks for it.
    pub transcripts: Arc<Transcripts>,
    /// Where a session the phone armed is recorded, when a flag names a folder.
    pub captures: Option<Arc<Captures>>,
}

/// The words themselves, for the one file `--log-transcripts` names. Nothing
/// here touches stderr: a journal line must never carry what was said.
pub struct Transcripts {
    file: Option<Mutex<std::fs::File>>,
}

impl Transcripts {
    pub fn open(path: Option<&Path>) -> Result<Self> {
        let Some(path) = path else { return Ok(Self { file: None }) };
        let file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .open(path)
            .with_context(|| format!("opening {} for transcripts", path.display()))?;
        Ok(Self { file: Some(Mutex::new(file)) })
    }

    pub fn writes(&self) -> bool {
        self.file.is_some()
    }

    fn heard(&self, text: &str) {
        self.append("stt", text);
    }

    fn said(&self, text: &str) {
        self.append("say", text);
    }

    fn append(&self, kind: &str, text: &str) {
        let Some(file) = &self.file else { return };
        let mut file = file.lock().unwrap_or_else(PoisonError::into_inner);
        let _ = writeln!(file, "[{kind}] {text}");
        let _ = file.flush();
    }
}

/// The connection that owns the voice session now.
struct Live {
    end: oneshot::Sender<()>,
    task: tokio::task::JoinHandle<()>,
}

/// A connection that sent a valid `hello`: only that is a phone.
struct Greeted {
    reader: tokio::net::tcp::OwnedReadHalf,
    out: mpsc::Sender<FromHost>,
    writing: tokio::task::JoinHandle<()>,
    /// Why the writer stopped, when it stopped on its own.
    died: oneshot::Receiver<String>,
    hello: Hello,
}

/// A phone has this long to say hello before the connection is dropped.
const HELLO_WITHIN: Duration = Duration::from_secs(5);

/// The phone plays 20 ms packets at their own pace; this long without one going
/// through means it stopped reading, and the session ends rather than wait.
const WRITE_TIMEOUT: Duration = Duration::from_secs(10);

/// Frames waiting for the phone: about two and a half seconds of speech.
const OUT_QUEUE: usize = 128;

/// A newer phone waits this long for the old session to clear up, then it is cut.
const TAKEOVER: Duration = Duration::from_secs(3);

/// Segments waiting for the ears. The mic reader never waits on STT, so a
/// transcriber that falls behind loses the oldest segment, not the newest frame.
const BACKLOG: usize = 4;

/// A phone that leaves without closing its socket is only noticed by a probe.
const KEEPALIVE: Duration = Duration::from_secs(30);

/// Accepts phones until the process ends. A new phone ends the session before
/// it, and waits for it to clear the session folder, so one voice session owns
/// the folder at a time. Only a connection that said hello counts: a stray
/// HTTP probe of the port never cuts Miguel off.
pub async fn serve<S, B, F, Fut>(listener: TcpListener, speech: Speech<S>, config: ServeConfig, brain: F) -> Result<()>
where
    S: Speak,
    B: Brain + Send + 'static,
    F: Fn(SessionDir) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Result<B>> + Send + 'static,
{
    let (greeted, mut phones) = mpsc::channel::<Greeted>(4);
    let uploads = config.captures.clone();
    let accepting = tokio::spawn(async move {
        loop {
            let (stream, peer) = match listener.accept().await {
                Ok(accepted) => accepted,
                Err(error) => return anyhow::Error::from(error).context("accepting a phone"),
            };
            tokio::spawn(greet(stream, peer, greeted.clone(), uploads.clone()));
        }
    });
    let brain = Arc::new(brain);
    let mut current: Option<Live> = None;
    while let Some(phone) = phones.recv().await {
        if let Some(live) = current.take() {
            eprintln!("[audio] a newer phone takes over");
            let _ = live.end.send(());
            retire(live.task).await;
        }
        let speech = speech.clone();
        let brain = Arc::clone(&brain);
        let gateway = config.gateway.clone();
        let transcripts = Arc::clone(&config.transcripts);
        let captures = config.captures.clone();
        let session = SessionDir::new(config.session_dir.clone());
        // The new session must not inherit the old one's marks, whether or not
        // that one had the time to clear them.
        if let Err(error) = session.clear() {
            eprintln!("[audio] clearing the session: {error:#}");
        }
        let (end, ended) = oneshot::channel();
        let task = tokio::spawn(async move {
            let cleared = session.clone();
            if let Err(error) = connection(phone, speech, gateway, session, ended, brain.as_ref(), Records { transcripts, captures }).await {
                eprintln!("[audio] connection ended: {error:#}");
            }
            if let Err(error) = cleared.clear() {
                eprintln!("[audio] clearing the session: {error:#}");
            }
            eprintln!("[audio] voice off");
        });
        current = Some(Live { end, task });
    }
    match accepting.await {
        Ok(error) => Err(error),
        Err(error) => Err(error).context("the accept loop stopped"),
    }
}

async fn greet(stream: TcpStream, peer: std::net::SocketAddr, phones: mpsc::Sender<Greeted>, captures: Option<Arc<Captures>>) {
    if let Err(error) = stream.set_nodelay(true) {
        eprintln!("[audio] {peer}: {error}");
        return;
    }
    keepalive(&stream, peer);
    let (mut reader, writer) = stream.into_split();
    let (out, out_rx) = mpsc::channel::<FromHost>(OUT_QUEUE);
    let (died, died_rx) = oneshot::channel();
    let writing = tokio::spawn(write_frames(BufWriter::new(writer), out_rx, died));
    let reason = match timeout(HELLO_WITHIN, FromPhone::read(&mut reader)).await {
        Ok(Ok(FromPhone::Hello(hello))) if hello.proto == PROTO => {
            eprintln!("[audio] voice on from {:?} at {peer}", hello.device);
            let _ = phones.send(Greeted { reader, out, writing, died: died_rx, hello }).await;
            return;
        }
        Ok(Ok(FromPhone::Hello(hello))) => format!("audio protocol {PROTO} here, {} from the phone", hello.proto),
        // A recorded file is not a phone: it never takes the voice session over.
        Ok(Ok(FromPhone::Upload(upload))) if upload.proto == PROTO => {
            let name = format!("{}/{}", upload.session, upload.name);
            match store(&mut reader, captures.as_deref(), &upload).await {
                Ok(bytes) => {
                    eprintln!("[capture] {name}: {bytes} bytes stored");
                    let _ = out.send(FromHost::Stored(Stored { name: upload.name, bytes })).await;
                    drop(out);
                    let _ = timeout(Duration::from_secs(2), writing).await;
                    return;
                }
                Err(error) => format!("{name} was not stored: {error:#}"),
            }
        }
        Ok(Ok(other)) => format!("the first frame must be hello, not {}", other.name()),
        Ok(Err(error)) => error.to_string(),
        Err(_) => format!("no hello within {} s", HELLO_WITHIN.as_secs()),
    };
    eprintln!("[audio] {peer} refused: {reason}");
    let _ = refuse(out, writing, reason).await;
}

/// Ten minutes of silence still proves the peer gone: a phone that walked out
/// of range never sends a `bye`.
fn keepalive(stream: &TcpStream, peer: std::net::SocketAddr) {
    let probe = socket2::TcpKeepalive::new().with_time(KEEPALIVE).with_interval(KEEPALIVE);
    if let Err(error) = socket2::SockRef::from(stream).set_tcp_keepalive(&probe) {
        eprintln!("[audio] {peer}: no keepalive: {error}");
    }
}

/// A file may pause this long between frames before the upload is given up.
const UPLOAD_PATIENCE: Duration = Duration::from_secs(30);

/// One recorded file from the phone into its recording's folder.
async fn store<R: AsyncRead + Unpin>(reader: &mut R, captures: Option<&Captures>, upload: &Upload) -> Result<u64> {
    let captures = captures.context("this host records nothing (no --capture-dir)")?;
    let mut file = captures.receive(upload)?;
    loop {
        match timeout(UPLOAD_PATIENCE, FromPhone::read(reader)).await {
            Ok(Ok(FromPhone::UploadData(bytes))) => file.write(&bytes)?,
            Ok(Ok(FromPhone::UploadEnd)) => return file.finish(),
            Ok(Ok(other)) => anyhow::bail!("an upload carries data frames, not {}", other.name()),
            Ok(Err(error)) => anyhow::bail!("{error}"),
            Err(_) => anyhow::bail!("the upload stalled for {} s", UPLOAD_PATIENCE.as_secs()),
        }
    }
}

/// What a session may keep of the words in it: both are off unless a flag asked.
struct Records {
    transcripts: Arc<Transcripts>,
    captures: Option<Arc<Captures>>,
}

async fn connection<S, B, F, Fut>(phone: Greeted, speech: Speech<S>, gateway: String, session: SessionDir, ended: oneshot::Receiver<()>, brain: &F, records: Records) -> Result<()>
where
    S: Speak,
    B: Brain + Send,
    F: Fn(SessionDir) -> Fut,
    Fut: Future<Output = Result<B>>,
{
    let Greeted { reader, out, writing, died, hello } = phone;
    let Records { transcripts, captures } = records;
    let host = match Gateway::connect(&gateway).await {
        Ok(host) => host,
        Err(error) => return refuse(out, writing, format!("the fleet is not reachable: {error:#}")).await,
    };
    let brain = match brain(session.clone()).await {
        Ok(brain) => brain,
        Err(error) => return refuse(out, writing, format!("the brain did not start: {error:#}")).await,
    };

    let (inputs, input_rx) = mpsc::channel(32);
    let (say, say_rx) = mpsc::unbounded_channel();
    let barges = Arc::new(AtomicU64::new(0));
    let segments = Arc::new(Backlog::new(BACKLOG));
    let (heard, heard_rx) = mpsc::channel(8);
    let (stop_events, events_stopped) = oneshot::channel();

    let capture = record(captures.as_deref(), &hello);
    if let Some(session) = capture.session() {
        eprintln!("[capture] recording this session as {session}");
        let _ = out.send(FromHost::Capturing(Capturing { session: session.to_owned() })).await;
    }

    tokio::spawn(forward(host.events(), inputs.clone(), events_stopped));
    tokio::spawn(transcribe(Arc::clone(&speech.ears), speech.turn.clone(), Arc::clone(&segments), heard, Arc::clone(&transcripts), capture.clone()));
    tokio::spawn(join(heard_rx, inputs, GRACE));
    let speaking = tokio::spawn(speak(Arc::clone(&speech.mouth), hello.codec, say_rx, out.clone(), Arc::clone(&barges), capture.clone()));
    let listening = tokio::spawn(listen(reader, hello.codec, segments, say.clone(), barges, Leaving { ended, died }, capture.clone()));
    let _ = out.send(FromHost::Ready).await;

    // The conductor ends when every input sender is gone: the mic reader's goes
    // with the transcriber when the phone leaves, the fleet's with `stop_events`.
    let conductor = Conductor::new(brain, host, PhoneVoice { say, transcripts, capture: capture.clone() }, session).run(input_rx);
    let stopper = async {
        let _ = listening.await;
        let _ = stop_events.send(());
    };
    let (result, ()) = tokio::join!(conductor, stopper);
    let _ = speaking.await;
    let result = failed(result, &out).await;
    capture.event("end", json!({ "error": result.as_ref().err().map(|error| format!("{error:#}")) }));
    drop(out);
    let _ = writing.await;
    eprintln!("[audio] {:?} left", hello.device);
    result
}

/// The recording for this session: only when the host was started with a
/// folder for it and this phone's hello asked.
fn record(captures: Option<&Captures>, hello: &Hello) -> Capture {
    let Some(captures) = captures.filter(|_| hello.capture) else { return Capture::off() };
    match captures.begin(&hello.device, hello.codec, STT) {
        Ok(capture) => capture,
        Err(error) => {
            eprintln!("[capture] not recording: {error:#}");
            Capture::off()
        }
    }
}

/// A session that failed says why before the phone is let go: on the other side
/// a silent close looks like the microphone's fault.
async fn failed(result: Result<()>, out: &mpsc::Sender<FromHost>) -> Result<()> {
    if let Err(error) = &result {
        let _ = out.send(FromHost::Error(Failure { reason: format!("{error:#}") })).await;
    }
    result
}

async fn refuse(out: mpsc::Sender<FromHost>, writing: tokio::task::JoinHandle<()>, reason: String) -> Result<()> {
    let _ = out.send(FromHost::Error(Failure { reason: reason.clone() })).await;
    // The writer ends, after the error frame, once its last sender is gone.
    drop(out);
    let _ = timeout(Duration::from_secs(2), writing).await;
    anyhow::bail!(reason)
}

/// Ends the session the last phone left. It has a few seconds to clear up on
/// its own; one stuck writing to a peer that vanished never would.
async fn retire(mut task: tokio::task::JoinHandle<()>) {
    if timeout(TAKEOVER, &mut task).await.is_err() {
        eprintln!("[audio] the last session did not let go within {} s: cutting it", TAKEOVER.as_secs());
        task.abort();
    }
}

/// Frames to the phone. A phone that stops reading ends the session: the queue
/// is bounded, so waiting on it forever would stall the speaker and the conductor.
async fn write_frames<W: AsyncWrite + Unpin>(mut writer: W, mut frames: mpsc::Receiver<FromHost>, died: oneshot::Sender<String>) {
    let reason = loop {
        let Some(frame) = frames.recv().await else { break None };
        let written = timeout(WRITE_TIMEOUT, async {
            frame.write(&mut writer).await?;
            // Audio comes in bursts of packets; flush once the burst is written.
            if frames.is_empty() {
                writer.flush().await?;
            }
            Ok::<(), std::io::Error>(())
        })
        .await;
        match written {
            Ok(Ok(())) => {}
            Ok(Err(error)) => break Some(format!("writing to the phone: {error}")),
            Err(_) => break Some(format!("the phone did not read for {} s", WRITE_TIMEOUT.as_secs())),
        }
    };
    let _ = timeout(WRITE_TIMEOUT, writer.flush()).await;
    if let Some(reason) = reason {
        eprintln!("[audio] {reason}");
        let _ = died.send(reason);
    }
}

/// One VAD segment, closed by `speech_end`, and when that frame arrived.
struct Segment {
    samples: Vec<f32>,
    ended: Instant,
    /// Its number in the session's recording, when there is one.
    filed: Option<u64>,
}

/// The mic reader's output: speech starting, then the segment it became.
enum Mic {
    Start,
    Segment(Segment),
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Segments on their way to the ears, bounded: the mic reader never blocks on
/// STT, so a barge-in frame behind a full queue is still read at once.
struct Backlog {
    segments: Mutex<VecDeque<Mic>>,
    wake: Notify,
    cap: usize,
    dropped: AtomicU64,
    closed: AtomicBool,
}

impl Backlog {
    fn new(cap: usize) -> Self {
        Self { segments: Mutex::new(VecDeque::new()), wake: Notify::new(), cap, dropped: AtomicU64::new(0), closed: AtomicBool::new(false) }
    }

    fn push(&self, mic: Mic) {
        let overflowed = {
            let mut segments = lock(&self.segments);
            let overflowed = segments.len() >= self.cap;
            if overflowed {
                segments.pop_front();
            }
            segments.push_back(mic);
            overflowed
        };
        if overflowed {
            let dropped = self.dropped.fetch_add(1, Ordering::Relaxed) + 1;
            eprintln!("[stt] the ears are behind: {dropped} segments dropped");
        }
        self.wake.notify_one();
    }

    async fn pop(&self) -> Option<Mic> {
        loop {
            // Registered before the queue is read: a push between the two would
            // otherwise be a wake-up nobody was waiting for.
            let mut wake = std::pin::pin!(self.wake.notified());
            wake.as_mut().enable();
            if let Some(mic) = lock(&self.segments).pop_front() {
                return Some(mic);
            }
            if self.closed.load(Ordering::SeqCst) {
                return None;
            }
            wake.await;
        }
    }

    fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        self.wake.notify_one();
        let dropped = self.dropped();
        if dropped > 0 {
            eprintln!("[stt] {dropped} segments were never transcribed");
        }
    }

    fn dropped(&self) -> u64 {
        self.dropped.load(Ordering::Relaxed)
    }
}

/// Closes the backlog however the mic reader ends, so the ears and the joiner
/// go with it and the conductor's channel closes.
struct Closing(Arc<Backlog>);

impl Drop for Closing {
    fn drop(&mut self) {
        self.0.close();
    }
}

/// The two ways a session ends from outside the phone's own frames.
struct Leaving {
    /// A newer phone took over.
    ended: oneshot::Receiver<()>,
    /// The writer to the phone stopped, with why.
    died: oneshot::Receiver<String>,
}

/// Frames from the phone until it says bye, the stream breaks, a newer phone
/// takes over, or the phone stops reading what the conductor says.
async fn listen<R: AsyncRead + Unpin>(
    mut reader: R,
    codec: Codec,
    segments: Arc<Backlog>,
    say: mpsc::UnboundedSender<Say>,
    barges: Arc<AtomicU64>,
    leaving: Leaving,
    capture: Capture,
) {
    let Leaving { mut ended, mut died } = leaving;
    let _closing = Closing(Arc::clone(&segments));
    let mut mic = match MicDecoder::new(codec) {
        Ok(mic) => mic,
        Err(error) => {
            eprintln!("[audio] {error:#}");
            return;
        }
    };
    let mut open = false;
    let mut over = 0u64;
    // Counted for the recording only: frames in the segment, frames that did
    // not decode, and frames that came with no segment open.
    let (mut frames, mut corrupt, mut stray) = (0u64, 0u64, 0u64);
    loop {
        let frame = tokio::select! {
            _ = &mut ended => {
                eprintln!("[audio] a newer connection took over");
                return;
            }
            why = &mut died => {
                eprintln!("[audio] {}", why.unwrap_or_else(|_| "the link to the phone closed".to_owned()));
                return;
            }
            frame = FromPhone::read(&mut reader) => frame,
        };
        match frame {
            Ok(FromPhone::SpeechStart) => {
                eprintln!("[mic] speech start");
                capture.event("speech_start", json!({ "reopened": open }));
                mic.take();
                open = true;
                (frames, corrupt) = (0, 0);
                segments.push(Mic::Start);
            }
            Ok(FromPhone::Audio(packet)) => {
                if !open {
                    stray += 1;
                    continue;
                }
                frames += 1;
                match mic.push(&packet) {
                    Intake::Kept => {}
                    Intake::Over => over += 1,
                    Intake::Corrupt => corrupt += 1,
                }
            }
            Ok(FromPhone::SpeechEnd) => {
                let samples = mic.take();
                if over > 0 {
                    eprintln!("[mic] {over} frames dropped past {MAX_SEGMENT_SECONDS} s");
                    over = 0;
                }
                let filed = if open && !samples.is_empty() { capture.next_segment() } else { None };
                capture.event("speech_end", json!({ "segment": filed, "samples": samples.len(), "frames": frames, "corrupt": corrupt, "stray": stray, "open": open }));
                stray = 0;
                if open && !samples.is_empty() {
                    segments.push(Mic::Segment(Segment { samples, ended: Instant::now(), filed }));
                }
                open = false;
            }
            Ok(FromPhone::BargeIn) => {
                eprintln!("[mic] barge-in");
                capture.event("barge_in", json!({}));
                barges.fetch_add(1, Ordering::SeqCst);
                let _ = say.send(Say::Cut);
            }
            Ok(FromPhone::Bye) => {
                capture.event("bye", json!({ "open": open }));
                return;
            }
            Err(FrameError::Closed) => {
                capture.event("closed", json!({ "open": open }));
                return;
            }
            Ok(FromPhone::Hello(_)) => eprintln!("[audio] a second hello is ignored"),
            Ok(FromPhone::Upload(_) | FromPhone::UploadData(_) | FromPhone::UploadEnd) => eprintln!("[audio] an upload inside a voice session is ignored"),
            Err(error) => {
                eprintln!("[audio] {error}");
                capture.event("broken", json!({ "error": error.to_string() }));
                return;
            }
        }
    }
}

/// A segment at least this long that comes back with no words was speech the
/// ears missed, not a cough or a click.
const UNCLEAR_SECONDS: f32 = 0.5;

/// Segments to text, one at a time so it reaches the joiner in the order
/// Miguel spoke it. When `turn` is loaded, acoustic end-of-turn runs in
/// parallel with Parakeet so it adds no latency to the critical path.
async fn transcribe(
    ears: Arc<Transcriber>,
    turn: Option<Arc<TurnDetector>>,
    backlog: Arc<Backlog>,
    heard: mpsc::Sender<Heard>,
    transcripts: Arc<Transcripts>,
    capture: Capture,
) {
    while let Some(mic) = backlog.pop().await {
        let segment = match mic {
            Mic::Start => {
                if heard.send(Heard::Start).await.is_err() {
                    return;
                }
                continue;
            }
            Mic::Segment(segment) => segment,
        };
        let ears = Arc::clone(&ears);
        let turn = turn.as_ref().map(Arc::clone);
        let seconds = segment.samples.len() as f32 / super::frame::MIC_RATE as f32;
        let filed = segment.filed;
        let recording = capture.clone();
        let decoded = tokio::task::spawn_blocking(move || {
            if let Some(n) = filed {
                recording.segment(n, &segment.samples);
            }
            let samples = &segment.samples;
            std::thread::scope(|scope| {
                let turn_handle = turn.as_deref().map(|detector| scope.spawn(move || detector.is_complete(samples)));
                let text = ears.transcribe(samples);
                let turn_res = turn_handle.and_then(|handle| match handle.join() {
                    Ok(Ok(verdict)) => Some(verdict),
                    Ok(Err(error)) => {
                        eprintln!("[turn] {error:#}");
                        None
                    }
                    Err(_) => {
                        eprintln!("[turn] detector thread panicked");
                        None
                    }
                });
                (text, turn_res)
            })
        });
        let (text, turn_res) = match decoded.await {
            Ok(pair) => pair,
            Err(error) => {
                eprintln!("[stt] {error}");
                continue;
            }
        };
        let (complete, turn_p) = match turn_res {
            Some((complete, p)) => (Some(complete), Some(p)),
            None => (None, None),
        };
        let turn_note = turn_p.map_or_else(String::new, |p| format!(" turn={p:.2}"));
        log::line(format!("[stt] {seconds:.1} s in {} ms ({} chars){turn_note}", segment.ended.elapsed().as_millis(), text.chars().count()));
        transcripts.heard(&text);
        capture.event(
            "stt",
            json!({ "segment": filed, "seconds": seconds, "ms": u64::try_from(segment.ended.elapsed().as_millis()).unwrap_or(u64::MAX), "text": text, "turn_p": turn_p }),
        );
        let heard_now = if text.is_empty() && seconds >= UNCLEAR_SECONDS {
            Heard::Unclear
        } else {
            Heard::Text { text, complete }
        };
        if heard.send(heard_now).await.is_err() {
            return;
        }
    }
}

/// What the conductor and the mic reader ask of the speaker.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Say {
    Thinking,
    Sentence(String),
    /// The conductor's turn, or its template, is over.
    Idle,
    /// Miguel talked over the answer: drop what is left of it.
    Cut,
    /// What follows is about this pane.
    About(String),
}

struct PhoneVoice {
    say: mpsc::UnboundedSender<Say>,
    transcripts: Arc<Transcripts>,
    capture: Capture,
}

impl Voice for PhoneVoice {
    fn say(&mut self, sentence: &str) {
        log::line(format!("» {} chars", sentence.chars().count()));
        self.transcripts.said(sentence);
        let _ = self.say.send(Say::Sentence(sentence.to_owned()));
    }

    fn thinking(&mut self) {
        let _ = self.say.send(Say::Thinking);
    }

    fn idle(&mut self) {
        let _ = self.say.send(Say::Idle);
    }

    fn about(&mut self, pane: &at_proto::PaneId) {
        let _ = self.say.send(Say::About(pane.0.clone()));
    }

    fn note(&mut self, note: Note<'_>) {
        match note {
            Note::Turn { n, spoken, heard } => self.capture.event("turn", json!({ "turn": n, "spoken": spoken, "heard": heard })),
            Note::Unclear => self.capture.event("unclear", json!({})),
            Note::Tool { turn, name, input } => self.capture.event("tool", json!({ "turn": turn, "name": name, "input": input })),
            Note::ToolResult { turn, name, is_error, output } => self.capture.event("tool_result", json!({ "turn": turn, "name": name, "is_error": is_error, "output": output })),
            Note::Cut { turn } => self.capture.event("turn_cut", json!({ "turn": turn })),
            Note::Late { turn } => self.capture.event("turn_late", json!({ "turn": turn })),
            Note::End { turn, ok } => self.capture.event("turn_end", json!({ "turn": turn, "ok": ok })),
        }
    }
}

/// Sentences to audio frames. A run of speech is bracketed by `say_start` and
/// `say_end`. After a barge-in the rest of that turn is dropped unspoken: the
/// brain still finishes it (a cough must not lose the answer's tool calls), but
/// Miguel is talking.
pub async fn speak<S: Speak>(mouth: Arc<S>, codec: Codec, mut said: mpsc::UnboundedReceiver<Say>, out: mpsc::Sender<FromHost>, barges: Arc<AtomicU64>, capture: Capture) {
    let mut encoder = match VoiceEncoder::new(codec) {
        Ok(encoder) => encoder,
        Err(error) => {
            eprintln!("[tts] {error:#}");
            return;
        }
    };
    let mut run = 0u64;
    let mut speaking = false;
    let mut muted = false;
    // A turn said `thinking` and has not started a run yet: the phone shows
    // `working…` until a run starts or the turn ends with nothing said.
    let mut unanswered = false;
    let mut lang = Lang::Es;
    while let Some(next) = said.recv().await {
        match next {
            Say::Thinking => {
                muted = false;
                unanswered = true;
                let _ = out.send(FromHost::Thinking).await;
            }
            Say::Sentence(sentence) => {
                capture.event("say", json!({ "text": sentence, "muted": muted }));
                if muted {
                    continue;
                }
                let epoch = barges.load(Ordering::SeqCst);
                lang = language(&sentence, lang);
                for clause in clauses(&sentence) {
                    let mouth = Arc::clone(&mouth);
                    let started = Instant::now();
                    let samples = match tokio::task::spawn_blocking(move || mouth.speak(&clause, lang)).await {
                        Ok(Ok(samples)) => samples,
                        Ok(Err(error)) => {
                            eprintln!("[tts] {error:#}");
                            break;
                        }
                        Err(error) => {
                            eprintln!("[tts] {error}");
                            break;
                        }
                    };
                    if barges.load(Ordering::SeqCst) != epoch {
                        capture.event("tts_dropped", json!({ "samples": samples.len() }));
                        break;
                    }
                    let packets = match encoder.packets(&samples) {
                        Ok(packets) => packets,
                        Err(error) => {
                            eprintln!("[tts] {error:#}");
                            break;
                        }
                    };
                    eprintln!("[tts] {:.1} s of audio in {} ms", samples.len() as f32 / super::frame::SPEAKER_RATE as f32, started.elapsed().as_millis());
                    if !speaking {
                        run += 1;
                        speaking = true;
                        unanswered = false;
                        if out.send(FromHost::SayStart(SayMark { turn: run })).await.is_err() {
                            return;
                        }
                        eprintln!("[say] first audio of run {run}");
                        capture.event("say_start", json!({ "run": run }));
                    }
                    let at = capture.spoke(&samples);
                    capture.event("tts", json!({ "run": run, "samples": samples.len(), "at": at, "ms": u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX) }));
                    for packet in packets {
                        if out.send(FromHost::Audio(packet)).await.is_err() {
                            return;
                        }
                    }
                }
            }
            Say::Idle => {
                muted = false;
                // A turn that said nothing (a failed brain, a cut before any
                // audio) still ends with `say_end` for the last run, so the
                // phone leaves `working…`; phones that predate it ignore a
                // `say_end` for a run that is not open.
                if speaking || unanswered {
                    capture.event("say_end", json!({ "run": run, "why": "idle", "spoke": speaking }));
                    speaking = false;
                    unanswered = false;
                    let _ = out.send(FromHost::SayEnd(SayMark { turn: run })).await;
                }
            }
            Say::About(pane) => {
                let _ = out.send(FromHost::About(About { pane })).await;
            }
            Say::Cut => {
                muted = true;
                if speaking {
                    capture.event("say_end", json!({ "run": run, "why": "cut" }));
                    speaking = false;
                    let _ = out.send(FromHost::SayEnd(SayMark { turn: run })).await;
                }
            }
        }
    }
}

/// The fleet's events become conductor inputs while the phone is connected.
pub async fn forward(mut events: broadcast::Receiver<FleetEvent>, inputs: mpsc::Sender<Input>, mut stopped: oneshot::Receiver<()>) {
    loop {
        tokio::select! {
            _ = &mut stopped => break,
            event = events.recv() => match event {
                Ok(event) => if inputs.send(Input::Fleet(event)).await.is_err() { break },
                Err(broadcast::error::RecvError::Lagged(_)) => continue,
                Err(broadcast::error::RecvError::Closed) => break,
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncWriteExt;

    struct Tone;

    impl Speak for Tone {
        fn speak(&self, sentence: &str, _: Lang) -> Result<Vec<f32>> {
            // 20 ms of samples per character keeps packet counts easy to read.
            Ok(vec![0.1; sentence.chars().count() * super::super::frame::SPEAKER_PACKET])
        }
    }

    fn kinds(frames: &[FromHost]) -> Vec<String> {
        frames
            .iter()
            .map(|frame| match frame {
                FromHost::Audio(_) => "audio".to_owned(),
                other => format!("{other:?}"),
            })
            .collect()
    }

    async fn run(said: Vec<Say>) -> Vec<FromHost> {
        let (tx, rx) = mpsc::unbounded_channel();
        let (out, mut frames) = mpsc::channel(64);
        let barges = Arc::new(AtomicU64::new(0));
        let task = tokio::spawn(speak(Arc::new(Tone), Codec::Opus, rx, out, barges, Capture::off()));
        for say in said {
            let _ = tx.send(say);
            tokio::task::yield_now().await;
        }
        drop(tx);
        let _ = task.await;
        let mut got = Vec::new();
        while let Ok(frame) = frames.try_recv() {
            got.push(frame);
        }
        got
    }

    #[tokio::test]
    async fn only_a_hello_makes_a_phone() {
        let Ok(listener) = TcpListener::bind("127.0.0.1:0").await else { panic!("bind") };
        let Ok(addr) = listener.local_addr() else { panic!("addr") };
        let (phones, mut greeted) = mpsc::channel(4);

        let Ok(mut probe) = TcpStream::connect(addr).await else { panic!("connect") };
        let Ok((stream, peer)) = listener.accept().await else { panic!("accept") };
        tokio::spawn(greet(stream, peer, phones.clone(), None));
        let _ = probe.write_all(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n").await;
        match FromHost::read(&mut probe).await {
            Ok(FromHost::Error(failure)) => assert!(failure.reason.contains("limit"), "{}", failure.reason),
            other => panic!("expected an error frame, got {other:?}"),
        }
        assert!(greeted.try_recv().is_err(), "an HTTP probe is not a phone");

        let Ok(mut phone) = TcpStream::connect(addr).await else { panic!("connect") };
        let Ok((stream, peer)) = listener.accept().await else { panic!("accept") };
        tokio::spawn(greet(stream, peer, phones, None));
        let hello = FromPhone::Hello(Hello { proto: PROTO, device: "pixel".into(), codec: Codec::Pcm16, capture: false });
        let _ = phone.write_all(&hello.encode()).await;
        let Ok(Some(got)) = tokio::time::timeout(Duration::from_secs(2), greeted.recv()).await else { panic!("a phone") };
        assert_eq!(got.hello.device, "pixel");
        assert_eq!(got.hello.codec, Codec::Pcm16);
    }

    #[tokio::test]
    async fn a_recorded_file_is_stored_without_becoming_the_phone() {
        let root = std::env::temp_dir().join(format!("redil-voice-upload-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let captures = Arc::new(Captures::open(&root).expect("open"));
        let hello = Hello { proto: PROTO, device: "pixel".into(), codec: Codec::Pcm16, capture: true };
        let recording = record(Some(&captures), &hello);
        let session = recording.session().expect("armed and offered: recorded").to_owned();
        assert!(record(Some(&captures), &Hello { capture: false, ..hello.clone() }).session().is_none(), "a phone that did not ask is not recorded");
        assert!(record(None, &hello).session().is_none(), "a host with no folder records nothing");

        let Ok(listener) = TcpListener::bind("127.0.0.1:0").await else { panic!("bind") };
        let Ok(addr) = listener.local_addr() else { panic!("addr") };
        let (phones, mut greeted) = mpsc::channel(4);
        let send = |frames: Vec<FromPhone>, captures: Option<Arc<Captures>>| {
            let phones = phones.clone();
            let listener = &listener;
            async move {
                let Ok(mut phone) = TcpStream::connect(addr).await else { panic!("connect") };
                let Ok((stream, peer)) = listener.accept().await else { panic!("accept") };
                tokio::spawn(greet(stream, peer, phones, captures));
                for frame in frames {
                    let _ = phone.write_all(&frame.encode()).await;
                }
                FromHost::read(&mut phone).await
            }
        };
        let upload = FromPhone::Upload(Upload { proto: PROTO, session: session.clone(), name: "mic.pcm".into(), bytes: 4 });
        let whole = vec![upload.clone(), FromPhone::UploadData(vec![1, 2]), FromPhone::UploadData(vec![3, 4]), FromPhone::UploadEnd];

        assert_eq!(send(whole.clone(), Some(Arc::clone(&captures))).await.ok(), Some(FromHost::Stored(Stored { name: "mic.pcm".into(), bytes: 4 })));
        assert_eq!(std::fs::read(root.join(&session).join("phone/mic.pcm")).expect("stored"), [1, 2, 3, 4]);
        assert!(greeted.try_recv().is_err(), "an upload never takes the voice session over");

        match send(whole, None).await {
            Ok(FromHost::Error(failure)) => assert!(failure.reason.contains("records nothing"), "{}", failure.reason),
            other => panic!("a host that records nothing says so, got {other:?}"),
        }
        match send(vec![upload, FromPhone::UploadData(vec![1]), FromPhone::UploadEnd], Some(captures)).await {
            Ok(FromHost::Error(failure)) => assert!(failure.reason.contains("1 of 4 bytes"), "{}", failure.reason),
            other => panic!("a cut upload is refused, got {other:?}"),
        }
        std::fs::remove_dir_all(&root).expect("cleanup");
    }

    #[tokio::test(start_paused = true)]
    async fn a_session_that_never_ends_does_not_hold_the_next_phone() {
        let (end, _ended) = oneshot::channel();
        let (held, mut gone) = mpsc::channel::<()>(1);
        let stuck = tokio::spawn(async move {
            let _held = held;
            std::future::pending::<()>().await
        });
        let _ = end.send(());
        let started = tokio::time::Instant::now();
        timeout(Duration::from_secs(10), retire(stuck)).await.expect("a newer phone is not made to wait for it");
        assert!(started.elapsed() >= TAKEOVER, "it gives the old session its few seconds");
        tokio::task::yield_now().await;
        assert!(gone.try_recv().is_err_and(|error| error == mpsc::error::TryRecvError::Disconnected), "and then cuts it");
    }

    #[tokio::test(start_paused = true)]
    async fn a_phone_that_stops_reading_ends_the_session() {
        let (phone, _plug) = tokio::io::duplex(64);
        let (out, frames) = mpsc::channel(8);
        let (died, why) = oneshot::channel();
        let writing = tokio::spawn(write_frames(phone, frames, died));
        for _ in 0..8 {
            let _ = out.try_send(FromHost::Audio(vec![0u8; 600]));
        }
        let reason = timeout(Duration::from_secs(20), why).await.expect("the writer gives up").expect("a reason");
        assert!(reason.contains("did not read"), "{reason}");
        let _ = writing.await;
    }

    #[tokio::test]
    async fn a_failed_session_tells_the_phone_why() {
        let (out, mut frames) = mpsc::channel(8);
        let result = failed(Err(anyhow::anyhow!("the brain did not start")), &out).await;
        assert!(result.is_err());
        assert!(matches!(frames.try_recv(), Ok(FromHost::Error(Failure { reason })) if reason.contains("the brain did not start")));

        let (quiet, mut nothing) = mpsc::channel(8);
        assert!(failed(Ok(()), &quiet).await.is_ok());
        assert!(nothing.try_recv().is_err(), "a session that ended on its own says nothing");
    }

    #[tokio::test]
    async fn the_ears_falling_behind_drop_the_oldest_segment_and_not_the_barge_in() {
        let (phone, host) = tokio::io::duplex(64 * 1024);
        let mut phone = phone;
        let (say, mut said) = mpsc::unbounded_channel();
        let (end, ended) = oneshot::channel();
        let (died, died_rx) = oneshot::channel();
        let segments = Arc::new(Backlog::new(1));
        let task = tokio::spawn(listen(host, Codec::Pcm16, Arc::clone(&segments), say, Arc::new(AtomicU64::new(0)), Leaving { ended, died: died_rx }, Capture::off()));
        for _ in 0..4 {
            phone.write_all(&FromPhone::SpeechStart.encode()).await.expect("start");
            phone.write_all(&FromPhone::Audio(vec![0u8; 640]).encode()).await.expect("audio");
            phone.write_all(&FromPhone::SpeechEnd.encode()).await.expect("end");
        }
        phone.write_all(&FromPhone::BargeIn.encode()).await.expect("barge");
        assert_eq!(timeout(Duration::from_secs(2), said.recv()).await.expect("reading goes on").expect("a say"), Say::Cut);
        assert!(segments.dropped() > 0, "the segments nobody could transcribe were dropped");
        drop(phone);
        let _ = task.await;
        let _ = end.send(());
        let _ = died.send(String::new());
    }

    #[tokio::test]
    async fn a_turn_is_thinking_then_one_bracketed_run_of_audio() {
        let frames = run(vec![Say::Thinking, Say::Sentence("ab".into()), Say::Sentence("c".into()), Say::Idle]).await;
        assert_eq!(kinds(&frames), ["Thinking", "SayStart(SayMark { turn: 1 })", "audio", "audio", "audio", "SayEnd(SayMark { turn: 1 })"]);
    }

    #[tokio::test]
    async fn after_a_cut_the_rest_of_the_turn_is_not_spoken_but_the_next_one_is() {
        let frames = run(vec![Say::Thinking, Say::Sentence("a".into()), Say::Cut, Say::Sentence("bb".into()), Say::Idle, Say::Thinking, Say::Sentence("c".into()), Say::Idle]).await;
        assert_eq!(
            kinds(&frames),
            ["Thinking", "SayStart(SayMark { turn: 1 })", "audio", "SayEnd(SayMark { turn: 1 })", "Thinking", "SayStart(SayMark { turn: 2 })", "audio", "SayEnd(SayMark { turn: 2 })"]
        );
    }

    #[tokio::test]
    async fn a_turn_that_says_nothing_still_ends() {
        let frames = run(vec![Say::Thinking, Say::Idle, Say::Idle]).await;
        assert_eq!(kinds(&frames), ["Thinking", "SayEnd(SayMark { turn: 0 })"]);
    }

    #[tokio::test]
    async fn a_template_while_idle_is_its_own_run() {
        let frames = run(vec![Say::Sentence("q".into()), Say::Idle]).await;
        assert_eq!(kinds(&frames), ["SayStart(SayMark { turn: 1 })", "audio", "SayEnd(SayMark { turn: 1 })"]);
    }

    #[tokio::test]
    async fn the_voice_logs_the_size_of_a_sentence_and_the_phone_still_gets_the_words() {
        let (say, mut said) = mpsc::unbounded_channel();
        let transcripts = Arc::new(Transcripts::open(None).expect("no file asked for"));
        let mut voice = PhoneVoice { say, transcripts, capture: Capture::off() };
        crate::log::capture();
        voice.say("Hola, señor.");
        let lines = crate::log::captured();
        crate::log::stop();
        assert_eq!(lines, ["» 12 chars"], "the journal carries the size, never the sentence");
        assert_eq!(said.recv().await, Some(Say::Sentence("Hola, señor.".into())));
    }

    #[test]
    fn a_transcript_file_is_private_and_only_written_when_a_flag_names_one() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("redil-voice-transcripts-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("mkdir");
        let path = dir.join("words.log");

        let quiet = Transcripts::open(None).expect("off by default");
        assert!(!quiet.writes());
        quiet.said("nada");
        assert!(!path.exists());

        let log = Transcripts::open(Some(&path)).expect("open");
        assert!(log.writes());
        log.heard("sí, confirmo");
        log.said("Listo.");
        let mode = std::fs::metadata(&path).expect("stat").permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "only its owner reads the transcript file");
        assert_eq!(std::fs::read_to_string(&path).expect("read"), "[stt] sí, confirmo\n[say] Listo.\n");
        std::fs::remove_dir_all(&dir).expect("cleanup");
    }
}
