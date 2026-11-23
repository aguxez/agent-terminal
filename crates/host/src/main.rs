//! CLI entry point: `serve`, `pair`, `mirror`.

use std::path::PathBuf;

use anyhow::Result;
use at_host::{hc, mirror, pair, serve};
use at_proto::{GATEWAY_PORT, PAIR_PORT};
use clap::{Args, Parser, Subcommand, ValueEnum};

/// osewa listens on the tailnet address; the phone dials this.
const DEFAULT_ADDR: &str = "100.89.161.105:7322";
const DEFAULT_PAIR_URL: &str = "https://devbox.tail5b0feb.ts.net:8455/pair";

#[derive(Debug, Parser)]
#[command(name = "redil", about = "phone gateway and pane mirror for a herdr session")]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Serve the gateway and the pairing endpoint for one herdr session.
    Serve(ServeArgs),
    /// Mint a pairing token and print its QR code and link.
    Pair(PairArgs),
    /// Repaint one pane into this terminal and relay stdin to it.
    Mirror(MirrorArgs),
}

#[derive(Debug, Args)]
struct ServeArgs {
    /// herdr session to read.
    #[arg(long, default_value = "pi")]
    session: String,
    /// Name shown on the phone.
    #[arg(long, default_value = "devbox")]
    host_name: String,
    #[arg(long, default_value_t = GATEWAY_PORT)]
    gateway_port: u16,
    #[arg(long, default_value_t = PAIR_PORT)]
    pair_port: u16,
    /// osewa server address carried in the pairing code.
    #[arg(long, default_value = DEFAULT_ADDR)]
    addr: String,
    /// URL the phone posts its PairRequest to.
    #[arg(long, default_value = DEFAULT_PAIR_URL)]
    pair_url: String,
    /// herdr socket, instead of deriving it from the session name.
    #[arg(long)]
    socket: Option<PathBuf>,
    /// Which terminal runtime the session lives in.
    #[arg(long, value_enum, default_value_t = RuntimeArg::Tui)]
    runtime: RuntimeArg,
    /// Local-only token socket, instead of $XDG_RUNTIME_DIR/redil/pair.sock.
    #[arg(long)]
    mint_socket: Option<PathBuf>,
    /// osewa binary used to enrol phones.
    #[arg(long)]
    osewa_bin: Option<PathBuf>,
    /// osewa server public key (base64), instead of deriving it from server.key.
    #[arg(long)]
    server_key: Option<String>,
    /// Prefix every enrollment's device name, marking this host a test device
    /// (e.g. `at-dev-`). Env: AT_DEVICE_NAME_PREFIX.
    #[arg(long = "device-name-prefix", env = "AT_DEVICE_NAME_PREFIX", value_name = "PREFIX")]
    device_prefix: Option<String>,
    /// Local Board this host binds agents to, e.g. http://127.0.0.1:4100/api/board.
    #[arg(long = "board-url", env = "BOARD_URL", value_name = "URL")]
    board_url: Option<String>,
    /// Board CLI used to renew a working agent's claim. Env: AT_BOARD_CLI.
    #[arg(long = "board-cli", env = "AT_BOARD_CLI", value_name = "PATH", default_value = "vb")]
    board_cli: PathBuf,
    /// TOML naming the harness and model each role starts on and the model
    /// lists to offer; without it, agents start as they always did.
    #[arg(long = "agents-config", value_name = "TOML")]
    agents_config: Option<PathBuf>,
}

/// `tui`: the Herdr TUI server (`--session` names it). `core`: herdr-core
/// (`--session` is its HC_SESSION; `--socket` or HC_SOCKET overrides).
#[derive(Debug, Clone, Copy, ValueEnum)]
enum RuntimeArg {
    Tui,
    Core,
}

#[derive(Debug, Args)]
struct PairArgs {
    /// osewa server address to put in the code.
    #[arg(long)]
    addr: Option<String>,
    /// Pairing URL to put in the code.
    #[arg(long)]
    pair_url: Option<String>,
    /// Host name to put in the code.
    #[arg(long)]
    host: Option<String>,
    /// Local-only token socket of the running serve.
    #[arg(long)]
    mint_socket: Option<PathBuf>,
}

#[derive(Debug, Args)]
struct MirrorArgs {
    /// herdr pane to mirror, e.g. w1:p1.
    pane: String,
    #[arg(long, default_value = "pi")]
    session: String,
    /// herdr socket, instead of deriving it from the session name.
    #[arg(long)]
    socket: Option<PathBuf>,
    /// Let an attached phone size this pane while it stays connected.
    #[arg(long)]
    phone_size: bool,
    /// Which terminal runtime the pane lives in.
    #[arg(long, value_enum, default_value_t = RuntimeArg::Tui)]
    runtime: RuntimeArg,
}

fn main() -> Result<()> {
    let cli = Cli::parse();
    match cli.command {
        Command::Serve(args) => {
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .build()?;
            runtime.block_on(serve::run(serve::ServeOptions {
                session: args.session,
                host_name: args.host_name,
                gateway_port: args.gateway_port,
                pair_port: args.pair_port,
                addr: args.addr,
                pair_url: args.pair_url,
                socket: args.socket,
                core: matches!(args.runtime, RuntimeArg::Core),
                mint_socket: args.mint_socket,
                osewa_bin: args.osewa_bin,
                server_key: args.server_key,
                device_prefix: args.device_prefix,
                board_url: args.board_url,
                board_cli: Some(args.board_cli),
                agents_config: args.agents_config,
            }))
        }
        Command::Pair(args) => {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
            runtime.block_on(pair::run(pair::PairOptions {
                addr: args.addr,
                pair_url: args.pair_url,
                host: args.host,
                mint_socket: args.mint_socket,
            }))
        }
        Command::Mirror(args) => {
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .build()?;
            match args.runtime {
                RuntimeArg::Tui => runtime.block_on(mirror::run(&args.session, &args.pane, args.socket, args.phone_size)),
                RuntimeArg::Core => {
                    let socket = match args.socket {
                        Some(socket) => socket,
                        None => hc::socket_path(&args.session)?,
                    };
                    runtime.block_on(mirror::run_core(socket, &args.pane, args.phone_size))
                }
            }
        }
    }
}
