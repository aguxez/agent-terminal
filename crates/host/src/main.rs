//! CLI entry point: `serve`, `pair`, `mirror`, `agent`.

use std::path::{Component, Path, PathBuf};

use anyhow::{bail, Result};
use at_host::agent::run::{self as agent, AgentOptions, Harness};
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
    Serve(Box<ServeArgs>),
    /// Mint a pairing token and print its QR code and link.
    Pair(PairArgs),
    /// Repaint one pane into this terminal and relay stdin to it.
    Mirror(MirrorArgs),
    /// Run one headless harness over ACP and serve its driver socket.
    Agent(AgentArgs),
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum HarnessArg {
    Hermes,
    Agy,
}

#[derive(Debug, Args)]
struct AgentArgs {
    harness: HarnessArg,
    /// Unix socket the host connects to.
    #[arg(long)]
    socket: PathBuf,
    /// Working directory of the harness session.
    #[arg(long)]
    cwd: PathBuf,
    #[arg(long)]
    model: Option<String>,
    /// ACP session id to load instead of opening a new one.
    #[arg(long)]
    resume: Option<String>,
    /// Harness command, instead of `<harness> acp`.
    #[arg(last = true)]
    command: Vec<String>,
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
    /// Start every Hermes agent on this HERMES_HOME (herdr-core only; herdr's
    /// own `agent.start` carries no environment).
    #[arg(long = "hermes-home", value_name = "DIR", requires = "hermes_gateway_lock_dir")]
    hermes_home: Option<PathBuf>,
    /// HERMES_GATEWAY_LOCK_DIR for those Hermes agents.
    #[arg(long = "hermes-gateway-lock-dir", value_name = "DIR", requires = "hermes_home")]
    hermes_gateway_lock_dir: Option<PathBuf>,
    /// Write every sealed notification into this folder instead of sending it.
    /// Env: AT_PUSH_OUTBOX.
    #[arg(long = "push-outbox", env = "AT_PUSH_OUTBOX", value_name = "DIR")]
    push_outbox: Option<PathBuf>,
    /// Firebase service account JSON the host sends FCM notes with. Env:
    /// AT_FCM_SERVICE_ACCOUNT. The file is read at start; the key in it is
    /// never printed.
    #[arg(long = "fcm-service-account", env = "AT_FCM_SERVICE_ACCOUNT", value_name = "JSON")]
    fcm_service_account: Option<PathBuf>,
}

impl ServeArgs {
    /// The home is refused rather than passed on when Hermes would not give it
    /// a gateway of its own: a relative path resolves against each pane's cwd,
    /// a home inside the operator's `~/.hermes` is folded back into it, and
    /// herdr's runtime cannot carry the environment at all.
    fn hermes_home(&self, operator_home: Option<&Path>) -> Result<Option<hc::HermesHome>> {
        let (Some(home), Some(lock_dir)) = (self.hermes_home.clone(), self.hermes_gateway_lock_dir.clone()) else {
            return Ok(None);
        };
        if !matches!(self.runtime, RuntimeArg::Core) {
            bail!("--hermes-home only applies to --runtime core: herdr's agent.start carries no environment");
        }
        for (flag, dir) in [("--hermes-home", &home), ("--hermes-gateway-lock-dir", &lock_dir)] {
            if !dir.is_absolute() || dir.components().any(|c| matches!(c, Component::ParentDir)) {
                bail!("{flag} must be an absolute path without `..`: {}", dir.display());
            }
        }
        if let Some(operator) = operator_home.map(|h| h.join(".hermes")) {
            if home.starts_with(&operator) {
                bail!("--hermes-home must sit outside {}: Hermes folds a home inside it back into the default one", operator.display());
            }
        }
        Ok(Some(hc::HermesHome { home, lock_dir }))
    }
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
            let args = *args;
            let hermes_home = args.hermes_home(std::env::var_os("HOME").map(PathBuf::from).as_deref())?;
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
                hermes_home,
                agents_config: args.agents_config,
                push_outbox: args.push_outbox,
                fcm_service_account: args.fcm_service_account,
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
        Command::Agent(args) => {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
            runtime.block_on(agent::run(AgentOptions {
                harness: match args.harness {
                    HarnessArg::Hermes => Harness::Hermes,
                    HarnessArg::Agy => Harness::Agy,
                },
                socket: args.socket,
                cwd: args.cwd,
                model: args.model,
                resume: args.resume,
                command: args.command,
            }))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn serve(extra: &[&str]) -> Result<ServeArgs, clap::Error> {
        let argv = ["redil", "serve"].into_iter().chain(extra.iter().copied());
        match Cli::try_parse_from(argv)?.command {
            Command::Serve(args) => Ok(*args),
            _ => unreachable!("the argv names serve"),
        }
    }

    fn home_of(extra: &[&str]) -> Result<Option<hc::HermesHome>> {
        let argv: Vec<&str> = ["--runtime", "core"].into_iter().chain(extra.iter().copied()).collect();
        serve(&argv).expect("the flags parse").hermes_home(Some(Path::new("/home/op")))
    }

    #[test]
    fn hermes_home_flags_name_a_home_and_its_lock_directory() {
        let own = home_of(&["--hermes-home", "/srv/h", "--hermes-gateway-lock-dir", "/srv/l"]).expect("a core home is taken");
        assert_eq!(own, Some(hc::HermesHome { home: "/srv/h".into(), lock_dir: "/srv/l".into() }));
        assert_eq!(home_of(&[]).expect("no flags are fine"), None);
    }

    #[test]
    fn a_home_hermes_would_not_split_off_is_refused() {
        for bad in [
            ["--hermes-home", "board", "--hermes-gateway-lock-dir", "/srv/l"],
            ["--hermes-home", "/srv/h", "--hermes-gateway-lock-dir", "~/locks"],
            ["--hermes-home", "/srv/../home/op/.hermes/b", "--hermes-gateway-lock-dir", "/srv/l"],
            ["--hermes-home", "/home/op/.hermes/board", "--hermes-gateway-lock-dir", "/srv/l"],
            ["--hermes-home", "/home/op/.hermes", "--hermes-gateway-lock-dir", "/srv/l"],
        ] {
            assert!(home_of(&bad).is_err(), "{bad:?} is refused");
        }
        let tui = serve(&["--hermes-home", "/srv/h", "--hermes-gateway-lock-dir", "/srv/l"]).expect("the flags parse");
        assert!(tui.hermes_home(None).is_err(), "herdr's runtime cannot carry the environment");
    }

    #[test]
    fn one_hermes_home_flag_without_the_other_is_refused() {
        assert!(serve(&["--hermes-home", "/srv/h"]).is_err());
        assert!(serve(&["--hermes-gateway-lock-dir", "/srv/l"]).is_err());
    }

    fn agent(argv: &[&str]) -> AgentArgs {
        let argv = ["redil", "agent"].into_iter().chain(argv.iter().copied());
        match Cli::try_parse_from(argv).expect("the flags parse").command {
            Command::Agent(args) => args,
            _ => unreachable!("the argv names agent"),
        }
    }

    #[test]
    fn agent_takes_a_harness_its_flags_and_a_command_after_the_dashes() {
        let args = agent(&["agy", "--socket", "/tmp/a.sock", "--cwd", "/w", "--model", "m1", "--", "agy", "acp", "--x"]);
        assert!(matches!(args.harness, HarnessArg::Agy));
        assert_eq!(args.socket, PathBuf::from("/tmp/a.sock"));
        assert_eq!(args.model.as_deref(), Some("m1"));
        assert_eq!(args.resume, None);
        assert_eq!(args.command, ["agy", "acp", "--x"]);
        assert!(agent(&["hermes", "--socket", "/s", "--cwd", "/w"]).command.is_empty());
    }
}
