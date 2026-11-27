//! A JSON-RPC 2.0 peer over newline-delimited JSON, one object per line.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use serde::Deserialize;
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::sync::{mpsc, oneshot};

use super::transcript;

pub const METHOD_NOT_FOUND: i64 = -32601;

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct RpcError {
    pub code: i64,
    pub message: String,
}

pub type Reply = Result<Value, RpcError>;

/// What the other side sent that no awaited call claimed, in arrival order.
#[derive(Debug, Clone, PartialEq)]
pub enum Incoming {
    Request { id: Value, method: String, params: Value },
    Notification { method: String, params: Value },
    /// The answer to a call made with [`Peer::send`].
    Response { id: u64, reply: Reply },
    /// The stream ended or failed; nothing follows.
    Closed(String),
}

#[derive(Deserialize)]
struct Wire {
    id: Option<Value>,
    method: Option<String>,
    params: Option<Value>,
    result: Option<Value>,
    error: Option<RpcError>,
}

enum Route {
    Waiter(oneshot::Sender<Reply>),
    Stream,
}

/// `None` once the stream closed, so a call made after that fails instead of
/// waiting forever.
type Pending = Arc<Mutex<Option<HashMap<u64, Route>>>>;

#[derive(Clone)]
pub struct Peer {
    out: mpsc::UnboundedSender<String>,
    pending: Pending,
    next: Arc<AtomicU64>,
}

impl Peer {
    pub fn spawn<R, W>(reader: R, writer: W) -> (Peer, mpsc::UnboundedReceiver<Incoming>)
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        let (out, out_rx) = mpsc::unbounded_channel();
        let (incoming, incoming_rx) = mpsc::unbounded_channel();
        let pending: Pending = Arc::new(Mutex::new(Some(HashMap::new())));
        tokio::spawn(write_lines(writer, out_rx));
        tokio::spawn(read_lines(reader, pending.clone(), incoming));
        (Peer { out, pending, next: Arc::new(AtomicU64::new(1)) }, incoming_rx)
    }

    /// Sends a request and waits for its answer.
    pub async fn call(&self, method: &str, params: Value) -> anyhow::Result<Value> {
        let (tx, rx) = oneshot::channel();
        self.request(method, params, Route::Waiter(tx))?;
        match rx.await {
            Ok(Ok(value)) => Ok(value),
            Ok(Err(error)) => anyhow::bail!("{method} failed: {} ({})", error.message, error.code),
            Err(_) => anyhow::bail!("{method}: the agent closed before answering"),
        }
    }

    /// Sends a request whose answer arrives later as [`Incoming::Response`],
    /// in order with everything the agent sent before it.
    pub fn send(&self, method: &str, params: Value) -> anyhow::Result<u64> {
        self.request(method, params, Route::Stream)
    }

    pub fn notify(&self, method: &str, params: Value) -> anyhow::Result<()> {
        self.write(json!({"jsonrpc": "2.0", "method": method, "params": params}))
    }

    pub fn respond(&self, id: Value, result: Value) -> anyhow::Result<()> {
        self.write(json!({"jsonrpc": "2.0", "id": id, "result": result}))
    }

    pub fn respond_error(&self, id: Value, code: i64, message: &str) -> anyhow::Result<()> {
        self.write(json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}}))
    }

    fn request(&self, method: &str, params: Value, route: Route) -> anyhow::Result<u64> {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        {
            let mut pending = self.pending.lock().map_err(|_| anyhow::anyhow!("pending calls poisoned"))?;
            let Some(pending) = pending.as_mut() else {
                anyhow::bail!("{method}: the agent has closed");
            };
            pending.insert(id, route);
        }
        let sent = self.write(json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}));
        if sent.is_err() {
            if let Ok(mut pending) = self.pending.lock() {
                if let Some(pending) = pending.as_mut() {
                    pending.remove(&id);
                }
            }
        }
        sent.map(|()| id)
    }

    fn write(&self, message: Value) -> anyhow::Result<()> {
        self.out.send(message.to_string()).map_err(|_| anyhow::anyhow!("the agent's input is closed"))
    }
}

async fn write_lines<W: AsyncWrite + Unpin>(mut writer: W, mut lines: mpsc::UnboundedReceiver<String>) {
    while let Some(mut line) = lines.recv().await {
        line.push('\n');
        if let Err(error) = writer.write_all(line.as_bytes()).await {
            transcript::warn(&format!("writing to the agent failed: {error}"));
            return;
        }
        if let Err(error) = writer.flush().await {
            transcript::warn(&format!("writing to the agent failed: {error}"));
            return;
        }
    }
}

async fn read_lines<R: AsyncRead + Unpin>(reader: R, pending: Pending, incoming: mpsc::UnboundedSender<Incoming>) {
    let mut lines = BufReader::new(reader).lines();
    let reason = loop {
        match lines.next_line().await {
            Ok(Some(line)) => route(&line, &pending, &incoming),
            Ok(None) => break "the agent closed its output".to_string(),
            Err(error) => break format!("reading from the agent failed: {error}"),
        }
    };
    // Dropping the waiters fails every call still waiting.
    if let Ok(mut pending) = pending.lock() {
        pending.take();
    }
    let _ = incoming.send(Incoming::Closed(reason));
}

fn route(line: &str, pending: &Pending, incoming: &mpsc::UnboundedSender<Incoming>) {
    if line.trim().is_empty() {
        return;
    }
    let wire: Wire = match serde_json::from_str(line) {
        Ok(wire) => wire,
        Err(error) => {
            transcript::warn(&format!("skipped a line that is not JSON-RPC ({error})"));
            return;
        }
    };
    let params = wire.params.unwrap_or(Value::Null);
    let message = match (wire.method, wire.id) {
        (Some(method), Some(id)) => Incoming::Request { id, method, params },
        (Some(method), None) => Incoming::Notification { method, params },
        (None, Some(id)) => {
            let Some(id) = id.as_u64() else {
                transcript::warn(&format!("skipped a response to an id this side never sent: {id}"));
                return;
            };
            let reply = match wire.error {
                Some(error) => Err(error),
                None => Ok(wire.result.unwrap_or(Value::Null)),
            };
            let route = pending.lock().ok().and_then(|mut pending| pending.as_mut().and_then(|p| p.remove(&id)));
            match route {
                Some(Route::Waiter(waiter)) => {
                    let _ = waiter.send(reply);
                    return;
                }
                Some(Route::Stream) => Incoming::Response { id, reply },
                None => {
                    transcript::warn(&format!("skipped a response to an id this side never sent: {id}"));
                    return;
                }
            }
        }
        (None, None) => {
            transcript::warn("skipped a message with neither a method nor an id");
            return;
        }
    };
    let _ = incoming.send(message);
}
