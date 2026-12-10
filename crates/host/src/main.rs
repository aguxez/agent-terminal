//! CLI entry point: `serve`, `pair`, `mirror`, `guard`, `agent`, `a2a`, `skills`.

use std::path::{Component, Path, PathBuf};
use std::time::Duration;

use anyhow::{bail, Result};
use at_a2a::{LeadReply, LeadRequest, TaskId};
use at_host::agent::run::{self as agent, AgentOptions, Harness};
use at_host::{a2a as lead, a2a_dashboard, a2a_events, a2a_log, guard, hc, mirror, pair, serve, skills};
use at_proto::{GATEWAY_PORT, PAIR_PORT};
use clap::{Args, CommandFactory, Parser, Subcommand, ValueEnum};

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
    /// Judge one tool call a harness's hook is about to run; the hook's stdin
    /// in, the harness's own answer out.
    Guard(GuardArgs),
    /// Run one headless harness over ACP and serve its driver socket.
    Agent(AgentArgs),
    /// Hand work to a driver worker through the running host, as a lead.
    A2a(A2aArgs),
    /// Install, remove, or inspect Redil's bundled agent skills across harnesses.
    Skills(SkillsArgs),
}

#[derive(Debug, Args)]
struct GuardArgs {
    /// The harness whose hook is calling.
    #[arg(long, value_enum)]
    harness: GuardHarness,
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum GuardHarness {
    Claude,
    Codex,
    Hermes,
    Antigravity,
}

impl GuardHarness {
    fn harness(self) -> at_proto::Harness {
        match self {
            Self::Claude => at_proto::Harness::Claude,
            Self::Codex => at_proto::Harness::Codex,
            Self::Hermes => at_proto::Harness::Hermes,
            Self::Antigravity => at_proto::Harness::Antigravity,
        }
    }
}

/// How long `wait` waits when not told.
const WAIT_TIMEOUT_S: u64 = 540;

#[derive(Debug, Args)]
struct A2aArgs {
    /// The host's lead socket, instead of $XDG_RUNTIME_DIR/redil/a2a.sock.
    #[arg(long, global = true)]
    socket: Option<PathBuf>,
    #[command(subcommand)]
    op: A2aCommand,
}

#[derive(Debug, Subcommand)]
enum A2aCommand {
    #[command(flatten)]
    Ask(A2aOp),
    /// What leads and driver workers did, from the host's event log; needs no running host.
    Log(A2aLogArgs),
    /// A read-only web view of agent-to-agent messages, on 127.0.0.1 only.
    Dashboard(A2aDashboardArgs),
}

#[derive(Debug, Args)]
struct A2aDashboardArgs {
    /// The loopback port to serve on. Env: AT_DASHBOARD_PORT.
    #[arg(long, env = "AT_DASHBOARD_PORT", default_value_t = 7464)]
    port: u16,
    /// The local Board to read threads from, e.g. http://127.0.0.1:4100/api/board;
    /// without it the page shows the event log alone.
    #[arg(long = "board-url", env = "BOARD_URL", value_name = "URL")]
    board_url: Option<String>,
    /// The log to read, instead of $XDG_STATE_HOME/redil/a2a.jsonl.
    #[arg(long)]
    file: Option<PathBuf>,
}

#[derive(Debug, Args)]
struct A2aLogArgs {
    /// Only what happened this long back, as 90s, 30m, 24h or 7d.
    #[arg(long, value_parser = a2a_log::parse_since)]
    since: Option<Duration>,
    /// The summary as JSON.
    #[arg(long)]
    json: bool,
    /// The log to read, instead of $XDG_STATE_HOME/redil/a2a.jsonl.
    #[arg(long)]
    file: Option<PathBuf>,
}

#[derive(Debug, Subcommand)]
enum A2aOp {
    /// Create a task for a worker (a profile, or `new`) and, with --wait, wait on it.
    Send {
        to: String,
        #[arg(allow_hyphen_values = true)]
        text: String,
        /// Seconds to wait for the worker's reply.
        #[arg(long)]
        wait: Option<u64>,
        /// The lead it is from. Env: BOARD_PROFILE.
        #[arg(long = "as", value_name = "PROFILE")]
        from: Option<String>,
    },
    /// The task as it stands.
    Get { task: String },
    /// Wait for the task to end or ask a question.
    Wait {
        task: String,
        #[arg(long, default_value_t = WAIT_TIMEOUT_S)]
        timeout: u64,
    },
    /// Cancel the task.
    Cancel {
        task: String,
        /// Who cancels it. Env: BOARD_PROFILE.
        #[arg(long = "as", value_name = "PROFILE")]
        from: Option<String>,
    },
    /// List open goals in this channel to find related work.
    Goals {
        /// Filter goals by id, title, or lead profile.
        #[arg(long)]
        query: Option<String>,
        /// The lead asking. Env: BOARD_PROFILE.
        #[arg(long = "as", value_name = "PROFILE")]
        from: Option<String>,
    },
    /// Link this lead's goal with another open goal in the same channel.
    Link {
        /// The other goal's id.
        goal: String,
        /// Optional note explaining why the goals are linked.
        #[arg(long)]
        reason: Option<String>,
        /// The lead linking its goal. Env: BOARD_PROFILE.
        #[arg(long = "as", value_name = "PROFILE")]
        from: Option<String>,
    },
    /// Remove the link between this lead's goal and another goal.
    Unlink {
        /// The other goal's id.
        goal: String,
        /// The lead unlinking its goal. Env: BOARD_PROFILE.
        #[arg(long = "as", value_name = "PROFILE")]
        from: Option<String>,
    },
}

impl A2aOp {
    /// The request, with `--as` falling back to `board_profile`
    /// (`$BOARD_PROFILE`); `Err` when a send or cancel has neither.
    fn request(self, board_profile: Option<String>) -> Result<LeadRequest, clap::Error> {
        let from = |given: Option<String>| {
            given.or(board_profile).filter(|from| !from.is_empty()).ok_or_else(|| {
                Cli::command().error(clap::error::ErrorKind::MissingRequiredArgument, "--as <PROFILE> is required when $BOARD_PROFILE is not set")
            })
        };
        Ok(match self {
            A2aOp::Send { to, text, wait, from: given } => LeadRequest::Send { from: from(given)?, to, text, wait_s: wait },
            A2aOp::Get { task } => LeadRequest::Get { task: TaskId(task) },
            A2aOp::Wait { task, timeout } => LeadRequest::Wait { task: TaskId(task), timeout_s: timeout },
            A2aOp::Cancel { task, from: given } => LeadRequest::Cancel { from: from(given)?, task: TaskId(task) },
            A2aOp::Goals { query, from: given } => LeadRequest::Goals { from: from(given)?, query },
            A2aOp::Link { goal, reason, from: given } => LeadRequest::Link { from: from(given)?, goal: TaskId(goal), reason },
            A2aOp::Unlink { goal, from: given } => LeadRequest::Unlink { from: from(given)?, goal: TaskId(goal) },
        })
    }
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum HarnessArg {
    Hermes,
    Agy,
    Codex,
    Claude,
}

impl HarnessArg {
    fn agent(self) -> &'static str {
        match self {
            Self::Hermes => "hermes",
            Self::Agy => "agy",
            Self::Codex => "codex",
            Self::Claude => "claude",
        }
    }
}

#[derive(Debug, Args)]
struct SkillsArgs {
    /// Limit to specific harness(es); defaults to every supported harness.
    #[arg(long = "harness", value_enum, global = true)]
    harnesses: Vec<HarnessArg>,
    /// Override Hermes's home directory (defaults to $HERMES_HOME or ~/.hermes).
    #[arg(long = "hermes-home", value_name = "DIR", global = true)]
    hermes_home: Option<PathBuf>,
    #[command(subcommand)]
    op: SkillsCommand,
}

#[derive(Debug, Subcommand)]
enum SkillsCommand {
    /// Install Redil's bundled skills into each selected harness.
    Install,
    /// Remove Redil's bundled skills from each selected harness.
    Remove,
    /// Show whether Redil's bundled skills are installed for each selected harness.
    Status,
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum AccessArg {
    Ask,
    Branch,
    Full,
}

impl AccessArg {
    fn access(self) -> at_proto::Access {
        match self {
            Self::Ask => at_proto::Access::Ask,
            Self::Branch => at_proto::Access::Branch,
            Self::Full => at_proto::Access::Full,
        }
    }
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
    /// Session or thread id to resume instead of opening a new one.
    #[arg(long)]
    resume: Option<String>,
    /// Goal access preset for bindings that set access on the wire (Codex).
    #[arg(long, value_enum)]
    access: Option<AccessArg>,
    /// Hold the harness to reading: it answers and changes nothing.
    #[arg(long = "read-only", conflicts_with = "access")]
    read_only: bool,
    /// An argument for the harness, as `--harness-arg=--yolo`.
    #[arg(long = "harness-arg", allow_hyphen_values = true)]
    harness_args: Vec<String>,
    /// Harness command, instead of the binding's default.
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
    /// Run a channel's configured workers as headless `redil agent`
    /// drivers the host hands tasks to; `false` (or `0`) starts them as TUIs
    /// the board rings. Env: AT_DRIVER_WORKERS.
    #[arg(
        long = "driver-workers",
        env = "AT_DRIVER_WORKERS",
        value_name = "BOOL",
        default_value_t = true,
        action = clap::ArgAction::Set,
        value_parser = clap::builder::BoolishValueParser::new()
    )]
    driver_workers: bool,
    /// Comma-separated worker harnesses to run as headless drivers when
    /// `--driver-workers` is on. Accepts hermes, agy, codex and claude
    /// (default: `hermes,codex`). Env: AT_DRIVER_KINDS.
    #[arg(
        long = "driver-kinds",
        env = "AT_DRIVER_KINDS",
        value_name = "KINDS",
        default_value = "hermes,codex"
    )]
    driver_kinds: serve::DriverKinds,
    /// Where leads reach this host with `redil a2a`, instead of
    /// $XDG_RUNTIME_DIR/redil/a2a.sock.
    #[arg(long)]
    a2a_socket: Option<PathBuf>,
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
    /// osewa or SSH server address to put in the code.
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
    /// Pair over post-quantum SSH instead of osewa.
    #[arg(long)]
    ssh: bool,
    /// SSH port to put in the pairing code (default 22).
    #[arg(long)]
    ssh_port: Option<u16>,
    /// SSH username to put in the pairing code (default $USER).
    #[arg(long)]
    ssh_user: Option<String>,
    /// Path to the SSH host public key to pin (default /etc/ssh/ssh_host_ed25519_key.pub).
    #[arg(long)]
    ssh_host_key: Option<PathBuf>,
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
                driver_workers: args.driver_workers,
                driver_kinds: args.driver_kinds,
                a2a_socket: args.a2a_socket,
            }))
        }
        Command::Pair(args) => {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
            runtime.block_on(pair::run(pair::PairOptions {
                addr: args.addr,
                pair_url: args.pair_url,
                host: args.host,
                mint_socket: args.mint_socket,
                ssh: args.ssh,
                ssh_port: args.ssh_port,
                ssh_user: args.ssh_user,
                ssh_host_key: args.ssh_host_key,
            }))
        }
        Command::Guard(args) => {
            let mut payload = String::new();
            let read = std::io::Read::read_to_string(&mut std::io::stdin(), &mut payload);
            let answer = match read {
                Ok(_) => guard::run(&args.harness.harness(), &payload, &|name| std::env::var(name).ok(), &guard::GitCheckout),
                Err(e) => at_harness::guard::HookAnswer::exit_two(&format!("Refused: the guard could not read the hook's input ({e}). Tell the person.")),
            };
            print!("{}", answer.stdout);
            eprint!("{}", answer.stderr);
            std::process::exit(answer.exit);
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
                    HarnessArg::Codex => Harness::Codex,
                    HarnessArg::Claude => Harness::Claude,
                },
                socket: args.socket,
                cwd: args.cwd,
                model: args.model,
                resume: args.resume,
                command: args.command,
                harness_args: args.harness_args,
                task_file: std::env::var_os(at_harness::guard::ENV_TASK_FILE).filter(|path| !path.is_empty()).map(PathBuf::from),
                access: args.access.map(AccessArg::access),
                read_only: args.read_only,
            }))
        }
        Command::A2a(args) => {
            let op = match args.op {
                A2aCommand::Ask(op) => op,
                A2aCommand::Log(log) => {
                    let path = match log.file {
                        Some(path) => path,
                        None => a2a_events::default_path()?,
                    };
                    print!("{}", a2a_log::report(&path, log.since, log.json, a2a_events::now_ms())?);
                    return Ok(());
                }
                A2aCommand::Dashboard(dashboard) => {
                    let file = match dashboard.file {
                        Some(path) => path,
                        None => a2a_events::default_path()?,
                    };
                    let config = a2a_dashboard::Config { port: dashboard.port, board_url: dashboard.board_url, file };
                    let runtime = tokio::runtime::Builder::new_multi_thread().enable_all().build()?;
                    return runtime.block_on(a2a_dashboard::run(config));
                }
            };
            let request = match op.request(std::env::var("BOARD_PROFILE").ok()) {
                Ok(request) => request,
                Err(usage) => usage.exit(),
            };
            let socket = match args.socket {
                Some(socket) => socket,
                None => lead::socket_path()?,
            };
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
            match runtime.block_on(lead::call(&socket, &request))? {
                LeadReply::Task(view) => {
                    println!("{}", lead::render(&view));
                    Ok(())
                }
                LeadReply::Created { task } => {
                    println!("task {} submitted", task.0);
                    Ok(())
                }
                LeadReply::Goals { goals } => {
                    println!("{}", lead::render_goals(&goals));
                    Ok(())
                }
                LeadReply::Linked { goal, linked } => {
                    println!("{}", lead::render_linked(&goal, &linked));
                    Ok(())
                }
                LeadReply::Error { reason } => {
                    eprintln!("redil a2a: {reason}");
                    std::process::exit(1)
                }
            }
        }
        Command::Skills(args) => {
            let roots = skills::SkillRoots::discover(args.hermes_home.as_deref())
                .ok_or_else(|| anyhow::anyhow!("HOME is not set"))?;
            let only: Vec<&str> = args.harnesses.iter().copied().map(HarnessArg::agent).collect();
            let harnesses = skills::select(&only);
            match args.op {
                SkillsCommand::Install => {
                    for outcome in skills::install(&roots, &harnesses)? {
                        println!("installed {} for {} ({})", outcome.installed.join(", "), outcome.agent, outcome.dir.display());
                    }
                    Ok(())
                }
                SkillsCommand::Remove => {
                    for outcome in skills::remove(&roots, &harnesses)? {
                        if outcome.removed.is_empty() {
                            println!("nothing to remove for {} ({})", outcome.agent, outcome.dir.display());
                        } else {
                            println!("removed {} for {} ({})", outcome.removed.join(", "), outcome.agent, outcome.dir.display());
                        }
                    }
                    Ok(())
                }
                SkillsCommand::Status => {
                    for outcome in skills::status(&roots, &harnesses) {
                        let summary: Vec<String> = outcome
                            .skills
                            .iter()
                            .map(|(name, state)| format!("{name}={}", state.label()))
                            .collect();
                        println!("{:<6} {} ({})", outcome.agent, summary.join(", "), outcome.dir.display());
                    }
                    Ok(())
                }
            }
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
    fn serve_args_default_to_driver_workers() {
        assert!(serve(&[]).expect("the flags parse").driver_workers);
        assert!(serve(&["--driver-workers=true"]).expect("the flags parse").driver_workers);
    }

    #[test]
    fn driver_workers_false_turns_them_off() {
        assert!(!serve(&["--driver-workers=false"]).expect("the flags parse").driver_workers);
        assert!(!serve(&["--driver-workers=0"]).expect("the flags parse").driver_workers);
    }

    #[test]
    fn serve_args_default_to_hermes_and_codex() {
        let kinds = serve(&[]).expect("the flags parse").driver_kinds;
        assert!(kinds.has("hermes") && kinds.has("codex"));
        assert!(!kinds.has("claude") && !kinds.has("agy"));
        let widened = serve(&["--driver-kinds", "hermes,codex,claude"]).expect("widened").driver_kinds;
        assert!(widened.has("claude"));
        assert!(serve(&["--driver-kinds", "bogus"]).is_err());
    }

    #[test]
    fn driver_kinds_env_is_read() {
        let cmd = Cli::command();
        let serve_cmd = cmd.find_subcommand("serve").expect("serve subcommand");
        let arg = serve_cmd.get_arguments().find(|a| a.get_id() == "driver_kinds").expect("driver_kinds arg");
        assert_eq!(arg.get_env(), Some(std::ffi::OsStr::new("AT_DRIVER_KINDS")));
    }

    #[test]
    fn hermes_home_flags_name_a_home_and_its_lock_directory() {
        let own = home_of(&["--hermes-home", "/srv/h", "--hermes-gateway-lock-dir", "/srv/l"]).expect("a core home is taken");
        assert_eq!(own, Some(hc::HermesHome { home: "/srv/h".into(), lock_dir: "/srv/l".into() }));
        assert_eq!(home_of(&[]).expect("no flags are fine"), None);
    }

    #[test]
    fn skills_subcommands_parse_with_optional_harness_and_hermes_home() {
        let parsed = Cli::try_parse_from([
            "redil",
            "skills",
            "install",
            "--harness",
            "claude",
            "--harness",
            "agy",
            "--hermes-home",
            "/srv/hermes-board",
        ])
        .expect("skills install parses");
        match parsed.command {
            Command::Skills(args) => {
                assert!(matches!(args.op, SkillsCommand::Install));
                assert_eq!(args.harnesses.iter().map(|h| h.agent()).collect::<Vec<_>>(), vec!["claude", "agy"]);
                assert_eq!(args.hermes_home, Some(PathBuf::from("/srv/hermes-board")));
            }
            _ => panic!("expected skills command"),
        }
        let remove = Cli::try_parse_from(["redil", "skills", "remove"]).expect("skills remove parses");
        assert!(matches!(remove.command, Command::Skills(SkillsArgs { op: SkillsCommand::Remove, .. })));
        let status = Cli::try_parse_from(["redil", "skills", "status"]).expect("skills status parses");
        assert!(matches!(status.command, Command::Skills(SkillsArgs { op: SkillsCommand::Status, .. })));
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

    #[test]
    fn agent_takes_harness_args_that_look_like_flags() {
        let args = agent(&["hermes", "--socket", "/s", "--cwd", "/w", "--harness-arg=--yolo"]);
        assert_eq!(args.harness_args, ["--yolo"]);
        assert!(args.command.is_empty());
    }

    #[test]
    fn agent_takes_codex_and_claude() {
        let codex = agent(&["codex", "--socket", "/s", "--cwd", "/w"]);
        assert!(matches!(codex.harness, HarnessArg::Codex));
        let claude = agent(&["claude", "--socket", "/s", "--cwd", "/w"]);
        assert!(matches!(claude.harness, HarnessArg::Claude));
    }

    fn a2a(argv: &[&str]) -> A2aArgs {
        let argv = ["redil", "a2a"].into_iter().chain(argv.iter().copied());
        match Cli::try_parse_from(argv).expect("the flags parse").command {
            Command::A2a(args) => args,
            _ => unreachable!("the argv names a2a"),
        }
    }

    fn task(id: &str) -> TaskId {
        TaskId(id.into())
    }

    fn op(args: A2aArgs) -> A2aOp {
        match args.op {
            A2aCommand::Ask(op) => op,
            A2aCommand::Log(_) | A2aCommand::Dashboard(_) => unreachable!("the argv names a request"),
        }
    }

    #[test]
    fn a2a_send_takes_a_worker_a_text_a_wait_and_who_it_is_from() {
        let args = a2a(&["send", "new", "fix the build", "--wait", "540", "--as", "lead-1"]);
        assert_eq!(args.socket, None);
        let want = LeadRequest::Send { from: "lead-1".into(), to: "new".into(), text: "fix the build".into(), wait_s: Some(540) };
        assert_eq!(op(args).request(None).expect("a request"), want);
        let args = a2a(&["send", "hermes-2", "-x looks like a flag", "--socket", "/s/a2a.sock"]);
        assert_eq!(args.socket, Some(PathBuf::from("/s/a2a.sock")));
        assert!(Cli::try_parse_from(["redil", "a2a", "send", "new"]).is_err(), "a send needs its text");
    }

    #[test]
    fn a2a_as_defaults_to_board_profile() {
        let send = op(a2a(&["send", "hermes-2", "go"]));
        let want = LeadRequest::Send { from: "lead-1".into(), to: "hermes-2".into(), text: "go".into(), wait_s: None };
        assert_eq!(send.request(Some("lead-1".into())).expect("a request"), want);
        let error = op(a2a(&["send", "hermes-2", "go"])).request(None).expect_err("nobody to send as");
        assert_eq!(error.exit_code(), 2);
        let own = op(a2a(&["cancel", "812", "--as", "lead-2"]));
        assert_eq!(own.request(Some("lead-1".into())).expect("a request"), LeadRequest::Cancel { from: "lead-2".into(), task: task("812") });
        assert!(op(a2a(&["cancel", "812"])).request(None).is_err());
    }

    #[test]
    fn a2a_get_wait_and_cancel_name_a_task() {
        assert_eq!(op(a2a(&["get", "812"])).request(None).expect("a request"), LeadRequest::Get { task: task("812") });
        assert_eq!(op(a2a(&["wait", "812"])).request(None).expect("a request"), LeadRequest::Wait { task: task("812"), timeout_s: 540 });
        assert_eq!(
            op(a2a(&["wait", "812", "--timeout", "30"])).request(None).expect("a request"),
            LeadRequest::Wait { task: task("812"), timeout_s: 30 }
        );
        assert_eq!(
            op(a2a(&["cancel", "812"])).request(Some("lead-1".into())).expect("a request"),
            LeadRequest::Cancel { from: "lead-1".into(), task: task("812") }
        );
        assert!(Cli::try_parse_from(["redil", "a2a", "get"]).is_err());
    }

    #[test]
    fn a2a_log_takes_a_time_back_a_form_and_a_file() {
        let log = |argv: &[&str]| match a2a(argv).op {
            A2aCommand::Log(log) => log,
            A2aCommand::Ask(_) | A2aCommand::Dashboard(_) => unreachable!("the argv names log"),
        };
        let bare = log(&["log"]);
        assert_eq!((bare.since, bare.json, bare.file), (None, false, None));
        let asked = log(&["log", "--since", "24h", "--json", "--file", "/tmp/a2a.jsonl"]);
        assert_eq!((asked.since, asked.json, asked.file), (Some(Duration::from_secs(86_400)), true, Some(PathBuf::from("/tmp/a2a.jsonl"))));
        assert!(Cli::try_parse_from(["redil", "a2a", "log", "--since", "yesterday"]).is_err());
    }

    fn dashboard(argv: &[&str]) -> A2aDashboardArgs {
        match a2a(argv).op {
            A2aCommand::Dashboard(args) => args,
            A2aCommand::Ask(_) | A2aCommand::Log(_) => unreachable!("the argv names dashboard"),
        }
    }

    #[test]
    fn a2a_dashboard_takes_a_port_a_board_and_a_file() {
        let given = dashboard(&["dashboard", "--port", "7500", "--board-url", "http://127.0.0.1:4100/api/board", "--file", "/tmp/a2a.jsonl"]);
        assert_eq!(
            (given.port, given.board_url.as_deref(), given.file),
            (7500, Some("http://127.0.0.1:4100/api/board"), Some(PathBuf::from("/tmp/a2a.jsonl")))
        );
        if std::env::var_os("AT_DASHBOARD_PORT").is_none() {
            assert_eq!(dashboard(&["dashboard"]).port, 7464);
        }
        assert!(Cli::try_parse_from(["redil", "a2a", "dashboard", "--port", "70000"]).is_err(), "a port is 16 bits");
    }
}
