//! Connecting to one driver's socket and waiting for its `Ready`.

use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use at_a2a::{FromDriver, Open};
use tokio::time::{sleep, timeout, Instant};

use crate::agent::client::{DriverClient, DriverReader, DriverWriter};
use crate::pairing::ensure_private_dir;

/// How long the host waits for a freshly spawned driver to listen and say
/// Ready. A first Hermes start in a fresh home prepares its dependencies,
/// well past a warm start's 7.5 s, and a driver closed mid-install leaves
/// that home half made.
pub const READY_WITHIN: Duration = Duration::from_secs(60);

const RETRY_EVERY: Duration = Duration::from_millis(50);

/// What a driver said about itself when it came up.
#[derive(Debug, Clone, PartialEq)]
pub struct Ready {
    pub harness: String,
    pub session: String,
    pub open: Option<Open>,
}

/// `$XDG_RUNTIME_DIR/redil/drivers`, private to the user.
pub fn socket_dir() -> Result<PathBuf> {
    let runtime = std::env::var_os("XDG_RUNTIME_DIR")
        .filter(|value| !value.is_empty())
        .ok_or_else(|| anyhow!("XDG_RUNTIME_DIR is not set"))?;
    socket_dir_in(Path::new(&runtime))
}

fn socket_dir_in(runtime_dir: &Path) -> Result<PathBuf> {
    let redil = runtime_dir.join("redil");
    ensure_private_dir(&redil)?;
    let dir = redil.join("drivers");
    ensure_private_dir(&dir)?;
    Ok(dir)
}

pub fn socket_for(dir: &Path, profile: &str) -> PathBuf {
    dir.join(format!("{profile}.sock"))
}

/// Connects (retrying while the driver is still starting) and waits for `Ready`,
/// all within `within`; a driver that is silent must not hang the host.
pub async fn connect_ready(
    path: &Path,
    within: Duration,
) -> Result<(Ready, DriverReader, DriverWriter)> {
    connect(path, within, true).await
}

/// One connect, then `Ready` within `within`: for a driver that should be up
/// already, so a socket a crashed driver left behind costs one refused connect.
pub async fn connect_ready_once(
    path: &Path,
    within: Duration,
) -> Result<(Ready, DriverReader, DriverWriter)> {
    connect(path, within, false).await
}

async fn connect(
    path: &Path,
    within: Duration,
    retry: bool,
) -> Result<(Ready, DriverReader, DriverWriter)> {
    let deadline = Instant::now() + within;
    let timed_out = || anyhow!("driver at {} not ready within {within:?}", path.display());
    let client = loop {
        match DriverClient::connect(path).await {
            Ok(client) => break client,
            Err(error) if !retry => return Err(error),
            Err(error) => {
                if Instant::now() + RETRY_EVERY >= deadline {
                    return Err(error.context(timed_out()));
                }
                sleep(RETRY_EVERY).await;
            }
        }
    };
    let (mut reader, writer) = client.into_split();
    let left = deadline.saturating_duration_since(Instant::now());
    let first = timeout(left, reader.next())
        .await
        .map_err(|_| timed_out())?
        .with_context(|| format!("reading Ready from {}", path.display()))?;
    match first {
        Some(FromDriver::Ready {
            harness,
            session,
            open,
        }) => Ok((
            Ready {
                harness,
                session,
                open,
            },
            reader,
            writer,
        )),
        Some(FromDriver::Exited { reason }) => bail!("the driver exited before Ready: {reason}"),
        Some(other) => bail!("driver at {} said {other:?} before Ready", path.display()),
        None => bail!("driver at {} closed before Ready", path.display()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agent::run::{run, AgentOptions, Harness};
    use tokio::net::UnixListener;

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("redil-conn-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("mkdir");
        dir
    }

    #[tokio::test]
    async fn connect_ready_reads_ready() {
        let dir = scratch("ready");
        let socket = dir.join("w.sock");
        let options = AgentOptions {
            harness: Harness::Hermes,
            socket: socket.clone(),
            cwd: dir.clone(),
            model: None,
            resume: None,
            command: vec![
                "python3".into(),
                "-I".into(),
                concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/fake_acp.py").into(),
            ],
            harness_args: Vec::new(),
            task_file: None,
            access: None,
            read_only: false,
        };
        let driver = tokio::spawn(run(options));
        let (ready, _reader, _writer) = connect_ready(&socket, Duration::from_secs(10))
            .await
            .expect("ready");
        assert_eq!(ready.harness, "hermes");
        assert_eq!(ready.session, "s1");
        assert_eq!(ready.open, None);
        driver.abort();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_driver_that_cannot_start_says_why() {
        let dir = scratch("why");
        let socket = dir.join("w.sock");
        let options = AgentOptions {
            harness: Harness::Hermes,
            socket: socket.clone(),
            cwd: dir.clone(),
            model: Some("nobody:nothing".into()),
            resume: None,
            command: vec![
                "python3".into(),
                "-I".into(),
                concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/fake_acp.py").into(),
            ],
            harness_args: Vec::new(),
            task_file: None,
            access: None,
            read_only: false,
        };
        let driver = tokio::spawn(run(options));
        let Err(error) = connect_ready(&socket, Duration::from_secs(10)).await else { panic!("it came up") };
        assert!(format!("{error:#}").contains("takes no model over ACP"), "{error:#}");
        assert!(driver.await.expect("joined").is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_socket_that_never_says_ready_times_out() {
        let dir = scratch("silent");
        let socket = dir.join("w.sock");
        let listener = UnixListener::bind(&socket).expect("bind");
        let server = tokio::spawn(async move {
            let _held = listener.accept().await;
            sleep(Duration::from_secs(30)).await;
        });
        let started = Instant::now();
        let error = connect_ready(&socket, Duration::from_millis(300))
            .await
            .map(|_| ())
            .expect_err("silent driver");
        assert!(error.to_string().contains("not ready within"), "{error}");
        assert!(started.elapsed() < Duration::from_secs(5));
        server.abort();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_missing_socket_times_out_too() {
        let dir = scratch("missing");
        let error = connect_ready(&dir.join("none.sock"), Duration::from_millis(200))
            .await
            .map(|_| ())
            .expect_err("no socket");
        assert!(error.to_string().contains("not ready within"), "{error}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn socket_dir_is_private() {
        use std::os::unix::fs::PermissionsExt;
        let runtime = scratch("runtime");
        let dir = socket_dir_in(&runtime).expect("dir");
        assert_eq!(dir, runtime.join("redil/drivers"));
        let mode = std::fs::metadata(&dir).expect("meta").permissions().mode() & 0o777;
        assert_eq!(mode, 0o700);
        assert_eq!(socket_for(&dir, "alice"), dir.join("alice.sock"));
        let _ = std::fs::remove_dir_all(&runtime);
    }
}
