//! The startup and shutdown the unit depends on: the host binds its ports before
//! herdr answers, so a slow herdr cannot crash-loop it, and SIGTERM ends it with
//! exit status 0 and no mint socket left behind.

use std::io::Read;
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

const BINARY: &str = env!("CARGO_BIN_EXE_agent-terminal-host");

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
fn spawn_host(dir: &Path, gateway_port: u16, pair_port: u16) -> Child {
    let home = dir.join("home");
    std::fs::create_dir_all(&home).expect("home");
    Command::new(BINARY)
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
        .env("HOME", &home)
        .env("XDG_STATE_HOME", dir.join("state"))
        .env("XDG_RUNTIME_DIR", dir)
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
    let mut host = spawn_host(&dir, gateway_port, pair_port);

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
