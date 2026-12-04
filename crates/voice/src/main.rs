//! CLI entry point.

mod audio;
mod brain;
mod claude;
mod conductor;
mod fleet;
mod gateway;
mod log;
mod mcp;
mod say;
mod session;
mod tools;

use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context, Result};
use clap::{Args, Parser, Subcommand, ValueEnum};
use tokio::io::AsyncBufReadExt;
use tokio::sync::{mpsc, oneshot};

use crate::audio::capture::Captures;
use crate::audio::frame::{MIC_RATE, SPEAKER_RATE};
use crate::audio::server::{forward, serve, ServeConfig, Speech, Transcripts};
use crate::audio::speech::{default_models_dir, language, Lang, Synthesizer, Transcriber};
use crate::audio::turn::TurnDetector;
use crate::brain::{Brain, BrainConfig, HermesBrain};
use crate::claude::{ClaudeBrain, ClaudeConfig};
use crate::conductor::{Conductor, Input, Voice};
use crate::gateway::Gateway;
use crate::session::SessionDir;

#[derive(Debug, Parser)]
#[command(name = "redil-voice", about = "Redil's voice conductor: runs the fleet through the host's gateway")]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum BrainKind {
    /// Claude Code, headless, one process per voice session.
    Claude,
    /// Hermes Agent, one run per turn in the `redil-voice` profile.
    Hermes,
}

#[derive(Debug, Args)]
struct BrainArgs {
    #[arg(long, env = "REDIL_VOICE_GATEWAY", default_value = "127.0.0.1:7461")]
    gateway: String,
    /// Which agent thinks for the conductor.
    #[arg(long, value_enum, default_value_t = BrainKind::Claude)]
    brain: BrainKind,
    /// The brain's model: Claude's defaults to sonnet, Hermes's to its profile's own.
    #[arg(long)]
    model: Option<String>,
    #[arg(long, default_value = "low")]
    effort: String,
    #[arg(long, default_value = "claude")]
    claude: PathBuf,
    #[arg(long, default_value = "hermes")]
    hermes: PathBuf,
    /// The folder the conductor and its fleet tools share.
    #[arg(long)]
    session_dir: Option<PathBuf>,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Print the fleet as the conductor sees it.
    Fleet {
        #[arg(long, env = "REDIL_VOICE_GATEWAY", default_value = "127.0.0.1:7461")]
        gateway: String,
    },
    /// Serve the fleet tools as an MCP server on stdin and stdout.
    Mcp {
        #[arg(long, env = "REDIL_VOICE_GATEWAY", default_value = "127.0.0.1:7461")]
        gateway: String,
        /// Where the conductor marks its turn and the tools record the panes they touched.
        #[arg(long)]
        session_dir: PathBuf,
    },
    /// Talk to the fleet from a terminal: type a line, read the answer on stdout.
    Chat(BrainArgs),
    /// Voice: serve the phone's audio stream on 127.0.0.1.
    Serve {
        #[command(flatten)]
        brain: BrainArgs,
        #[arg(long, env = "REDIL_VOICE_AUDIO_PORT", default_value_t = 7463)]
        audio_port: u16,
        /// Where scripts/voice-models.sh put the speech models.
        #[arg(long, env = "REDIL_VOICE_MODELS")]
        models: Option<PathBuf>,
        /// Append what was heard and said to this file (created 0600). Off by
        /// default: stderr carries sizes only, and the unit ships its journal.
        #[arg(long)]
        log_transcripts: Option<PathBuf>,
        /// Record the sessions a phone arms into this folder (created 0700):
        /// audio, transcripts, tool calls and what was spoken. Off by default,
        /// and off in the deployed unit.
        #[arg(long)]
        capture_dir: Option<PathBuf>,
    },
    /// Transcribe wavs with the ears `serve` uses: one JSON line per file.
    Transcribe {
        wavs: Vec<PathBuf>,
        #[arg(long, env = "REDIL_VOICE_MODELS")]
        models: Option<PathBuf>,
    },
    /// Read a sentence aloud into a 24 kHz wav, to hear a voice.
    Speak {
        text: String,
        #[arg(long)]
        out: PathBuf,
        #[arg(long, env = "REDIL_VOICE_MODELS")]
        models: Option<PathBuf>,
    },
}

#[tokio::main]
async fn main() -> Result<()> {
    match Cli::parse().command {
        Command::Fleet { gateway } => {
            let gateway = Gateway::connect(&gateway).await?;
            print!("{}", gateway.fleet().summary());
            Ok(())
        }
        Command::Mcp { gateway, session_dir } => {
            let fleet = crate::tools::Fleet::connect(&gateway, SessionDir::new(session_dir)).await?;
            crate::mcp::serve_stdio(fleet).await?;
            Ok(())
        }
        Command::Chat(args) => chat(args).await,
        Command::Serve { brain, audio_port, models, log_transcripts, capture_dir } => {
            voice(brain, audio_port, models.unwrap_or_else(default_models_dir), log_transcripts, capture_dir).await
        }
        Command::Transcribe { wavs, models } => transcribe(&wavs, &models.unwrap_or_else(default_models_dir)),
        Command::Speak { text, out, models } => {
            let mouth = Synthesizer::load(&models.unwrap_or_else(default_models_dir))?;
            let samples = mouth.speak(&text, language(&text, Lang::Es))?;
            let path = out.to_str().context("the wav path is not UTF-8")?;
            anyhow::ensure!(sherpa_onnx::write(path, &samples, SPEAKER_RATE as i32), "writing {path}");
            Ok(())
        }
    }
}

/// Sentences out as they are cut, one line each.
struct Speaker;

impl Voice for Speaker {
    fn say(&mut self, sentence: &str) {
        println!("» {sentence}");
        let _ = std::io::stdout().flush();
    }
}

/// The session folder, made private and emptied of any session before this one.
fn open_session(dir: Option<PathBuf>) -> Result<SessionDir> {
    let dir = dir.unwrap_or_else(runtime_dir);
    private_dir(&dir)?;
    let session = SessionDir::new(dir);
    session.clear()?;
    Ok(session)
}

async fn chat(args: BrainArgs) -> Result<()> {
    let session = open_session(args.session_dir.clone())?;
    let host = Gateway::connect(&args.gateway).await?;
    match args.brain {
        BrainKind::Claude => converse(ClaudeBrain::new(claude_config(&args, session.clone())), host, session).await,
        BrainKind::Hermes => {
            let config = hermes_config(&args, session.clone());
            HermesBrain::prepare(&config).await?;
            converse(HermesBrain::new(config), host, session).await
        }
    }
}

fn claude_config(args: &BrainArgs, session: SessionDir) -> ClaudeConfig {
    let model = args.model.clone().unwrap_or_else(|| "sonnet".to_owned());
    ClaudeConfig { session, gateway: args.gateway.clone(), claude: args.claude.clone(), model, effort: args.effort.clone() }
}

fn hermes_config(args: &BrainArgs, session: SessionDir) -> BrainConfig {
    BrainConfig { session, gateway: args.gateway.clone(), hermes: args.hermes.clone(), model: args.model.clone(), effort: args.effort.clone() }
}

async fn converse<B: Brain + Send>(brain: B, host: Gateway, session: SessionDir) -> Result<()> {
    let (inputs, input_rx) = mpsc::channel(32);
    let (stop, stopped) = oneshot::channel();
    tokio::spawn(forward(host.events(), inputs.clone(), stopped));
    tokio::spawn(read_lines(inputs, stop));

    Conductor::new(brain, host, Speaker, session).run(input_rx).await
}

/// The same model, build and thread count a live segment goes through, so a
/// replayed clip is heard the way the host heard it.
fn transcribe(wavs: &[PathBuf], models: &Path) -> Result<()> {
    let ears = Transcriber::load(models)?;
    let turn = TurnDetector::load_optional(models)?;
    for wav in wavs {
        let path = wav.to_str().context("the wav path is not UTF-8")?;
        let wave = sherpa_onnx::Wave::read(path).with_context(|| format!("{path} is not a wav this reads"))?;
        anyhow::ensure!(wave.sample_rate() == MIC_RATE as i32, "{path} is {} Hz; the ears take {MIC_RATE} Hz", wave.sample_rate());
        let started = std::time::Instant::now();
        let text = ears.transcribe(wave.samples());
        let turn_p = turn.as_ref().map(|d| d.predict(wave.samples())).transpose()?;
        let line = serde_json::json!({ "file": path, "seconds": wave.samples().len() as f64 / f64::from(MIC_RATE), "ms": u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX), "text": text, "turn_p": turn_p });
        println!("{line}");
    }
    Ok(())
}

async fn voice(args: BrainArgs, port: u16, models: PathBuf, log_transcripts: Option<PathBuf>, capture_dir: Option<PathBuf>) -> Result<()> {
    let session = open_session(args.session_dir.clone())?;
    let started = std::time::Instant::now();
    let (ears, mouth, turn) = tokio::task::spawn_blocking(move || {
        Ok::<_, anyhow::Error>((Transcriber::load(&models)?, Synthesizer::load(&models)?, TurnDetector::load_optional(&models)?))
    })
    .await
    .context("loading the speech models")??;
    eprintln!(
        "[audio] models loaded in {} ms (smart-turn: {})",
        started.elapsed().as_millis(),
        if turn.is_some() { "on" } else { "off" }
    );
    let speech = Speech { ears: Arc::new(ears), mouth: Arc::new(mouth), turn: turn.map(Arc::new) };
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", port)).await.with_context(|| format!("binding 127.0.0.1:{port}"))?;
    eprintln!("[audio] listening on 127.0.0.1:{port}");
    let transcripts = Transcripts::open(log_transcripts.as_deref())?;
    if transcripts.writes() {
        eprintln!("[audio] transcripts go to {}", log_transcripts.map_or_else(String::new, |path| path.display().to_string()));
    }
    let captures = match &capture_dir {
        Some(dir) => {
            eprintln!("[capture] sessions a phone arms are recorded in {}", dir.display());
            Some(Arc::new(Captures::open(dir)?))
        }
        None => None,
    };
    let config = ServeConfig { gateway: args.gateway.clone(), session_dir: session.path().to_path_buf(), transcripts: Arc::new(transcripts), captures };
    match args.brain {
        BrainKind::Claude => {
            let args = Arc::new(args);
            serve(listener, speech, config, move |session| {
                let config = claude_config(&args, session);
                async move { Ok(ClaudeBrain::new(config)) }
            })
            .await
        }
        BrainKind::Hermes => {
            HermesBrain::prepare(&hermes_config(&args, session)).await?;
            let args = Arc::new(args);
            serve(listener, speech, config, move |session| {
                let config = hermes_config(&args, session);
                async move { Ok(HermesBrain::new(config)) }
            })
            .await
        }
    }
}

/// `$XDG_RUNTIME_DIR/redil-voice/session`: one voice session at a time, and the
/// path the brain's profile points its fleet server at.
fn runtime_dir() -> PathBuf {
    let base = std::env::var("XDG_RUNTIME_DIR").ok().filter(|dir| !dir.is_empty()).map_or_else(std::env::temp_dir, PathBuf::from);
    base.join("redil-voice").join("session")
}

fn private_dir(dir: &Path) -> Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir).with_context(|| format!("creating {}", dir.display()))?;
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).with_context(|| format!("opening {}", dir.display()))
}

/// Every terminal line is one thing Miguel said; the channel closes when stdin
/// does, and the conductor finishes what it was doing and exits.
async fn read_lines(inputs: mpsc::Sender<Input>, stop: oneshot::Sender<()>) {
    let mut lines = tokio::io::BufReader::new(tokio::io::stdin()).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        if inputs.send(Input::Utterance(line.to_owned())).await.is_err() {
            break;
        }
    }
    let _ = stop.send(());
}
