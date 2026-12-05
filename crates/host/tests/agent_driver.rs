//! `redil agent` end to end: the run loop over a fake ACP agent, driven through its socket.

// Helpers outside `#[test]` fns, which clippy.toml's test allowance does not reach.
#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::path::{Path, PathBuf};
use std::time::Duration;

use at_a2a::{FromDriver, Message, Open, Part, Role, StopReason, TaskId, TaskState, ToDriver};
use at_host::agent::client::DriverClient;
use at_host::agent::run::{run, AgentOptions, Harness};
use tokio::task::JoinHandle;
use tokio::time::timeout;

const WAIT: Duration = Duration::from_secs(10);

fn fixture() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/fake_acp.py")
}

fn start(name: &str) -> (PathBuf, JoinHandle<anyhow::Result<()>>) {
    start_with(name, None)
}

fn start_with(name: &str, task_file: Option<PathBuf>) -> (PathBuf, JoinHandle<anyhow::Result<()>>) {
    let socket =
        std::env::temp_dir().join(format!("redil-agent-{}-{name}.sock", std::process::id()));
    let options = AgentOptions {
        harness: Harness::Hermes,
        socket: socket.clone(),
        cwd: std::env::temp_dir(),
        model: None,
        resume: None,
        command: vec![
            "python3".into(),
            "-I".into(),
            fixture().to_string_lossy().into_owned(),
        ],
        harness_args: Vec::new(),
        task_file,
        access: None,
        read_only: false,
    };
    (socket, tokio::spawn(run(options)))
}

async fn connect(socket: &Path) -> DriverClient {
    timeout(WAIT, async {
        loop {
            if let Ok(client) = DriverClient::connect(socket).await {
                return client;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the driver never listened")
}

async fn next(client: &mut DriverClient) -> FromDriver {
    timeout(WAIT, client.next())
        .await
        .expect("driver timed out")
        .expect("read")
        .expect("driver closed")
}

fn send(task: &str, text: &str) -> ToDriver {
    ToDriver::Send {
        task: TaskId(task.into()),
        message: Message {
            message_id: "m1".into(),
            task: TaskId(task.into()),
            role: Role::User,
            parts: vec![Part::Text { text: text.into() }],
        },
    }
}

fn cleanup(socket: &Path) {
    let _ = std::fs::remove_file(socket);
    let mut log = socket.as_os_str().to_owned();
    log.push(".log");
    let _ = std::fs::remove_file(PathBuf::from(log));
}

#[tokio::test]
async fn a_prompt_round_trips_through_the_driver() {
    let (socket, driver) = start("turn");
    let mut client = connect(&socket).await;

    assert_eq!(
        next(&mut client).await,
        FromDriver::Ready {
            harness: "hermes".into(),
            session: "s1".into(),
            open: None
        }
    );
    client.send(&send("7", "ping")).await.expect("send");
    assert_eq!(
        next(&mut client).await,
        FromDriver::Status {
            task: TaskId("7".into()),
            state: TaskState::Working
        }
    );
    match next(&mut client).await {
        FromDriver::TurnEnded { task, stop, reply } => {
            assert_eq!(task, TaskId("7".into()));
            assert_eq!(stop, StopReason::EndTurn);
            assert_eq!(
                reply.parts,
                vec![Part::Text {
                    text: "pong".into()
                }]
            );
        }
        other => panic!("expected TurnEnded, got {other:?}"),
    }

    driver.abort();
    cleanup(&socket);
}

#[tokio::test]
async fn a_send_names_its_task_in_the_task_file_before_the_turn() {
    let task_file =
        std::env::temp_dir().join(format!("redil-agent-{}-taskfile", std::process::id()));
    let _ = std::fs::remove_file(&task_file);
    let (socket, driver) = start_with("taskfile", Some(task_file.clone()));
    let mut client = connect(&socket).await;
    assert!(matches!(next(&mut client).await, FromDriver::Ready { .. }));
    client.send(&send("4426", "ping")).await.expect("send");
    assert!(matches!(next(&mut client).await, FromDriver::Status { .. }));
    assert_eq!(std::fs::read_to_string(&task_file).expect("the task file is written"), "4426");
    client.send(&send("4427", "ping")).await.expect("send");
    driver.abort();
    let _ = std::fs::remove_file(&task_file);
    cleanup(&socket);
}

#[tokio::test]
async fn the_driver_reports_the_harness_exit_and_ends() {
    let (socket, driver) = start("exit");
    let mut client = connect(&socket).await;
    assert!(matches!(next(&mut client).await, FromDriver::Ready { .. }));

    client.send(&send("8", "bye")).await.expect("send");
    assert!(matches!(next(&mut client).await, FromDriver::Status { .. }));
    assert!(matches!(
        next(&mut client).await,
        FromDriver::TurnEnded {
            stop: StopReason::Exited,
            ..
        }
    ));
    assert!(matches!(next(&mut client).await, FromDriver::Exited { .. }));
    timeout(WAIT, driver)
        .await
        .expect("the driver kept running")
        .expect("join")
        .expect("run ends cleanly");

    cleanup(&socket);
}

#[tokio::test]
async fn a_reply_made_while_no_host_is_connected_is_held_for_the_next() {
    let (socket, driver) = start("away");
    let mut client = connect(&socket).await;
    assert!(matches!(next(&mut client).await, FromDriver::Ready { .. }));
    client.send(&send("10", "slow")).await.expect("send");
    assert_eq!(
        next(&mut client).await,
        FromDriver::Status {
            task: TaskId("10".into()),
            state: TaskState::Working
        }
    );
    drop(client);
    tokio::time::sleep(Duration::from_millis(1600)).await;

    let mut client = connect(&socket).await;
    assert_eq!(
        next(&mut client).await,
        FromDriver::Ready {
            harness: "hermes".into(),
            session: "s1".into(),
            open: Some(Open {
                task: TaskId("10".into()),
                state: TaskState::Submitted,
                question: None,
            })
        }
    );
    match next(&mut client).await {
        FromDriver::TurnEnded { task, stop, reply } => {
            assert_eq!(task, TaskId("10".into()));
            assert_eq!(stop, StopReason::EndTurn);
            assert_eq!(
                reply.parts,
                vec![Part::Text {
                    text: "pong".into()
                }]
            );
        }
        other => panic!("expected the held TurnEnded, got {other:?}"),
    }

    driver.abort();
    cleanup(&socket);
}

#[tokio::test]
async fn a_host_that_reconnects_after_the_exit_collects_what_was_held() {
    let (socket, driver) = start("held");
    let mut client = connect(&socket).await;
    assert!(matches!(next(&mut client).await, FromDriver::Ready { .. }));
    client.send(&send("9", "bye")).await.expect("send");
    drop(client);
    // Inside the driver's exit grace, after the harness has exited.
    tokio::time::sleep(Duration::from_millis(500)).await;

    let mut client = connect(&socket).await;
    assert!(matches!(next(&mut client).await, FromDriver::Ready { .. }));
    let mut held = Vec::new();
    loop {
        let msg = next(&mut client).await;
        let exited = matches!(msg, FromDriver::Exited { .. });
        held.push(msg);
        if exited {
            break;
        }
    }
    assert!(held.iter().any(|msg| matches!(
        msg,
        FromDriver::TurnEnded { task, stop: StopReason::Exited, .. } if task.0 == "9"
    )));
    timeout(WAIT, driver)
        .await
        .expect("the driver kept running")
        .expect("join")
        .expect("run ends cleanly");

    cleanup(&socket);
}

/// Runs the `redil agent` binary, so what `main` prints is what is checked.
fn binary(name: &str, extra: &[&str]) -> (PathBuf, tokio::process::Child) {
    let socket =
        std::env::temp_dir().join(format!("redil-agent-{}-{name}.sock", std::process::id()));
    let fixture = fixture();
    let mut args = vec![
        "agent".to_string(),
        "hermes".into(),
        "--socket".into(),
        socket.to_string_lossy().into_owned(),
        "--cwd".into(),
        std::env::temp_dir().to_string_lossy().into_owned(),
        "--".into(),
        "python3".into(),
        "-I".into(),
        fixture.to_string_lossy().into_owned(),
    ];
    args.extend(extra.iter().map(|a| a.to_string()));
    let child = tokio::process::Command::new(env!("CARGO_BIN_EXE_redil"))
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .expect("spawn redil");
    (socket, child)
}

#[tokio::test]
async fn a_failed_start_prints_no_agent_escape_and_reads_working_until_then() {
    let (socket, child) = binary("failnew", &["--fail-new"]);
    let out = timeout(WAIT, child.wait_with_output())
        .await
        .expect("redil kept running")
        .expect("wait");
    assert!(!out.status.success());
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("]7501;state=idle"), "stderr: {stderr:?}");
    assert!(!stderr.contains('\x1b'), "stderr: {stderr:?}");
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert_eq!(
        stdout,
        "\x1b]7501;state=working:app=redil-agent-hermes\x1b\\"
    );
    cleanup(&socket);
}

#[tokio::test]
async fn a_failed_prompt_prints_no_agent_escape() {
    let (socket, mut child) = binary("failprompt", &[]);
    let mut client = connect(&socket).await;
    assert!(matches!(next(&mut client).await, FromDriver::Ready { .. }));
    client.send(&send("11", "fail")).await.expect("send");
    assert!(matches!(next(&mut client).await, FromDriver::Status { .. }));
    assert!(matches!(
        next(&mut client).await,
        FromDriver::TurnEnded {
            stop: StopReason::Refused,
            ..
        }
    ));
    child.start_kill().expect("kill");
    let out = timeout(WAIT, child.wait_with_output())
        .await
        .expect("redil kept running")
        .expect("wait");
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("]7501;state=idle"), "stderr: {stderr:?}");
    assert!(!stderr.contains('\x1b'), "stderr: {stderr:?}");
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(
        stdout.starts_with(
            "\x1b]7501;state=working:app=redil-agent-hermes\x1b\\\x1b]7501;state=idle:app=redil-agent-hermes\x1b\\"
        ),
        "stdout: {stdout:?}"
    );
    cleanup(&socket);
}

fn start_harness(
    harness: Harness,
    fixture_name: &str,
    name: &str,
) -> (PathBuf, JoinHandle<anyhow::Result<()>>) {
    let socket =
        std::env::temp_dir().join(format!("redil-agent-{}-{name}.sock", std::process::id()));
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures")
        .join(fixture_name);
    let options = AgentOptions {
        harness,
        socket: socket.clone(),
        cwd: std::env::temp_dir(),
        model: None,
        resume: None,
        command: vec![
            "python3".into(),
            "-I".into(),
            path.to_string_lossy().into_owned(),
        ],
        harness_args: Vec::new(),
        task_file: None,
        access: None,
        read_only: false,
    };
    (socket, tokio::spawn(run(options)))
}

#[tokio::test]
async fn codex_driver_round_trips_a_turn() {
    let (socket, driver) = start_harness(Harness::Codex, "fake_codex.py", "codex-turn");
    let mut client = connect(&socket).await;

    assert_eq!(
        next(&mut client).await,
        FromDriver::Ready {
            harness: "codex".into(),
            session: "thr-1".into(),
            open: None,
        }
    );
    client.send(&send("21", "ping")).await.expect("send");
    assert_eq!(
        next(&mut client).await,
        FromDriver::Status {
            task: TaskId("21".into()),
            state: TaskState::Working,
        }
    );
    match next(&mut client).await {
        FromDriver::TurnEnded { task, stop, reply } => {
            assert_eq!(task, TaskId("21".into()));
            assert_eq!(stop, StopReason::EndTurn);
            assert_eq!(reply.parts, vec![Part::Text { text: "done".into() }]);
        }
        other => panic!("expected TurnEnded, got {other:?}"),
    }

    driver.abort();
    cleanup(&socket);
}

#[tokio::test]
async fn codex_exiting_mid_turn_reports_exited() {
    let (socket, driver) = start_harness(Harness::Codex, "fake_codex.py", "codex-exit");
    let mut client = connect(&socket).await;
    assert!(matches!(next(&mut client).await, FromDriver::Ready { .. }));

    client.send(&send("22", "die")).await.expect("send");
    assert!(matches!(next(&mut client).await, FromDriver::Status { .. }));
    assert!(matches!(
        next(&mut client).await,
        FromDriver::TurnEnded {
            task,
            stop: StopReason::Exited,
            ..
        } if task.0 == "22"
    ));
    assert!(matches!(next(&mut client).await, FromDriver::Exited { .. }));
    timeout(WAIT, driver)
        .await
        .expect("the driver kept running")
        .expect("join")
        .expect("run ends cleanly");

    cleanup(&socket);
}

#[tokio::test]
async fn claude_driver_round_trips_a_turn_and_an_ask() {
    let (socket, driver) = start_harness(Harness::Claude, "fake_claude.py", "claude-ask");
    let mut client = connect(&socket).await;

    assert_eq!(
        next(&mut client).await,
        FromDriver::Ready {
            harness: "claude".into(),
            session: String::new(),
            open: None,
        }
    );
    client.send(&send("31", "ask")).await.expect("send");
    assert_eq!(
        next(&mut client).await,
        FromDriver::Status {
            task: TaskId("31".into()),
            state: TaskState::Working,
        }
    );
    let question_id = match next(&mut client).await {
        FromDriver::Asked { task, question } => {
            assert_eq!(task, TaskId("31".into()));
            assert_eq!(question.title, "Create probe.txt");
            question.id
        }
        other => panic!("expected Asked, got {other:?}"),
    };
    assert_eq!(
        next(&mut client).await,
        FromDriver::Status {
            task: TaskId("31".into()),
            state: TaskState::InputRequired,
        }
    );
    client
        .send(&ToDriver::Answer {
            question: question_id,
            choice: "allow".into(),
        })
        .await
        .expect("answer");
    assert_eq!(
        next(&mut client).await,
        FromDriver::Status {
            task: TaskId("31".into()),
            state: TaskState::Working,
        }
    );
    match next(&mut client).await {
        FromDriver::TurnEnded { task, stop, reply } => {
            assert_eq!(task, TaskId("31".into()));
            assert_eq!(stop, StopReason::EndTurn);
            assert_eq!(reply.parts, vec![Part::Text { text: "allowed".into() }]);
        }
        other => panic!("expected TurnEnded, got {other:?}"),
    }

    driver.abort();
    cleanup(&socket);
}

#[tokio::test]
async fn claude_exiting_mid_turn_reports_exited() {
    let (socket, driver) = start_harness(Harness::Claude, "fake_claude.py", "claude-exit");
    let mut client = connect(&socket).await;
    assert!(matches!(next(&mut client).await, FromDriver::Ready { .. }));

    client.send(&send("32", "die")).await.expect("send");
    assert!(matches!(next(&mut client).await, FromDriver::Status { .. }));
    assert!(matches!(
        next(&mut client).await,
        FromDriver::TurnEnded {
            task,
            stop: StopReason::Exited,
            ..
        } if task.0 == "32"
    ));
    assert!(matches!(next(&mut client).await, FromDriver::Exited { .. }));
    timeout(WAIT, driver)
        .await
        .expect("the driver kept running")
        .expect("join")
        .expect("run ends cleanly");

    cleanup(&socket);
}
