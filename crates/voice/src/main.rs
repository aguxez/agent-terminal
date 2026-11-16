//! CLI entry point.

use std::io::Write as _;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use clap::{Parser, Subcommand, ValueEnum};
use tokio::io::AsyncBufReadExt;
use tokio::sync::{broadcast, mpsc, oneshot};

use redil_voice::brain::{Brain, BrainConfig, HermesBrain};
use redil_voice::claude::{ClaudeBrain, ClaudeConfig};
use redil_voice::conductor::{Conductor, Input, Voice};
use redil_voice::fleet::FleetEvent;
use redil_voice::gateway::Gateway;
use redil_voice::session::SessionDir;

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
    Chat {
        #[arg(long, env = "REDIL_VOICE_GATEWAY", default_value = "127.0.0.1:7461")]
        gateway: String,
        /// Which agent thinks for the conductor.
        #[arg(long, value_enum, default_value_t = BrainKind::Claude)]
        brain: BrainKind,
        /// The brain's model: Claude's defaults to opus, Hermes's to its profile's own.
        #[arg(long)]
        model: Option<String>,
        #[arg(long, default_value = "medium")]
        effort: String,
        #[arg(long, default_value = "claude")]
        claude: PathBuf,
        #[arg(long, default_value = "hermes")]
        hermes: PathBuf,
        /// The folder the conductor and its fleet tools share.
        #[arg(long)]
        session_dir: Option<PathBuf>,
    },
}

#[tokio::main]
async fn main() -> Result<()> {
    match Cli::parse().command {
        Command::Fleet { gateway } => {
            let gateway = redil_voice::gateway::Gateway::connect(&gateway).await?;
            print!("{}", gateway.fleet().summary());
            Ok(())
        }
        Command::Mcp { gateway, session_dir } => {
            let fleet = redil_voice::tools::Fleet::connect(&gateway, redil_voice::session::SessionDir::new(session_dir)).await?;
            redil_voice::mcp::serve_stdio(fleet).await?;
            Ok(())
        }
        Command::Chat { gateway, brain, model, effort, claude, hermes, session_dir } => chat(gateway, brain, model, effort, claude, hermes, session_dir).await,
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

async fn chat(gateway: String, kind: BrainKind, model: Option<String>, effort: String, claude: PathBuf, hermes: PathBuf, session_dir: Option<PathBuf>) -> Result<()> {
    let dir = session_dir.unwrap_or_else(runtime_dir);
    private_dir(&dir)?;
    let session = SessionDir::new(dir);
    let host = Gateway::connect(&gateway).await?;
    match kind {
        BrainKind::Claude => {
            let model = model.unwrap_or_else(|| "opus".to_owned());
            converse(ClaudeBrain::new(ClaudeConfig { session: session.clone(), gateway, claude, model, effort }), host, session).await
        }
        BrainKind::Hermes => {
            let config = BrainConfig { session: session.clone(), gateway, hermes, model, effort };
            HermesBrain::prepare(&config).await?;
            converse(HermesBrain::new(config), host, session).await
        }
    }
}

async fn converse<B: Brain + Send>(brain: B, host: Gateway, session: SessionDir) -> Result<()> {
    let (inputs, input_rx) = mpsc::channel(32);
    let (stop, stopped) = oneshot::channel();
    tokio::spawn(forward(host.events(), inputs.clone(), stopped));
    tokio::spawn(read_lines(inputs, stop));

    Conductor::new(brain, host, Speaker, session).run(input_rx).await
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

/// The fleet's events become conductor inputs while the terminal is open.
async fn forward(mut events: broadcast::Receiver<FleetEvent>, inputs: mpsc::Sender<Input>, mut stopped: oneshot::Receiver<()>) {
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
