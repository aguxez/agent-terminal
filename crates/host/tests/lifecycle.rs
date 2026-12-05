//! The startup and shutdown the unit depends on: the host binds its ports before
//! herdr answers, so a slow herdr cannot crash-loop it, and SIGTERM ends it with
//! exit status 0 and no mint or a2a socket left behind. Only a host with a
//! board serves leads on the a2a socket.

// Helpers outside `#[test]` fns, which clippy.toml's test allowance does not reach.
#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::io::Read;
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

const BINARY: &str = env!("CARGO_BIN_EXE_redil");

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("at-host-lifecycle-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("scratch dir");
    // It holds the mint socket, whose folder the host refuses when others can write it.
    std::fs::set_permissions(&dir, std::os::unix::fs::PermissionsExt::from_mode(0o700)).expect("private scratch dir");
    dir
}

fn free_port() -> u16 {
    TcpListener::bind(("127.0.0.1", 0)).expect("probe port").local_addr().expect("addr").port()
}

/// A host whose herdr socket does not exist, so it never gets past the wait.
fn spawn_host(dir: &Path, gateway_port: u16, pair_port: u16, extra: &[&str]) -> Child {
    let mut command = Command::new(BINARY);
    command.env_remove("BOARD_URL");
    spawn_host_with(command, dir, gateway_port, pair_port, extra)
}

fn spawn_host_with(mut command: Command, dir: &Path, gateway_port: u16, pair_port: u16, extra: &[&str]) -> Child {
    let home = dir.join("home");
    std::fs::create_dir_all(&home).expect("home");
    command
        .args([
            "serve",
            "--session",
            "at-hl-test",
            "--socket",
            &dir.join("herdr.sock").display().to_string(),
            "--gateway-port",
            &gateway_port.to_string(),
            "--pair-port",
            &pair_port.to_string(),
            "--mint-socket",
            &dir.join("pair.sock").display().to_string(),
            "--osewa-bin",
            "/bin/false",
            "--server-key",
            "AAAA",
            "--device-name-prefix",
            "at-dev-",
        ])
        .args(extra)
        .env("HOME", &home)
        .env("XDG_STATE_HOME", dir.join("state"))
        .env("XDG_RUNTIME_DIR", dir)
        .env_remove("AT_DRIVER_WORKERS")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn the host")
}

fn until(what: &str, mut check: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(20);
    while Instant::now() < deadline {
        if check() {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    panic!("timed out waiting for {what}");
}

#[test]
fn binds_its_ports_before_herdr_answers_and_stops_cleanly_on_sigterm() {
    let dir = scratch("stop");
    let gateway_port = free_port();
    let pair_port = free_port();
    let mint = dir.join("pair.sock");
    let mut host = spawn_host(&dir, gateway_port, pair_port, &[]);

    until("the mint socket", || mint.exists());
    until("the gateway port", || TcpStream::connect(("127.0.0.1", gateway_port)).is_ok());

    assert!(!dir.join("herdr.sock").exists(), "the host was supposed to start with herdr down");
    assert_eq!(host.try_wait().expect("poll the host"), None, "a herdr that is not up yet must not end the host");

    let killed = Command::new("kill")
        .args(["-TERM", &host.id().to_string()])
        .status()
        .expect("send SIGTERM");
    assert!(killed.success(), "SIGTERM delivered");

    let deadline = Instant::now() + Duration::from_secs(20);
    while Instant::now() < deadline {
        if let Some(status) = host.try_wait().expect("poll the host") {
            let mut log = String::new();
            if let Some(stderr) = host.stderr.as_mut() {
                let _ = stderr.read_to_string(&mut log);
            }
            assert!(status.success(), "SIGTERM must exit 0, got {status}: {log}");
            assert!(!mint.exists(), "the mint socket is gone after a clean stop");
            assert!(!dir.join("herdr.sock").exists());
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let _ = host.kill();
    panic!("the host did not exit after SIGTERM");
}

/// SIGTERM `host` and wait for its exit, with what it said on stderr.
fn terminate(host: &mut Child) -> (std::process::ExitStatus, String) {
    let killed = Command::new("kill").args(["-TERM", &host.id().to_string()]).status().expect("send SIGTERM");
    assert!(killed.success(), "SIGTERM delivered");
    let deadline = Instant::now() + Duration::from_secs(20);
    while Instant::now() < deadline {
        if let Some(status) = host.try_wait().expect("poll the host") {
            let mut log = String::new();
            if let Some(stderr) = host.stderr.as_mut() {
                let _ = stderr.read_to_string(&mut log);
            }
            return (status, log);
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let _ = host.kill();
    let _ = host.wait();
    panic!("the host did not exit after SIGTERM");
}

/// A board that answers every request with who it is and who the token
/// writes as: enough for a host to open it at start.
fn fake_board() -> String {
    use std::io::Write as _;
    let listener = TcpListener::bind(("127.0.0.1", 0)).expect("a port");
    let port = listener.local_addr().expect("addr").port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut buffer = [0_u8; 4096];
            let _ = stream.read(&mut buffer);
            let body = r#"{"version":"test","principal":"local:user:t","handle":"t"}"#;
            let _ = write!(stream, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}", body.len());
        }
    });
    format!("http://127.0.0.1:{port}/api/board")
}

/// The flags of a core host with `board` behind it.
fn with_board(board: &str) -> Vec<String> {
    ["--runtime", "core", "--board-url", board, "--board-cli", "/bin/false"].into_iter().map(str::to_owned).collect()
}

fn spawn_board_host(dir: &Path, board: &str, extra: &[&str]) -> Child {
    let mut flags = with_board(board);
    flags.extend(extra.iter().map(|flag| (*flag).to_owned()));
    let flags: Vec<&str> = flags.iter().map(String::as_str).collect();
    let mut command = Command::new(BINARY);
    command.env("BOARD_TOKEN", "t");
    spawn_host_with(command, dir, free_port(), free_port(), &flags)
}

#[test]
fn a_host_with_a_board_binds_its_a2a_socket_and_removes_it_on_sigterm() {
    let dir = scratch("a2a");
    let a2a = dir.join("redil").join("a2a.sock");
    let mut host = spawn_board_host(&dir, &fake_board(), &[]);
    until("the a2a socket", || a2a.exists());
    let (status, log) = terminate(&mut host);
    assert!(status.success(), "SIGTERM must exit 0, got {status}: {log}");
    assert!(!a2a.exists(), "the a2a socket is gone after a clean stop: {log}");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_host_without_a_board_leaves_another_hosts_a2a_socket_alone() {
    let dir = scratch("noboard");
    let mint = dir.join("pair.sock");
    let redil = dir.join("redil");
    std::fs::create_dir_all(&redil).expect("the runtime folder");
    std::fs::set_permissions(&redil, std::os::unix::fs::PermissionsExt::from_mode(0o700)).expect("private");
    let a2a = redil.join("a2a.sock");
    // The core host on the same XDG_RUNTIME_DIR, serving its leads.
    let other = std::os::unix::net::UnixListener::bind(&a2a).expect("the other host's socket");
    let mut host = spawn_host(&dir, free_port(), free_port(), &[]);
    until("the mint socket", || mint.exists());
    std::thread::sleep(Duration::from_millis(300));
    let (status, log) = terminate(&mut host);
    assert!(status.success(), "SIGTERM must exit 0, got {status}: {log}");
    assert!(a2a.exists(), "a host with no board never touches the a2a socket: {log}");
    assert!(std::os::unix::net::UnixStream::connect(&a2a).is_ok(), "the other host still answers on it");
    assert!(!log.contains("a2a"), "{log}");
    drop(other);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn no_a2a_socket_without_driver_workers() {
    let dir = scratch("noa2a");
    let mint = dir.join("pair.sock");
    let mut host = spawn_board_host(&dir, &fake_board(), &["--driver-workers=false"]);
    until("the mint socket", || mint.exists());
    std::thread::sleep(Duration::from_millis(300));
    assert!(!dir.join("redil").join("a2a.sock").exists(), "no drivers, no lead socket");
    let _ = host.kill();
    let _ = host.wait();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_host_with_a_board_and_no_runtime_dir_names_the_flag_and_leaves_no_mint_socket() {
    let dir = scratch("nortdir");
    let mint = dir.join("pair.sock");
    let mut child = Command::new(BINARY);
    child
        .args(["serve", "--session", "at-hl-test", "--socket", &dir.join("herdr.sock").display().to_string()])
        .args(with_board(&fake_board()))
        .args(["--gateway-port", &free_port().to_string(), "--pair-port", &free_port().to_string()])
        .args(["--mint-socket", &mint.display().to_string(), "--osewa-bin", "/bin/false", "--server-key", "AAAA", "--device-name-prefix", "at-dev-"])
        .env("HOME", dir.join("home"))
        .env("XDG_STATE_HOME", dir.join("state"))
        .env("BOARD_TOKEN", "t")
        .env_remove("XDG_RUNTIME_DIR")
        .env_remove("AT_DRIVER_WORKERS")
        .stdin(Stdio::null());
    std::fs::create_dir_all(dir.join("home")).expect("home");
    let out = child.output().expect("run the host");
    let log = String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success(), "{log}");
    assert!(log.contains("--driver-workers=false"), "{log}");
    assert!(!mint.exists(), "the mint socket is released: {log}");
    let _ = std::fs::remove_dir_all(&dir);
}
