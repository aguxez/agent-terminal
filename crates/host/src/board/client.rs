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
use std::sync::{Arc, RwLock};
use std::time::Duration;

use anyhow::{bail, Context, Result};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::json;

use crate::board::WRITTEN_FOR;

/// The board's own cap is 300 seconds; a long-poll that holds this long leaves
/// room for the answer to come back before the next one is due.
const EVENT_WAIT: u32 = 25;
/// Discovery and the rest are local, so a board that does not answer quickly is
/// a board that is not running.
const DISCOVERY_TIMEOUT: Duration = Duration::from_secs(5);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
/// Board ids are short numbers; nothing longer is one.
const MAX_ID: usize = 64;

/// A client for one board, writing as the token's principal.
#[derive(Clone)]
pub struct Client {
    http: reqwest::Client,
    url: String,
    /// The bearer the next request sends. A board restarted under the same URL
    /// mints a new token, so this is re-read once from the file it came from
    /// when the board answers 401.
    token: Arc<RwLock<String>>,
    /// The file `vb serve` wrote this board's token to, when it came from one.
    token_file: Option<PathBuf>,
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
        let mut bare = Self {
            http,
            url: url.trim_end_matches('/').to_owned(),
            token: Arc::new(RwLock::new(String::new())),
            token_file: None,
            me: Me::default(),
        };
        let discovery: Discovery = bare.discover().await?;
        let note = (discovery.version != WRITTEN_FOR).then(|| {
            format!(
                "board at {} speaks {}; this host was written against {WRITTEN_FOR}",
                bare.url, discovery.version
            )
        });
        let (token, token_file) = match token {
            Some(token) => (token, None),
            None => match token_from_env() {
                Some(token) => (token, None),
                None => {
                    let (path, token) = written_token_for(&bare.url, &config_home()).ok_or_else(|| {
                        anyhow::anyhow!(
                            "no token for the board at {}: run `vb serve` for it, or set BOARD_TOKEN",
                            bare.url
                        )
                    })?;
                    (token, Some(path))
                }
            },
        };
        if let Ok(mut current) = bare.token.write() {
            *current = token;
        }
        bare.token_file = token_file;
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
        Self::with_token(url, principal, "", None)
    }

    /// A client whose token is re-read from `file` when the board answers 401.
    #[cfg(test)]
    pub(crate) fn with_token_file(url: &str, principal: &str, token: &str, file: PathBuf) -> Self {
        Self::with_token(url, principal, token, Some(file))
    }

    #[cfg(test)]
    fn with_token(url: &str, principal: &str, token: &str, token_file: Option<PathBuf>) -> Self {
        Self {
            http: reqwest::Client::new(),
            url: url.trim_end_matches('/').to_owned(),
            token: Arc::new(RwLock::new(token.to_owned())),
            token_file,
            me: Me { principal: principal.to_owned(), handle: String::new() },
        }
    }

    /// The principal the token belongs to; a profile's actor is this plus `+name`.
    pub fn principal(&self) -> &str {
        &self.me.principal
    }

    /// The handle the board knows this principal by, when `/me` said.
    pub fn handle(&self) -> &str {
        &self.me.handle
    }

    /// The token a board answer of 401 makes due again: the file it came from
    /// is read afresh, since a restarted board writes a new one there.
    fn reload_token(&self) -> Option<()> {
        let now = match &self.token_file {
            Some(path) => {
                let text = std::fs::read_to_string(path).ok()?;
                let written: Written = serde_json::from_str(&text).ok()?;
                if written.url.trim_end_matches('/') != self.url {
                    return None;
                }
                written.token
            }
            None => token_from_env()?,
        };
        if now.is_empty() {
            return None;
        }
        let mut token = self.token.write().ok()?;
        if *token == now {
            return None;
        }
        *token = now;
        Some(())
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
            return Err(board_error(status.as_u16(), &body).into());
        }
        serde_json::from_str(&body).with_context(|| format!("decoding the board's discovery at {}", self.url))
    }

    async fn identity(&self) -> Result<Me> {
        self.get("/me", &[]).await
    }

    /// The tasks in one state, oldest first; `channel` narrows it to one
    /// channel, `None` to every channel the token reads.
    pub async fn tasks(&self, state: &str, channel: Option<&str>) -> Result<Vec<Message>> {
        Ok(self.task_threads(state, channel).await?.into_iter().map(|thread| thread.message).collect())
    }

    /// The tasks in one state as their channel lists them: the root, how many
    /// replies it has, and the latest one, which is where a finished task's
    /// time is read from.
    pub async fn task_threads(&self, state: &str, channel: Option<&str>) -> Result<Vec<TaskThread>> {
        self.read_tasks(state, channel, TASK_PAGE).await
    }

    /// Every page of `GET /tasks`, oldest first. One page is 50 tasks unless
    /// `limit` says more, so a channel past its first page would lose its
    /// newest tasks, and with them every goal posted since.
    async fn read_tasks(&self, state: &str, channel: Option<&str>, page_size: u32) -> Result<Vec<TaskThread>> {
        let mut tasks = Vec::new();
        let mut after: Option<String> = None;
        for _ in 0..TASK_PAGES {
            let mut query = vec![("state", state.to_owned()), ("limit", page_size.to_string())];
            if let Some(channel) = channel {
                query.push(("channel", channel.to_owned()));
            }
            if let Some(after) = &after {
                query.push(("after", after.clone()));
            }
            let page: TaskPage = self.get("/tasks", &query).await?;
            let last = page.tasks.len() < page_size as usize;
            tasks.extend(page.tasks);
            match page.cursor {
                Some(cursor) if !last && after.as_deref() != Some(cursor.as_str()) => after = Some(cursor),
                _ => break,
            }
        }
        Ok(tasks)
    }

    /// The threads of `channel` whose root carries `label`, oldest first: the
    /// newest [`LABELLED_PAGES`] pages of them.
    pub async fn labelled_threads(&self, channel: &str, label: &str) -> Result<Vec<TaskThread>> {
        let mut threads: Vec<TaskThread> = Vec::new();
        let mut before: Option<String> = None;
        for _ in 0..LABELLED_PAGES {
            let mut query = vec![("channel", channel.to_owned()), ("label", label.to_owned()), ("limit", LABELLED_PAGE.to_string())];
            if let Some(before) = &before {
                query.push(("before", before.clone()));
            }
            let page: ThreadPage = self.get("/threads", &query).await?;
            threads.splice(0..0, page.threads);
            match page.older {
                Some(older) if before.as_deref() != Some(older.as_str()) => before = Some(older),
                _ => break,
            }
        }
        Ok(threads)
    }

    /// Every channel the token reads, a page at a time: at most
    /// [`CHANNEL_PAGES`] pages of [`CHANNEL_PAGE`].
    pub async fn channels(&self) -> Result<Vec<ChannelInfo>> {
        let mut channels = Vec::new();
        let mut after: Option<String> = None;
        for _ in 0..CHANNEL_PAGES {
            let mut query = vec![("limit", CHANNEL_PAGE.to_string())];
            if let Some(after) = &after {
                query.push(("after", after.clone()));
            }
            let page: ChannelPage = self.get("/channels", &query).await?;
            channels.extend(page.channels);
            match page.next {
                Some(next) if after.as_deref() != Some(next.as_str()) => after = Some(next),
                _ => break,
            }
        }
        Ok(channels)
    }

    /// The latest `limit` threads of `channel`, as the board lists them.
    pub async fn threads(&self, channel: &str, limit: u32) -> Result<Vec<TaskThread>> {
        let page: ThreadPage = self.get("/threads", &[("channel", channel.to_owned()), ("limit", limit.to_string())]).await?;
        Ok(page.threads)
    }

    /// One thread: its root and every reply.
    pub async fn thread(&self, id: &str) -> Result<Detail> {
        self.get(&path_of("messages", id, None)?, &[]).await
    }

    /// A channel's messages across its threads, oldest first, one page of them.
    pub async fn messages(&self, channel: &str, limit: u32) -> Result<Vec<Message>> {
        let page: MessagePage = self
            .get("/messages", &[("channel", channel.to_owned()), ("limit", limit.to_string())])
            .await?;
        Ok(page.messages)
    }

    /// Up to `keep` of a channel's messages just before message `before`,
    /// oldest first; `None` when `before` is not in the channel.
    ///
    /// `GET /messages` reads forward only (`after` and `limit`), so this reads
    /// the channel from its start a page at a time until it reaches `before`.
    pub async fn messages_before(&self, channel: &str, before: &str, keep: usize) -> Result<Option<Older>> {
        self.read_before(channel, before, keep, OLDER_PAGE).await
    }

    async fn read_before(&self, channel: &str, before: &str, keep: usize, page_size: u32) -> Result<Option<Older>> {
        let mut window = Window::new(keep);
        // Reading after "0" starts at the channel's first message on vb serve 0.54.0.
        let mut after = "0".to_owned();
        for _ in 0..OLDER_PAGES {
            let page: MessagePage = self
                .get(
                    "/messages",
                    &[("channel", channel.to_owned()), ("after", after.clone()), ("limit", page_size.to_string())],
                )
                .await?;
            let last = page.messages.len() < page_size as usize;
            if window.take(page.messages, before) {
                return Ok(Some(window.done()));
            }
            match page.cursor {
                Some(cursor) if !last && cursor != after => after = cursor,
                _ => return Ok(None),
            }
        }
        Ok(None)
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

    /// Every event of the thread rooted at `root` after its root was posted,
    /// oldest first. Read forward rather than with `last`, which leaves out a
    /// hold or failure since cleared, the history a lifted hold is drawn from.
    /// The feed scans 200 events a call and answers an empty page when none of
    /// them is the thread's, so a page with nothing in it is read past until
    /// the cursor stops moving (the feed's head).
    pub async fn thread_events(&self, root: &str) -> Result<Vec<Event>> {
        let mut events = Vec::new();
        let mut after = root.to_owned();
        for _ in 0..THREAD_PAGES {
            let page: Page = self
                .get("/events", &[("re", root.to_owned()), ("after", after.clone()), ("wait", "0".to_owned())])
                .await?;
            events.extend(page.events);
            match page.cursor {
                Some(cursor) if cursor != after => after = cursor,
                _ => break,
            }
        }
        Ok(events)
    }

    /// One page of the feed after `after`, answered at once: the events the
    /// board finds among the next 200 it scans, and the cursor it got to.
    pub async fn events_now(&self, after: &str) -> Result<Page> {
        self.get("/events", &[("wait", "0".to_owned()), ("after", after.to_owned())]).await
    }

    /// Where the feed is now, without waiting for anything.
    pub async fn head(&self) -> Result<Option<String>> {
        let page: Page = self.get("/events", &[("wait", "0".to_owned())]).await?;
        Ok(page.cursor)
    }

    /// Post as the person: a new thread in `channel`, or a reply in `thread`
    /// (the thread's root). Answers the new message's id.
    pub async fn post_message(
        &self,
        channel: &str,
        text: &str,
        thread: Option<&str>,
        attachments: &[String],
    ) -> Result<String> {
        self.post_labelled(channel, text, thread, attachments, &BTreeMap::new()).await
    }

    /// [`Client::post_message`] with labels on the message from the start, so
    /// nothing that reads the board ever sees it without them.
    pub async fn post_labelled(
        &self,
        channel: &str,
        text: &str,
        thread: Option<&str>,
        attachments: &[String],
        labels: &BTreeMap<String, String>,
    ) -> Result<String> {
        let mut body = post_body(channel, text, thread);
        if !labels.is_empty() {
            body["labels"] = json!(labels);
        }
        if !attachments.is_empty() {
            body["attachments"] = json!(attachments);
        }
        let answer: Wrote = self.post("/messages", &body).await?;
        Ok(answer.message.id)
    }

    /// Upload one file and answer the attachment a post names it by.
    pub async fn upload(&self, name: &str, content_type: &str, bytes: Vec<u8>) -> Result<Attachment> {
        let answer: Uploaded = self.post_bytes("/attachments", name, content_type, &bytes).await?;
        Ok(answer.attachment)
    }

    /// One stored file's bytes.
    pub async fn download(&self, attachment: &str) -> Result<Vec<u8>> {
        self.call_raw(&path_of("attachments", attachment, None)?, &[], None).await
    }

    /// Make the thread rooted at `root` a task the person owns, as it is.
    /// `Ok(false)` when it is a task already (`already_a_task`).
    pub async fn make_task(&self, root: &str) -> Result<bool> {
        match self.post::<serde_json::Value>("/tasks", &json!({ "re": root })).await {
            Ok(_) => Ok(true),
            Err(error) if refused(&error, "already_a_task") => Ok(false),
            Err(error) => Err(error),
        }
    }

    /// Set labels on a message.
    pub async fn label(&self, message: &str, labels: &BTreeMap<String, String>) -> Result<()> {
        self.post_ok(&path_of("messages", message, Some("labels"))?, &json!({ "set": labels })).await
    }

    /// Replace a message's text, which keeps its labels and files. The board
    /// lets only its author, and takes no blank text.
    pub async fn edit(&self, message: &str, text: &str) -> Result<()> {
        self.post_ok(&path_of("messages", message, Some("edit"))?, &json!({ "text": text })).await
    }

    /// Unset labels on a message.
    pub async fn unlabel(&self, message: &str, keys: &[&str]) -> Result<()> {
        self.post_ok(&path_of("messages", message, Some("labels"))?, &json!({ "unset": keys })).await
    }

    /// Keep a task for one actor, or with `None` for anyone who may claim it.
    pub async fn assign(&self, task: &str, actor: Option<&str>) -> Result<()> {
        self.post_ok(&path_of("tasks", task, Some("assign"))?, &json!({ "for": actor })).await
    }

    /// Claim a task as the person and complete it with `result` in one go:
    /// a goal that finished by itself is the person's to close.
    pub async fn claim_and_complete(&self, task: &str, result: &str) -> Result<()> {
        let claimed: Claimed = self.post(&path_of("tasks", task, Some("claim"))?, &json!({})).await?;
        self.post_ok(
            &path_of("tasks", task, Some("complete"))?,
            &json!({ "epoch": claimed.claim.epoch, "token": claimed.claim.token, "result": result }),
        )
        .await
    }

    /// Claim a task as the person and fail it with `reason` in one go: when
    /// the host cannot start a worker for it, the waiting lead hears at once
    /// instead of waiting for its timeout to run out.
    pub async fn claim_and_fail(&self, task: &str, reason: &str) -> Result<()> {
        let claimed: Claimed = self.post(&path_of("tasks", task, Some("claim"))?, &json!({})).await?;
        self.post_ok(
            &path_of("tasks", task, Some("fail"))?,
            &json!({ "epoch": claimed.claim.epoch, "token": claimed.claim.token, "reason": reason }),
        )
        .await
    }

    /// Cancel a task that has not completed, as the person, who may cancel any
    /// task its profiles made. A finished one is refused (`task_finished`).
    pub async fn cancel(&self, task: &str, reason: &str) -> Result<()> {
        self.post_ok(&path_of("tasks", task, Some("cancel"))?, &json!({ "reason": reason })).await
    }

    /// Lift a task's hold, returning it to ready (or to waiting while a task it
    /// needs has not completed). Its owner does this, or `manage`.
    pub async fn unblock(&self, task: &str) -> Result<()> {
        let _: Unblocked = self.post(&path_of("tasks", task, Some("unblock"))?, &json!({})).await?;
        Ok(())
    }

    async fn get<T: DeserializeOwned>(&self, path: &str, query: &[(&str, String)]) -> Result<T> {
        decode(path, &self.call(path, query, None).await?)
    }

    async fn post<T: DeserializeOwned>(&self, path: &str, body: &serde_json::Value) -> Result<T> {
        let bytes = serde_json::to_vec(body).context("encoding a board write")?;
        decode(path, &self.call(path, &[], Some(Write::Json(bytes))).await?)
    }

    /// A write whose answer says nothing the host needs.
    async fn post_ok(&self, path: &str, body: &serde_json::Value) -> Result<()> {
        self.post::<serde_json::Value>(path, body).await.map(drop)
    }

    async fn post_bytes<T: DeserializeOwned>(&self, path: &str, name: &str, content_type: &str, bytes: &[u8]) -> Result<T> {
        decode(path, &self.call(path, &[], Some(Write::File { content_type, name, bytes: bytes.to_vec() })).await?)
    }

    /// One request, with the token that is current for it. A 401 re-reads the
    /// token file once: a board restarted under the same URL wrote a new one.
    async fn call(
        &self,
        path: &str,
        query: &[(&str, String)],
        write: Option<Write<'_>>,
    ) -> Result<String> {
        let bytes = self.call_raw(path, query, write).await?;
        String::from_utf8(bytes).with_context(|| format!("reading the board's answer from {path} as text"))
    }

    async fn call_raw(
        &self,
        path: &str,
        query: &[(&str, String)],
        write: Option<Write<'_>>,
    ) -> Result<Vec<u8>> {
        for attempt in 0..2 {
            let token = self.token.read().map(|token| token.clone()).unwrap_or_default();
            let mut request = match write.is_some() {
                true => self.http.post(format!("{}{path}", self.url)),
                false => self.http.get(format!("{}{path}", self.url)),
            }
            .bearer_auth(token);
            if !query.is_empty() {
                request = request.query(query);
            }
            match &write {
                Some(Write::Json(bytes)) => request = request.header("content-type", "application/json").body(bytes.clone()),
                Some(Write::File { content_type, name, bytes }) => {
                    request = request
                        .header("content-type", *content_type)
                        .header("x-board-filename", uri_encoded(name))
                        .body(bytes.clone());
                }
                None => {}
            }
            let response = request
                .send()
                .await
                .with_context(|| format!("asking the board at {}{path}", self.url))?;
            let status = response.status();
            let body = response.bytes().await.with_context(|| format!("reading the board's answer from {path}"))?;
            if status == reqwest::StatusCode::UNAUTHORIZED && attempt == 0 && self.reload_token().is_some() {
                continue;
            }
            if !status.is_success() {
                return Err(board_error(status.as_u16(), &String::from_utf8_lossy(&body)).into());
            }
            return Ok(body.to_vec());
        }
        Err(anyhow::anyhow!("the board at {} refused the token in it twice", self.url))
    }
}

/// What a write sends: a JSON body, or one file's bytes under its name.
enum Write<'a> {
    Json(Vec<u8>),
    File { content_type: &'a str, name: &'a str, bytes: Vec<u8> },
}

/// A file name as a header value: everything but the unreserved characters
/// (`x-board-filename` is URI-encoded).
fn uri_encoded(name: &str) -> String {
    let mut encoded = String::with_capacity(name.len());
    for byte in name.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => encoded.push(byte as char),
            _ => encoded.push_str(&format!("%{byte:02X}")),
        }
    }
    encoded
}

fn decode<T: DeserializeOwned>(path: &str, body: &str) -> Result<T> {
    serde_json::from_str(body).with_context(|| format!("decoding the board's answer from {path}"))
}

/// `/<collection>/<id>[/<action>]`. The id is a single path segment of the
/// board's own shape: one the phone sent (a thread, a task) must not carry a
/// `/`, `..` or `?` into a different route of the board.
fn path_of(collection: &str, id: &str, action: Option<&str>) -> Result<String> {
    let plain = !id.is_empty() && id.len() <= MAX_ID && id.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_');
    if !plain {
        anyhow::bail!("{id:?} is not a board id");
    }
    Ok(match action {
        Some(action) => format!("/{collection}/{id}/{action}"),
        None => format!("/{collection}/{id}"),
    })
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
/// The file and token `vb serve` keeps for a board, so a request the board
/// refuses with 401 can read the file its board rewrote.
fn written_token_for(url: &str, config_home: &Path) -> Option<(PathBuf, String)> {
    let entries = std::fs::read_dir(config_home.join("board").join("local")).ok()?;
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|extension| extension.to_str()) != Some("json") {
            continue;
        }
        let Ok(text) = std::fs::read_to_string(&path) else { continue };
        let Ok(written) = serde_json::from_str::<Written>(&text) else { continue };
        if written.url.trim_end_matches('/') == url.trim_end_matches('/') && !written.token.is_empty() {
            return Some((path, written.token));
        }
    }
    None
}

#[derive(Deserialize)]
struct Written {
    url: String,
    token: String,
}

/// A board answer that is not a success, keeping its code so a caller can tell
/// one refusal from another (`no_files` on a board that keeps no files).
#[derive(Debug)]
pub struct CallError {
    pub status: u16,
    pub code: String,
    pub message: String,
}

impl std::fmt::Display for CallError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "the board answered {}: {} ({})", self.status, self.message, self.code)
    }
}

impl std::error::Error for CallError {}

impl CallError {
    pub fn is(&self, code: &str) -> bool {
        self.code == code
    }
}

/// Whether `error` is the board refusing with `code`.
pub fn refused(error: &anyhow::Error, code: &str) -> bool {
    error.downcast_ref::<CallError>().is_some_and(|refusal| refusal.is(code))
}

/// The board's own error document, which says what failed and why.
fn board_error(status: u16, body: &str) -> CallError {
    match serde_json::from_str::<Failure>(body) {
        Ok(failure) => CallError { status, code: failure.error.code, message: failure.error.message },
        Err(_) => CallError { status, code: "unknown".to_owned(), message: "and no error document".to_owned() },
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
    principal: String,
    #[serde(default)]
    handle: String,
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
    /// How the board shows its author: its kind, and the handle a mention of it
    /// types.
    #[serde(default)]
    pub author: Option<AuthorRecord>,
    #[serde(default)]
    pub created_at: Option<String>,
    /// The labels on the message; a task's `agent=<kind>` is one of them.
    #[serde(default)]
    pub labels: BTreeMap<String, String>,
    #[serde(default)]
    pub task: Option<Task>,
    #[serde(default)]
    pub attachments: Vec<Attachment>,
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

/// How the board shows an author in a view: its kind and the handle it is
/// mentioned by.
#[derive(Debug, Clone, Deserialize)]
pub struct AuthorRecord {
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub handle: String,
    #[serde(default)]
    pub name: String,
}

/// A file the board stored for a message.
#[derive(Debug, Clone, Deserialize)]
pub struct Attachment {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(rename = "type", default)]
    pub content_type: String,
    #[serde(default)]
    pub size: u64,
}

/// A thread's task state.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Task {
    pub state: String,
    #[serde(default)]
    pub owner: Option<String>,
    /// The actor that made the thread a task: the person, or one of its
    /// profiles (a lead planning its goal).
    #[serde(default)]
    pub by: Option<String>,
    /// The one actor that may claim it, or null for anyone.
    #[serde(rename = "for", default)]
    pub assigned: Option<String>,
    #[serde(default)]
    pub epoch: u64,
    #[serde(default)]
    pub claim: Option<Claim>,
    /// The tasks it waits on.
    #[serde(default)]
    pub needs: Vec<String>,
    /// What a hold is for, and what the holder asked.
    #[serde(default)]
    pub blocked: Option<Blocked>,
    /// What a completed task came to.
    #[serde(default)]
    pub result: Option<String>,
    /// Why a failed or canceled one ended.
    #[serde(default)]
    pub reason: Option<String>,
}

/// A task held for a person.
#[derive(Debug, Clone, Deserialize)]
pub struct Blocked {
    /// The board's own category, which it may leave out.
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub reason: String,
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
    tasks: Vec<TaskThread>,
    #[serde(default)]
    cursor: Option<String>,
}

/// A page of `GET /tasks`: the most vb serve 0.54.0 takes (501 is refused).
const TASK_PAGE: u32 = 500;

/// How far a task read goes: 100,000 tasks.
const TASK_PAGES: usize = 200;

const LABELLED_PAGE: u32 = 100;
const LABELLED_PAGES: usize = 5;

/// A task as its channel's list shows it: its root, its reply count, and the
/// latest reply.
#[derive(Debug, Clone, Deserialize)]
pub struct TaskThread {
    pub message: Message,
    #[serde(default)]
    pub replies: u32,
    #[serde(default)]
    pub last: Option<Message>,
}

#[derive(Deserialize)]
struct MessagePage {
    #[serde(default)]
    messages: Vec<Message>,
    #[serde(default)]
    cursor: Option<String>,
}

/// A channel as `GET /channels` lists it; the counts are left out by a board
/// that does not keep them.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct ChannelInfo {
    pub path: String,
    #[serde(rename = "lastIndex", default)]
    pub last_index: Option<u64>,
    #[serde(default)]
    pub messages: u64,
    #[serde(default)]
    pub threads: u64,
}

#[derive(Deserialize)]
struct ChannelPage {
    #[serde(default)]
    channels: Vec<ChannelInfo>,
    /// What to read `after` for the next page; null on the last.
    #[serde(default)]
    next: Option<String>,
}

const CHANNEL_PAGE: u32 = 500;
const CHANNEL_PAGES: usize = 20;

#[derive(Deserialize)]
struct ThreadPage {
    #[serde(default)]
    threads: Vec<TaskThread>,
    /// What to read `before` for the threads older than these.
    #[serde(default)]
    older: Option<String>,
}

/// A post's answer.
#[derive(Deserialize)]
struct Wrote {
    message: WroteMessage,
}

#[derive(Deserialize)]
struct WroteMessage {
    id: String,
}

#[derive(Deserialize)]
struct Uploaded {
    attachment: Attachment,
}

/// A claim the person took, whose token its completion carries.
#[derive(Deserialize)]
struct Claimed {
    claim: ClaimToken,
}

#[derive(Deserialize)]
struct ClaimToken {
    epoch: u64,
    token: String,
}

/// A board's answer to an unblock: the task is in it, but the host reads only
/// that the call succeeded.
#[derive(Deserialize)]
struct Unblocked {}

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
    #[cfg(test)]
    #[serde(default)]
    pub cursor: String,
    #[serde(rename = "type")]
    pub kind: String,
    #[serde(default)]
    pub payload: Payload,
    #[serde(default)]
    pub message: Option<Message>,
    /// When the board wrote it.
    #[serde(default)]
    pub created_at: Option<String>,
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
    /// Who did it, on the events that say (`task.blocked` and the rest).
    #[serde(default)]
    pub by: Option<Record>,
    /// Why a task was blocked, failed or canceled.
    #[serde(default)]
    pub reason: Option<String>,
}

/// A page of messages read forward while looking for older ones.
const OLDER_PAGE: u32 = 500;

/// How far forward a read for older messages goes: 100,000 messages.
const OLDER_PAGES: usize = 200;

/// The messages before one message, and whether they start the channel.
#[derive(Debug, Clone)]
pub struct Older {
    pub messages: Vec<Message>,
    pub start: bool,
}

/// The last `keep` messages seen before a message, read a page at a time.
#[derive(Debug)]
pub struct Window {
    keep: usize,
    kept: std::collections::VecDeque<Message>,
    dropped: bool,
}

impl Window {
    pub fn new(keep: usize) -> Self {
        Self { keep, kept: std::collections::VecDeque::new(), dropped: false }
    }

    /// Takes the next page, oldest first; true once `before` is in it.
    pub fn take(&mut self, page: Vec<Message>, before: &str) -> bool {
        for message in page {
            if message.id == before {
                return true;
            }
            if self.kept.len() == self.keep {
                self.kept.pop_front();
                self.dropped = true;
            }
            self.kept.push_back(message);
        }
        false
    }

    pub fn done(self) -> Older {
        Older { messages: self.kept.into(), start: !self.dropped }
    }
}

/// How many pages of one thread's events a history read follows: 20,000
/// events of the log after the thread's root, a bound on one read rather than
/// on how long a thread may live. Each history is read once per change.
const THREAD_PAGES: usize = 100;

/// A post names its channel and a reply its `re`, never both: the board
/// refuses a body with both (`invalid_request`).
fn post_body(channel: &str, text: &str, thread: Option<&str>) -> serde_json::Value {
    match thread {
        Some(thread) => json!({ "re": thread, "text": text }),
        None => json!({ "channel": channel, "text": text }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_id_that_is_not_one_segment_never_reaches_a_path() {
        assert_eq!(path_of("tasks", "1236", Some("claim")).expect("an id"), "/tasks/1236/claim");
        assert_eq!(path_of("messages", "12", None).expect("an id"), "/messages/12");
        for bad in ["", "../me", "5/../../attachments/9", "5?x=1", "5#", "a b", "%2e%2e", "5\n", &"9".repeat(65)] {
            assert!(path_of("tasks", bad, Some("cancel")).is_err(), "{bad:?} is no id");
        }
    }

    #[tokio::test]
    async fn a_thread_the_phone_names_with_a_path_in_it_is_refused_before_any_request() {
        let url = fake_board(vec![("/api/board/messages/5", "{}")]).await;
        let client = Client::with_token_file(&url, "local:user:ada", "t", std::path::PathBuf::from("/nonexistent"));
        let said = |result: Result<()>| result.expect_err("refused").to_string();
        assert!(said(client.thread("5/../me").await.map(drop)).contains("is not a board id"));
        assert!(said(client.unblock("5/../../tasks/9/cancel#").await).contains("is not a board id"));
        assert!(said(client.cancel("../x", "r").await).contains("is not a board id"));
    }

    #[test]
    fn a_reply_names_its_thread_and_never_its_channel() {
        assert_eq!(post_body("greet", "hi", None), json!({ "channel": "greet", "text": "hi" }));
        assert_eq!(post_body("greet", "Use: hola", Some("11")), json!({ "re": "11", "text": "Use: hola" }));
    }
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

    fn token_written_for(url: &str, config_home: &Path) -> Option<String> {
        written_token_for(url, config_home).map(|(_, token)| token)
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

    fn messages(ids: std::ops::RangeInclusive<u32>) -> Vec<Message> {
        ids.map(|id| serde_json::from_str(&format!(r#"{{"id":"{id}","text":"m{id}"}}"#)).expect("a message")).collect()
    }

    fn ids(older: &Older) -> Vec<&str> {
        older.messages.iter().map(|message| message.id.as_str()).collect()
    }

    #[test]
    fn the_window_keeps_the_last_messages_before_one_across_pages() {
        let mut window = Window::new(3);
        assert!(!window.take(messages(1..=4), "9"));
        assert!(window.take(messages(5..=10), "9"));
        let older = window.done();
        assert_eq!(ids(&older), ["6", "7", "8"]);
        assert!(!older.start, "1 to 5 lie before it");
    }

    #[test]
    fn a_window_that_kept_everything_starts_the_channel() {
        let mut window = Window::new(500);
        assert!(window.take(messages(1..=4), "3"));
        let older = window.done();
        assert_eq!(ids(&older), ["1", "2"]);
        assert!(older.start);

        let mut window = Window::new(500);
        assert!(window.take(messages(1..=4), "1"));
        let older = window.done();
        assert!(older.messages.is_empty() && older.start, "nothing lies before the first message");
    }

    /// The page before a message on a real board: pages read forward with
    /// `after`, other channels' messages between, and the channel's start.
    ///
    /// ```sh
    /// AT_TEST_VB=/path/to/node_modules/.bin/vb cargo test -p redil -- --ignored board
    /// ```
    #[tokio::test]
    #[ignore = "starts a real vb serve: name its binary in AT_TEST_VB"]
    async fn a_real_board_gives_the_page_before_a_message() {
        let Some(vb) = std::env::var_os("AT_TEST_VB").map(std::path::PathBuf::from) else {
            eprintln!("AT_TEST_VB is not set: name the vb binary of a local @vercel/board 0.54.0");
            return;
        };
        let dir = std::env::temp_dir().join(format!("at-board-older-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("a scratch dir");
        let board = crate::board::served::Served::start(&vb, &dir);
        board.wait_ready().await;
        for i in 1..=7 {
            board.cli(&vb, &["post", "work", &format!("work {i}"), "--as", "codex"]);
            board.cli(&vb, &["post", "other", &format!("other {i}"), "--as", "codex"]);
        }
        let client = Client::open(&board.url, None).await.expect("the host reaches the board").client;
        let all = client.messages("work", 500).await.expect("the channel");
        let texts = |messages: &[Message]| messages.iter().map(|message| message.text.clone()).collect::<Vec<_>>();
        assert_eq!(texts(&all), (1..=7).map(|i| format!("work {i}")).collect::<Vec<_>>());

        // Pages of two, so the read goes on past several cursors.
        let older = client.read_before("work", &all[5].id, 3, 2).await.expect("the board answers").expect("found");
        assert_eq!(texts(&older.messages), ["work 3", "work 4", "work 5"]);
        assert!(!older.start);
        let first = client.read_before("work", &all[2].id, 3, 2).await.expect("the board answers").expect("found");
        assert_eq!(texts(&first.messages), ["work 1", "work 2"]);
        assert!(first.start);
        assert!(client.read_before("work", "999999", 3, 2).await.expect("the board answers").is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn tasks_and_events_decode_into_typed_shapes() {
        let claim = r#"{"tasks":[{"message":{"id":"12","channel":"redil","text":"fix it","by":{"actor":"local:user:ada+codex-2","principal":"local:user:ada","profile":"codex-2"},"task":{"state":"claimed","epoch":2,"claim":{"actor":"local:user:ada+codex-2","until":"2026-11-22T09:28:35.443Z"}}},"replies":0,"last":null}],"cursor":"9"}"#;
        let events = r#"{"events":[{"cursor":"7","type":"task.ready","payload":{"id":"12"},"message":{"id":"12","channel":"redil","text":"fix it"}}],"cursor":"7"}"#;
        let url = fake_board(vec![
            ("/api/board", discovery(WRITTEN_FOR)),
            ("/api/board/me", ME),
            ("/api/board/tasks", claim),
            ("/api/board/events", events),
        ])
        .await;
        let opened = Client::open(&url, Some("token".into())).await.expect("a board");
        let client = opened.client;

        let claims = client.tasks("claimed", Some("redil")).await.expect("tasks decode");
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
    async fn a_channel_past_one_page_of_tasks_reads_every_page() {
        use std::sync::Mutex;
        let task = |id: u32| format!(r#"{{"message":{{"id":"{id}","channel":"work","text":"t{id}","task":{{"state":"ready","epoch":0}}}},"replies":0,"last":null}}"#);
        let page = |ids: std::ops::RangeInclusive<u32>, cursor: &str| {
            let tasks: Vec<String> = ids.map(task).collect();
            format!(r#"{{"tasks":[{}],"cursor":"{cursor}"}}"#, tasks.join(","))
        };
        let first = page(1..=2, "c2");
        let second = page(3..=4, "c4");
        let third = page(5..=5, "head");
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("a port");
        let port = listener.local_addr().expect("the port it took").port();
        let asked: Arc<Mutex<Vec<String>>> = Arc::default();
        let seen = asked.clone();
        tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else { return };
                let mut buffer = vec![0_u8; 8192];
                let Ok(read) = socket.read(&mut buffer).await else { continue };
                let request = String::from_utf8_lossy(&buffer[..read]).into_owned();
                if crate::testing::is_port_probe(&request) {
                    continue;
                }
                let target = request.split_whitespace().nth(1).unwrap_or("/").to_owned();
                let body = match target.split('?').next().unwrap_or("/") {
                    "/api/board" => discovery(WRITTEN_FOR).to_owned(),
                    "/api/board/me" => ME.to_owned(),
                    _ => {
                        seen.lock().expect("the log").push(target.clone());
                        if target.contains("after=c4") {
                            third.clone()
                        } else if target.contains("after=c2") {
                            second.clone()
                        } else {
                            first.clone()
                        }
                    }
                };
                let answer = format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = socket.write_all(answer.as_bytes()).await;
            }
        });
        let url = format!("http://127.0.0.1:{port}/api/board");
        let client = Client::open(&url, Some("token".into())).await.expect("a board").client;

        let tasks = client.read_tasks("all", Some("work"), 2).await.expect("every page");
        let ids: Vec<&str> = tasks.iter().map(|thread| thread.message.id.as_str()).collect();
        assert_eq!(ids, ["1", "2", "3", "4", "5"], "the newest tasks are past the first page");
        let asked = asked.lock().expect("the log").clone();
        assert_eq!(asked.len(), 3, "a short page is the last: {asked:?}");
        assert!(asked.iter().all(|target| target.contains("limit=2") && target.contains("channel=work")), "{asked:?}");
    }

    #[tokio::test]
    async fn channels_are_read_page_by_page_and_threads_by_channel() {
        use std::sync::Mutex;
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("a port");
        let port = listener.local_addr().expect("the port it took").port();
        let asked: Arc<Mutex<Vec<String>>> = Arc::default();
        let seen = asked.clone();
        tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else { return };
                let mut buffer = vec![0_u8; 8192];
                let Ok(read) = socket.read(&mut buffer).await else { continue };
                let request = String::from_utf8_lossy(&buffer[..read]).into_owned();
                if crate::testing::is_port_probe(&request) {
                    continue;
                }
                let target = request.split_whitespace().nth(1).unwrap_or("/").to_owned();
                let body = match target.split('?').next().unwrap_or("/") {
                    "/api/board" => discovery(WRITTEN_FOR).to_owned(),
                    "/api/board/me" => ME.to_owned(),
                    "/api/board/channels" if target.contains("after=p2") => {
                        r#"{"channels":[{"path":"c"}],"cursor":"9","next":null}"#.to_owned()
                    }
                    "/api/board/channels" => {
                        seen.lock().expect("the log").push(target.clone());
                        r#"{"channels":[{"path":"a","lastIndex":7,"messages":5,"threads":2},{"path":"b"}],"cursor":"8","next":"p2"}"#.to_owned()
                    }
                    _ => {
                        seen.lock().expect("the log").push(target.clone());
                        r#"{"threads":[{"message":{"id":"4","channel":"a","text":"t","labels":{"via":"a2a"},"task":{"state":"ready"}},"replies":2,"last":null}],"cursor":"4","older":null}"#.to_owned()
                    }
                };
                let answer = format!("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}", body.len());
                let _ = socket.write_all(answer.as_bytes()).await;
            }
        });
        let url = format!("http://127.0.0.1:{port}/api/board");
        let client = Client::open(&url, Some("token".into())).await.expect("a board").client;

        let channels = client.channels().await.expect("every page");
        let paths: Vec<&str> = channels.iter().map(|channel| channel.path.as_str()).collect();
        assert_eq!(paths, ["a", "b", "c"]);
        assert_eq!((channels[0].last_index, channels[0].messages, channels[0].threads), (Some(7), 5, 2));
        assert_eq!((channels[1].last_index, channels[1].messages, channels[1].threads), (None, 0, 0), "a board that does not count leaves them out");

        let threads = client.threads("a", 25).await.expect("threads");
        assert_eq!(threads.len(), 1);
        assert_eq!((threads[0].message.id.as_str(), threads[0].replies), ("4", 2));
        assert_eq!(threads[0].message.labels.get("via").map(String::as_str), Some("a2a"));
        let asked = asked.lock().expect("the log").clone();
        assert!(asked.iter().any(|target| target.contains("/threads") && target.contains("channel=a") && target.contains("limit=25")), "{asked:?}");
    }

    #[tokio::test]
    async fn a_channel_cursor_that_repeats_ends_the_read() {
        let url = fake_board(vec![
            ("/api/board", discovery(WRITTEN_FOR)),
            ("/api/board/me", ME),
            ("/api/board/channels", r#"{"channels":[{"path":"a"}],"next":"again"}"#),
        ])
        .await;
        let client = Client::open(&url, Some("token".into())).await.expect("a board").client;
        let channels = client.channels().await.expect("channels");
        assert_eq!(channels.len(), 2, "a repeated cursor ends the read after the second page");
    }

    /// A board that answers discovery and `/me` always, and a thread only to
    /// the token `wanted`. Every request's path and bearer are recorded.
    async fn authorizing_board(wanted: &'static str) -> (String, Arc<std::sync::Mutex<Vec<(String, String)>>>) {
        use std::sync::Mutex;

        let listener = TcpListener::bind("127.0.0.1:0").await.expect("a port");
        let port = listener.local_addr().expect("the port it took").port();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = seen.clone();
        tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else { return };
                let log = log.clone();
                tokio::spawn(async move {
                    let mut buffer = vec![0_u8; 8192];
                    let Ok(read) = socket.read(&mut buffer).await else { return };
                    let request = String::from_utf8_lossy(&buffer[..read]).into_owned();
                    let path = request.split_whitespace().nth(1).unwrap_or("/").split('?').next().unwrap_or("/").to_owned();
                    let token = request
                        .lines()
                        .find_map(|line| {
                            let (name, value) = line.split_once(':')?;
                            name.eq_ignore_ascii_case("authorization")
                                .then(|| value.trim().strip_prefix("Bearer ").unwrap_or(value.trim()).to_owned())
                        })
                        .unwrap_or_default();
                    if let Ok(mut seen) = log.lock() {
                        seen.push((path.clone(), token.clone()));
                    }
                    let (status, body) = match path.as_str() {
                        "/api/board" => ("200 OK", discovery(WRITTEN_FOR)),
                        "/api/board/me" => ("200 OK", ME),
                        "/api/board/messages/5" if token == wanted => {
                            ("200 OK", r#"{"message":{"id":"5","channel":"nails","text":"a task"},"replies":[]}"#)
                        }
                        "/api/board/messages/5" => {
                            ("401 Unauthorized", r#"{"error":{"code":"unauthorized","message":"bad token"}}"#)
                        }
                        _ => ("404 Not Found", r#"{"error":{"code":"not_found","message":"nope"}}"#),
                    };
                    let answer = format!(
                        "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = socket.write_all(answer.as_bytes()).await;
                });
            }
        });
        (format!("http://127.0.0.1:{port}/api/board"), seen)
    }

    fn wrote_token(dir: &std::path::Path, url: &str, token: &str) -> PathBuf {
        std::fs::create_dir_all(dir).expect("a token folder");
        let path = dir.join("board.json");
        std::fs::write(&path, format!(r#"{{"url":"{url}","token":"{token}"}}"#)).expect("a board token");
        path
    }

    #[tokio::test]
    async fn a_refused_token_is_read_once_more_from_the_file_and_the_retry_uses_it() {
        let (url, seen) = authorizing_board("new").await;
        let dir = std::env::temp_dir().join(format!("at-board-reload-ok-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let file = wrote_token(&dir, &url, "new");
        let client = Client::with_token_file(&url, "local:user:ada", "old", file);
        let detail = client.thread("5").await.expect("the retry with the file's token works");
        assert_eq!(detail.message.id, "5");
        let tokens: Vec<String> = seen
            .lock()
            .expect("the request log")
            .iter()
            .filter(|(path, _)| path == "/api/board/messages/5")
            .map(|(_, token)| token.clone())
            .collect();
        assert_eq!(tokens, vec!["old".to_owned(), "new".to_owned()], "one retry, with the token the file holds now");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_token_the_file_still_does_not_satisfy_is_tried_once_and_then_refused() {
        let (url, seen) = authorizing_board("new").await;
        let dir = std::env::temp_dir().join(format!("at-board-reload-fail-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let file = wrote_token(&dir, &url, "stale");
        let client = Client::with_token_file(&url, "local:user:ada", "old", file);
        let error = client.thread("5").await.expect_err("two refusals").to_string();
        assert!(error.contains("401") && error.contains("unauthorized"), "{error}");
        let tokens: Vec<String> = seen
            .lock()
            .expect("the request log")
            .iter()
            .filter(|(path, _)| path == "/api/board/messages/5")
            .map(|(_, token)| token.clone())
            .collect();
        assert_eq!(tokens, vec!["old".to_owned(), "stale".to_owned()], "a 401 is reloaded once, then the call gives up");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_hold_whose_kind_the_board_left_out_still_decodes() {
        let page: TaskThread = serde_json::from_str(
            r#"{"message":{"id":"5","channel":"work","text":"a task","task":{"state":"blocked","blocked":{"kind":null,"reason":"commit it?"}}},"replies":0,"last":null}"#,
        )
        .expect("the board writes a null kind on a hold");
        let task = page.message.task.expect("a task");
        let blocked = task.blocked.expect("a hold");
        assert_eq!(blocked.kind, None);
        assert_eq!(blocked.reason, "commit it?");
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

    /// A task's history is read from its own thread, however far into the
    /// board's log the thread starts: the feed scans 200 events a call, so a
    /// thread past the first 200 answers empty pages before its own events.
    ///
    /// Opt-in, like the other real-board tests:
    /// `AT_TEST_VB=/path/to/vb cargo test -p redil -- --ignored board`.
    #[tokio::test]
    #[ignore = "starts a real vb serve: name its binary in AT_TEST_VB"]
    async fn a_real_board_gives_a_late_threads_history() {
        let Some(vb) = std::env::var_os("AT_TEST_VB").map(PathBuf::from) else {
            eprintln!("AT_TEST_VB is not set: name the vb binary of a local @vercel/board 0.54.0");
            return;
        };
        let dir = std::env::temp_dir().join(format!("at-board-history-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("a scratch dir");
        let board = crate::board::served::Served::start(&vb, &dir);
        board.wait_ready().await;
        let client = Client::open(&board.url, None).await.expect("the host reaches the board").client;
        for n in 0..450 {
            client.post_message("work", &format!("filler {n}"), None, &[]).await.expect("a filler post");
        }
        let created = board.cli(&vb, &["tasks", "create", "work", "a late task", "--as", "codex-1"]);
        let id = created.split_whitespace().last().expect("the task's id").trim_start_matches('#').to_owned();
        board.cli(&vb, &["tasks", "claim", &id, "--as", "codex-2"]);
        board.cli(&vb, &["tasks", "complete", &id, "done", "--as", "codex-2"]);

        let events = client.thread_events(&id).await.expect("the thread's events");
        let closer = crate::board::log::closer(&events, &id);
        assert_eq!(closer, Some(format!("{}+codex-2", client.principal())), "events read: {}", events.len());
        assert!(crate::board::log::finished_at(&events, &id).is_some());
        drop(board);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
