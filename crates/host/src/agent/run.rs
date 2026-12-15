//! `redil agent`: runs one headless harness over ACP and serves its driver socket.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use anyhow::{bail, Context};
use at_a2a::{decode, encode, FromDriver, ToDriver};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines, Stdout};
use tokio::net::unix::{OwnedReadHalf, OwnedWriteHalf};
use tokio::net::UnixListener;
use tokio::process::{Child, Command};
use tokio::time::timeout;

use super::binding::{self, Event, Session};
use super::driver::{Driver, Effect};
use super::osc::{self, OscState};
use super::socket::{listen, Outbox, SocketFile};
use super::transcript;

/// How long a driver whose harness exited waits for a host to collect what it still holds.
const EXIT_GRACE: Duration = Duration::from_secs(2);
/// A host that stops reading is dropped rather than stalling the harness.
const HOST_WRITE: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Harness {
    Hermes,
    Agy,
    Codex,
    Claude,
}

impl Harness {
    pub fn name(self) -> &'static str {
        match self {
            Harness::Hermes => "hermes",
            Harness::Agy => "agy",
            Harness::Codex => "codex",
            Harness::Claude => "claude",
        }
    }
}

#[derive(Debug, Clone)]
pub struct AgentOptions {
    pub harness: Harness,
    pub socket: PathBuf,
    pub cwd: PathBuf,
    pub model: Option<String>,
    pub resume: Option<String>,
    /// Empty runs `<harness> acp`.
    pub command: Vec<String>,
    /// Put before `acp`, where the harness reads its own flags: what a goal's
    /// access asks of it (`hermes --yolo acp`; after `acp` Hermes refuses it).
    pub harness_args: Vec<String>,
    /// Where the guard reads the task this driver works on now (`AT_GUARD_TASK_FILE`).
    pub task_file: Option<PathBuf>,
    /// Goal access when started under a goal's terms (`--access <ask|branch|full>`).
    pub access: Option<at_proto::Access>,
    /// Hold the harness to reading (`--read-only`): it answers and changes nothing.
    pub read_only: bool,
}

struct Host {
    lines: Lines<BufReader<OwnedReadHalf>>,
    writer: OwnedWriteHalf,
}

impl Host {
    async fn write(&mut self, msg: &FromDriver) -> anyhow::Result<()> {
        let line = encode(msg)?;
        timeout(HOST_WRITE, self.writer.write_all(line.as_bytes()))
            .await
            .context("host stopped reading")??;
        Ok(())
    }
}

struct Loop {
    driver: Driver,
    session: Session,
    host: Option<Host>,
    outbox: Outbox,
    stdout: Stdout,
    app: String,
    task_file: Option<PathBuf>,
}

/// The error is flattened and cleaned: `main` prints it on the worker's terminal, and it can
/// carry the agent's own text.
pub async fn run(options: AgentOptions) -> anyhow::Result<()> {
    drive(options)
        .await
        .map_err(|error| anyhow::anyhow!(transcript::clean(&format!("{error:#}"))))
}

async fn drive(options: AgentOptions) -> anyhow::Result<()> {
    let app = format!("redil-agent-{}", options.harness.name());
    let mut terminal = tokio::io::stdout();
    // Starting can take seconds; the terminal reads working, not unknown, meanwhile.
    terminal
        .write_all(osc::record(OscState::Working, &app, None).as_bytes())
        .await?;
    terminal.flush().await?;
    let listener = listen(&options.socket).await?;
    let _socket = SocketFile::new(&options.socket)?;
    let mut child = spawn(&options)?;
    let (Some(stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
        kill(&mut child).await;
        bail!("the harness has no stdio pipes");
    };
    let started = match binding::start(options.harness, stdout, stdin, &options).await {
        Ok(started) => started,
        Err(error) => {
            kill(&mut child).await;
            let error = error.context(format!(
                "starting {} (its stderr is in {})",
                options.harness.name(),
                log_path(&options.socket).display()
            ));
            tell_host(&listener, transcript::clean(&format!("{error:#}"))).await;
            return Err(error);
        }
    };
    let mut state = Loop {
        driver: Driver::new(options.harness.name(), &started.id),
        session: started.session,
        host: None,
        outbox: Outbox::default(),
        stdout: terminal,
        app,
        task_file: options.task_file.clone(),
    };
    let started_effects = state.driver.started();
    state.apply(started_effects).await;
    state.serve(&listener, started.events).await;
    state.grace(&listener).await;
    kill(&mut child).await;
    Ok(())
}

/// The terminal closes with the driver, so a host waiting for `Ready` is told why.
async fn tell_host(listener: &UnixListener, reason: String) {
    let told = timeout(HOST_WRITE, async {
        let (stream, _) = listener.accept().await?;
        let (read, writer) = stream.into_split();
        let mut host = Host { lines: BufReader::new(read).lines(), writer };
        host.write(&FromDriver::Exited { reason }).await
    });
    if let Ok(Err(error)) = told.await {
        transcript::warn(&format!("could not tell the host why: {error:#}"));
    }
}

/// The harness's command line, or the given command as it is.
pub fn command_line(options: &AgentOptions) -> Vec<String> {
    binding::command_line(options)
}

/// Written whole and swapped in, so a hook reading it mid-write sees the old
/// task or the new one, never half of one.
pub fn write_task_file(path: &Path, task: &str) -> std::io::Result<()> {
    let mut staged = OsString::from(path.as_os_str());
    staged.push(".new");
    let staged = PathBuf::from(staged);
    std::fs::write(&staged, task)?;
    std::fs::rename(&staged, path)
}

fn spawn(options: &AgentOptions) -> anyhow::Result<Child> {
    let command = command_line(options);
    let Some((program, args)) = command.split_first() else {
        bail!("no harness command");
    };
    let log_path = log_path(&options.socket);
    let log = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_path)
        .with_context(|| format!("open {}", log_path.display()))?;
    Command::new(program)
        .args(args)
        .current_dir(&options.cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::from(log))
        .kill_on_drop(true)
        .spawn()
        .with_context(|| format!("spawn {program}"))
}

fn log_path(socket: &Path) -> PathBuf {
    let mut path = OsString::from(socket.as_os_str());
    path.push(".log");
    PathBuf::from(path)
}

async fn kill(child: &mut Child) {
    let _ = child.start_kill();
    let _ = timeout(EXIT_GRACE, child.wait()).await;
}

async fn next_line(host: &mut Option<Host>) -> std::io::Result<Option<String>> {
    match host {
        Some(host) => host.lines.next_line().await,
        None => std::future::pending().await,
    }
}

impl Loop {
    /// Runs until the harness exits.
    async fn serve(
        &mut self,
        listener: &UnixListener,
        mut events: tokio::sync::mpsc::Receiver<Event>,
    ) {
        loop {
            // Lines the old host already sent are read before a new host replaces it.
            tokio::select! {
                biased;
                line = next_line(&mut self.host) => match line {
                    Ok(Some(line)) => match decode::<ToDriver>(&line) {
                        Ok(msg) => {
                            if let (ToDriver::Send { task, .. }, Some(path)) = (&msg, self.task_file.as_deref()) {
                                if let Err(error) = write_task_file(path, &task.0) {
                                    transcript::warn(&format!("writing the task file {} failed: {error}", path.display()));
                                }
                            }
                            let effects = self.driver.on_host(msg);
                            self.apply(effects).await;
                        }
                        Err(error) => transcript::warn(&format!("ignored a host line: {error}")),
                    },
                    Ok(None) => self.host = None,
                    Err(error) => {
                        transcript::warn(&format!("host dropped: {error}"));
                        self.host = None;
                    }
                },
                accepted = listener.accept() => match accepted {
                    Ok((stream, _)) => self.attach(stream).await,
                    Err(error) => transcript::warn(&format!("accept failed: {error}")),
                },
                event = events.recv() => {
                    let event = event.unwrap_or_else(|| Event::Exited("the binding stopped".into()));
                    let exited = matches!(event, Event::Exited(_));
                    let effects = self.driver.on_event(event);
                    self.apply(effects).await;
                    if exited {
                        return;
                    }
                }
            }
        }
    }

    /// Gives a host a moment to connect and collect what the outbox still holds.
    async fn grace(&mut self, listener: &UnixListener) {
        if self.host.is_some() || self.outbox.is_empty() {
            return;
        }
        if let Ok(Ok((stream, _))) = timeout(EXIT_GRACE, listener.accept()).await {
            self.attach(stream).await;
        }
    }

    /// A new host replaces the old one: it gets `Ready`, then whatever was held for it.
    async fn attach(&mut self, stream: tokio::net::UnixStream) {
        let (read, writer) = stream.into_split();
        let mut host = Host {
            lines: BufReader::new(read).lines(),
            writer,
        };
        if let Err(error) = host.write(&self.driver.ready()).await {
            transcript::warn(&format!("host dropped: {error}"));
            self.host = None;
            return;
        }
        let mut held = self.outbox.drain().into_iter();
        while let Some(msg) = held.next() {
            if let Err(error) = host.write(&msg).await {
                transcript::warn(&format!("host dropped: {error}"));
                self.outbox.push(msg);
                held.for_each(|msg| self.outbox.push(msg));
                self.host = None;
                return;
            }
        }
        self.host = Some(host);
    }

    async fn apply(&mut self, effects: Vec<Effect>) {
        for effect in effects {
            match effect {
                Effect::Prompt(text) => {
                    if let Err(error) = self.session.prompt(&text).await {
                        transcript::warn(&format!("prompt failed: {error}"));
                    }
                }
                Effect::Answer { request, choice } => {
                    if let Err(error) = self.session.answer(request, &choice).await {
                        transcript::warn(&format!("answer failed: {error}"));
                    }
                }
                Effect::Decline(request) => {
                    if let Err(error) = self.session.decline(request).await {
                        transcript::warn(&format!("decline failed: {error}"));
                    }
                }
                Effect::CancelTurn => {
                    if let Err(error) = self.session.cancel().await {
                        transcript::warn(&format!("cancel failed: {error}"));
                    }
                }
                Effect::ToHost(msg) => self.send_host(msg).await,
                Effect::Osc(state, kind) => self.print(&osc::record(state, &self.app, kind)).await,
                Effect::Transcript(kind, text) => {
                    let mut line = transcript::line(kind, &text);
                    line.push('\n');
                    self.print(&line).await;
                }
            }
        }
        if let Err(error) = self.stdout.flush().await {
            transcript::warn(&format!("stdout: {error}"));
        }
    }

    async fn send_host(&mut self, msg: FromDriver) {
        let Some(host) = self.host.as_mut() else {
            self.outbox.push(msg);
            return;
        };
        if let Err(error) = host.write(&msg).await {
            transcript::warn(&format!("host dropped: {error}"));
            self.host = None;
            self.outbox.push(msg);
        }
    }

    async fn print(&mut self, text: &str) {
        if let Err(error) = self.stdout.write_all(text.as_bytes()).await {
            transcript::warn(&format!("stdout: {error}"));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn options(command: &[&str], harness_args: &[&str]) -> AgentOptions {
        AgentOptions {
            harness: Harness::Hermes,
            socket: PathBuf::from("/s"),
            cwd: PathBuf::from("/w"),
            model: None,
            resume: None,
            command: command.iter().map(|word| (*word).to_owned()).collect(),
            harness_args: harness_args.iter().map(|word| (*word).to_owned()).collect(),
            task_file: None,
            access: None,
            read_only: false,
        }
    }

    #[test]
    fn harness_args_go_before_acp() {
        assert_eq!(command_line(&options(&[], &["--yolo"])), ["hermes", "--yolo", "acp"]);
        assert_eq!(command_line(&options(&[], &[])), ["hermes", "acp"]);
    }

    #[test]
    fn a_given_command_is_run_as_it_is() {
        assert_eq!(command_line(&options(&["python3", "fake.py"], &["--yolo"])), ["python3", "fake.py"]);
    }

    #[test]
    fn the_task_file_is_replaced_whole() {
        let path = std::env::temp_dir().join(format!("redil-task-file-{}", std::process::id()));
        write_task_file(&path, "7").expect("written");
        write_task_file(&path, "8").expect("written again");
        assert_eq!(std::fs::read_to_string(&path).expect("it reads"), "8");
        let _ = std::fs::remove_file(&path);
    }
}
