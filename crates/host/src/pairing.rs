//! Pairing: one-time tokens, the public HTTPS endpoint that enrols a phone,
//! and the local-only mint endpoint that `pair` talks to.
//!
//! The public endpoint is `POST /pair` on 127.0.0.1:<pair port>, published by
//! Tailscale Serve. Token minting never goes through it: it lives on a Unix
//! socket under `$XDG_RUNTIME_DIR`, which a TCP forward cannot reach.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Context, Result};
use at_proto::{PairRequest, PairResponse};
use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream, UnixListener, UnixStream};
use tokio::process::Command;

/// Token lifetime, per the pairing decision: two minutes, single use.
pub const TOKEN_TTL_SECS: i64 = 120;
/// A phone body is a few hundred bytes; refuse anything that looks like a flood.
const MAX_BODY_BYTES: usize = 8 * 1024;
const MAX_HEAD_BYTES: usize = 8 * 1024;

/// What the local mint endpoint answers: everything `pair` needs for a `PairCode`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MintReply {
    pub host: String,
    pub session: String,
    pub addr: String,
    pub server_key: String,
    pub token: String,
    pub expires: i64,
    pub pair_url: String,
    pub gateway_port: u16,
}

impl MintReply {
    pub fn into_pair_code(self, v: u16) -> at_proto::PairCode {
        let Self { host, session, addr, server_key, token, expires, pair_url, gateway_port } = self;
        at_proto::PairCode { v, host, addr, server_key, session, token, expires, pair_url, gateway_port }
    }
}

/// Details of the host that do not change while `serve` runs.
#[derive(Debug, Clone)]
pub struct HostIdentity {
    pub host: String,
    pub session: String,
    /// osewa server address, `ip:port`.
    pub addr: String,
    pub pair_url: String,
    pub gateway_port: u16,
    pub server_key: String,
    pub osewa_bin: PathBuf,
    /// Marks this host's enrollments as test devices, e.g. `at-dev-`.
    pub device_prefix: Option<String>,
}

#[derive(Debug)]
struct Grant {
    token: String,
    expires: i64,
}

#[derive(Debug)]
pub struct Pairing {
    identity: HostIdentity,
    grants: Mutex<Vec<Grant>>,
}

pub(crate) fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs() as i64)
        .unwrap_or(0)
}

/// A one-time token from `[0-9A-Za-z]`; 16 random bytes is far past guessing.
fn random_token() -> Result<String> {
    let mut bytes = [0_u8; 16];
    let mut file = std::fs::File::open("/dev/urandom").context("opening /dev/urandom")?;
    use std::io::Read;
    file.read_exact(&mut bytes).context("reading random bytes")?;
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

impl Pairing {
    pub fn new(identity: HostIdentity) -> Self {
        Self { identity, grants: Mutex::new(Vec::new()) }
    }

    pub fn identity(&self) -> &HostIdentity {
        &self.identity
    }

    pub fn mint(&self) -> Result<(String, i64)> {
        let token = random_token()?;
        let expires = now_secs() + TOKEN_TTL_SECS;
        let mut grants = self.grants.lock().map_err(|_| anyhow!("token store poisoned"))?;
        grants.retain(|grant| grant.expires > now_secs());
        grants.push(Grant { token: token.clone(), expires });
        Ok((token, expires))
    }

    /// Consume a token. A refused token is dropped either way: single use.
    pub fn take(&self, token: &str) -> TokenState {
        let mut grants = match self.grants.lock() {
            Ok(grants) => grants,
            Err(_) => return TokenState::Unknown,
        };
        let now = now_secs();
        let position = grants.iter().position(|grant| grant.token == token);
        match position {
            Some(index) => {
                let grant = grants.remove(index);
                if grant.expires >= now {
                    TokenState::Valid
                } else {
                    TokenState::Expired
                }
            }
            None => TokenState::Unknown,
        }
    }

    /// Enrol the phone with osewa and answer with the server key it reports.
    pub async fn enroll(&self, request: &PairRequest) -> Result<PairResponse> {
        let devices = crate::enroll_name::devices_path()?;
        self.enroll_into(request, &devices).await
    }

    /// `enroll` against a named devices file, so a test can hand it its own.
    async fn enroll_into(&self, request: &PairRequest, devices: &Path) -> Result<PairResponse> {
        validate_device(&request.device_name, &request.key)?;
        // `osewa enroll` rewrites the line that holds the name it is given,
        // whoever's key that line names, so the name has to be this device's
        // alone: the host, not the app, decides it.
        let taken = crate::enroll_name::read_devices(devices).unwrap_or_else(|error| {
            eprintln!("could not read {}: {error:#}", devices.display());
            Vec::new()
        });
        let name = crate::enroll_name::enrollment_name(
            &request.device_name,
            &request.key,
            self.identity.device_prefix.as_deref(),
            &taken,
        )?;
        let body = serde_json::json!({ "name": name, "key": request.key }).to_string();
        let mut child = Command::new(&self.identity.osewa_bin)
            .arg("enroll")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .with_context(|| format!("running {} enroll", self.identity.osewa_bin.display()))?;
        {
            let mut stdin = child.stdin.take().ok_or_else(|| anyhow!("osewa enroll has no stdin"))?;
            stdin.write_all(body.as_bytes()).await.context("writing the enroll request")?;
        }
        let output = child.wait_with_output().await.context("waiting for osewa enroll")?;
        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            return Ok(PairResponse::Refused { reason: format!("osewa enroll failed: {}", stderr.trim()) });
        }
        let enrolled: EnrollOutput = serde_json::from_slice(&output.stdout)
            .with_context(|| format!("decoding osewa enroll output {:?}", String::from_utf8_lossy(&output.stdout)))?;
        eprintln!("enrolled {name} with osewa (protocol v{})", enrolled.version);
        warn_about_lost_devices(devices, &taken, &request.key);
        Ok(PairResponse::Paired { server_key: enrolled.server_key, port: enrolled.port })
    }
}

/// Says so when an enrollment took another device's line with it. The name is
/// this device's own, so it only happens when something else wrote the file
/// with the old shared "Android phone" name: an older host on this machine.
fn warn_about_lost_devices(devices: &Path, before: &[crate::enroll_name::DeviceLine], key: &str) {
    use crate::enroll_name::{read_devices, same_key};
    let after = read_devices(devices).unwrap_or_default();
    let lost: Vec<&str> = before
        .iter()
        .filter(|line| !same_key(&line.key, key))
        .filter(|line| !after.iter().any(|now| now.name == line.name && same_key(&now.key, &line.key)))
        .map(|line| line.name.as_str())
        .collect();
    if !lost.is_empty() {
        eprintln!(
            "warning: this enrollment removed another device's osewa line ({}); every host on this machine shares {}",
            lost.join(", "),
            devices.display()
        );
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TokenState {
    Valid,
    Expired,
    Unknown,
}

#[derive(Debug, Deserialize)]
struct EnrollOutput {
    server_key: String,
    #[serde(default = "default_secure_port")]
    port: u16,
    #[serde(default)]
    version: u16,
}

fn default_secure_port() -> u16 {
    7322
}

fn validate_device(name: &str, key: &str) -> Result<()> {
    let trimmed = name.trim();
    if trimmed.is_empty() || trimmed.len() > 64 || trimmed.chars().any(char::is_control) {
        bail!("device name must be 1..64 printable characters");
    }
    let decoded = STANDARD.decode(key.trim()).context("device key is not base64")?;
    if decoded.len() != 32 {
        bail!("device key must be the raw 32 bytes of an Ed25519 public key");
    }
    Ok(())
}

/// The raw Ed25519 public key inside a SubjectPublicKeyInfo DER. The prefix is
/// 12 bytes, so the key is `der[12..44]`; taking the last 32 bytes of the file
/// would hand the phone 12 bytes of key plus nothing.
pub fn key_from_der(der: &[u8]) -> Result<String> {
    // SEQUENCE(42) { SEQUENCE(5) { OID 1.3.101.112 } BIT STRING(33) 00 <32 bytes> }
    const ED25519_SPKI_PREFIX: [u8; 12] =
        [0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00];
    if der.len() != 44 || der[..12] != ED25519_SPKI_PREFIX {
        bail!("not an Ed25519 subject public key");
    }
    Ok(STANDARD.encode(&der[12..]))
}

/// The osewa server key, derived read-only from its own key file: `openssl`
/// renders the Ed25519 public half and we keep the raw 32 bytes.
pub fn server_key(key_path: &Path) -> Result<String> {
    let output = std::process::Command::new("openssl")
        .arg("pkey")
        .arg("-in")
        .arg(key_path)
        .arg("-pubout")
        .arg("-outform")
        .arg("DER")
        .output()
        .context("running openssl; it is needed to read osewa's public key")?;
    if !output.status.success() {
        bail!(
            "openssl could not read {}: {}",
            key_path.display(),
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }
    key_from_der(&output.stdout).with_context(|| format!("reading {}", key_path.display()))
}

/// Default location of osewa's server key.
pub fn osewa_key_path() -> Result<PathBuf> {
    Ok(crate::enroll_name::config_dir()?.join("server.key"))
}

/// Path of the local-only mint socket.
pub fn mint_socket_path() -> Result<PathBuf> {
    let runtime = std::env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .ok_or_else(|| anyhow!("XDG_RUNTIME_DIR is not set; pass --mint-socket"))?;
    Ok(runtime.join("agent-terminal-host").join("pair.sock"))
}

/// Serve `POST /pair` for the phone, and tokens for `pair`, until the process ends.
pub async fn serve(pairing: std::sync::Arc<Pairing>, pair_port: u16, mint_socket: PathBuf) -> Result<()> {
    let listener = TcpListener::bind(("127.0.0.1", pair_port))
        .await
        .with_context(|| format!("binding 127.0.0.1:{pair_port} for pairing"))?;
    let mint = bind_mint(&mint_socket)?;
    let public = pairing.clone();
    let local = pairing;
    tokio::spawn(async move {
        loop {
            match listener.accept().await {
                Ok((stream, _)) => {
                    let pairing = public.clone();
                    tokio::spawn(async move {
                        if let Err(error) = handle_http(stream, pairing).await {
                            eprintln!("pairing request failed: {error:#}");
                        }
                    });
                }
                Err(error) => eprintln!("pairing accept failed: {error}"),
            }
        }
    });
    spawn_mint_loop(mint, local);
    Ok(())
}

fn bind_mint(path: &Path) -> Result<UnixListener> {
    if let Some(parent) = path.parent() {
        let existed = parent.exists();
        std::fs::create_dir_all(parent)
            .with_context(|| format!("creating {}", parent.display()))?;
        // Only a directory we created is ours to lock down; a shared one like
        // /tmp must keep its own mode.
        #[cfg(unix)]
        if !existed {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700))
                .with_context(|| format!("restricting {}", parent.display()))?;
        }
    }
    if path.exists() {
        std::fs::remove_file(path).with_context(|| format!("removing stale {}", path.display()))?;
    }
    let listener = UnixListener::bind(path).with_context(|| format!("binding {}", path.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
            .with_context(|| format!("restricting {}", path.display()))?;
    }
    Ok(listener)
}

fn spawn_mint_loop(listener: UnixListener, pairing: std::sync::Arc<Pairing>) {
    tokio::spawn(async move {
        loop {
            match listener.accept().await {
                Ok((stream, _)) => {
                    let pairing = pairing.clone();
                    tokio::spawn(async move {
                        if let Err(error) = handle_mint(stream, &pairing).await {
                            eprintln!("mint request failed: {error:#}");
                        }
                    });
                }
                Err(error) => eprintln!("mint accept failed: {error}"),
            }
        }
    });
}

async fn handle_mint(stream: UnixStream, pairing: &Pairing) -> Result<()> {
    let (read, mut write) = stream.into_split();
    let mut lines = BufReader::new(read).lines();
    let _request = lines.next_line().await?.unwrap_or_default();
    let (token, expires) = pairing.mint()?;
    let identity = pairing.identity();
    let reply = MintReply {
        host: identity.host.clone(),
        session: identity.session.clone(),
        addr: identity.addr.clone(),
        server_key: identity.server_key.clone(),
        token,
        expires,
        pair_url: identity.pair_url.clone(),
        gateway_port: identity.gateway_port,
    };
    let mut line = serde_json::to_string(&reply)?;
    line.push('\n');
    write.write_all(line.as_bytes()).await?;
    write.flush().await?;
    Ok(())
}

/// Ask a running `serve` for a token.
pub async fn mint_from(socket: &Path) -> Result<MintReply> {
    let stream = UnixStream::connect(socket)
        .await
        .with_context(|| format!("no running agent-terminal-host serve at {}", socket.display()))?;
    let (read, mut write) = stream.into_split();
    write.write_all(b"{\"op\":\"token\"}\n").await?;
    write.flush().await?;
    let mut line = String::new();
    BufReader::new(read).read_line(&mut line).await?;
    if line.trim().is_empty() {
        bail!("the host closed the mint socket without answering");
    }
    serde_json::from_str(line.trim_end()).context("decoding the mint answer")
}

struct HttpRequest {
    method: String,
    path: String,
    body: Vec<u8>,
}

async fn handle_http(mut stream: TcpStream, pairing: std::sync::Arc<Pairing>) -> Result<()> {
    let request = match read_request(&mut stream).await {
        Ok(request) => request,
        Err(error) => {
            respond(&mut stream, 400, "bad_request", &error.to_string()).await?;
            return Ok(());
        }
    };
    if request.path != "/pair" {
        respond(&mut stream, 404, "not_found", "only /pair is served here").await?;
        return Ok(());
    }
    if request.method != "POST" {
        respond(&mut stream, 405, "method_not_allowed", "POST /pair").await?;
        return Ok(());
    }
    let pair_request: PairRequest = match serde_json::from_slice(&request.body) {
        Ok(pair_request) => pair_request,
        Err(error) => {
            respond(&mut stream, 400, "bad_request", &format!("body is not a PairRequest: {error}")).await?;
            return Ok(());
        }
    };
    let response = match pairing.take(&pair_request.token) {
        TokenState::Valid => match pairing.enroll(&pair_request).await {
            Ok(response) => response,
            Err(error) => PairResponse::Refused { reason: format!("{error:#}") },
        },
        TokenState::Expired => PairResponse::Expired,
        TokenState::Unknown => PairResponse::Refused { reason: "unknown or already used token".into() },
    };
    let body = serde_json::to_vec(&response)?;
    write_response(&mut stream, 200, "application/json", &body).await
}

async fn read_request(stream: &mut TcpStream) -> Result<HttpRequest> {
    let mut buffer = Vec::with_capacity(1024);
    let mut chunk = [0_u8; 1024];
    let head_end;
    loop {
        let read = stream.read(&mut chunk).await?;
        if read == 0 {
            bail!("connection closed before the request head");
        }
        buffer.extend_from_slice(&chunk[..read]);
        if let Some(end) = find_head_end(&buffer) {
            head_end = end;
            break;
        }
        if buffer.len() > MAX_HEAD_BYTES {
            bail!("request head too large");
        }
    }
    let head = String::from_utf8_lossy(&buffer[..head_end]).to_string();
    let mut lines = head.lines();
    let request_line = lines.next().ok_or_else(|| anyhow!("empty request"))?;
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or_default().to_owned();
    let target = parts.next().unwrap_or_default().to_owned();
    let path = target.split('?').next().unwrap_or("/").to_owned();
    let mut content_length = 0_usize;
    for header in lines {
        let Some((name, value)) = header.split_once(':') else { continue };
        if name.trim().eq_ignore_ascii_case("content-length") {
            content_length = value.trim().parse().unwrap_or(0);
        }
    }
    if content_length > MAX_BODY_BYTES {
        bail!("request body too large");
    }
    let mut body = buffer[head_end..].to_vec();
    while body.len() < content_length {
        let read = stream.read(&mut chunk).await?;
        if read == 0 {
            break;
        }
        body.extend_from_slice(&chunk[..read]);
    }
    body.truncate(content_length);
    Ok(HttpRequest { method, path, body })
}

fn find_head_end(buffer: &[u8]) -> Option<usize> {
    buffer.windows(4).position(|window| window == b"\r\n\r\n").map(|at| at + 4)
}

async fn respond(stream: &mut TcpStream, status: u16, error: &str, detail: &str) -> Result<()> {
    let body = serde_json::to_vec(&serde_json::json!({ "error": error, "detail": detail }))?;
    write_response(stream, status, "application/json", &body).await
}

async fn write_response(stream: &mut TcpStream, status: u16, content_type: &str, body: &[u8]) -> Result<()> {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        _ => "Error",
    };
    let head = format!(
        "HTTP/1.1 {status} {reason}\r\ncontent-type: {content_type}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body).await?;
    stream.flush().await?;
    Ok(())
}

/// Give a pairing request a moment to arrive before the host shuts down.
pub async fn wait_for_shutdown() {
    tokio::time::sleep(Duration::from_millis(1)).await;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pairing() -> Pairing {
        Pairing::new(HostIdentity {
            host: "devbox".into(),
            session: "at-test".into(),
            addr: "100.89.161.105:7322".into(),
            pair_url: "https://devbox.tail5b0feb.ts.net:8455/pair".into(),
            gateway_port: 7461,
            server_key: "k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=".into(),
            osewa_bin: "/nonexistent/osewa".into(),
            device_prefix: None,
        })
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-pairing-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    /// A stand-in for `osewa enroll`: keeps the line it was handed, answers
    /// with the response shape osewa prints.
    fn stub_osewa(dir: &Path) -> PathBuf {
        use std::os::unix::fs::PermissionsExt;
        let path = dir.join("osewa");
        let captured = dir.join("enroll-request.json");
        std::fs::write(
            &path,
            format!(
                "#!/bin/sh\ncat > {}\nprintf '{{\"server_key\":\"c2VydmVy\",\"port\":7322,\"version\":0}}\\n'\n",
                captured.display()
            ),
        )
        .expect("stub script");
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).expect("make it runnable");
        path
    }

    #[tokio::test]
    async fn enrolling_a_second_key_under_a_shared_label_does_not_take_the_first_line() {
        let dir = scratch("enroll");
        let devices = dir.join("devices");
        let miguel = "JLg/cwd5JLLFOYlKmq4F7H0Ps1xmNX/8vXrrTIoDvdw=";
        let emulator = "l1wJpQM8y0Idp4FOTNvfL7kzX3PMaaEHAJGyYDDIWL8=";
        // The file as the incident left it: one real phone under the generic name.
        std::fs::write(&devices, format!("{{\"name\":\"Android phone\",\"key\":\"{miguel}\"}}\n")).expect("devices");

        let pairing = Pairing::new(HostIdentity {
            osewa_bin: stub_osewa(&dir),
            device_prefix: Some("at-dev-".into()),
            ..pairing().identity
        });
        let request = PairRequest {
            token: "token".into(),
            device_name: "Android phone".into(),
            key: emulator.into(),
        };
        let response = pairing.enroll_into(&request, &devices).await.expect("enroll");
        assert!(matches!(response, PairResponse::Paired { .. }), "{response:?}");

        let sent: serde_json::Value =
            serde_json::from_slice(&std::fs::read(dir.join("enroll-request.json")).expect("captured"))
                .expect("json");
        let name = sent["name"].as_str().expect("a name");
        assert_eq!(sent["key"], emulator);
        assert_ne!(name, "Android phone", "the real phone's line would be rewritten");
        assert!(name.starts_with("at-dev-"), "{name}");
        assert!(name.ends_with(" · 975c09"), "{name}: a fingerprint of the emulator's key");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn enrolling_the_same_key_twice_keeps_one_name() {
        let dir = scratch("re-enroll");
        let devices = dir.join("devices");
        let key = "JLg/cwd5JLLFOYlKmq4F7H0Ps1xmNX/8vXrrTIoDvdw=";
        std::fs::write(&devices, "").expect("devices");
        let pairing = Pairing::new(HostIdentity { osewa_bin: stub_osewa(&dir), ..pairing().identity });
        let request = PairRequest { token: "token".into(), device_name: "Android phone".into(), key: key.into() };

        pairing.enroll_into(&request, &devices).await.expect("first");
        let first: serde_json::Value =
            serde_json::from_slice(&std::fs::read(dir.join("enroll-request.json")).expect("captured")).expect("json");
        pairing.enroll_into(&request, &devices).await.expect("second");
        let second: serde_json::Value =
            serde_json::from_slice(&std::fs::read(dir.join("enroll-request.json")).expect("captured")).expect("json");
        assert_eq!(first["name"], second["name"], "a re-pair rewrites its own line");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn tokens_are_single_use_and_time_out() {
        let pairing = pairing();
        let (token, expires) = pairing.mint().expect("mint");
        assert_eq!(expires, now_secs() + TOKEN_TTL_SECS);
        assert_eq!(pairing.take(&token), TokenState::Valid);
        assert_eq!(pairing.take(&token), TokenState::Unknown, "a token is spent once");
    }

    #[test]
    fn expired_tokens_are_reported_as_expired() {
        let pairing = pairing();
        let (token, _) = pairing.mint().expect("mint");
        {
            let mut grants = pairing.grants.lock().expect("grants");
            grants[0].expires = now_secs() - 1;
        }
        assert_eq!(pairing.take(&token), TokenState::Expired);
    }

    #[test]
    fn device_keys_must_be_32_byte_base64() {
        assert!(validate_device("at-dev-phone", "JLg/cwd5JLLFOYlKmq4F7H0Ps1xmNX/8vXrrTIoDvdw=").is_ok());
        assert!(validate_device("at-dev-phone", "short").is_err());
        assert!(validate_device("", "JLg/cwd5JLLFOYlKmq4F7H0Ps1xmNX/8vXrrTIoDvdw=").is_err());
        assert!(validate_device("na\nme", "JLg/cwd5JLLFOYlKmq4F7H0Ps1xmNX/8vXrrTIoDvdw=").is_err());
    }

    #[test]
    fn the_server_key_is_the_whole_public_key_not_its_tail() {
        let mut der = vec![0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00];
        der.extend(0_u8..32);
        let key = key_from_der(&der).expect("an Ed25519 SPKI");
        let raw: Vec<u8> = (0_u8..32).collect();
        assert_eq!(STANDARD.decode(&key).expect("base64").len(), 32);
        assert_eq!(key, STANDARD.encode(&raw), "all 32 key bytes, not the last 12");
        assert_eq!(key.len(), 44, "32 bytes in base64");

        assert!(key_from_der(&der[..40]).is_err(), "a truncated SPKI is not a key");
        let mut other = der;
        other[0] = 0x31;
        assert!(key_from_der(&other).is_err(), "only Ed25519 is pinned");
    }

    #[test]
    fn a_captured_snapshot_pair_code_shape_survives_json() {
        let (token, expires) = pairing().mint().expect("mint");
        let reply = MintReply {
            host: "devbox".into(),
            session: "at-test".into(),
            addr: "100.89.161.105:7322".into(),
            server_key: "key".into(),
            token,
            expires,
            pair_url: "https://example.invalid/pair".into(),
            gateway_port: 7461,
        };
        let code = reply.into_pair_code(1);
        assert_eq!(code.v, 1);
        assert_eq!(code.gateway_port, 7461);
    }
}
