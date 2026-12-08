//! `a2a.sock`: where a lead's `redil a2a` reaches the running host to hand
//! work to a driver worker, read it, wait on it or cancel it. One request per
//! connection, each on its own task, so one lead's long wait holds no other.

use std::net::Shutdown;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};
use at_a2a::{GoalInfo, LeadReply, LeadRequest, TaskId, TaskState, TaskView};
use socket2::SockRef;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::net::unix::{OwnedReadHalf, OwnedWriteHalf};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{mpsc, watch};

use crate::a2a_events::{state_word, Asked, Sink};
use crate::board::as_profile::Via;
use crate::board::channels::finished;
use crate::board::doorbell::Terminal;
use crate::board::drivers::{Drivers, LONGEST_WAIT};
use crate::board::{glue, goals, links, workers};
use crate::serve::Host;

/// `$XDG_RUNTIME_DIR/redil/a2a.sock`.
pub fn socket_path() -> Result<PathBuf> {
    let runtime = std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from).ok_or_else(|| anyhow!("XDG_RUNTIME_DIR is not set; pass --socket"))?;
    Ok(runtime.join("redil").join("a2a.sock"))
}

/// Binds the socket in a folder only this user can write, refusing to take
/// over one a live host answers on, and readable by this user only.
pub async fn bind(path: &Path) -> Result<UnixListener> {
    if let Some(parent) = path.parent().filter(|parent| !parent.as_os_str().is_empty()) {
        crate::pairing::ensure_private_dir(parent)?;
    }
    match std::fs::symlink_metadata(path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error).with_context(|| format!("checking {}", path.display())),
        Ok(metadata) => {
            use std::os::unix::fs::FileTypeExt as _;
            if !metadata.file_type().is_socket() {
                bail!("{} exists and is not a socket; refusing to replace it (pass --a2a-socket)", path.display());
            }
            match UnixStream::connect(path).await {
                Ok(_) => bail!("another redil serve is already serving {}; stop it or pass --a2a-socket", path.display()),
                // Nobody is listening: the socket file is a leftover. A reset is a listener
                // that closed while the connect was queued on it.
                Err(error) if matches!(error.kind(), std::io::ErrorKind::ConnectionRefused | std::io::ErrorKind::ConnectionReset | std::io::ErrorKind::NotFound) => {
                    std::fs::remove_file(path).with_context(|| format!("removing stale {}", path.display()))?;
                }
                Err(error) => return Err(error).with_context(|| format!("checking {}", path.display())),
            }
        }
    }
    let listener = UnixListener::bind(path).with_context(|| format!("binding {}", path.display()))?;
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).with_context(|| format!("restricting {}", path.display()))?;
    }
    Ok(listener)
}

/// How long a stopping host gives its open requests to be answered.
const STOP_WITHIN: Duration = Duration::from_secs(5);

/// How long a stopping host reads a task it has not sent before it answers
/// with the task's id alone.
const STOP_READ_WITHIN: Duration = Duration::from_secs(2);

/// The lead socket being served. [`Server::stop`] answers every open
/// request with its task as it stands before the host goes.
pub struct Server {
    listener: Arc<UnixListener>,
    stopping: watch::Sender<bool>,
    accept: tokio::task::JoinHandle<()>,
    /// Closed once every connection is answered: each holds a sender.
    open: mpsc::Receiver<()>,
}

impl Server {
    pub async fn stop(mut self) {
        let _ = self.stopping.send(true);
        self.accept.abort();
        let _ = (&mut self.accept).await;
        // Shut, not only closed: a child this host is forking holds the
        // listener until it execs, and a lead it took meanwhile is never answered.
        if let Err(error) = SockRef::from(&*self.listener).shutdown(Shutdown::Read) {
            eprintln!("redil: could not shut the lead socket: {error}");
        }
        if tokio::time::timeout(STOP_WITHIN, self.open.recv()).await.is_err() {
            eprintln!("redil: a lead's request was still open after {}s; stopping anyway", STOP_WITHIN.as_secs());
        }
    }
}

/// Answer leads on `listener` until the [`Server`] stops. With no drivers
/// (no board) every request is refused.
pub fn spawn(listener: UnixListener, drivers: Option<Arc<Drivers>>, host: Arc<Host>, events: Sink) -> Server {
    let (stopping, stopped) = watch::channel(false);
    let (open, closed) = mpsc::channel::<()>(1);
    let listener = Arc::new(listener);
    let accepting = listener.clone();
    let accept = tokio::spawn(async move {
        let mut backoff = crate::accept::AcceptBackoff::new("a2a");
        loop {
            match accepting.accept().await {
                Ok((stream, _)) => {
                    backoff.accepted();
                    let (drivers, host, events, stopped, open) = (drivers.clone(), host.clone(), events.clone(), stopped.clone(), open.clone());
                    tokio::spawn(async move {
                        if let Err(error) = serve_one(stream, drivers.as_deref(), &host, &events, stopped).await {
                            eprintln!("a2a request failed: {error:#}");
                        }
                        drop(open);
                    });
                }
                Err(error) => backoff.pause(&error).await,
            }
        }
    });
    Server { listener, stopping, accept, open: closed }
}

async fn serve_one(stream: UnixStream, drivers: Option<&Drivers>, host: &Host, events: &Sink, stopped: watch::Receiver<bool>) -> Result<()> {
    let (read, mut write) = stream.into_split();
    let mut lines = BufReader::new(read).lines();
    let line = lines.next_line().await?.unwrap_or_default();
    let req = match at_a2a::decode::<LeadRequest>(&line) {
        Ok(req) => req,
        Err(error) => return send_line(&mut write, &LeadReply::Error { reason: format!("not a lead request: {error}") }).await,
    };
    let asked = Asked::of(&req);
    events.record(asked.request());
    let began = Instant::now();
    let mut made = None;
    let answered = match drivers {
        None => Ok(Some(LeadReply::Error { reason: "this host has no board to hand work through".into() })),
        Some(drivers) => answer(drivers, host, req, stopped, &mut lines, &mut write, &mut made).await,
    };
    let unanswered = match &answered {
        Ok(Some(_)) => String::new(),
        Ok(None) => "the lead hung up before its answer".to_owned(),
        Err(error) => format!("{error:#}"),
    };
    let said = match &answered {
        Ok(Some(reply)) => Ok(reply),
        _ => Err(unanswered.as_str()),
    };
    events.record(asked.reply(said, made.as_ref(), began.elapsed()));
    match answered? {
        Some(reply) => send_line(&mut write, &reply).await,
        None => Ok(()),
    }
}

async fn send_line(write: &mut OwnedWriteHalf, reply: &LeadReply) -> Result<()> {
    write.write_all(at_a2a::encode(reply)?.as_bytes()).await?;
    write.flush().await?;
    Ok(())
}

/// The last line `req` is answered with, after naming to the lead any task it
/// creates, which `made` keeps. `None` when the lead hung up first.
async fn answer(
    drivers: &Drivers,
    host: &Host,
    req: LeadRequest,
    stopped: watch::Receiver<bool>,
    lines: &mut Lines<BufReader<OwnedReadHalf>>,
    write: &mut OwnedWriteHalf,
    made: &mut Option<TaskId>,
) -> Result<Option<LeadReply>> {
    let mut known = match &req {
        LeadRequest::Get { task } | LeadRequest::Wait { task, .. } => Some(task.clone()),
        LeadRequest::Send { .. }
        | LeadRequest::Cancel { .. }
        | LeadRequest::Goals { .. }
        | LeadRequest::Link { .. }
        | LeadRequest::Unlink { .. } => None,
    };
    let (created, mut creations) = mpsc::unbounded_channel();
    let handling = handle_reporting(drivers, host, req, Some(&created));
    tokio::pin!(handling);
    let stop = until_stopped(stopped);
    tokio::pin!(stop);
    let mut stopping = false;
    loop {
        tokio::select! {
            biased;
            Some(task) = creations.recv() => {
                *made = Some(task.clone());
                send_line(write, &LeadReply::Created { task: task.clone() }).await?;
                if stopping {
                    return Ok(Some(as_it_stands(drivers, &task).await));
                }
                known = Some(task);
            }
            reply = &mut handling => return Ok(Some(reply)),
            () = &mut stop, if !stopping => {
                stopping = true;
                // A send whose task is still being made is answered once it exists.
                if let Some(task) = &known {
                    return Ok(Some(as_it_stands(drivers, task).await));
                }
            }
            // A lead that hung up stops waiting, so the task's end goes to it as a note.
            () = hung_up(lines) => return Ok(None),
        }
    }
}

/// Once the server stops; never, when it was dropped without stopping.
async fn until_stopped(mut stopped: watch::Receiver<bool>) {
    if stopped.wait_for(|stopped| *stopped).await.is_err() {
        std::future::pending::<()>().await;
    }
}

/// The task as it stands, for a lead whose host is stopping: what the host
/// knows of it, or the board's word read briefly, or at least its id.
async fn as_it_stands(drivers: &Drivers, task: &TaskId) -> LeadReply {
    let view = match tokio::time::timeout(STOP_READ_WITHIN, drivers.wait(task, Duration::ZERO)).await {
        Ok(Ok(view)) => view,
        Ok(Err(error)) => {
            eprintln!("a2a: reading task {} for a lead as the host stops failed: {error:#}", task.0);
            submitted(task.clone())
        }
        Err(_) => submitted(task.clone()),
    };
    LeadReply::Task(view)
}

async fn hung_up(lines: &mut Lines<BufReader<OwnedReadHalf>>) {
    while let Ok(Some(_)) = lines.next_line().await {}
}

/// What one lead request does. A send is made as the bound lead named in
/// `from`, in its channel and for its goal, and anyone else is refused
/// before anything is created.
pub async fn handle(drivers: &Drivers, host: &Host, req: LeadRequest) -> LeadReply {
    handle_reporting(drivers, host, req, None).await
}

/// [`handle`], telling `created` a send's task as soon as it exists.
async fn handle_reporting(drivers: &Drivers, host: &Host, req: LeadRequest, created: Option<&mpsc::UnboundedSender<TaskId>>) -> LeadReply {
    let answered = match req {
        LeadRequest::Send { from, to, text, wait_s } => send(drivers, host, &from, &to, &text, wait_s, created).await,
        LeadRequest::Get { task } => drivers.wait(&task, Duration::ZERO).await.map(LeadReply::Task),
        LeadRequest::Wait { task, timeout_s } => drivers.wait(&task, within(timeout_s)).await.map(LeadReply::Task),
        LeadRequest::Cancel { from, task } => cancel(drivers, host, &from, &task).await,
        LeadRequest::Goals { from, query } => list_goals(drivers, host, &from, query.as_deref()).await,
        LeadRequest::Link { from, goal, reason } => link_goal(drivers, host, &from, &goal, reason.as_deref(), false).await,
        LeadRequest::Unlink { from, goal } => link_goal(drivers, host, &from, &goal, None, true).await,
    };
    answered.unwrap_or_else(|error| LeadReply::Error { reason: format!("{error:#}") })
}

async fn send(
    drivers: &Drivers,
    host: &Host,
    from: &str,
    to: &str,
    text: &str,
    wait_s: Option<u64>,
    created: Option<&mpsc::UnboundedSender<TaskId>>,
) -> Result<LeadReply> {
    let Some(lead) = lead_named(drivers, host, from).await? else {
        return Ok(LeadReply::Error { reason: format!("{from} is not a lead here") });
    };
    let for_profile = (to != "new").then_some(to);
    let task = drivers.vb().create(from, &lead.channel, text, lead.goal.as_deref(), for_profile, Some(Via::A2a)).await?;
    if let Some(created) = created {
        let _ = created.send(task.clone());
    }
    // Once the task exists the lead is always told its id: an error here
    // would read as a failed send, and a retry would make a second task.
    let waited = match wait_s {
        Some(wait_s) => drivers.wait(&task, within(wait_s)).await,
        None => return Ok(LeadReply::Task(submitted(task))),
    };
    Ok(LeadReply::Task(waited.unwrap_or_else(|error| {
        eprintln!("a2a: waiting on task {} for {from} failed: {error:#}", task.0);
        submitted(task)
    })))
}

/// The host cancels as the person, so a lead may cancel only what is its
/// own: a task of its goal in its channel, or one it made.
async fn cancel(drivers: &Drivers, host: &Host, from: &str, task: &TaskId) -> Result<LeadReply> {
    let Some(lead) = lead_named(drivers, host, from).await? else {
        return Ok(LeadReply::Error { reason: format!("{from} is not a lead here") });
    };
    let detail = drivers.client().thread(&task.0).await?;
    if !may_cancel(&lead, &detail.message) {
        return Ok(LeadReply::Error { reason: format!("{from} cannot cancel {}", task.0) });
    }
    drivers.cancel(from, task).await.map(LeadReply::Task)
}

fn may_cancel(lead: &Terminal, message: &crate::board::client::Message) -> bool {
    let made = message.task.as_ref().and_then(|task| task.by.as_deref()) == Some(lead.actor.as_str()) || message.actor() == Some(lead.actor.as_str());
    let goal = message.labels.get(crate::board::goals::GOAL_LABEL).map(String::as_str);
    made || (message.channel == lead.channel && goal == lead.goal.as_deref())
}

fn a2a_state(board_state: &str) -> TaskState {
    match board_state {
        "working" | "claimed" => TaskState::Working,
        "blocked" => TaskState::InputRequired,
        "completed" => TaskState::Completed,
        "failed" => TaskState::Failed,
        "canceled" => TaskState::Canceled,
        _ => TaskState::Submitted,
    }
}

async fn list_goals(drivers: &Drivers, host: &Host, from: &str, query: Option<&str>) -> Result<LeadReply> {
    let fleet = host.runtime_fleet().await?;
    let client = drivers.client();
    let terminals = glue::bound(&fleet, client.url(), client.principal());
    let Some(lead) = terminals.iter().find(|terminal| terminal.profile == from && workers::is_lead(terminal)) else {
        return Ok(LeadReply::Error { reason: format!("{from} is not a lead here") });
    };
    let tasks = client.task_threads("all", Some(&lead.channel)).await?;
    let by_goal = links::links_by_goal(&tasks);
    let needle = query.map(|q| q.trim().to_ascii_lowercase()).filter(|q| !q.is_empty());
    let pane_folders: std::collections::BTreeMap<&str, &str> =
        fleet.panes.iter().filter_map(|pane| pane.cwd.as_deref().map(|cwd| (pane.id.as_str(), cwd))).collect();
    let mut out: Vec<GoalInfo> = tasks
        .iter()
        .map(|thread| &thread.message)
        .filter(|message| goals::is_goal(message))
        .filter_map(|root| {
            let task = root.task.as_ref()?;
            if finished(&task.state) {
                return None;
            }
            let title = root.text.lines().next().unwrap_or_default().trim().to_owned();
            let goal_lead = workers::lead_for(&lead.channel, Some(&root.id), &terminals);
            let lead_profile = goal_lead.map(|term| term.profile.clone());
            let folder = goal_lead.and_then(|term| pane_folders.get(term.pane.as_str()).copied()).map(str::to_owned);
            if let Some(needle) = &needle {
                let matches = root.id.to_ascii_lowercase().contains(needle)
                    || title.to_ascii_lowercase().contains(needle)
                    || lead_profile.as_deref().is_some_and(|p| p.to_ascii_lowercase().contains(needle));
                if !matches {
                    return None;
                }
            }
            let linked = by_goal.get(&root.id).cloned().unwrap_or_default().into_iter().map(TaskId).collect();
            Some(GoalInfo {
                id: TaskId(root.id.clone()),
                title,
                state: a2a_state(&task.state),
                lead: lead_profile,
                folder,
                linked,
                mine: lead.goal.as_deref() == Some(root.id.as_str()),
            })
        })
        .collect();
    out.sort_by(|left, right| goals::id_rank(&left.id.0).cmp(&goals::id_rank(&right.id.0)));
    Ok(LeadReply::Goals { goals: out })
}

async fn link_goal(drivers: &Drivers, host: &Host, from: &str, target: &TaskId, reason: Option<&str>, unlink: bool) -> Result<LeadReply> {
    let Some(lead) = lead_named(drivers, host, from).await? else {
        return Ok(LeadReply::Error { reason: format!("{from} is not a lead here") });
    };
    let Some(my_goal) = lead.goal.as_deref() else {
        return Ok(LeadReply::Error { reason: format!("{from} does not lead a goal") });
    };
    let channel = at_proto::ChannelId(lead.channel.clone());
    let mine = at_proto::TaskId(my_goal.to_owned());
    let other = at_proto::TaskId(target.0.clone());
    match host.link_goals(&channel, &mine, &other, unlink, Some(my_goal)).await {
        Ok(linked) => {
            if !unlink {
                if let Some(why) = reason.map(str::trim).filter(|why| !why.is_empty()) {
                    let note = format!("Linked with goal #{} ({why}).", target.0);
                    let _ = drivers.vb().reply(from, &TaskId(my_goal.to_owned()), &note).await;
                }
            }
            Ok(LeadReply::Linked { goal: TaskId(my_goal.to_owned()), linked: linked.into_iter().map(|id| TaskId(id.0)).collect() })
        }
        Err(reason) => Ok(LeadReply::Error { reason }),
    }
}

fn submitted(task: TaskId) -> TaskView {
    TaskView { task, state: TaskState::Submitted, worker: None, reply: None }
}

/// What a lead asked to wait, up to [`LONGEST_WAIT`].
fn within(seconds: u64) -> Duration {
    Duration::from_secs(seconds).min(LONGEST_WAIT)
}

/// The bound terminal of `profile`, when it is a lead.
async fn lead_named(drivers: &Drivers, host: &Host, profile: &str) -> Result<Option<Terminal>> {
    let fleet = host.runtime_fleet().await?;
    let client = drivers.client();
    let terminals = glue::bound(&fleet, client.url(), client.principal());
    Ok(terminals.into_iter().find(|terminal| terminal.profile == profile && workers::is_lead(terminal)))
}

/// Ask the host on `socket`: one line out, its answer back. A send's task
/// is named first, so a host that goes before its answer still leaves the
/// lead the task's id, as submitted.
pub async fn call(socket: &Path, req: &LeadRequest) -> Result<LeadReply> {
    let stream = UnixStream::connect(socket).await.with_context(|| format!("no running redil serve at {}", socket.display()))?;
    let (read, mut write) = stream.into_split();
    write.write_all(at_a2a::encode(req)?.as_bytes()).await?;
    write.flush().await?;
    let mut lines = BufReader::new(read).lines();
    let mut created = None;
    loop {
        let line = match lines.next_line().await {
            Ok(Some(line)) => line,
            Ok(None) => break,
            Err(error) if created.is_some() => {
                eprintln!("redil a2a: reading the host's answer failed: {error}");
                break;
            }
            Err(error) => return Err(error).context("reading the host's answer"),
        };
        if line.trim().is_empty() {
            continue;
        }
        match at_a2a::decode::<LeadReply>(&line).context("decoding the host's answer")? {
            LeadReply::Created { task } => created = Some(task),
            answer => return Ok(answer),
        }
    }
    match created {
        Some(task) => {
            eprintln!("redil a2a: the host at {} went before task {} ended; read it with `redil a2a get {}`", socket.display(), task.0, task.0);
            Ok(LeadReply::Task(submitted(task)))
        }
        None => bail!("the host closed {} without answering", socket.display()),
    }
}

/// `task <id> <state>[ <worker>]`, then the reply on the lines after.
pub fn render(view: &TaskView) -> String {
    let mut out = format!("task {} {}", view.task.0, state_word(view.state));
    if let Some(worker) = &view.worker {
        out.push(' ');
        out.push_str(worker);
    }
    if let Some(reply) = view.reply.as_deref().filter(|reply| !reply.is_empty()) {
        out.push('\n');
        out.push_str(reply.trim_end_matches('\n'));
    }
    out
}

/// One line per open goal in the lead's channel.
pub fn render_goals(goals: &[GoalInfo]) -> String {
    if goals.is_empty() {
        return "no open goals".to_owned();
    }
    goals
        .iter()
        .map(|goal| {
            let mut line = format!("#{} {}", goal.id.0, state_word(goal.state));
            if goal.mine {
                line.push_str(" (mine)");
            }
            if let Some(lead) = &goal.lead {
                line.push_str(&format!(" lead={lead}"));
            }
            if !goal.linked.is_empty() {
                let ids: Vec<&str> = goal.linked.iter().map(|id| id.0.as_str()).collect();
                line.push_str(&format!(" linked={}", ids.join(",")));
            }
            if !goal.title.is_empty() {
                line.push_str("  ");
                line.push_str(&goal.title);
            }
            if let Some(folder) = &goal.folder {
                line.push_str(&format!("  [{folder}]"));
            }
            line
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// `goal <id> linked: ...`
pub fn render_linked(goal: &TaskId, linked: &[TaskId]) -> String {
    if linked.is_empty() {
        format!("goal #{} has no links", goal.0)
    } else {
        let ids: Vec<String> = linked.iter().map(|id| format!("#{}", id.0)).collect();
        format!("goal #{} linked with {}", goal.0, ids.join(", "))
    }
}

/// Removes the socket this host bound, if it is still a socket.
pub fn release(path: &Path) -> std::io::Result<()> {
    crate::pairing::release_mint_socket(path)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;
    use std::path::{Path, PathBuf};
    use std::sync::Arc;

    use at_a2a::{TaskId, TaskState, TaskView};

    use super::*;
    use crate::a2a_events::{Event, Logged};
    use crate::board::as_profile::Vb;
    use crate::board::client::Client;
    use crate::runtime::fake::{fleet_with, pane as fake_pane, workspace as fake_workspace, FakeRuntime};
    use crate::runtime::{Episode, RuntimeAgent, RuntimePane, Status};
    use crate::testing::{leftover_socket, recording_vb, write_script};

    const URL: &str = "http://127.0.0.1:1/api/board";

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("a2a-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("a scratch dir");
        dir
    }

    fn bound(id: &str, profile: &str, parent: Option<&str>, goal: Option<&str>) -> RuntimePane {
        let mut pane = fake_pane(id, "w1", Some("/src/repo"));
        pane.parent = parent.map(str::to_owned);
        let mut labels: BTreeMap<String, String> =
            [(crate::board::PROFILE_LABEL, profile), (crate::board::CHANNEL_LABEL, "ch")].into_iter().map(|(k, v)| (k.to_owned(), v.to_owned())).collect();
        if let Some(goal) = goal {
            labels.insert(crate::board::goals::GOAL_LABEL.to_owned(), goal.to_owned());
        }
        pane.labels = labels;
        pane
    }

    fn agent(pane: &str) -> RuntimeAgent {
        RuntimeAgent {
            pane_id: pane.into(),
            kind: Some("claude".into()),
            name: None,
            status: Status::Idle,
            completion_seq: None,
            episode: Episode(1),
            interactive_ready: true,
            session: None,
        }
    }

    /// A lead `lead-1` of goal 40 on `w1:p1`, and its worker `codex-2` on `w1:p2`.
    async fn host(dir: &Path) -> Host {
        let fleet = fleet_with(
            vec![fake_workspace("w1", "ch", None)],
            vec![bound("w1:p1", "lead-1", None, Some("40")), bound("w1:p2", "codex-2", Some("w1:p1"), Some("40"))],
            vec![agent("w1:p1"), agent("w1:p2")],
        );
        Host::new(Arc::new(FakeRuntime::new(fleet)), "at-a2a".into(), "devbox".into(), crate::uploads::Uploads::new(dir.join("uploads")), Arc::default(), None)
    }

    fn drivers(dir: &Path, vb: &Path) -> Drivers {
        Drivers::new(Vb::new(vb.display().to_string(), URL), Client::for_test(URL, "local:user:ada"), dir.to_owned(), PathBuf::from("/opt/redil"), None)
    }

    /// A `vb` that logs each call and answers a create with task 812.
    fn creating_vb(dir: &Path, log: &Path) -> PathBuf {
        let script = dir.join("vb");
        write_script(&script, &format!("#!/bin/sh\nin=$(cat)\nprintf '%s <%s>\\n' \"$*\" \"$in\" >> {}\necho '{{\"task\":{{\"id\":\"812\"}}}}'\n", log.display()));
        script
    }

    fn send(from: &str, to: &str, wait_s: Option<u64>) -> LeadRequest {
        LeadRequest::Send { from: from.into(), to: to.into(), text: "fix the build".into(), wait_s }
    }

    fn submitted() -> LeadReply {
        LeadReply::Task(TaskView { task: TaskId("812".into()), state: TaskState::Submitted, worker: None, reply: None })
    }

    #[tokio::test]
    async fn send_from_a_non_lead_is_refused_and_creates_nothing() {
        let dir = scratch("nonlead");
        let record = dir.join("record");
        let drivers = drivers(&dir, &recording_vb(&dir, &record, 0));
        let host = host(&dir).await;
        for from in ["codex-2", "nobody"] {
            let reply = handle(&drivers, &host, send(from, "new", Some(5))).await;
            assert_eq!(reply, LeadReply::Error { reason: format!("{from} is not a lead here") });
        }
        assert!(!record.exists(), "no vb call: {:?}", std::fs::read_to_string(&record));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn send_new_creates_as_the_lead_with_its_goal() {
        let dir = scratch("new");
        let log = dir.join("vb.log");
        let drivers = drivers(&dir, &creating_vb(&dir, &log));
        let host = host(&dir).await;
        assert_eq!(handle(&drivers, &host, send("lead-1", "new", None)).await, submitted());
        let calls = std::fs::read_to_string(&log).expect("vb ran");
        assert_eq!(calls, format!("tasks create ch - --label goal=40 --label via=a2a --as lead-1 --url {URL} --json <fix the build>\n"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn send_to_a_profile_names_it_with_for() {
        let dir = scratch("for");
        let log = dir.join("vb.log");
        let drivers = drivers(&dir, &creating_vb(&dir, &log));
        let host = host(&dir).await;
        assert_eq!(handle(&drivers, &host, send("lead-1", "hermes-3", None)).await, submitted());
        let calls = std::fs::read_to_string(&log).expect("vb ran");
        assert_eq!(calls, format!("tasks create ch - --label goal=40 --label via=a2a --for hermes-3 --as lead-1 --url {URL} --json <fix the build>\n"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn send_without_wait_returns_submitted() {
        let dir = scratch("nowait");
        let log = dir.join("vb.log");
        let drivers = drivers(&dir, &creating_vb(&dir, &log));
        let host = host(&dir).await;
        let began = std::time::Instant::now();
        // No board is behind the client: a send that read it would fail.
        assert_eq!(handle(&drivers, &host, send("lead-1", "new", None)).await, submitted());
        assert!(began.elapsed() < std::time::Duration::from_secs(5), "{:?}", began.elapsed());
        let refused = creating_vb(&dir, &log);
        write_script(&refused, "#!/bin/sh\necho '{\"reason\":\"no_channel\",\"message\":\"no such channel\"}'\nexit 1\n");
        let LeadReply::Error { reason } = handle(&drivers, &host, send("lead-1", "new", None)).await else { panic!("a refused create is an error") };
        assert!(reason.contains("no such channel"), "{reason}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_lead_is_answered_over_the_socket_and_a_live_socket_is_not_taken() {
        let dir = scratch("socket");
        let log = dir.join("vb.log");
        let socket = dir.join("redil").join("a2a.sock");
        let listener = bind(&socket).await.expect("bound");
        {
            use std::os::unix::fs::PermissionsExt as _;
            let mode = std::fs::metadata(&socket).expect("the socket").permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
        let _server = spawn(listener, Some(Arc::new(drivers(&dir, &creating_vb(&dir, &log)))), Arc::new(host(&dir).await), Sink::default());
        assert_eq!(call(&socket, &send("lead-1", "new", None)).await.expect("answered"), submitted());
        let error = bind(&socket).await.expect_err("a live host keeps its socket");
        assert!(format!("{error:#}").contains("already serving"), "{error:#}");

        let stale = dir.join("redil").join("stale.sock");
        leftover_socket(&stale);
        let listener = bind(&stale).await.expect("a leftover socket is replaced");
        let _refusing = spawn(listener, None, Arc::new(host(&dir).await), Sink::default());
        let reply = call(&stale, &LeadRequest::Get { task: TaskId("812".into()) }).await.expect("answered");
        assert!(matches!(reply, LeadReply::Error { .. }), "{reply:?}");
        release(&stale).expect("removed");
        assert!(!stale.exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_view_prints_its_line_then_the_reply() {
        let mut view = TaskView { task: TaskId("812".into()), state: TaskState::InputRequired, worker: None, reply: None };
        assert_eq!(render(&view), "task 812 input-required");
        view.state = TaskState::Completed;
        view.worker = Some("hermes-2".into());
        view.reply = Some("done\nall green\n".into());
        assert_eq!(render(&view), "task 812 completed hermes-2\ndone\nall green");
    }

    #[tokio::test]
    async fn a_send_whose_wait_cannot_read_the_board_still_names_its_task() {
        let dir = scratch("waitfails");
        let log = dir.join("vb.log");
        let drivers = drivers(&dir, &creating_vb(&dir, &log));
        let host = host(&dir).await;
        // No board answers at URL: every read after the create fails.
        assert_eq!(handle(&drivers, &host, send("lead-1", "new", Some(1))).await, submitted());
        let reply = render(&match handle(&drivers, &host, send("lead-1", "new", Some(1))).await {
            LeadReply::Task(view) => view,
            other => panic!("a created task is named: {other:?}"),
        });
        assert_eq!(reply, "task 812 submitted");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_huge_wait_returns_normally() {
        let dir = scratch("huge");
        let log = dir.join("vb.log");
        let drivers = drivers(&dir, &creating_vb(&dir, &log));
        let host = host(&dir).await;
        assert_eq!(handle(&drivers, &host, send("lead-1", "new", Some(u64::MAX))).await, submitted());
        let reply = handle(&drivers, &host, LeadRequest::Wait { task: TaskId("812".into()), timeout_s: u64::MAX }).await;
        assert!(matches!(reply, LeadReply::Error { .. }), "no board to read: {reply:?}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn cancel_from_a_non_lead_is_refused_and_touches_nothing() {
        let dir = scratch("cancel");
        let record = dir.join("record");
        let drivers = drivers(&dir, &recording_vb(&dir, &record, 0));
        let host = host(&dir).await;
        for from in ["codex-2", "nobody"] {
            let reply = handle(&drivers, &host, LeadRequest::Cancel { from: from.into(), task: TaskId("812".into()) }).await;
            assert_eq!(reply, LeadReply::Error { reason: format!("{from} is not a lead here") });
        }
        assert!(!record.exists(), "no vb call");
        let LeadReply::Error { reason } = handle(&drivers, &host, LeadRequest::Cancel { from: "lead-1".into(), task: TaskId("812".into()) }).await else {
            panic!("no board to cancel on")
        };
        assert!(!reason.contains("is not a lead here"), "the lead's cancel reaches the board: {reason}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Drivers that sent task 812 to `hermes-2`, which is working on it.
    fn working_on_812(dir: &Path, vb: &Path) -> Drivers {
        let drivers = drivers(dir, vb);
        {
            let mut registry = drivers.registry();
            registry.add(crate::board::drivers::registry::Worker {
                profile: "hermes-2".into(),
                pane: "w1:p3".into(),
                channel: "ch".into(),
                goal: Some("40".into()),
                kind: "hermes".into(),
                lead: "w1:p1".into(),
                lead_cwd: String::new(),
                busy: None,
                conn: 0,
                idle_since: 0,
            });
            registry.sent("hermes-2", &TaskId("812".into()));
        }
        drivers
    }

    /// One raw request on `socket`: a reader of the lines it gets back, and
    /// the write half, kept open, since a closed one reads as a lead that hung up.
    async fn ask(socket: &Path, req: &LeadRequest) -> (Lines<BufReader<OwnedReadHalf>>, tokio::net::unix::OwnedWriteHalf) {
        let stream = UnixStream::connect(socket).await.expect("the host listens");
        let (read, mut write) = stream.into_split();
        write.write_all(at_a2a::encode(req).expect("encodes").as_bytes()).await.expect("sent");
        (BufReader::new(read).lines(), write)
    }

    async fn next(lines: &mut Lines<BufReader<OwnedReadHalf>>) -> LeadReply {
        let line = tokio::time::timeout(Duration::from_secs(10), lines.next_line()).await.expect("in time").expect("read").expect("a line");
        at_a2a::decode(&line).expect("a reply")
    }

    #[tokio::test]
    async fn a_stopping_host_answers_its_open_waits_with_the_task_as_it_stands() {
        let dir = scratch("stop");
        let log = dir.join("vb.log");
        // A folder `bind` makes itself, private whatever the umask.
        let socket = dir.join("redil").join("a2a.sock");
        let file = dir.join("a2a.jsonl");
        let listener = bind(&socket).await.expect("bound");
        // What a child being forked holds: the listener, past the server's own close of it.
        let held_by_a_fork = SockRef::from(&listener).try_clone().expect("a second descriptor");
        let server = spawn(listener, Some(Arc::new(working_on_812(&dir, &creating_vb(&dir, &log)))), Arc::new(host(&dir).await), Sink::file(file.clone()));
        let (mut sending, _held) = ask(&socket, &send("lead-1", "new", Some(500))).await;
        assert_eq!(next(&mut sending).await, LeadReply::Created { task: TaskId("812".into()) }, "the id comes first");
        let (mut waiting, _also_held) = ask(&socket, &LeadRequest::Wait { task: TaskId("812".into()), timeout_s: 500 }).await;
        // Both requests are read: a connection the host had not taken would be dropped by the stop.
        events(&file, 2).await;
        let began = std::time::Instant::now();
        let stopped = tokio::spawn(server.stop());
        let working = LeadReply::Task(TaskView { task: TaskId("812".into()), state: TaskState::Working, worker: Some("hermes-2".into()), reply: None });
        assert_eq!(next(&mut sending).await, working);
        assert_eq!(next(&mut waiting).await, working);
        stopped.await.expect("the stop ran");
        assert!(began.elapsed() < STOP_WITHIN, "{:?}", began.elapsed());
        assert!(UnixStream::connect(&socket).await.is_err(), "nobody is taken after the stop");
        drop(held_by_a_fork);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_host_that_dies_after_the_create_still_leaves_the_lead_its_task() {
        let dir = scratch("crash");
        let socket = dir.join("a2a.sock");
        let listener = UnixListener::bind(&socket).expect("a socket");
        let host = tokio::spawn(async move {
            for answer in [r#"{"type":"created","task":"812"}"#, ""] {
                let (stream, _) = listener.accept().await.expect("the lead connects");
                let (read, mut write) = stream.into_split();
                let _ = BufReader::new(read).lines().next_line().await;
                if !answer.is_empty() {
                    write.write_all(format!("{answer}\n").as_bytes()).await.expect("written");
                }
            }
        });
        let reply = call(&socket, &send("lead-1", "new", Some(500))).await.expect("what the host said is kept");
        assert_eq!(render(&match reply { LeadReply::Task(view) => view, other => panic!("{other:?}") }), "task 812 submitted");
        let error = call(&socket, &send("lead-1", "new", Some(500))).await.expect_err("nothing was said");
        assert!(format!("{error:#}").contains("without answering"), "{error:#}");
        host.await.expect("the host ran");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The events in `path`, once it holds `count` of them, without their times.
    async fn events(path: &Path, count: usize) -> Vec<Event> {
        let found = tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                let text = std::fs::read_to_string(path).unwrap_or_default();
                if text.lines().count() >= count {
                    return text.lines().map(|line| serde_json::from_str::<Logged>(line).expect("an event").event).collect();
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await;
        found.unwrap_or_else(|_| panic!("no {count} events: {:?}", std::fs::read_to_string(path)))
    }

    #[tokio::test]
    async fn each_request_and_its_answer_or_refusal_is_logged() {
        let dir = scratch("logged");
        let log = dir.join("vb.log");
        let socket = dir.join("redil").join("a2a.sock");
        let file = dir.join("a2a.jsonl");
        let listener = bind(&socket).await.expect("bound");
        let _server = spawn(listener, Some(Arc::new(drivers(&dir, &creating_vb(&dir, &log)))), Arc::new(host(&dir).await), Sink::file(file.clone()));
        assert_eq!(call(&socket, &send("lead-1", "new", None)).await.expect("answered"), submitted());
        call(&socket, &send("nobody", "new", None)).await.expect("refused");
        let bare = dir.join("redil").join("bare.sock");
        let listener = bind(&bare).await.expect("bound");
        let _boardless = spawn(listener, None, Arc::new(host(&dir).await), Sink::file(file.clone()));
        call(&bare, &LeadRequest::Get { task: TaskId("812".into()) }).await.expect("refused");

        let seen: Vec<String> = events(&file, 6)
            .await
            .into_iter()
            .map(|mut event| {
                if let Event::LeadReply { ms, .. } = &mut event {
                    *ms = 0;
                }
                event.to_string()
            })
            .collect();
        assert_eq!(
            seen,
            [
                "lead_request send from=lead-1 to=new",
                "lead_reply send from=lead-1 task=812 state=submitted ms=0",
                "lead_request send from=nobody to=new",
                "lead_reply send from=nobody ms=0 error=\"nobody is not a lead here\"",
                "lead_request get task=812",
                "lead_reply get task=812 ms=0 error=\"this host has no board to hand work through\"",
            ]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_lead_that_hangs_up_is_logged_with_the_task_it_made() {
        let dir = scratch("hungup");
        let log = dir.join("vb.log");
        let socket = dir.join("redil").join("a2a.sock");
        let file = dir.join("a2a.jsonl");
        let listener = bind(&socket).await.expect("bound");
        let _server = spawn(listener, Some(Arc::new(working_on_812(&dir, &creating_vb(&dir, &log)))), Arc::new(host(&dir).await), Sink::file(file.clone()));
        let (mut sending, held) = ask(&socket, &send("lead-1", "new", Some(500))).await;
        assert_eq!(next(&mut sending).await, LeadReply::Created { task: TaskId("812".into()) });
        drop((sending, held));
        let reply = events(&file, 2).await.pop().expect("the reply");
        assert!(
            matches!(&reply, Event::LeadReply { task: Some(task), error: Some(error), .. } if task.0 == "812" && error.contains("hung up")),
            "{reply:?}"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_lead_cancels_only_its_goals_tasks_or_the_ones_it_made() {
        let dir = scratch("authority");
        let (board, seen) = crate::testing::fake_board(vec![
            ("GET /api/board/messages/812", r#"{"message":{"id":"812","channel":"ch","labels":{"goal":"41"},"by":{"actor":"local:user:ada+lead-2"},"task":{"state":"ready","by":"local:user:ada+lead-2"}}}"#),
            ("GET /api/board/messages/813", r#"{"message":{"id":"813","channel":"ch","labels":{"goal":"40"},"task":{"state":"ready","by":"local:user:ada"}}}"#),
            ("GET /api/board/messages/814", r#"{"message":{"id":"814","channel":"ch","labels":{"goal":"41"},"task":{"state":"ready","by":"local:user:ada+lead-1"}}}"#),
            ("GET /api/board/messages/815", r#"{"message":{"id":"815","channel":"other","labels":{"goal":"40"},"task":{"state":"ready","by":"local:user:ada"}}}"#),
            ("POST /api/board/tasks/813/cancel", "{}"),
            ("POST /api/board/tasks/814/cancel", "{}"),
        ])
        .await;
        let drivers = Drivers::new(Vb::new("/bin/false", board.clone()), Client::for_test(&board, "local:user:ada"), dir.clone(), PathBuf::from("/opt/redil"), None);
        let host = host(&dir).await;
        let cancel = |task: &str| LeadRequest::Cancel { from: "lead-1".into(), task: TaskId(task.into()) };
        for refused in ["812", "815"] {
            assert_eq!(handle(&drivers, &host, cancel(refused)).await, LeadReply::Error { reason: format!("lead-1 cannot cancel {refused}") });
        }
        for allowed in ["813", "814"] {
            let reply = handle(&drivers, &host, cancel(allowed)).await;
            assert!(matches!(&reply, LeadReply::Task(view) if view.state == TaskState::Canceled), "{allowed}: {reply:?}");
        }
        let posts: Vec<String> = seen.lock().expect("the board's log").iter().filter(|request| request.starts_with("POST")).cloned().collect();
        assert_eq!(posts.len(), 2, "only its own goal's task and the one it made are cancelled: {posts:?}");
        assert!(posts.iter().all(|post| post.contains("cancelled by lead-1")), "{posts:?}");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
