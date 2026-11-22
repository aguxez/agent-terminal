//! The board's HTTP API, as one client.
//!
//! Every request the host makes to a board goes through here, and every answer
//! is decoded into a typed shape at this boundary: no `serde_json::Value`
//! leaves this module. The shapes come from `GET /openapi.json` on a board of
//! [`WRITTEN_FOR`](crate::board::WRITTEN_FOR).
//!
//! The token is a secret. It is read from `BOARD_TOKEN` or from the file
//! `vb serve` writes for its board, sent as a bearer header, and never put in
//! an error, a log line or a `Debug` rendering.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{bail, Context, Result};
use serde::de::DeserializeOwned;
use serde::Deserialize;

use crate::board::WRITTEN_FOR;

/// The board's own cap is 300 seconds; a long-poll that holds this long leaves
/// room for the answer to come back before the next one is due.
const EVENT_WAIT: u32 = 25;
/// Discovery and the rest are local, so a board that does not answer quickly is
/// a board that is not running.
const DISCOVERY_TIMEOUT: Duration = Duration::from_secs(5);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

/// A client for one board, writing as the token's principal.
#[derive(Clone)]
pub struct Client {
    http: reqwest::Client,
    url: String,
    token: String,
    me: Me,
}

/// A client that reached its board, and what the start should say about it.
#[derive(Debug)]
pub struct Opened {
    pub client: Client,
    /// A board of another version than the one this was written against.
    pub note: Option<String>,
}

impl std::fmt::Debug for Client {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.debug_struct("Client").field("url", &self.url).field("token", &"***").finish()
    }
}

impl Client {
    /// Reach the board at `url`: its discovery, its token (the one given, else
    /// `BOARD_TOKEN`, else the file `vb serve` wrote) and who that token is.
    pub async fn open(url: &str, token: Option<String>) -> Result<Opened> {
        let parsed = reqwest::Url::parse(url).with_context(|| format!("{url} is not a board URL"))?;
        if !is_loopback(&parsed) {
            bail!(
                "{url} is not a local board: only a `vb serve` board on 127.0.0.1 is supported, at its full URL (http://127.0.0.1:<port>/api/board)"
            );
        }
        let http = reqwest::Client::builder()
            .timeout(REQUEST_TIMEOUT)
            .build()
            .context("building the board's HTTP client")?;
        let mut bare = Self { http, url: url.trim_end_matches('/').to_owned(), token: String::new(), me: Me::default() };
        let discovery: Discovery = bare.discover().await?;
        let note = (discovery.version != WRITTEN_FOR).then(|| {
            format!(
                "board at {} speaks {}; this host was written against {WRITTEN_FOR}",
                bare.url, discovery.version
            )
        });
        let token = match token {
            Some(token) => token,
            None => token_from_env().or_else(|| token_written_for(&bare.url, &config_home())).ok_or_else(|| {
                anyhow::anyhow!(
                    "no token for the board at {}: run `vb serve` for it, or set BOARD_TOKEN",
                    bare.url
                )
            })?,
        };
        bare.token = token;
        bare.me = bare.identity().await?;
        Ok(Opened { client: bare, note })
    }

    pub fn url(&self) -> &str {
        &self.url
    }

    /// A client for a board no test talks to: the URL it was given and who it
    /// writes as, with no discovery and no token.
    #[cfg(test)]
    pub(crate) fn for_test(url: &str, principal: &str) -> Self {
        Self {
            http: reqwest::Client::new(),
            url: url.trim_end_matches('/').to_owned(),
            token: String::new(),
            me: Me { actor: principal.to_owned(), principal: principal.to_owned() },
        }
    }

    /// The principal the token belongs to; a profile's actor is this plus `+name`.
    pub fn principal(&self) -> &str {
        &self.me.principal
    }

    pub fn actor(&self) -> &str {
        &self.me.actor
    }

    /// Discovery, which the board answers without a token.
    async fn discover(&self) -> Result<Discovery> {
        let response = self
            .http
            .get(&self.url)
            .timeout(DISCOVERY_TIMEOUT)
            .send()
            .await
            .with_context(|| format!("asking the board at {} who it is", self.url))?;
        let status = response.status();
        let body = response.text().await.context("reading the board's discovery")?;
        if !status.is_success() {
            return Err(board_error(status.as_u16(), &body));
        }
        serde_json::from_str(&body).with_context(|| format!("decoding the board's discovery at {}", self.url))
    }

    async fn identity(&self) -> Result<Me> {
        self.get("/me", &[]).await
    }

    /// The tasks in one state, oldest first; `channel` narrows it to one
    /// channel, `None` to every channel the token reads.
    pub async fn tasks(&self, state: &str, channel: Option<&str>) -> Result<Vec<Message>> {
        let mut query = vec![("state", state.to_owned())];
        if let Some(channel) = channel {
            query.push(("channel", channel.to_owned()));
        }
        let page: TaskPage = self.get("/tasks", &query).await?;
        Ok(page.tasks.into_iter().map(|thread| thread.message).collect())
    }

    /// One thread: its root and every reply.
    pub async fn thread(&self, id: &str) -> Result<Detail> {
        self.get(&format!("/messages/{id}"), &[]).await
    }

    /// Board events after `after`, holding the request up to [`EVENT_WAIT`] for
    /// a match. Without `after` the board starts at its head, which is how a
    /// fresh tail finds where it is without replaying the log.
    pub async fn events(&self, after: Option<&str>) -> Result<Page> {
        let mut query = vec![("wait", EVENT_WAIT.to_string())];
        if let Some(after) = after {
            query.push(("after", after.to_owned()));
        }
        self.get("/events", &query).await
    }

    /// Where the feed is now, without waiting for anything.
    pub async fn head(&self) -> Result<Option<String>> {
        let page: Page = self.get("/events", &[("wait", "0".to_owned())]).await?;
        Ok(page.cursor)
    }

    async fn get<T: DeserializeOwned>(&self, path: &str, query: &[(&str, String)]) -> Result<T> {
        let mut request = self.http.get(format!("{}{path}", self.url)).bearer_auth(&self.token);
        if !query.is_empty() {
            request = request.query(query);
        }
        let response = request.send().await.with_context(|| format!("asking the board at {}{path}", self.url))?;
        let status = response.status();
        let body = response.text().await.with_context(|| format!("reading the board's answer from {path}"))?;
        if !status.is_success() {
            return Err(board_error(status.as_u16(), &body));
        }
        serde_json::from_str(&body).with_context(|| format!("decoding the board's answer from {path}"))
    }
}

/// Only a board on the loopback address is reachable with the token `vb serve`
/// writes, and only there does the board hold no TLS. The URL names its mount
/// (`/api/board`), which is where discovery and every route hang off.
fn is_loopback(url: &reqwest::Url) -> bool {
    url.scheme() == "http" && url.host_str() == Some("127.0.0.1") && url.port().is_some() && !url.path().trim_end_matches('/').is_empty()
}

fn token_from_env() -> Option<String> {
    std::env::var("BOARD_TOKEN").ok().filter(|token| !token.trim().is_empty())
}

fn config_home() -> PathBuf {
    match std::env::var_os("XDG_CONFIG_HOME").filter(|value| !value.is_empty()) {
        Some(home) => PathBuf::from(home),
        None => PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".config"),
    }
}

/// The token `vb serve` keeps for its board: one file per board under
/// `board/local`, mode 0600, naming its `url` and `token`. The token is never
/// returned for a URL that is not the one asked for.
pub fn token_written_for(url: &str, config_home: &Path) -> Option<String> {
    let entries = std::fs::read_dir(config_home.join("board").join("local")).ok()?;
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|extension| extension.to_str()) != Some("json") {
            continue;
        }
        let Ok(text) = std::fs::read_to_string(&path) else { continue };
        let Ok(written) = serde_json::from_str::<Written>(&text) else { continue };
        if written.url.trim_end_matches('/') == url.trim_end_matches('/') && !written.token.is_empty() {
            return Some(written.token);
        }
    }
    None
}

#[derive(Deserialize)]
struct Written {
    url: String,
    token: String,
}

/// The board's own error document, which says what failed and why.
fn board_error(status: u16, body: &str) -> anyhow::Error {
    match serde_json::from_str::<Failure>(body) {
        Ok(failure) => anyhow::anyhow!("the board answered {}: {} ({})", status, failure.error.message, failure.error.code),
        Err(_) => anyhow::anyhow!("the board answered {status}"),
    }
}

#[derive(Deserialize)]
struct Failure {
    error: FailureBody,
}

#[derive(Deserialize)]
struct FailureBody {
    code: String,
    message: String,
}

#[derive(Debug, Clone, Default, Deserialize)]
struct Discovery {
    #[serde(default)]
    version: String,
}

/// Who a token writes as.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Me {
    #[serde(default)]
    actor: String,
    #[serde(default)]
    principal: String,
}

/// A message: a thread's root or one of its replies.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Message {
    pub id: String,
    #[serde(default)]
    pub channel: String,
    #[serde(default)]
    pub text: String,
    /// The thread's key, which is not its root's id.
    #[serde(default)]
    pub thread: Option<String>,
    /// The thread root, null on a root.
    #[serde(default)]
    pub re: Option<String>,
    #[serde(default)]
    pub by: Option<By>,
    #[serde(default)]
    pub created_at: Option<String>,
    /// The labels on the message; a task's `agent=<kind>` is one of them.
    #[serde(default)]
    pub labels: BTreeMap<String, String>,
    #[serde(default)]
    pub task: Option<Task>,
}

impl Message {
    /// The id of the thread this message belongs to.
    pub fn root(&self) -> &str {
        self.re.as_deref().unwrap_or(&self.id)
    }

    /// The actor that wrote it, when the board says.
    pub fn actor(&self) -> Option<&str> {
        self.by.as_ref().map(By::actor)
    }
}

/// A thread's task state.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Task {
    pub state: String,
    #[serde(default)]
    pub owner: Option<String>,
    /// The one actor that may claim it, or null for anyone.
    #[serde(rename = "for", default)]
    pub assigned: Option<String>,
    #[serde(default)]
    pub epoch: u64,
    #[serde(default)]
    pub claim: Option<Claim>,
}

/// Who holds a task, and until when. The claim's token is never in a view.
#[derive(Debug, Clone, Deserialize)]
pub struct Claim {
    pub actor: String,
    pub until: String,
}

/// Who a message is attributed to: the board sends the record on a message and
/// a plain actor id on a task.
#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub enum By {
    Record(Record),
    Actor(String),
}

impl By {
    pub fn actor(&self) -> &str {
        match self {
            By::Record(record) => &record.actor,
            By::Actor(actor) => actor,
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Record {
    pub actor: String,
    #[serde(default)]
    pub principal: Option<String>,
    #[serde(default)]
    pub profile: Option<String>,
}

#[derive(Deserialize)]
struct TaskPage {
    tasks: Vec<Thread>,
}

/// A thread as the task list shows it: its root and how many replies it has.
#[derive(Deserialize)]
struct Thread {
    message: Message,
}

/// One thread with its replies.
#[derive(Debug, Deserialize)]
pub struct Detail {
    pub message: Message,
    #[serde(default)]
    pub replies: Vec<Message>,
}

/// A page of the event feed.
#[derive(Debug, Deserialize)]
pub struct Page {
    #[serde(default)]
    pub events: Vec<Event>,
    #[serde(default)]
    pub cursor: Option<String>,
}

/// One board event.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Event {
    #[serde(default)]
    pub cursor: String,
    #[serde(rename = "type")]
    pub kind: String,
    #[serde(default)]
    pub payload: Payload,
    #[serde(default)]
    pub message: Option<Message>,
}

/// The fields of an event's payload this host reads; every event type carries
/// its own, so all of them are optional.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Payload {
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default)]
    pub channel: Option<String>,
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub re: Option<String>,
    #[serde(default)]
    pub thread: Option<String>,
    #[serde(rename = "for", default)]
    pub assigned: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    /// A board that answers `routes` by path, one request per connection. A
    /// path it does not know is the board's own 404 document.
    async fn fake_board(routes: Vec<(&'static str, &'static str)>) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("a port");
        let port = listener.local_addr().expect("the port it took").port();
        tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else { return };
                let routes = routes.clone();
                tokio::spawn(async move {
                    let mut buffer = vec![0_u8; 8192];
                    let Ok(read) = socket.read(&mut buffer).await else { return };
                    let request = String::from_utf8_lossy(&buffer[..read]).into_owned();
                    let target = request.split_whitespace().nth(1).unwrap_or("/").to_owned();
                    let path = target.split('?').next().unwrap_or("/");
                    let known = routes.iter().any(|(route, _)| *route == path);
                    let body = routes
                        .iter()
                        .find(|(route, _)| *route == path)
                        .map(|(_, body)| *body)
                        .unwrap_or(r#"{"error":{"code":"not_found","message":"nope"}}"#);
                    let status = if known { "200 OK" } else { "404 Not Found" };
                    let answer = format!(
                        "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = socket.write_all(answer.as_bytes()).await;
                });
            }
        });
        format!("http://127.0.0.1:{port}/api/board")
    }

    fn discovery(version: &'static str) -> &'static str {
        Box::leak(
            format!(r#"{{"version":"{version}","url":"http://127.0.0.1:1/api/board","audience":"x"}}"#).into_boxed_str(),
        )
    }

    const ME: &str = r#"{"actor":"local:user:ada","principal":"local:user:ada","handle":"ada"}"#;

    #[tokio::test]
    async fn a_version_this_was_not_written_against_is_a_note_not_a_refusal() {
        let url = fake_board(vec![("/api/board", discovery("0.60.0")), ("/api/board/me", ME)]).await;
        let opened = Client::open(&url, Some("token".into())).await.expect("a board of another version still opens");
        let note = opened.note.expect("a note names the version");
        assert!(note.contains("0.60.0"), "{note}");
        assert!(note.contains(WRITTEN_FOR), "{note}");
        assert_eq!(opened.client.principal(), "local:user:ada");

        let url = fake_board(vec![("/api/board", discovery(WRITTEN_FOR)), ("/api/board/me", ME)]).await;
        assert!(Client::open(&url, Some("token".into())).await.expect("the version this was written for").note.is_none());
    }

    #[tokio::test]
    async fn a_board_that_is_not_on_loopback_is_refused() {
        for url in ["https://example.com/api/board", "http://example.com/api/board"] {
            let error = Client::open(url, Some("token".into())).await.expect_err("refused").to_string();
            assert!(error.contains("127.0.0.1"), "{url}: {error}");
        }
        let error = Client::open("http://127.0.0.1:4100", Some("token".into())).await.expect_err("no mount").to_string();
        assert!(error.contains("/api/board"), "a board's URL names its mount: {error}");
    }

    #[test]
    fn the_token_is_the_one_written_for_that_board_url() {
        let home = std::env::temp_dir().join(format!("at-board-token-{}", std::process::id()));
        let local = home.join("board").join("local");
        std::fs::create_dir_all(&local).expect("the local board folder");
        std::fs::write(local.join("a.json"), r#"{"url":"http://127.0.0.1:4100/api/board","token":"other"}"#).expect("a board");
        std::fs::write(local.join("b.json"), r#"{"url":"http://127.0.0.1:4199/api/board","token":"fake-token"}"#).expect("the board");
        std::fs::write(local.join("c.json"), "not json").expect("a broken file");
        std::fs::write(local.join("notes.txt"), "ignored").expect("not a board's");

        assert_eq!(
            token_written_for("http://127.0.0.1:4199/api/board", &home).as_deref(),
            Some("fake-token")
        );
        assert_eq!(
            token_written_for("http://127.0.0.1:4199/api/board/", &home).as_deref(),
            Some("fake-token"),
            "a trailing slash is the same board"
        );
        assert_eq!(token_written_for("http://127.0.0.1:4200/api/board", &home), None);
        assert_eq!(token_written_for("http://127.0.0.1:4199/api/board", &home.join("nowhere")), None);
        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn tasks_and_events_decode_into_typed_shapes() {
        let claim = r#"{"tasks":[{"message":{"id":"12","channel":"agent-terminal","text":"fix it","by":{"actor":"local:user:ada+codex-2","principal":"local:user:ada","profile":"codex-2"},"task":{"state":"claimed","epoch":2,"claim":{"actor":"local:user:ada+codex-2","until":"2026-11-22T09:28:35.443Z"}}},"replies":0,"last":null}],"cursor":"9"}"#;
        let events = r#"{"events":[{"cursor":"7","type":"task.ready","payload":{"id":"12"},"message":{"id":"12","channel":"agent-terminal","text":"fix it"}}],"cursor":"7"}"#;
        let url = fake_board(vec![
            ("/api/board", discovery(WRITTEN_FOR)),
            ("/api/board/me", ME),
            ("/api/board/tasks", claim),
            ("/api/board/events", events),
        ])
        .await;
        let opened = Client::open(&url, Some("token".into())).await.expect("a board");
        let client = opened.client;

        let claims = client.tasks("claimed", Some("agent-terminal")).await.expect("tasks decode");
        let task = claims.first().and_then(|message| message.task.as_ref()).expect("a task");
        assert_eq!(task.state, "claimed");
        assert_eq!(task.claim.as_ref().map(|claim| claim.actor.as_str()), Some("local:user:ada+codex-2"));
        assert_eq!(claims[0].actor(), Some("local:user:ada+codex-2"));

        let page = client.events(Some("6")).await.expect("events decode");
        assert_eq!(page.cursor.as_deref(), Some("7"));
        let event = page.events.first().expect("an event");
        assert_eq!(event.kind, "task.ready");
        assert_eq!(event.payload.id.as_deref(), Some("12"));
        assert_eq!(event.message.as_ref().map(|message| message.id.as_str()), Some("12"));
    }

    #[tokio::test]
    async fn a_board_error_carries_its_code_and_message() {
        let url = fake_board(vec![("/api/board", discovery(WRITTEN_FOR)), ("/api/board/me", ME)]).await;
        let opened = Client::open(&url, Some("token".into())).await.expect("a board");
        let error = opened.client.thread("9999").await.expect_err("a missing message").to_string();
        assert!(error.contains("404"), "{error}");
        assert!(error.contains("not_found"), "{error}");
        assert!(error.contains("nope"), "{error}");
    }
}
