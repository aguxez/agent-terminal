//! Fixtures for tests that run a program the test wrote.

use std::path::Path;
use std::process::Command;

/// `body` at `path` as an executable script, written by a child process.
/// Tests run on threads of one process: while this one held the file open to
/// write it, a fork on another thread would carry the descriptor into its
/// child until that child execs, and running the script then fails with
/// `Text file busy`.
pub fn write_script(path: &Path, body: &str) {
    let source = path.with_extension("source");
    std::fs::write(&source, body).expect("the script's source");
    let installed = Command::new("install").arg("-m").arg("755").arg(&source).arg(path).status().expect("install runs");
    assert!(installed.success(), "install wrote {}", path.display());
}

/// A `vb` that records its arguments and `BOARD_URL` in `record`, then exits
/// with `exit`. No board is behind it: the test reads what it was told.
pub fn recording_vb(dir: &Path, record: &Path, exit: u8) -> std::path::PathBuf {
    let script = dir.join("vb");
    write_script(
        &script,
        &format!(
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > {record}\nprintf 'BOARD_URL=%s\\n' \"$BOARD_URL\" >> {record}\nexit {exit}\n",
            record = record.display()
        ),
    );
    script
}

/// A `vb` that appends each call, with what it read on stdin, to `log`, and
/// exits 0: every write the host makes as a profile, in order.
pub fn logging_vb(dir: &Path, log: &Path) -> std::path::PathBuf {
    let script = dir.join("vb");
    write_script(&script, &format!("#!/bin/sh\nin=$(cat)\nprintf '%s <%s>\\n' \"$*\" \"$in\" >> {}\n", log.display()));
    script
}

/// A socket file nobody listens on, as a host that died leaves one. Shut
/// before it is dropped: a child another test thread is forking holds it
/// until that child execs.
pub fn leftover_socket(path: &Path) {
    let listener = std::os::unix::net::UnixListener::bind(path).expect("a socket");
    socket2::SockRef::from(&listener).shutdown(std::net::Shutdown::Read).expect("shut");
}

/// Whether `request` is another process on this machine asking a new port
/// what it serves. No fake here serves `/`, so a fake drops it unrecorded.
pub fn is_port_probe(request: &str) -> bool {
    request.starts_with("GET / ")
}

/// A board that answers `routes` (`"<METHOD> <path>"`, then the JSON body) and
/// keeps every request as `"<METHOD> <path> <body>"`. Any other route is a 404.
pub async fn fake_board(routes: Vec<(&'static str, &'static str)>) -> (String, std::sync::Arc<std::sync::Mutex<Vec<String>>>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.expect("a port");
    let port = listener.local_addr().expect("its port").port();
    let seen = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let kept = seen.clone();
    tokio::spawn(async move {
        loop {
            let Ok((mut socket, _)) = listener.accept().await else { return };
            let mut buffer = vec![0_u8; 8192];
            let Ok(read) = socket.read(&mut buffer).await else { continue };
            let request = String::from_utf8_lossy(&buffer[..read]).into_owned();
            if is_port_probe(&request) {
                continue;
            }
            let mut words = request.split_whitespace();
            let route = format!("{} {}", words.next().unwrap_or_default(), words.next().unwrap_or_default());
            let body = request.split("\r\n\r\n").nth(1).unwrap_or_default().to_owned();
            kept.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(format!("{route} {body}"));
            let (status, answer) = match routes.iter().find(|(known, _)| *known == route) {
                Some((_, answer)) => ("200 OK", *answer),
                None => ("404 Not Found", r#"{"error":{"code":"not_found","message":"nope"}}"#),
            };
            let reply = format!(
                "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{answer}",
                answer.len()
            );
            let _ = socket.write_all(reply.as_bytes()).await;
        }
    });
    (format!("http://127.0.0.1:{port}/api/board"), seen)
}
