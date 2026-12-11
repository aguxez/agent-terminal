//! `redil setup`: bring this computer to a working host in one command.
//!
//! It looks at what is there (`Facts`), turns that into an ordered plan
//! (`plan`, pure), shows it, and carries out each step that needs doing after
//! the person agrees (or at once with `--yes`). Anything that needs `sudo`, a
//! browser or a choice only the person can make is a `Blocked` step: it is
//! printed with the exact command or link, never run. Run again, it only does
//! what is still missing, so it doubles as the check that a host is healthy.

use std::io::{BufRead, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use anyhow::{bail, Context, Result};

use crate::config::{self, RuntimeKind};
use crate::discover::{self, OSEWA_PORT};
use crate::pairing;

/// The first tailnet slot tried for pairing; the next free one up to
/// `LAST_SLOT` when it is taken.
pub const FIRST_SLOT: u16 = 8455;
const LAST_SLOT: u16 = 8465;
const UNIT_NAME: &str = "redil.service";
/// Installing osewa or herdr reveals the steps after it, so setup plans again.
const ROUNDS: usize = 4;
const OSEWA_INSTALL: &str = "curl -fsSL https://osewa.dev/install.sh | sh";
const HERDR_INSTALL: &str = "curl -fsSL https://herdr.dev/install.sh | sh";

#[derive(Debug, Clone, Default)]
pub struct SetupOptions {
    pub config: Option<PathBuf>,
    /// The herdr-core session to serve, instead of the config's or `default`.
    pub session: Option<String>,
    /// Do every step without asking.
    pub yes: bool,
    /// Show the plan and change nothing.
    pub dry_run: bool,
    /// Stop before showing a pairing code.
    pub no_pair: bool,
}

/// What a step does. Each is idempotent: run twice, the second finds it done.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    /// A command, with extra environment.
    Run { argv: Vec<String>, env: Vec<(String, String)> },
    /// Write the user unit, then reload systemd and enable and start it.
    InstallUnit { path: PathBuf, contents: String },
    /// Restart the unit, so it serves with what was just set up.
    RestartUnit,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// Already as it should be.
    Ok(String),
    /// Something to do; the text says what, in plain words.
    Do(String, Action),
    /// Something only the person can do; nothing after it is planned.
    Blocked(String),
    /// Worth knowing, not in the way.
    Note(String),
}

/// What is on this computer now. Gathered by `look`; everything in it is a
/// plain value so `plan` can be tested without a machine.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Facts {
    pub tailnet_ip: Option<Ipv4Addr>,
    pub osewa_bin: Option<PathBuf>,
    pub osewa_listening: bool,
    pub runtime: RuntimeKind,
    pub session: String,
    pub hc_bin: Option<PathBuf>,
    pub core_running: bool,
    pub pair_port: u16,
    pub pair_url: Option<String>,
    /// Tailnet ports `tailscale serve` already publishes.
    pub published_ports: Vec<u16>,
    pub systemd: bool,
    pub unit_path: PathBuf,
    pub unit_now: Option<String>,
    pub unit_wanted: String,
    pub host_running: bool,
    pub linger: bool,
}

/// The steps that bring `facts` to a working host, in order. A `Blocked` step
/// ends the plan, and so does installing osewa or herdr: what follows depends
/// on them, so `run` plans again once they are there.
pub fn plan(facts: &Facts) -> Vec<Step> {
    let mut steps = Vec::new();
    let mut changed = false;

    let Some(ip) = facts.tailnet_ip else {
        steps.push(Step::Blocked(
            "Tailscale is not running or not signed in on this computer. Install it from https://tailscale.com/download, run `sudo tailscale up` and sign in, then run `redil setup` again.".into(),
        ));
        return steps;
    };
    steps.push(Step::Ok(format!("Tailscale is up at {ip}")));

    match &facts.osewa_bin {
        None => {
            steps.push(Step::Do(format!("Install osewa, the encrypted link to the phone ({OSEWA_INSTALL})"), shell(OSEWA_INSTALL)));
            return steps;
        }
        Some(bin) if !facts.osewa_listening => {
            let listen = format!("{ip}:{OSEWA_PORT}");
            steps.push(Step::Do(
                format!("Run osewa as a background service on {listen}, the Tailscale address only"),
                Action::Run { argv: vec![bin.display().to_string(), "service".into(), "install".into(), "--listen".into(), listen], env: Vec::new() },
            ));
            changed = true;
        }
        Some(_) => steps.push(Step::Ok(format!("osewa is listening on {ip}:{OSEWA_PORT}"))),
    }

    if facts.runtime == RuntimeKind::Core {
        match &facts.hc_bin {
            None => {
                steps.push(Step::Do(format!("Install herdr and herdr-core, where the agents run ({HERDR_INSTALL})"), shell(HERDR_INSTALL)));
                    return steps;
            }
            Some(hc) if !facts.core_running => {
                steps.push(Step::Do(
                    format!("Start the herdr-core session `{}`", facts.session),
                    Action::Run {
                        argv: vec![hc.display().to_string(), "server".into(), "start".into()],
                        env: vec![("HC_SESSION".into(), facts.session.clone())],
                    },
                ));
                changed = true;
            }
            Some(_) => steps.push(Step::Ok(format!("herdr-core session `{}` is running", facts.session))),
        }
    }

    match &facts.pair_url {
        Some(url) => steps.push(Step::Ok(format!("pairing is published at {url}"))),
        None => {
            let Some(slot) = free_slot(&facts.published_ports) else {
                steps.push(Step::Blocked(format!(
                    "every Tailscale port from {FIRST_SLOT} to {LAST_SLOT} is taken; publish pairing yourself with `tailscale serve --bg --https=<port> http://127.0.0.1:{}`",
                    facts.pair_port
                )));
                return steps;
            };
            steps.push(Step::Do(
                format!("Publish pairing on Tailscale port {slot}, reachable only from your own devices"),
                Action::Run {
                    argv: vec!["tailscale".into(), "serve".into(), "--bg".into(), format!("--https={slot}"), format!("http://127.0.0.1:{}", facts.pair_port)],
                    env: Vec::new(),
                },
            ));
        }
    }

    if !facts.systemd {
        if !facts.host_running {
            steps.push(Step::Blocked(
                "this computer has no systemd user manager, so Redil cannot run itself in the background yet: start `redil serve` in a terminal that stays open, then run `redil setup` again".into(),
            ));
            return steps;
        }
        steps.push(Step::Ok("Redil is running".into()));
        return steps;
    }
    let unit_matches = facts.unit_now.as_deref() == Some(facts.unit_wanted.as_str());
    if !unit_matches {
        let what = if facts.unit_now.is_some() { "Update" } else { "Install" };
        steps.push(Step::Do(
            format!("{what} the background service {} and start it", facts.unit_path.display()),
            Action::InstallUnit { path: facts.unit_path.clone(), contents: facts.unit_wanted.clone() },
        ));
    } else if !facts.host_running {
        steps.push(Step::Do("Start the background service".into(), Action::RestartUnit));
    } else if changed {
        steps.push(Step::Do("Restart the background service so it uses what was just set up".into(), Action::RestartUnit));
    } else {
        steps.push(Step::Ok("Redil is running as a background service".into()));
    }
    if !facts.linger {
        steps.push(Step::Note(
            "Redil stops when you log out of this computer. To keep it running, run `sudo loginctl enable-linger $USER` once.".into(),
        ));
    }
    steps
}

/// The first tailnet slot from `FIRST_SLOT` up that nothing publishes yet.
pub fn free_slot(published: &[u16]) -> Option<u16> {
    (FIRST_SLOT..=LAST_SLOT).find(|slot| !published.contains(slot))
}

/// The user unit `setup` installs: `serve` with no flags but the session it
/// was asked for, so the config stays the one place settings live.
pub fn unit(exe: &Path, runtime: RuntimeKind, session: &str, session_flag: bool) -> String {
    let mut text = String::from(
        "# Written by `redil setup`; run it again after changing this computer's setup.\n[Unit]\nDescription=Redil host\nAfter=network-online.target\n\n[Service]\nEnvironment=PATH=%h/.local/bin:/usr/local/bin:/usr/bin:/bin\n",
    );
    if runtime == RuntimeKind::Core {
        text.push_str(&format!("Environment=HC_SESSION={session}\nExecStartPre=-/usr/bin/env hc server start\n"));
    }
    let flag = if session_flag { format!(" --session {session}") } else { String::new() };
    text.push_str(&format!("ExecStart={} serve{flag}\nRestart=on-failure\nRestartSec=2\n\n[Install]\nWantedBy=default.target\n", exe.display()));
    text
}

fn shell(command: &str) -> Action {
    Action::Run { argv: vec!["sh".into(), "-c".into(), command.into()], env: Vec::new() }
}

pub async fn run(options: SetupOptions) -> Result<()> {
    let cfg = config::load(options.config.as_deref())?;
    let mut shown: Vec<Step> = Vec::new();
    for round in 0..ROUNDS {
        let mut facts = look(&cfg, &options).await?;
        if round > 0 && facts.systemd {
            for _ in 0..20 {
                if facts.host_running {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(500)).await;
                facts = look(&cfg, &options).await?;
            }
        }
        let steps = plan(&facts);
        let fresh: Vec<Step> = steps.iter().filter(|step| !shown.contains(step)).cloned().collect();
        show(&fresh);
        shown.extend(fresh);
        if steps.iter().any(|step| matches!(step, Step::Blocked(_))) {
            bail!("setup needs you for the step marked ✗");
        }
        let todo: Vec<(String, Action)> = steps
            .into_iter()
            .filter_map(|step| match step {
                Step::Do(what, action) => Some((what, action)),
                _ => None,
            })
            .collect();
        if todo.is_empty() {
            return finish(cfg, &options).await;
        }
        if options.dry_run {
            println!("\n(dry run: nothing was changed; steps after these show once they are done)");
            return Ok(());
        }
        for (what, action) in todo {
            if !options.yes && !confirm(&what)? {
                bail!("stopped before: {what}");
            }
            perform(&action).with_context(|| what.clone())?;
        }
    }
    bail!("setup did not settle after {ROUNDS} rounds; run `redil setup --dry-run` to see what is left")
}

async fn finish(cfg: config::Config, options: &SetupOptions) -> Result<()> {
    println!("\nThis computer is a Redil host.");
    if options.no_pair {
        println!("Run `redil pair` to pair a phone.");
        return Ok(());
    }
    println!("Scan this code from the Redil app's Connect screen (it expires in two minutes):\n");
    crate::pair::run(crate::pair::PairOptions {
        addr: cfg.addr,
        pair_url: cfg.pair_url,
        host: cfg.host_name,
        mint_socket: cfg.mint_socket,
        ssh: false,
        ssh_port: None,
        ssh_user: None,
        ssh_host_key: None,
    })
    .await
}

fn show(steps: &[Step]) {
    for step in steps {
        match step {
            Step::Ok(text) => println!("  ✓ {text}"),
            Step::Do(text, _) => println!("  → {text}"),
            Step::Blocked(text) => println!("  ✗ {text}"),
            Step::Note(text) => println!("  · {text}"),
        }
    }
}

fn confirm(what: &str) -> Result<bool> {
    print!("{what}? [Y/n] ");
    std::io::stdout().flush()?;
    let mut answer = String::new();
    std::io::stdin().lock().read_line(&mut answer)?;
    Ok(matches!(answer.trim().to_ascii_lowercase().as_str(), "" | "y" | "yes"))
}

fn perform(action: &Action) -> Result<()> {
    match action {
        Action::Run { argv, env } => run_command(argv, env),
        Action::InstallUnit { path, contents } => {
            if let Some(dir) = path.parent() {
                std::fs::create_dir_all(dir).with_context(|| format!("creating {}", dir.display()))?;
            }
            std::fs::write(path, contents).with_context(|| format!("writing {}", path.display()))?;
            systemctl(&["daemon-reload"])?;
            systemctl(&["enable", UNIT_NAME])?;
            systemctl(&["restart", UNIT_NAME])
        }
        Action::RestartUnit => systemctl(&["restart", UNIT_NAME]),
    }
}

fn systemctl(args: &[&str]) -> Result<()> {
    let argv: Vec<String> = ["systemctl", "--user"].iter().chain(args).map(|s| (*s).to_owned()).collect();
    run_command(&argv, &[])
}

fn run_command(argv: &[String], env: &[(String, String)]) -> Result<()> {
    let Some((program, args)) = argv.split_first() else { bail!("an empty command") };
    let output = Command::new(program).args(args).envs(env.iter().cloned()).output().with_context(|| format!("running {program}"))?;
    if output.status.success() {
        return Ok(());
    }
    let said = format!("{}{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
    let hint = if program == "tailscale" && said.contains("ccess denied") {
        "\nLet your user manage Tailscale once with `sudo tailscale set --operator=$USER`, then run `redil setup` again."
    } else if program == "tailscale" && said.to_ascii_lowercase().contains("https") {
        "\nTurn on HTTPS Certificates at https://login.tailscale.com/admin/dns, then run `redil setup` again."
    } else {
        ""
    };
    bail!("`{}` failed:\n{}{hint}", argv.join(" "), said.trim())
}

/// Read this computer: only reads, so `--dry-run` changes nothing.
async fn look(cfg: &config::Config, options: &SetupOptions) -> Result<Facts> {
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let session = options.session.clone().or_else(|| cfg.session.clone()).unwrap_or_else(|| "default".to_owned());
    let runtime = cfg.runtime.unwrap_or(RuntimeKind::Core);
    let pair_port = cfg.pair_port.unwrap_or(at_proto::PAIR_PORT);
    let tailnet_ip = discover::this_tailnet_ip();
    let osewa_bin = cfg.osewa_bin.clone().filter(|path| path.is_file()).or_else(|| find_program("osewa", home.as_deref()));
    let osewa_listening = tailnet_ip.is_some_and(|ip| TcpStream::connect_timeout(&SocketAddr::from((ip, OSEWA_PORT)), Duration::from_secs(1)).is_ok());
    let hc_bin = find_program("hc", home.as_deref());
    let core_running = cfg.socket.clone().or_else(|| crate::hc::socket_path(&session).ok()).is_some_and(|socket| std::os::unix::net::UnixStream::connect(socket).is_ok());
    let status = discover::serve_status();
    let pair_url = status.as_deref().and_then(|json| discover::published_pair_url(json, pair_port));
    let published_ports = status.as_deref().map(discover::published_ports).unwrap_or_default();
    let systemd = Command::new("systemctl").args(["--user", "show-environment"]).output().is_ok_and(|out| out.status.success());
    let config_home = std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).or_else(|| home.as_ref().map(|h| h.join(".config"))).unwrap_or_default();
    let unit_path = config_home.join("systemd/user").join(UNIT_NAME);
    let unit_now = std::fs::read_to_string(&unit_path).ok();
    let exe = std::env::current_exe().context("finding this redil")?;
    let unit_wanted = unit(&exe, runtime, &session, options.session.is_some());
    let host_running = host_running(cfg).await;
    let linger = std::env::var("USER").ok().is_some_and(|user| {
        Command::new("loginctl").args(["show-user", &user, "--property=Linger"]).output().is_ok_and(|out| String::from_utf8_lossy(&out.stdout).trim() == "Linger=yes")
    });
    Ok(Facts {
        tailnet_ip,
        osewa_bin,
        osewa_listening,
        runtime,
        session,
        hc_bin,
        core_running,
        pair_port,
        pair_url,
        published_ports,
        systemd,
        unit_path,
        unit_now,
        unit_wanted,
        host_running,
        linger,
    })
}

async fn host_running(cfg: &config::Config) -> bool {
    let socket = match &cfg.mint_socket {
        Some(socket) => socket.clone(),
        None => match pairing::mint_socket_path() {
            Ok(socket) => socket,
            Err(_) => return false,
        },
    };
    tokio::time::timeout(Duration::from_secs(2), pairing::who_from(&socket)).await.is_ok_and(|who| who.is_ok())
}

/// `name` on `PATH`, or in `~/.local/bin`, where the installers put it.
fn find_program(name: &str, home: Option<&Path>) -> Option<PathBuf> {
    let on_path = std::env::var_os("PATH").into_iter().flat_map(|path| std::env::split_paths(&path).collect::<Vec<_>>());
    let local = home.map(|h| h.join(".local/bin"));
    on_path.chain(local).map(|dir| dir.join(name)).find(|path| path.is_file())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn healthy() -> Facts {
        let wanted = unit(Path::new("/home/u/.local/bin/redil"), RuntimeKind::Core, "default", false);
        Facts {
            tailnet_ip: Some(Ipv4Addr::new(100, 64, 0, 1)),
            osewa_bin: Some("/home/u/.local/bin/osewa".into()),
            osewa_listening: true,
            runtime: RuntimeKind::Core,
            session: "default".into(),
            hc_bin: Some("/home/u/.local/bin/hc".into()),
            core_running: true,
            pair_port: 7462,
            pair_url: Some("https://box.ts.net:8455/pair".into()),
            published_ports: vec![8455],
            systemd: true,
            unit_path: "/home/u/.config/systemd/user/redil.service".into(),
            unit_now: Some(wanted.clone()),
            unit_wanted: wanted,
            host_running: true,
            linger: true,
        }
    }

    fn todo(steps: &[Step]) -> Vec<&Action> {
        steps.iter().filter_map(|step| if let Step::Do(_, action) = step { Some(action) } else { None }).collect()
    }

    #[test]
    fn a_healthy_host_needs_nothing() {
        let steps = plan(&healthy());
        assert!(steps.iter().all(|step| matches!(step, Step::Ok(_))), "{steps:?}");
    }

    #[test]
    fn no_tailscale_stops_everything_and_says_how() {
        let steps = plan(&Facts { tailnet_ip: None, ..healthy() });
        assert_eq!(steps.len(), 1);
        assert!(matches!(&steps[0], Step::Blocked(text) if text.contains("sudo tailscale up")), "{steps:?}");
    }

    #[test]
    fn a_missing_osewa_is_installed_and_nothing_after_is_guessed() {
        let steps = plan(&Facts { osewa_bin: None, osewa_listening: false, ..healthy() });
        assert_eq!(todo(&steps), vec![&shell(OSEWA_INSTALL)]);
    }

    #[test]
    fn osewa_listens_on_the_tailnet_address_only_and_the_host_restarts_after() {
        let steps = plan(&Facts { osewa_listening: false, ..healthy() });
        let argv = vec!["/home/u/.local/bin/osewa".to_owned(), "service".into(), "install".into(), "--listen".into(), "100.64.0.1:7322".into()];
        assert_eq!(todo(&steps), vec![&Action::Run { argv, env: Vec::new() }, &Action::RestartUnit]);
    }

    #[test]
    fn the_core_session_is_started_by_name() {
        let steps = plan(&Facts { core_running: false, ..healthy() });
        let start = Action::Run {
            argv: vec!["/home/u/.local/bin/hc".into(), "server".into(), "start".into()],
            env: vec![("HC_SESSION".into(), "default".into())],
        };
        assert_eq!(todo(&steps)[0], &start);
    }

    #[test]
    fn a_tui_host_needs_no_herdr_core() {
        let steps = plan(&Facts { runtime: RuntimeKind::Tui, hc_bin: None, core_running: false, ..healthy() });
        assert!(todo(&steps).is_empty(), "{steps:?}");
    }

    #[test]
    fn pairing_is_published_on_the_first_free_slot() {
        let steps = plan(&Facts { pair_url: None, published_ports: vec![443, 8455, 8456], ..healthy() });
        let argv: Vec<String> = ["tailscale", "serve", "--bg", "--https=8457", "http://127.0.0.1:7462"].map(String::from).to_vec();
        assert_eq!(todo(&steps), vec![&Action::Run { argv, env: Vec::new() }]);
        assert_eq!(free_slot(&(FIRST_SLOT..=LAST_SLOT).collect::<Vec<_>>()), None);
    }

    #[test]
    fn the_service_is_installed_updated_or_started() {
        let fresh = plan(&Facts { unit_now: None, host_running: false, ..healthy() });
        assert!(matches!(todo(&fresh)[..], [Action::InstallUnit { .. }]), "{fresh:?}");
        let stale = plan(&Facts { unit_now: Some("old".into()), ..healthy() });
        assert!(matches!(&stale.last(), Some(Step::Do(text, Action::InstallUnit { .. })) if text.starts_with("Update")), "{stale:?}");
        let stopped = plan(&Facts { host_running: false, ..healthy() });
        assert_eq!(todo(&stopped), vec![&Action::RestartUnit]);
    }

    #[test]
    fn without_systemd_the_person_runs_serve() {
        let steps = plan(&Facts { systemd: false, host_running: false, ..healthy() });
        assert!(matches!(steps.last(), Some(Step::Blocked(text)) if text.contains("redil serve")), "{steps:?}");
        let running = plan(&Facts { systemd: false, ..healthy() });
        assert!(todo(&running).is_empty());
    }

    #[test]
    fn linger_is_a_note_with_the_command() {
        let steps = plan(&Facts { linger: false, ..healthy() });
        assert!(steps.iter().any(|step| matches!(step, Step::Note(text) if text.contains("enable-linger"))), "{steps:?}");
        assert!(todo(&steps).is_empty());
    }

    #[test]
    fn the_unit_starts_the_core_session_and_serves_with_the_config() {
        let core = unit(Path::new("/b/redil"), RuntimeKind::Core, "work", false);
        assert!(core.contains("Environment=HC_SESSION=work\nExecStartPre=-/usr/bin/env hc server start\n"), "{core}");
        assert!(core.contains("ExecStart=/b/redil serve\n"), "{core}");
        let named = unit(Path::new("/b/redil"), RuntimeKind::Core, "work", true);
        assert!(named.contains("ExecStart=/b/redil serve --session work\n"), "{named}");
        let tui = unit(Path::new("/b/redil"), RuntimeKind::Tui, "pi", false);
        assert!(!tui.contains("hc server"), "{tui}");
    }
}
