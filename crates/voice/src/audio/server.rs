//! The audio server: one phone at a time on 127.0.0.1:7463, each connection a
//! voice session with its own conductor, brain and gateway connection.
//!
//! Four tasks per connection: the mic reader (frames in, segments out, barge-in
//! at once), the transcriber (segments to text, in order), the joiner (text to
//! utterances, holding a sentence left open; see `ending`) and the speaker
//! (sentences to Opus, cut short by a barge-in). The conductor's loop runs on
//! the connection's own task and is the same one `chat` drives from a terminal.

use std::future::Future;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use tokio::io::{AsyncWrite, AsyncWriteExt, BufWriter};
use tokio::net::tcp::OwnedReadHalf;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, mpsc, oneshot};

use super::ending::{join, Heard, GRACE};
use super::frame::{About, Codec, Failure, FrameError, FromHost, FromPhone, Hello, SayMark, PROTO};
use super::speech::{clauses, language, Lang, MicDecoder, Synthesizer, Transcriber, VoiceEncoder};
use crate::brain::Brain;
use crate::conductor::{Conductor, Input, Voice};
use crate::fleet::FleetEvent;
use crate::gateway::Gateway;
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
}

impl<S> Clone for Speech<S> {
    fn clone(&self) -> Self {
        Self { ears: Arc::clone(&self.ears), mouth: Arc::clone(&self.mouth) }
    }
}

pub struct ServeConfig {
    pub gateway: String,
    pub session_dir: PathBuf,
}

/// The connection that owns the voice session now.
struct Live {
    end: oneshot::Sender<()>,
    task: tokio::task::JoinHandle<()>,
}

/// A connection that sent a valid `hello`: only that is a phone.
struct Greeted {
    reader: OwnedReadHalf,
    out: mpsc::UnboundedSender<FromHost>,
    writing: tokio::task::JoinHandle<()>,
    hello: Hello,
}

/// A phone has this long to say hello before the connection is dropped.
const HELLO_WITHIN: Duration = Duration::from_secs(5);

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
    let accepting = tokio::spawn(async move {
        loop {
            let (stream, peer) = match listener.accept().await {
                Ok(accepted) => accepted,
                Err(error) => return anyhow::Error::from(error).context("accepting a phone"),
            };
            tokio::spawn(greet(stream, peer, greeted.clone()));
        }
    });
    let brain = Arc::new(brain);
    let mut current: Option<Live> = None;
    while let Some(phone) = phones.recv().await {
        if let Some(live) = current.take() {
            eprintln!("[audio] a newer phone takes over");
            let _ = live.end.send(());
            let _ = live.task.await;
        }
        let (end, ended) = oneshot::channel();
        let speech = speech.clone();
        let brain = Arc::clone(&brain);
        let gateway = config.gateway.clone();
        let session = SessionDir::new(config.session_dir.clone());
        let task = tokio::spawn(async move {
            if let Err(error) = connection(phone, speech, gateway, session.clone(), ended, brain.as_ref()).await {
                eprintln!("[audio] connection ended: {error:#}");
            }
            if let Err(error) = session.clear() {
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

async fn greet(stream: TcpStream, peer: std::net::SocketAddr, phones: mpsc::Sender<Greeted>) {
    if let Err(error) = stream.set_nodelay(true) {
        eprintln!("[audio] {peer}: {error}");
        return;
    }
    let (mut reader, writer) = stream.into_split();
    let (out, out_rx) = mpsc::unbounded_channel::<FromHost>();
    let writing = tokio::spawn(write_frames(BufWriter::new(writer), out_rx));
    let reason = match tokio::time::timeout(HELLO_WITHIN, FromPhone::read(&mut reader)).await {
        Ok(Ok(FromPhone::Hello(hello))) if hello.proto == PROTO => {
            eprintln!("[audio] voice on from {:?} at {peer}", hello.device);
            let _ = phones.send(Greeted { reader, out, writing, hello }).await;
            return;
        }
        Ok(Ok(FromPhone::Hello(hello))) => format!("audio protocol {PROTO} here, {} from the phone", hello.proto),
        Ok(Ok(other)) => format!("the first frame must be hello, not {other:?}"),
        Ok(Err(error)) => error.to_string(),
        Err(_) => format!("no hello within {} s", HELLO_WITHIN.as_secs()),
    };
    eprintln!("[audio] {peer} refused: {reason}");
    let _ = refuse(out, writing, reason).await;
}

async fn connection<S, B, F, Fut>(phone: Greeted, speech: Speech<S>, gateway: String, session: SessionDir, ended: oneshot::Receiver<()>, brain: &F) -> Result<()>
where
    S: Speak,
    B: Brain + Send,
    F: Fn(SessionDir) -> Fut,
    Fut: Future<Output = Result<B>>,
{
    let Greeted { reader, out, writing, hello } = phone;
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
    let (segments, segment_rx) = mpsc::channel(4);
    let (heard, heard_rx) = mpsc::channel(8);
    let (stop_events, events_stopped) = oneshot::channel();

    tokio::spawn(forward(host.events(), inputs.clone(), events_stopped));
    tokio::spawn(transcribe(Arc::clone(&speech.ears), segment_rx, heard));
    tokio::spawn(join(heard_rx, inputs, GRACE));
    let speaking = tokio::spawn(speak(Arc::clone(&speech.mouth), hello.codec, say_rx, out.clone(), Arc::clone(&barges)));
    let listening = tokio::spawn(listen(reader, hello.codec, segments, say.clone(), barges, ended));
    let _ = out.send(FromHost::Ready);

    // The conductor ends when every input sender is gone: the mic reader's goes
    // with the transcriber when the phone leaves, the fleet's with `stop_events`.
    let conductor = Conductor::new(brain, host, PhoneVoice { say }, session).run(input_rx);
    let stopper = async {
        let _ = listening.await;
        let _ = stop_events.send(());
    };
    let (result, ()) = tokio::join!(conductor, stopper);
    let _ = speaking.await;
    drop(out);
    let _ = writing.await;
    eprintln!("[audio] {:?} left", hello.device);
    result
}

async fn refuse(out: mpsc::UnboundedSender<FromHost>, writing: tokio::task::JoinHandle<()>, reason: String) -> Result<()> {
    let _ = out.send(FromHost::Error(Failure { reason: reason.clone() }));
    // The writer ends, after the error frame, once its last sender is gone.
    drop(out);
    let _ = tokio::time::timeout(std::time::Duration::from_secs(2), writing).await;
    anyhow::bail!(reason)
}

async fn write_frames<W: AsyncWrite + Unpin>(mut writer: W, mut frames: mpsc::UnboundedReceiver<FromHost>) {
    while let Some(frame) = frames.recv().await {
        if frame.write(&mut writer).await.is_err() {
            return;
        }
        // Audio comes in bursts of packets; flush once the burst is written.
        if frames.is_empty() && writer.flush().await.is_err() {
            return;
        }
    }
    let _ = writer.flush().await;
}

/// One VAD segment, closed by `speech_end`, and when that frame arrived.
struct Segment {
    samples: Vec<f32>,
    ended: Instant,
}

/// The mic reader's output: speech starting, then the segment it became.
enum Mic {
    Start,
    Segment(Segment),
}

/// Frames from the phone until it says bye, the stream breaks, or a newer
/// phone takes over.
async fn listen(mut reader: OwnedReadHalf, codec: Codec, segments: mpsc::Sender<Mic>, say: mpsc::UnboundedSender<Say>, barges: Arc<AtomicU64>, mut ended: oneshot::Receiver<()>) {
    let mut mic = match MicDecoder::new(codec) {
        Ok(mic) => mic,
        Err(error) => {
            eprintln!("[audio] {error:#}");
            return;
        }
    };
    let mut open = false;
    loop {
        let frame = tokio::select! {
            _ = &mut ended => {
                eprintln!("[audio] a newer connection took over");
                return;
            }
            frame = FromPhone::read(&mut reader) => frame,
        };
        match frame {
            Ok(FromPhone::SpeechStart) => {
                eprintln!("[mic] speech start");
                mic.take();
                open = true;
                if segments.send(Mic::Start).await.is_err() {
                    return;
                }
            }
            Ok(FromPhone::Audio(packet)) => {
                if open {
                    mic.push(&packet);
                }
            }
            Ok(FromPhone::SpeechEnd) => {
                let samples = mic.take();
                if open && !samples.is_empty() && segments.send(Mic::Segment(Segment { samples, ended: Instant::now() })).await.is_err() {
                    return;
                }
                open = false;
            }
            Ok(FromPhone::BargeIn) => {
                eprintln!("[mic] barge-in");
                barges.fetch_add(1, Ordering::SeqCst);
                let _ = say.send(Say::Cut);
            }
            Ok(FromPhone::Bye) | Err(FrameError::Closed) => return,
            Ok(FromPhone::Hello(_)) => eprintln!("[audio] a second hello is ignored"),
            Err(error) => {
                eprintln!("[audio] {error}");
                return;
            }
        }
    }
}

/// A segment at least this long that comes back with no words was speech the
/// ears missed, not a cough or a click.
const UNCLEAR_SECONDS: f32 = 0.5;

/// Segments to text, one at a time so it reaches the joiner in the order
/// Miguel spoke it.
async fn transcribe(ears: Arc<Transcriber>, mut segments: mpsc::Receiver<Mic>, heard: mpsc::Sender<Heard>) {
    while let Some(mic) = segments.recv().await {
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
        let seconds = segment.samples.len() as f32 / super::frame::MIC_RATE as f32;
        let text = match tokio::task::spawn_blocking(move || ears.transcribe(&segment.samples)).await {
            Ok(text) => text,
            Err(error) => {
                eprintln!("[stt] {error}");
                continue;
            }
        };
        eprintln!("[stt] {seconds:.1} s in {} ms: {text:?}", segment.ended.elapsed().as_millis());
        let heard_now = if text.is_empty() && seconds >= UNCLEAR_SECONDS { Heard::Unclear } else { Heard::Text(text) };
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
}

impl Voice for PhoneVoice {
    fn say(&mut self, sentence: &str) {
        eprintln!("» {sentence}");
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
}

/// Sentences to audio frames. A run of speech is bracketed by `say_start` and
/// `say_end`. After a barge-in the rest of that turn is dropped unspoken: the
/// brain still finishes it (a cough must not lose the answer's tool calls), but
/// Miguel is talking.
pub async fn speak<S: Speak>(mouth: Arc<S>, codec: Codec, mut said: mpsc::UnboundedReceiver<Say>, out: mpsc::UnboundedSender<FromHost>, barges: Arc<AtomicU64>) {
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
                let _ = out.send(FromHost::Thinking);
            }
            Say::Sentence(sentence) => {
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
                        let _ = out.send(FromHost::SayStart(SayMark { turn: run }));
                        eprintln!("[say] first audio of run {run}");
                    }
                    for packet in packets {
                        let _ = out.send(FromHost::Audio(packet));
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
                    speaking = false;
                    unanswered = false;
                    let _ = out.send(FromHost::SayEnd(SayMark { turn: run }));
                }
            }
            Say::About(pane) => {
                let _ = out.send(FromHost::About(About { pane }));
            }
            Say::Cut => {
                muted = true;
                if speaking {
                    speaking = false;
                    let _ = out.send(FromHost::SayEnd(SayMark { turn: run }));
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
        let (out, mut frames) = mpsc::unbounded_channel();
        let barges = Arc::new(AtomicU64::new(0));
        let task = tokio::spawn(speak(Arc::new(Tone), Codec::Opus, rx, out, barges));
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
        tokio::spawn(greet(stream, peer, phones.clone()));
        let _ = probe.write_all(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n").await;
        match FromHost::read(&mut probe).await {
            Ok(FromHost::Error(failure)) => assert!(failure.reason.contains("limit"), "{}", failure.reason),
            other => panic!("expected an error frame, got {other:?}"),
        }
        assert!(greeted.try_recv().is_err(), "an HTTP probe is not a phone");

        let Ok(mut phone) = TcpStream::connect(addr).await else { panic!("connect") };
        let Ok((stream, peer)) = listener.accept().await else { panic!("accept") };
        tokio::spawn(greet(stream, peer, phones));
        let hello = FromPhone::Hello(Hello { proto: PROTO, device: "pixel".into(), codec: Codec::Pcm16 });
        let _ = phone.write_all(&hello.encode()).await;
        let Ok(Some(got)) = tokio::time::timeout(Duration::from_secs(2), greeted.recv()).await else { panic!("a phone") };
        assert_eq!(got.hello.device, "pixel");
        assert_eq!(got.hello.codec, Codec::Pcm16);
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
}
