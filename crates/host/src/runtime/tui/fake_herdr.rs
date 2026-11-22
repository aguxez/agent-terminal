//! A scripted herdr socket for tests: real JSON lines over a real unix socket,
//! with no session behind it, so the host's herdr code can be exercised without
//! touching a running herdr.

use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixListener;

use crate::runtime::tui::herdr::Client;

/// What the fake answers one request with.
pub enum Reply {
    /// A `result` object, as herdr sends it.
    Result(Value),
    /// herdr's own refusal, which the host tells apart by code.
    Refused { code: &'static str, message: &'static str },
    /// Take the request and never answer, like a herdr that stopped serving.
    Silence,
}

/// One request the host sent, in order.
pub type Request = (String, Value);

type Handler = Arc<dyn Fn(&str, &Value) -> Reply + Send + Sync>;

static NEXT: AtomicU64 = AtomicU64::new(0);

/// A herdr socket whose answers are a closure of the test.
pub struct FakeHerdr {
    dir: PathBuf,
    requests: Arc<Mutex<Vec<Request>>>,
}

impl FakeHerdr {
    /// Start answering on a socket of its own; the directory goes away with it.
    pub fn start(handler: Handler) -> Self {
        let dir = std::env::temp_dir().join(format!(
            "at-fake-herdr-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&dir).expect("fake herdr directory");
        let socket = dir.join("herdr.sock");
        let listener = UnixListener::bind(&socket).expect("bind the fake herdr socket");
        let requests = Arc::new(Mutex::new(Vec::new()));
        let recorded = Arc::clone(&requests);
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let handler = Arc::clone(&handler);
                let requests = Arc::clone(&recorded);
                tokio::spawn(async move {
                    let mut reader = BufReader::new(stream);
                    let mut line = String::new();
                    if reader.read_line(&mut line).await.unwrap_or(0) == 0 {
                        return;
                    }
                    let Ok(value) = serde_json::from_str::<Value>(line.trim_end()) else { return };
                    let method = value.get("method").and_then(Value::as_str).unwrap_or_default().to_owned();
                    let params = value.get("params").cloned().unwrap_or(Value::Null);
                    if let Ok(mut requests) = requests.lock() {
                        requests.push((method.clone(), params.clone()));
                    }
                    let answer = match handler(&method, &params) {
                        Reply::Result(result) => json!({ "id": value["id"], "result": result }),
                        Reply::Refused { code, message } => {
                            json!({ "id": value["id"], "error": { "code": code, "message": message } })
                        }
                        // Held open, never answered: the caller must time out on
                        // its own rather than see the socket close.
                        Reply::Silence => {
                            tokio::time::sleep(Duration::from_secs(3600)).await;
                            return;
                        }
                    };
                    let mut text = answer.to_string();
                    text.push('\n');
                    let _ = reader.get_mut().write_all(text.as_bytes()).await;
                    let _ = reader.get_mut().flush().await;
                });
            }
        });
        Self { dir, requests }
    }

    pub fn client(&self) -> Client {
        Client::new(self.dir.join("herdr.sock"))
    }

    pub fn requests(&self) -> Vec<Request> {
        self.requests.lock().map(|requests| requests.clone()).unwrap_or_default()
    }

    /// The requests that wrote into a pane: what a refusal must not produce.
    pub fn typed(&self) -> Vec<Request> {
        self.requests()
            .into_iter()
            .filter(|(method, _)| {
                matches!(method.as_str(), "pane.send_text" | "pane.send_keys" | "pane.send_input" | "agent.prompt")
            })
            .collect()
    }

    /// Wait until the host sent `method`, so a background task can be watched
    /// without sleeping a fixed time.
    pub async fn await_method(&self, method: &str, limit: Duration) -> bool {
        let deadline = Instant::now() + limit;
        while Instant::now() < deadline {
            if self.requests().iter().any(|(sent, _)| sent == method) {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        false
    }
}

impl Drop for FakeHerdr {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}
