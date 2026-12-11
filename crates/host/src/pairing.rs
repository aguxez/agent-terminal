//! Pairing: one-time tokens, the public HTTPS endpoint that enrols a phone,
//! and the local-only mint endpoint that `pair` talks to.
//!
//! The public endpoint is `POST /pair` on 127.0.0.1:<pair port>, published by
//! Tailscale Serve. Token minting never goes through it: it lives on a Unix
//! socket under `$XDG_RUNTIME_DIR`, which a TCP forward cannot reach.
//!
//! Anything a stranger can reach is bounded here: a request head and body have
//! a size, the whole request has a deadline, and the endpoint runs a fixed
//! number of handlers, so a phone that walks away mid-request costs one slot
//! for ten seconds instead of one forever.

use std::os::unix::fs::{FileTypeExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Context, Result};
use at_proto::{PairRequest, PairResponse, PairTransport};
use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD};
use base64::Engine;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream, UnixListener, UnixStream};
use tokio::process::Command;
use tokio::sync::Semaphore;

/// Token lifetime, per the pairing decision: two minutes, single use.
pub const TOKEN_TTL_SECS: i64 = 120;
/// A phone body is a few hundred bytes; refuse anything that looks like a flood.
const MAX_BODY_BYTES: usize = 8 * 1024;
const MAX_HEAD_BYTES: usize = 8 * 1024;
/// The whole request, head and body, from the first byte to the last.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);
/// `osewa enroll` writes one line and prints one; a minute is a hang.
const ENROLL_TIMEOUT: Duration = Duration::from_secs(20);
/// Neither osewa's stdout nor its stderr is a stream to trust.
const MAX_OUTPUT_BYTES: usize = 64 * 1024;
/// Bytes of osewa's own error a phone is shown; the rest goes to the host log.
const MAX_REASON_BYTES: usize = 512;
/// Unread request bytes are read out before closing, or the close is a RST
/// and the phone loses the answer it was about to read.
const MAX_DRAIN_BYTES: usize = 64 * 1024;
const DRAIN_TIMEOUT: Duration = Duration::from_secs(1);

/// What the local mint endpoint answers: everything `pair` needs for a `PairCode`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MintReply {
    pub host: String,
    pub session: String,
    pub addr: String,
    /// Empty until osewa has a key: the first `osewa enroll` creates one and
    /// the phone takes the key from that answer, not from the code.
    /// For SSH pairing, this holds the host's pinned `SHA256:...` fingerprint.
    pub server_key: String,
    pub token: String,
    pub expires: i64,
    pub pair_url: String,
    pub gateway_port: u16,
    /// The loopback port pairing is served on, so `pair` can find the
    /// address `tailscale serve` publishes it at when none is configured.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pair_port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transport: Option<PairTransport>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ssh_user: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ssh_host_key_type: Option<String>,
}

impl MintReply {
    pub fn into_pair_code(self, v: u16) -> at_proto::PairCode {
        let Self {
            host,
            session,
            addr,
            server_key,
            token,
            expires,
            pair_url,
            gateway_port,
            pair_port: _,
            transport,
            ssh_user,
            ssh_host_key_type,
        } = self;
        at_proto::PairCode {
            v,
            host,
            addr,
            server_key,
            session,
            token,
            expires,
            pair_url,
            gateway_port,
            transport,
            ssh_user,
            ssh_host_key_type,
        }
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
    pub pair_port: u16,
    /// osewa's Ed25519 public key, base64 of the raw 32 bytes. `None` until
    /// osewa has written its key file (the first `osewa enroll` creates it).
    pub server_key: Option<String>,
    /// Where osewa keeps the private half; reread while `server_key` is `None`.
    pub key_path: PathBuf,
    pub osewa_bin: PathBuf,
    /// Marks this host's enrollments as test devices, e.g. `at-dev-`.
    pub device_prefix: Option<String>,
}

#[derive(Debug, Clone)]
enum GrantKind {
    Osewa,
    Ssh { port: u16, host_key_fingerprint: String },
}

#[derive(Debug)]
struct Grant {
    token: String,
    expires: i64,
    kind: GrantKind,
    /// One request at a time may hold a token; the rest see it as unknown.
    in_flight: bool,
}

/// How long a request may take and how many run at once. Tests shorten these.
#[derive(Debug, Clone, Copy)]
struct Limits {
    request: Duration,
    enroll: Duration,
    handlers: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self { request: REQUEST_TIMEOUT, enroll: ENROLL_TIMEOUT, handlers: 16 }
    }
}

#[derive(Debug)]
pub struct Pairing {
    identity: HostIdentity,
    /// osewa's public key once read: a file that appears later is picked up
    /// here instead of failing the host at startup.
    server_key: Mutex<Option<String>>,
    grants: Mutex<Vec<Grant>>,
    /// One enrollment at a time in this host: the clash check reads the
    /// devices file and `osewa enroll` then rewrites it, so two enrollments
    /// interleaved would each pick a name the other silently replaces. Other
    /// hosts on this machine are serialised by osewa's own flock.
    enrollments: tokio::sync::Mutex<()>,
    limits: Limits,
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

/// The outcome of claiming a token for one enrollment attempt.
enum Claim<'a> {
    Granted(HeldToken<'a>),
    Expired,
    Unavailable,
}

/// A token held for one enrollment: nobody else can use it meanwhile, and only
/// a pairing spends it. Dropping it hands the token back, so a refusal,
/// a failed enrollment or a cancelled request leaves the live link usable.
pub struct HeldToken<'a> {
    pairing: &'a Pairing,
    token: String,
    kind: GrantKind,
    paired: bool,
}

impl HeldToken<'_> {
    /// The enrollment paired: the token is spent for good.
    pub fn commit(mut self) {
        self.paired = true;
        self.pairing.spend(&self.token);
    }
}

impl Drop for HeldToken<'_> {
    fn drop(&mut self) {
        if !self.paired {
            self.pairing.release(&self.token);
        }
    }
}

impl Pairing {
    pub fn new(identity: HostIdentity) -> Self {
        Self::with_limits(identity, Limits::default())
    }

    fn with_limits(identity: HostIdentity, limits: Limits) -> Self {
        let server_key = identity.server_key.clone();
        Self {
            identity,
            server_key: Mutex::new(server_key),
            grants: Mutex::new(Vec::new()),
            enrollments: tokio::sync::Mutex::new(()),
            limits,
        }
    }

    pub fn identity(&self) -> &HostIdentity {
        &self.identity
    }

    pub fn mint(&self) -> Result<(String, i64)> {
        self.mint_kind(GrantKind::Osewa)
    }

    pub fn mint_ssh(&self, port: u16, host_key_fingerprint: String) -> Result<(String, i64)> {
        self.mint_kind(GrantKind::Ssh { port, host_key_fingerprint })
    }

    fn mint_kind(&self, kind: GrantKind) -> Result<(String, i64)> {
        let token = random_token()?;
        let expires = now_secs() + TOKEN_TTL_SECS;
        let mut grants = self.grants.lock().map_err(|_| anyhow!("token store poisoned"))?;
        grants.retain(|grant| grant.expires > now_secs());
        grants.push(Grant { token: token.clone(), expires, kind, in_flight: false });
        Ok((token, expires))
    }

    /// Claim a token for one enrollment attempt. An unknown, spent, expired or
    /// currently held token is refused; expiry is reported apart from the rest
    /// because the app shows it differently.
    fn claim(&self, token: &str) -> Claim<'_> {
        let mut grants = match self.grants.lock() {
            Ok(grants) => grants,
            Err(_) => return Claim::Unavailable,
        };
        let now = now_secs();
        let Some(index) = grants.iter().position(|grant| grant.token == token) else {
            return Claim::Unavailable;
        };
        if grants[index].expires < now {
            grants.remove(index);
            return Claim::Expired;
        }
        if grants[index].in_flight {
            return Claim::Unavailable;
        }
        grants[index].in_flight = true;
        let kind = grants[index].kind.clone();
        Claim::Granted(HeldToken { pairing: self, token: token.to_owned(), kind, paired: false })
    }

    fn release(&self, token: &str) {
        if let Ok(mut grants) = self.grants.lock() {
            if let Some(grant) = grants.iter_mut().find(|grant| grant.token == token) {
                grant.in_flight = false;
            }
        }
    }

    fn spend(&self, token: &str) {
        if let Ok(mut grants) = self.grants.lock() {
            grants.retain(|grant| grant.token != token);
        }
    }

    /// osewa's public key: the one we started with, else whatever its key file
    /// holds now, else none (which the pairing code carries as an empty field).
    fn current_server_key(&self) -> Option<String> {
        let mut cached = self.server_key.lock().ok()?;
        if let Some(key) = cached.as_ref() {
            return Some(key.clone());
        }
        match optional_server_key(&self.identity.key_path) {
            Ok(Some(key)) => {
                *cached = Some(key.clone());
                Some(key)
            }
            Ok(None) => None,
            Err(error) => {
                eprintln!("{error:#}");
                None
            }
        }
    }

    /// Adopt the key osewa reports after an enrollment, which is the one the
    /// phone pinned: an empty or different cached key would make the next
    /// pairing code name a key the phone cannot verify.
    fn note_enrolled_key(&self, enrolled: &str) {
        let Ok(mut cached) = self.server_key.lock() else { return };
        match cached.as_deref() {
            Some(key) if key.trim() == enrolled.trim() => {}
            Some(key) => {
                eprintln!(
                    "osewa reported server key {} while this host had {}; adopting osewa's (the phone pinned that one)",
                    enrolled.trim(),
                    key.trim()
                );
                *cached = Some(enrolled.to_owned());
            }
            None => *cached = Some(enrolled.to_owned()),
        }
    }

    /// Enrol the phone with osewa and answer with the server key it reports.
    pub async fn enroll(&self, request: &PairRequest) -> Result<PairResponse> {
        let devices = crate::enroll_name::devices_path()?;
        self.enroll_into(request, &devices).await
    }

    /// `enroll` against a named devices file, so a test can hand it its own.
    async fn enroll_into(&self, request: &PairRequest, devices: &Path) -> Result<PairResponse> {
        validate_key(&request.key)?;
        let _one_at_a_time = self.enrollments.lock().await;
        // A devices file that exists but will not read is not "no devices":
        // the clash check would then hand out a name another device holds.
        let taken = crate::enroll_name::read_devices(devices)
            .with_context(|| format!("reading {}", devices.display()))?;
        // `osewa enroll` rewrites the line that holds the name it is given,
        // whoever's key that line names, so the name has to be this device's
        // alone: the host, not the app, decides it.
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
        let stdout = child.stdout.take().ok_or_else(|| anyhow!("osewa enroll has no stdout"))?;
        let stderr = child.stderr.take().ok_or_else(|| anyhow!("osewa enroll has no stderr"))?;
        let read_out = tokio::spawn(read_capped(stdout, MAX_OUTPUT_BYTES));
        let read_err = tokio::spawn(read_capped(stderr, MAX_OUTPUT_BYTES));
        let status = match tokio::time::timeout(self.limits.enroll, child.wait()).await {
            Ok(Ok(status)) => status,
            Ok(Err(error)) => {
                read_out.abort();
                read_err.abort();
                return Err(error).context("waiting for osewa enroll");
            }
            Err(_) => {
                // Its pipes would outlive a child we no longer read from.
                read_out.abort();
                read_err.abort();
                let _ = child.start_kill();
                let _ = child.wait().await;
                eprintln!(
                    "osewa enroll did not answer within {}s for {name}; killed it",
                    self.limits.enroll.as_secs()
                );
                return Ok(PairResponse::Refused {
                    reason: format!("osewa enroll did not answer within {}s", self.limits.enroll.as_secs()),
                });
            }
        };
        let stdout = read_out.await.unwrap_or_default();
        let stderr = read_err.await.unwrap_or_default();
        if !status.success() {
            let text = String::from_utf8_lossy(&stderr).trim().to_owned();
            eprintln!("osewa enroll failed ({status}) for {name}: {text}");
            return Ok(PairResponse::Refused {
                reason: format!("osewa enroll failed: {}", for_the_phone(&text)),
            });
        }
        let enrolled: EnrollOutput = match serde_json::from_slice(&stdout) {
            Ok(enrolled) => enrolled,
            Err(error) => {
                let printed = String::from_utf8_lossy(&stdout).trim().to_owned();
                eprintln!("osewa enroll for {name} printed something else: {error} ({printed})");
                return Ok(PairResponse::Refused {
                    reason: format!("osewa enroll printed no enroll response: {error}"),
                });
            }
        };
        eprintln!("enrolled {name} with osewa (protocol v{})", enrolled.version);
        self.note_enrolled_key(&enrolled.server_key);
        warn_about_lost_devices(devices, &taken, &request.key);
        Ok(PairResponse::Paired { server_key: enrolled.server_key, port: enrolled.port })
    }

    /// Enrol the phone's Ed25519 SSH public key into `~/.ssh/authorized_keys`
    /// without touching any other device's line.
    pub async fn enroll_ssh(
        &self,
        request: &PairRequest,
        host_key_fingerprint: &str,
        ssh_port: u16,
    ) -> Result<PairResponse> {
        let authorized_keys = ssh_authorized_keys_path()?;
        self.enroll_ssh_into(request, host_key_fingerprint, ssh_port, &authorized_keys).await
    }

    async fn enroll_ssh_into(
        &self,
        request: &PairRequest,
        host_key_fingerprint: &str,
        ssh_port: u16,
        authorized_keys: &Path,
    ) -> Result<PairResponse> {
        let raw_key = request
            .ssh_public_key
            .as_deref()
            .ok_or_else(|| anyhow!("missing ssh_public_key for SSH pairing"))?;
        let (key_type, key_b64, key_blob) = validate_ssh_ed25519_public_key(raw_key)?;
        let _one_at_a_time = self.enrollments.lock().await;
        let tag = ssh_enrollment_tag(
            &request.device_name,
            &key_blob,
            self.identity.device_prefix.as_deref(),
        );
        let entry = format!("{key_type} {key_b64} {tag}");
        write_authorized_key(authorized_keys, &key_b64, &tag, &entry)?;
        eprintln!("enrolled {tag} in {}", authorized_keys.display());
        Ok(PairResponse::Paired {
            server_key: host_key_fingerprint.to_owned(),
            port: ssh_port,
        })
    }
}

/// Reads at most `cap` bytes, so a child that floods its pipes cannot grow this
/// process while it runs.
async fn read_capped<R: AsyncRead + Unpin>(reader: R, cap: usize) -> Vec<u8> {
    let mut buffer = Vec::new();
    let _ = reader.take(cap as u64).read_to_end(&mut buffer).await;
    buffer
}

/// osewa's text as a phone should see it: one line, bounded, without the host's
/// full log line.
fn for_the_phone(text: &str) -> String {
    let one_line = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if one_line.len() <= MAX_REASON_BYTES {
        return one_line;
    }
    let mut end = MAX_REASON_BYTES;
    while end > 0 && !one_line.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}…", &one_line[..end])
}

/// Says so when an enrollment took another device's line with it, and returns
/// the names it lost. The name is this device's own, so it only happens when
/// something else wrote the file with an older shared name: an old host on
/// this machine, or another host pairing at the same moment.
fn warn_about_lost_devices(
    devices: &Path,
    before: &[crate::enroll_name::DeviceLine],
    key: &str,
) -> Vec<String> {
    use crate::enroll_name::{read_devices, same_key};
    let after = match read_devices(devices) {
        Ok(after) => after,
        Err(error) => {
            eprintln!("could not re-read {} after enrolling: {error:#}", devices.display());
            return Vec::new();
        }
    };
    let lost: Vec<String> = before
        .iter()
        .filter(|line| !same_key(&line.key, key))
        .filter(|line| !after.iter().any(|now| now.name == line.name && same_key(&now.key, &line.key)))
        .map(|line| line.name.clone())
        .collect();
    if !lost.is_empty() {
        eprintln!(
            "warning: this enrollment removed another device's osewa line ({}); every host on this machine shares {}",
            lost.join(", "),
            devices.display()
        );
    }
    lost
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

/// The app's own label is untrusted text (`enroll_name` strips it down); only
/// the key has to hold a shape, because it is what osewa stores.
fn validate_key(key: &str) -> Result<()> {
    let decoded = STANDARD.decode(key.trim()).context("device key is not base64")?;
    if decoded.len() != 32 {
        bail!("device key must be the raw 32 bytes of an Ed25519 public key");
    }
    Ok(())
}

/// The AlgorithmIdentifier a PKCS#8 key must carry for osewa: 1.3.101.112
/// (Ed25519), right after the version field.
const ED25519_ALGORITHM: [u8; 7] = [0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70];

/// The public half of a PEM PKCS#8 Ed25519 key, base64 of the raw 32 bytes.
/// Derived in process: `openssl` on PATH used to be a hard dependency of the
/// host, and the same operation is what osewa does with this very file.
pub fn server_key_from_pem(pem: &str) -> Result<String> {
    let der = pem_private_key_der(pem)?;
    let is_ed25519 = der.len() > 16 && der[0] == 0x30 && der[5..12] == ED25519_ALGORITHM;
    if !is_ed25519 {
        bail!("not an Ed25519 PKCS#8 private key; osewa pins Ed25519, so an RSA key cannot be used");
    }
    let pair = ring::signature::Ed25519KeyPair::from_pkcs8_maybe_unchecked(&der)
        .map_err(|error| anyhow!("not an Ed25519 PKCS#8 private key ({error})"))?;
    use ring::signature::KeyPair;
    Ok(STANDARD.encode(pair.public_key().as_ref()))
}

/// Reads the first `PRIVATE KEY` block of a PEM document.
fn pem_private_key_der(pem: &str) -> Result<Vec<u8>> {
    const BEGIN: &str = "-----BEGIN PRIVATE KEY-----";
    const END: &str = "-----END PRIVATE KEY-----";
    let mut body = String::new();
    let mut inside = false;
    for line in pem.lines() {
        let line = line.trim();
        if line == BEGIN {
            inside = true;
        } else if line == END {
            if !inside {
                bail!("the PEM end marker comes before its begin marker");
            }
            break;
        } else if inside {
            body.push_str(line);
        }
    }
    if body.is_empty() {
        bail!("no PEM PKCS#8 private key in this file");
    }
    STANDARD.decode(body).context("the PEM body is not base64")
}

/// The osewa server key, or `None` when osewa has not written one yet. A file
/// that exists but does not hold an Ed25519 key is an error: pairing with it
/// would hand the phone a key it can never verify.
pub fn optional_server_key(key_path: &Path) -> Result<Option<String>> {
    let bytes = match std::fs::read(key_path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => {
            return Err(error).with_context(|| format!("reading {}", key_path.display()))
        }
    };
    let pem = String::from_utf8(bytes).with_context(|| format!("{} is not UTF-8", key_path.display()))?;
    server_key_from_pem(&pem).map(Some).with_context(|| format!("reading {}", key_path.display()))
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
    Ok(runtime.join("redil").join("pair.sock"))
}

/// Removes the mint socket this host bound, for a shutdown handler.
pub fn release_mint_socket(path: &Path) -> std::io::Result<()> {
    match std::fs::symlink_metadata(path) {
        Ok(metadata) if metadata.file_type().is_socket() => std::fs::remove_file(path),
        Ok(_) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

/// Serve `POST /pair` for the phone, and tokens for `pair`, until the process ends.
pub async fn serve(pairing: Arc<Pairing>, pair_port: u16, mint_socket: PathBuf) -> Result<()> {
    let listener = TcpListener::bind(("127.0.0.1", pair_port))
        .await
        .with_context(|| format!("binding 127.0.0.1:{pair_port} for pairing"))?;
    let mint = bind_mint(&mint_socket).await?;
    let handlers = Arc::new(Semaphore::new(pairing.limits.handlers));
    let public = pairing.clone();
    let local = pairing;
    tokio::spawn(async move {
        let mut backoff = crate::accept::AcceptBackoff::new("pairing");
        loop {
            match listener.accept().await {
                Ok((stream, _)) => {
                    backoff.accepted();
                    // Taken before the spawn, so a flood of half-sent heads waits
                    // in the backlog instead of holding a task each.
                    let Ok(slot) = handlers.clone().acquire_owned().await else { break };
                    stream.set_nodelay(true).ok();
                    let pairing = public.clone();
                    tokio::spawn(async move {
                        let _slot = slot;
                        if let Err(error) = handle_http(stream, pairing).await {
                            eprintln!("pairing request failed: {error:#}");
                        }
                    });
                }
                Err(error) => backoff.pause(&error).await,
            }
        }
    });
    spawn_mint_loop(mint, local);
    Ok(())
}

/// Binds the mint socket, refusing to take over one a live host owns.
async fn bind_mint(path: &Path) -> Result<UnixListener> {
    if let Some(parent) = path.parent().filter(|parent| !parent.as_os_str().is_empty()) {
        ensure_private_dir(parent)?;
    }
    match std::fs::symlink_metadata(path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error).with_context(|| format!("checking {}", path.display())),
        Ok(metadata) => {
            if !metadata.file_type().is_socket() {
                bail!(
                    "{} exists and is not a socket; refusing to replace it (pass --mint-socket)",
                    path.display()
                );
            }
            match UnixStream::connect(path).await {
                Ok(stream) => {
                    let owner = describe_mint_owner(stream).await;
                    bail!(
                        "another redil serve is already serving {} ({owner}); stop it or pass --mint-socket",
                        path.display()
                    );
                }
                // Nobody is listening: the socket file is a leftover.
                Err(error)
                    if matches!(
                        error.kind(),
                        std::io::ErrorKind::ConnectionRefused | std::io::ErrorKind::NotFound
                    ) =>
                {
                    std::fs::remove_file(path)
                        .with_context(|| format!("removing stale {}", path.display()))?;
                }
                Err(error) => {
                    return Err(error).with_context(|| format!("checking {}", path.display()))
                }
            }
        }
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

/// A socket folder nobody else can write to, so nobody else can swap one of
/// the host's sockets for their own. A folder we create is ours; a shared one
/// is refused.
pub(crate) fn ensure_private_dir(parent: &Path) -> Result<()> {
    if !parent.exists() {
        std::fs::create_dir_all(parent).with_context(|| format!("creating {}", parent.display()))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700))
                .with_context(|| format!("restricting {}", parent.display()))?;
        }
        return Ok(());
    }
    let metadata = std::fs::metadata(parent).with_context(|| format!("checking {}", parent.display()))?;
    if !metadata.is_dir() {
        bail!("{} is not a directory", parent.display());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = metadata.permissions().mode() & 0o777;
        if mode & 0o022 != 0 {
            bail!(
                "{} has mode {mode:o}; a socket folder must not be writable by others (chmod go-w {})",
                parent.display(),
                parent.display()
            );
        }
    }
    Ok(())
}

/// Asks a host that already owns the mint socket which one it is.
async fn describe_mint_owner(stream: UnixStream) -> String {
    let (read, mut write) = stream.into_split();
    let asked = async {
        write.write_all(b"{\"op\":\"who\"}\n").await.ok()?;
        write.flush().await.ok()?;
        let mut line = String::new();
        BufReader::new(read).read_line(&mut line).await.ok()?;
        Some(line)
    };
    let Some(line) = tokio::time::timeout(DRAIN_TIMEOUT, asked).await.ok().flatten() else {
        return "it did not say which host it is".to_owned();
    };
    let answer: serde_json::Value = match serde_json::from_str(line.trim()) {
        Ok(answer) => answer,
        Err(_) => return "it did not say which host it is".to_owned(),
    };
    let field = |name: &str| answer.get(name).and_then(|value| value.as_str()).unwrap_or("?");
    format!("host {} · session {}", field("host"), field("session"))
}

fn spawn_mint_loop(listener: UnixListener, pairing: Arc<Pairing>) {
    tokio::spawn(async move {
        let mut backoff = crate::accept::AcceptBackoff::new("mint");
        loop {
            match listener.accept().await {
                Ok((stream, _)) => {
                    backoff.accepted();
                    let pairing = pairing.clone();
                    tokio::spawn(async move {
                        if let Err(error) = handle_mint(stream, &pairing).await {
                            eprintln!("mint request failed: {error:#}");
                        }
                    });
                }
                Err(error) => backoff.pause(&error).await,
            }
        }
    });
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct MintRequest {
    #[serde(default)]
    pub op: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transport: Option<PairTransport>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ssh_port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ssh_user: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ssh_host_key: Option<PathBuf>,
}

async fn handle_mint(stream: UnixStream, pairing: &Pairing) -> Result<()> {
    let (read, mut write) = stream.into_split();
    let mut lines = BufReader::new(read).lines();
    let request = lines.next_line().await?.unwrap_or_default();
    let mint_req = serde_json::from_str::<MintRequest>(request.trim()).unwrap_or_default();
    let identity = pairing.identity();
    if mint_req.op == "who" {
        let answer = serde_json::json!({ "host": identity.host, "session": identity.session });
        let mut line = serde_json::to_string(&answer)?;
        line.push('\n');
        write.write_all(line.as_bytes()).await?;
        write.flush().await?;
        return Ok(());
    }
    let reply = if mint_req.transport == Some(PairTransport::Ssh) {
        let ssh_port = mint_req.ssh_port.unwrap_or(22);
        let ssh_user = mint_req
            .ssh_user
            .or_else(|| std::env::var("USER").ok())
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| anyhow!("cannot determine SSH user; pass --ssh-user"))?;
        let host_key_path = mint_req
            .ssh_host_key
            .unwrap_or_else(|| PathBuf::from("/etc/ssh/ssh_host_ed25519_key.pub"));
        let (key_type, fingerprint) = read_ssh_host_key_fingerprint(&host_key_path)?;
        let (token, expires) = pairing.mint_ssh(ssh_port, fingerprint.clone())?;
        MintReply {
            host: identity.host.clone(),
            session: identity.session.clone(),
            addr: replace_addr_port(&identity.addr, ssh_port),
            server_key: fingerprint,
            token,
            expires,
            pair_url: identity.pair_url.clone(),
            gateway_port: identity.gateway_port,
            pair_port: Some(identity.pair_port),
            transport: Some(PairTransport::Ssh),
            ssh_user: Some(ssh_user),
            ssh_host_key_type: Some(key_type),
        }
    } else {
        let (token, expires) = pairing.mint()?;
        MintReply {
            host: identity.host.clone(),
            session: identity.session.clone(),
            addr: identity.addr.clone(),
            server_key: pairing.current_server_key().unwrap_or_default(),
            token,
            expires,
            pair_url: identity.pair_url.clone(),
            gateway_port: identity.gateway_port,
            pair_port: Some(identity.pair_port),
            transport: None,
            ssh_user: None,
            ssh_host_key_type: None,
        }
    };
    let mut line = serde_json::to_string(&reply)?;
    line.push('\n');
    write.write_all(line.as_bytes()).await?;
    write.flush().await?;
    Ok(())
}

/// Ask a running `serve` for a token.
pub async fn mint_from(socket: &Path) -> Result<MintReply> {
    mint_request_from(socket, &MintRequest { op: "token".into(), ..MintRequest::default() }).await
}

/// Ask a running `serve` for a token with explicit transport options (e.g. SSH).
pub async fn mint_request_from(socket: &Path, request: &MintRequest) -> Result<MintReply> {
    let stream = UnixStream::connect(socket)
        .await
        .with_context(|| format!("no running redil serve at {}", socket.display()))?;
    let (read, mut write) = stream.into_split();
    let mut body = serde_json::to_string(request)?;
    body.push('\n');
    write.write_all(body.as_bytes()).await?;
    write.flush().await?;
    let mut line = String::new();
    BufReader::new(read).read_line(&mut line).await?;
    if line.trim().is_empty() {
        bail!("the host closed the mint socket without answering");
    }
    serde_json::from_str(line.trim_end()).context("decoding the mint answer")
}

/// What a running host says it is, asked with `{"op":"who"}`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct Who {
    pub host: String,
    pub session: String,
}

/// Ask the host behind `socket` who it is; mints nothing.
pub async fn who_from(socket: &Path) -> Result<Who> {
    let stream = UnixStream::connect(socket).await.with_context(|| format!("no running redil serve at {}", socket.display()))?;
    let (read, mut write) = stream.into_split();
    write.write_all(b"{\"op\":\"who\"}\n").await?;
    write.flush().await?;
    let mut line = String::new();
    BufReader::new(read).read_line(&mut line).await?;
    serde_json::from_str(line.trim_end()).context("decoding the host's answer")
}

/// Where a host on this machine may keep its mint socket: the default, and
/// `pair.sock` one folder down in the runtime dir, as a unit's own
/// `RuntimeDirectory` puts it (`redil-core/pair.sock`).
pub fn mint_socket_candidates(runtime: &Path) -> Vec<PathBuf> {
    let default = runtime.join("redil").join("pair.sock");
    let mut more: Vec<PathBuf> = std::fs::read_dir(runtime)
        .map(|entries| entries.flatten().map(|entry| entry.path().join("pair.sock")).filter(|path| path.exists() && *path != default).collect())
        .unwrap_or_default();
    more.sort();
    std::iter::once(default).chain(more).collect()
}

/// The one live host to mint from, or why there is none to pick.
pub fn choose_host(live: &[(PathBuf, Who)]) -> Result<PathBuf> {
    match live {
        [] => bail!("no running Redil host found on this computer: start `redil serve` (or pass --mint-socket)"),
        [(socket, _)] => Ok(socket.clone()),
        many => {
            let list: Vec<String> = many.iter().map(|(socket, who)| format!("  {} · session {} · --mint-socket {}", who.host, who.session, socket.display())).collect();
            bail!("{} Redil hosts are running here; pick one with --mint-socket:\n{}", many.len(), list.join("\n"))
        }
    }
}

struct HttpRequest {
    method: String,
    path: String,
    body: Vec<u8>,
}

/// A refusal that carries the status it deserves, so a body that cannot be
/// read is not reported as a malformed `PairRequest`.
#[derive(Debug)]
struct RequestError {
    status: u16,
    code: &'static str,
    detail: String,
}

impl RequestError {
    fn bad(detail: impl Into<String>) -> Self {
        Self { status: 400, code: "bad_request", detail: detail.into() }
    }
}

impl std::fmt::Display for RequestError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.detail)
    }
}

async fn handle_http(mut stream: TcpStream, pairing: Arc<Pairing>) -> Result<()> {
    let request = match tokio::time::timeout(pairing.limits.request, read_request(&mut stream)).await {
        Ok(Ok(request)) => request,
        Ok(Err(error)) => {
            respond(&mut stream, error.status, error.code, &error.detail).await?;
            return Ok(());
        }
        Err(_) => {
            let detail = format!("no complete request within {}s", pairing.limits.request.as_secs());
            respond(&mut stream, 408, "request_timeout", &detail).await?;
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
    let response = answer_pair(&pairing, &pair_request).await;
    let body = serde_json::to_vec(&response)?;
    write_response(&mut stream, 200, "application/json", &body).await
}

/// The token and enrollment half of `POST /pair`, apart from the HTTP it
/// arrived on. A token is held for the attempt and spent only by a pairing.
async fn answer_pair(pairing: &Pairing, request: &PairRequest) -> PairResponse {
    let held = match pairing.claim(&request.token) {
        Claim::Granted(held) => held,
        Claim::Expired => return PairResponse::Expired,
        Claim::Unavailable => {
            return PairResponse::Refused { reason: "unknown or already used token".into() }
        }
    };
    let response = match &held.kind {
        GrantKind::Osewa => match pairing.enroll(request).await {
            Ok(response) => response,
            Err(error) => PairResponse::Refused { reason: format!("{error:#}") },
        },
        GrantKind::Ssh { port, host_key_fingerprint } => {
            match pairing.enroll_ssh(request, host_key_fingerprint, *port).await {
                Ok(response) => response,
                Err(error) => PairResponse::Refused { reason: format!("{error:#}") },
            }
        }
    };
    if matches!(response, PairResponse::Paired { .. }) {
        held.commit();
    }
    response
}

async fn read_request(stream: &mut TcpStream) -> Result<HttpRequest, RequestError> {
    let mut buffer = Vec::with_capacity(1024);
    let mut chunk = [0_u8; 1024];
    // The size is checked before the scan, so a head with no terminator cannot
    // grow past the limit by one buffer's worth per read.
    let head_end = loop {
        let read = stream
            .read(&mut chunk)
            .await
            .map_err(|error| RequestError::bad(format!("reading the request: {error}")))?;
        if read == 0 {
            return Err(RequestError::bad("connection closed before the request head"));
        }
        buffer.extend_from_slice(&chunk[..read]);
        if buffer.len() > MAX_HEAD_BYTES {
            return Err(RequestError::bad("request head too large"));
        }
        if let Some(end) = find_head_end(&buffer) {
            if end > MAX_HEAD_BYTES {
                return Err(RequestError::bad("request head too large"));
            }
            break end;
        }
    };
    let head = String::from_utf8_lossy(&buffer[..head_end]).to_string();
    let mut lines = head.lines();
    let request_line = lines.next().ok_or_else(|| RequestError::bad("empty request"))?;
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or_default().to_owned();
    let target = parts.next().unwrap_or_default().to_owned();
    if method.is_empty() || target.is_empty() {
        return Err(RequestError::bad("the request line names no method and target"));
    }
    let path = target.split('?').next().unwrap_or("/").to_owned();
    let mut content_length: Option<usize> = None;
    let mut chunked = false;
    for header in lines {
        let Some((name, value)) = header.split_once(':') else { continue };
        let name = name.trim();
        let value = value.trim();
        if name.eq_ignore_ascii_case("content-length") {
            let length = value
                .parse::<usize>()
                .map_err(|_| RequestError::bad(format!("content-length {value:?} is not a number")))?;
            content_length = Some(length);
        } else if name.eq_ignore_ascii_case("transfer-encoding")
            && value.to_ascii_lowercase().contains("chunked")
        {
            chunked = true;
        }
    }
    if chunked {
        return Err(RequestError {
            status: 501,
            code: "not_implemented",
            detail: "chunked bodies are not served; POST a PairRequest with a content-length".into(),
        });
    }
    let content_length = match content_length {
        Some(length) => length,
        None if method == "POST" => {
            return Err(RequestError {
                status: 411,
                code: "length_required",
                detail: "a POST body needs a content-length".into(),
            })
        }
        None => 0,
    };
    if content_length > MAX_BODY_BYTES {
        return Err(RequestError::bad("request body too large"));
    }
    let mut body = buffer[head_end..].to_vec();
    while body.len() < content_length {
        let read = stream
            .read(&mut chunk)
            .await
            .map_err(|error| RequestError::bad(format!("reading the request: {error}")))?;
        if read == 0 {
            return Err(RequestError::bad("connection closed before the request body"));
        }
        body.extend_from_slice(&chunk[..read]);
    }
    body.truncate(content_length);
    Ok(HttpRequest { method, path, body })
}

/// `\r\n\r\n`, or the bare `\n\n` some hand-written clients send.
fn find_head_end(buffer: &[u8]) -> Option<usize> {
    if let Some(at) = buffer.windows(4).position(|window| window == b"\r\n\r\n") {
        return Some(at + 4);
    }
    buffer.windows(2).position(|window| window == b"\n\n").map(|at| at + 2)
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
        408 => "Request Timeout",
        411 => "Length Required",
        501 => "Not Implemented",
        _ => "Error",
    };
    let head = format!(
        "HTTP/1.1 {status} {reason}\r\ncontent-type: {content_type}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body).await?;
    stream.flush().await?;
    stream.shutdown().await?;
    drain(stream).await;
    Ok(())
}

/// Reads what the client sent after its request before closing: a close with
/// unread bytes answers with a RST, which discards the response we just wrote.
async fn drain(stream: &mut TcpStream) {
    let mut sink = [0_u8; 1024];
    let mut read = 0_usize;
    let _ = tokio::time::timeout(DRAIN_TIMEOUT, async {
        while read < MAX_DRAIN_BYTES {
            match stream.read(&mut sink).await {
                Ok(0) | Err(_) => break,
                Ok(count) => read += count,
            }
        }
    })
    .await;
}

fn replace_addr_port(addr: &str, port: u16) -> String {
    if addr.trim().is_empty() {
        return String::new();
    }
    if let Some(colon) = addr.rfind(':') {
        if !addr[colon + 1..].contains(']') {
            return format!("{}:{port}", &addr[..colon]);
        }
    }
    format!("{addr}:{port}")
}

fn read_ssh_host_key_fingerprint(path: &Path) -> Result<(String, String)> {
    let content = std::fs::read_to_string(path)
        .with_context(|| format!("reading SSH host public key {}", path.display()))?;
    let line = content
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty() && !line.starts_with('#'))
        .ok_or_else(|| anyhow!("{} contains no public key", path.display()))?;
    let mut parts = line.split_whitespace();
    let key_type = parts
        .next()
        .ok_or_else(|| anyhow!("missing key type in {}", path.display()))?;
    let b64 = parts
        .next()
        .ok_or_else(|| anyhow!("missing key data in {}", path.display()))?;
    let blob = STANDARD
        .decode(b64)
        .with_context(|| format!("decoding base64 key in {}", path.display()))?;
    let digest = Sha256::digest(&blob);
    let fingerprint = format!("SHA256:{}", STANDARD_NO_PAD.encode(digest));
    Ok((key_type.to_owned(), fingerprint))
}

/// Validates a single-line `ssh-ed25519 <base64>[ <comment>]` public key so an
/// untrusted caller cannot inject newlines or `authorized_keys` options.
fn validate_ssh_ed25519_public_key(raw: &str) -> Result<(String, String, Vec<u8>)> {
    if raw.contains('\n') || raw.contains('\r') || raw.bytes().any(|b| b < 0x20 || b == 0x7f) {
        bail!("SSH public key contains control characters");
    }
    let parts: Vec<&str> = raw.split_whitespace().collect();
    if parts.len() < 2 || parts.len() > 3 {
        bail!("SSH public key must be 'ssh-ed25519 <base64> [comment]'");
    }
    if parts[0] != "ssh-ed25519" {
        bail!("only ssh-ed25519 keys are accepted for SSH pairing");
    }
    let blob = STANDARD
        .decode(parts[1])
        .context("decoding SSH public key base64")?;
    // OpenSSH wire format: u32(11) || "ssh-ed25519" || u32(32) || 32-byte key = 51 bytes.
    const PREFIX: &[u8] = b"\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20";
    if blob.len() != 51 || !blob.starts_with(PREFIX) {
        bail!("SSH public key is not a valid Ed25519 wire blob");
    }
    Ok((parts[0].to_owned(), parts[1].to_owned(), blob))
}

fn ssh_enrollment_tag(device_name: &str, key_blob: &[u8], prefix: Option<&str>) -> String {
    let clean: String = device_name
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        .take(32)
        .collect();
    let label = if clean.is_empty() { "phone" } else { &clean };
    let digest = Sha256::digest(key_blob);
    let short_hex: String = digest.iter().take(4).map(|b| format!("{b:02x}")).collect();
    let pref = prefix.unwrap_or("");
    format!("redil:{pref}{label}-{short_hex}")
}

fn ssh_authorized_keys_path() -> Result<PathBuf> {
    let home = std::env::var_os("HOME").ok_or_else(|| anyhow!("HOME is not set"))?;
    Ok(PathBuf::from(home).join(".ssh").join("authorized_keys"))
}

fn write_authorized_key(path: &Path, key_b64: &str, tag: &str, entry: &str) -> Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| anyhow!("authorized_keys has no parent folder"))?;
    std::fs::create_dir_all(parent)
        .with_context(|| format!("creating {}", parent.display()))?;
    std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700))
        .with_context(|| format!("chmod 700 {}", parent.display()))?;

    let existing = match std::fs::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(error) => return Err(error).with_context(|| format!("reading {}", path.display())),
    };

    let mut kept: Vec<&str> = existing
        .lines()
        .filter(|line| {
            let trimmed = line.trim();
            if trimmed.ends_with(&format!(" {tag}")) {
                return false;
            }
            let mut parts = trimmed.split_whitespace();
            !(parts.next() == Some("ssh-ed25519") && parts.next() == Some(key_b64))
        })
        .collect();
    kept.push(entry);
    let mut output = kept.join("\n");
    output.push('\n');

    let tmp = parent.join(format!(".authorized_keys.redil.{}.tmp", std::process::id()));
    std::fs::write(&tmp, output.as_bytes())
        .with_context(|| format!("writing {}", tmp.display()))?;
    std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600))
        .with_context(|| format!("chmod 600 {}", tmp.display()))?;
    std::fs::rename(&tmp, path)
        .with_context(|| format!("replacing {}", path.display()))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn identity(dir: &Path) -> HostIdentity {
        HostIdentity {
            host: "devbox".into(),
            session: "at-test".into(),
            addr: "100.64.0.1:7322".into(),
            pair_url: "https://host.example:8455/pair".into(),
            gateway_port: 7461,
            pair_port: 7462,
            server_key: Some("k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=".into()),
            key_path: dir.join("server.key"),
            osewa_bin: "/nonexistent/osewa".into(),
            device_prefix: None,
        }
    }

    fn pairing_in(dir: &Path) -> Pairing {
        Pairing::new(identity(dir))
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-pairing-{}-{name}", std::process::id()));
        std::fs::remove_dir_all(&dir).ok();
        std::fs::create_dir_all(&dir).expect("scratch dir");
        // $XDG_RUNTIME_DIR is private; a scratch dir that is not would be
        // refused by the mint socket's own check.
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).expect("chmod");
        dir
    }

    /// A stand-in for `osewa enroll`: applies the line it was handed to a
    /// devices file the way `Devices::add` does (same name replaces the line,
    /// whoever's key it holds) and answers with the shape osewa prints.
    fn stub_osewa(dir: &Path, devices: &Path, mode: &str, server_key: &str) -> PathBuf {
        let path = dir.join("osewa");
        let read = r#"request=$(cat)
name=$(printf '%s' "$request" | sed -n 's/.*"name":"\([^"]*\)".*/\1/p')
key=$(printf '%s' "$request" | sed -n 's/.*"key":"\([^"]*\)".*/\1/p')
"#;
        let keep = r#"if [ -f @devices@ ]; then
  grep -vF "\"name\":\"$name\"" @devices@ > @devices@.new || true
  cat @devices@.new > @devices@
  rm -f @devices@.new
fi
printf '{"name":"%s","key":"%s"}\n' "$name" "$key" >> @devices@
"#;
        let script = match mode {
            "fail" => {
                let complaint = format!("osewa enroll: {}", "a".repeat(2000));
                format!("#!/bin/sh\ncat > /dev/null\nprintf '%s\\n' \"{complaint}\" >&2\nexit 1\n")
            }
            "hang" => format!(
                "#!/bin/sh\ncat > /dev/null\necho $$ > {}\nexec sleep 60\n",
                dir.join("pid").display()
            ),
            "garbage" => "#!/bin/sh\ncat > /dev/null\nprintf 'half a line, not json\\n'\n".to_owned(),
            _ => {
                let answer = format!(
                    "{read}{keep}printf '{{\"server_key\":\"{server_key}\",\"port\":7322,\"version\":0}}\\n'\n"
                );
                format!("#!/bin/sh\n{}", answer.replace("@devices@", &devices.display().to_string()))
            }
        };
        crate::testing::write_script(&path, &script);
        path
    }

    fn request(token: &str, label: &str, key: &str) -> PairRequest {
        PairRequest { token: token.into(), device_name: label.into(), key: key.into(), ssh_public_key: None }
    }

    #[tokio::test]
    async fn ssh_enrollment_preserves_other_keys_replaces_same_device_and_rejects_injection() {
        let dir = scratch("ssh-enroll");
        let auth_keys = dir.join(".ssh").join("authorized_keys");
        std::fs::create_dir_all(auth_keys.parent().expect("parent")).expect("mkdir");
        let existing_other = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockOtherUserKey00000000000000000000000000 other@laptop\n";
        std::fs::write(&auth_keys, existing_other).expect("seed");

        let mut blob = Vec::from(&b"\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20"[..]);
        blob.extend_from_slice(&[7_u8; 32]);
        let phone_pub = format!("ssh-ed25519 {} redil", STANDARD.encode(&blob));

        let pairing = pairing_in(&dir);
        let req = PairRequest {
            token: "tok".into(),
            device_name: "Android phone".into(),
            key: MIGUEL.into(),
            ssh_public_key: Some(phone_pub.clone()),
        };
        let first = pairing
            .enroll_ssh_into(&req, "SHA256:hostfp", 22, &auth_keys)
            .await
            .expect("first ssh enroll");
        assert_eq!(first, PairResponse::Paired { server_key: "SHA256:hostfp".into(), port: 22 });

        // Re-enrolling the same key replaces its own line rather than duplicating it.
        let second = pairing
            .enroll_ssh_into(&req, "SHA256:hostfp", 22, &auth_keys)
            .await
            .expect("second ssh enroll");
        assert_eq!(second, PairResponse::Paired { server_key: "SHA256:hostfp".into(), port: 22 });

        let text = std::fs::read_to_string(&auth_keys).expect("read");
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines.len(), 2, "existing key + one redil entry: {lines:?}");
        assert_eq!(lines[0], existing_other.trim());
        assert!(lines[1].starts_with("ssh-ed25519 "));
        assert!(lines[1].contains(" redil:Androidphone-"));

        let mode = std::fs::metadata(&auth_keys).expect("meta").permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);

        // Reject newline/options injection.
        let bad = PairRequest {
            ssh_public_key: Some(format!("command=\"id\" {phone_pub}")),
            ..req.clone()
        };
        assert!(pairing.enroll_ssh_into(&bad, "SHA256:hostfp", 22, &auth_keys).await.is_err());

        let multiline = PairRequest {
            ssh_public_key: Some(format!("{phone_pub}\nssh-ed25519 AAAA")),
            ..req
        };
        assert!(pairing.enroll_ssh_into(&multiline, "SHA256:hostfp", 22, &auth_keys).await.is_err());
    }

    fn devices_lines(path: &Path) -> Vec<crate::enroll_name::DeviceLine> {
        crate::enroll_name::read_devices(path).expect("devices")
    }

    const MIGUEL: &str = "JLg/cwd5JLLFOYlKmq4F7H0Ps1xmNX/8vXrrTIoDvdw=";
    /// Shares its first three bytes (01 01 02) with `CLASH_TWIN`, which is all
    /// the short fingerprint looks at.
    const CLASH_ONE: &str = "AQECAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
    const CLASH_TWIN: &str = "AQECAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";

    #[tokio::test]
    async fn enrolling_a_second_key_under_a_shared_label_does_not_take_the_first_line() {
        let dir = scratch("enroll");
        let devices = dir.join("devices");
        // The file as the incident left it: one real phone under the generic name.
        std::fs::write(&devices, format!("{{\"name\":\"Android phone\",\"key\":\"{MIGUEL}\"}}\n")).expect("devices");
        let pairing = Pairing::new(HostIdentity {
            osewa_bin: stub_osewa(&dir, &devices, "ok", "server"),
            device_prefix: Some("at-dev-".into()),
            ..identity(&dir)
        });
        let response = pairing.enroll_into(&request("token", "Android phone", CLASH_TWIN), &devices).await.expect("enroll");
        assert!(matches!(response, PairResponse::Paired { .. }), "{response:?}");

        let name = devices_lines(&devices)
            .into_iter()
            .find(|line| line.key == CLASH_TWIN)
            .expect("the new device's line")
            .name;
        assert_ne!(name, "Android phone", "the real phone's line would be rewritten");
        assert!(name.starts_with("at-dev-"), "{name}");
        assert!(name.ends_with(" · 010102"), "{name}: a fingerprint of the emulator's key");
        assert!(
            devices_lines(&devices).iter().any(|line| line.name == "Android phone" && line.key == MIGUEL),
            "the phone that was there keeps its line"
        );
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn enrolling_the_same_key_twice_keeps_one_name() {
        let dir = scratch("re-enroll");
        let devices = dir.join("devices");
        std::fs::write(&devices, "").expect("devices");
        let pairing = Pairing::new(HostIdentity {
            osewa_bin: stub_osewa(&dir, &devices, "ok", "server"),
            ..identity(&dir)
        });
        pairing.enroll_into(&request("token", "Android phone", MIGUEL), &devices).await.expect("first");
        pairing.enroll_into(&request("token", "Android phone", MIGUEL), &devices).await.expect("second");
        let names: Vec<String> = devices_lines(&devices).into_iter().map(|line| line.name).collect();
        assert_eq!(names.len(), 1, "a re-pair rewrites its own line: {names:?}");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn concurrent_pairings_with_clashing_keys_both_keep_their_line() {
        let dir = scratch("clash");
        let devices = dir.join("devices");
        std::fs::write(&devices, "").expect("devices");
        let pairing = Arc::new(Pairing::new(HostIdentity {
            osewa_bin: stub_osewa(&dir, &devices, "ok", "server"),
            ..identity(&dir)
        }));
        let (one, two) = (pairing.clone(), pairing.clone());
        let first = request("a", "Android phone", CLASH_ONE);
        let second = request("b", "Android phone", CLASH_TWIN);
        let (left, right) = tokio::join!(
            one.enroll_into(&first, &devices),
            two.enroll_into(&second, &devices),
        );
        assert!(matches!(left.expect("left"), PairResponse::Paired { .. }));
        assert!(matches!(right.expect("right"), PairResponse::Paired { .. }));
        let lines = devices_lines(&devices);
        assert_eq!(lines.len(), 2, "{lines:?}");
        assert_ne!(lines[0].name, lines[1].name, "a name belongs to exactly one key");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_devices_file_that_will_not_read_refuses_the_enrollment() {
        let dir = scratch("unreadable");
        let devices = dir.join("devices");
        std::fs::create_dir_all(&devices).expect("a directory where the file belongs");
        let pairing = Pairing::new(HostIdentity {
            osewa_bin: stub_osewa(&dir, &devices, "ok", "server"),
            ..identity(&dir)
        });
        let error = pairing
            .enroll_into(&request("token", "Android phone", MIGUEL), &devices)
            .await
            .expect_err("an unreadable devices file must not read as empty");
        assert!(format!("{error:#}").contains("devices"), "{error:#}");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_failed_enrollment_hands_the_token_back() {
        let dir = scratch("failed");
        let devices = dir.join("devices");
        std::fs::write(&devices, "").expect("devices");
        let pairing = Pairing::new(HostIdentity {
            osewa_bin: stub_osewa(&dir, &devices, "fail", "server"),
            ..identity(&dir)
        });
        let (token, _) = pairing.mint().expect("mint");

        let response = answer_pair(&pairing, &request(&token, "Android phone", MIGUEL)).await;
        let PairResponse::Refused { reason } = response else { panic!("{response:?}") };
        assert!(reason.starts_with("osewa enroll failed"), "{reason}");
        assert!(reason.len() <= MAX_REASON_BYTES + 32, "{} bytes reached the phone", reason.len());

        // The link is still live: the same token pairs once osewa answers.
        stub_osewa(&dir, &devices, "ok", "server");
        let paired = answer_pair(&pairing, &request(&token, "Android phone", MIGUEL)).await;
        assert!(matches!(paired, PairResponse::Paired { .. }), "{paired:?}");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_hung_enrollment_is_refused_and_its_child_killed() {
        let dir = scratch("hang");
        let devices = dir.join("devices");
        std::fs::write(&devices, "").expect("devices");
        let pairing = Pairing::with_limits(
            HostIdentity {
                osewa_bin: stub_osewa(&dir, &devices, "hang", "server"),
                ..identity(&dir)
            },
            Limits { enroll: Duration::from_millis(200), ..Limits::default() },
        );
        let (token, _) = pairing.mint().expect("mint");
        // The limit must not run out before the stub is up. A paused clock stays
        // put while a blocking task runs, then jumps to the limit.
        tokio::time::pause();
        let pid_file = dir.join("pid");
        let up = tokio::task::spawn_blocking(move || {
            let began = std::time::Instant::now();
            while !std::fs::read_to_string(&pid_file).is_ok_and(|pid| pid.ends_with('\n')) && began.elapsed() < Duration::from_secs(30) {
                std::thread::sleep(Duration::from_millis(5));
            }
        });
        let started = std::time::Instant::now();
        let response = answer_pair(&pairing, &request(&token, "Android phone", MIGUEL)).await;
        up.await.expect("the wait for the stub ran");
        assert!(started.elapsed() < Duration::from_secs(45), "the request waits on a hung osewa");
        let PairResponse::Refused { reason } = response else { panic!("{response:?}") };
        assert!(reason.contains("did not answer"), "{reason}");

        let pid = std::fs::read_to_string(dir.join("pid")).expect("the stub wrote its pid");
        let pid: u32 = pid.trim().parse().expect("a pid");
        let gone = !Path::new(&format!("/proc/{pid}")).exists();
        assert!(gone, "the hung osewa enroll (pid {pid}) outlived the request");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_garbage_enroll_answer_is_refused_without_echoing_it_to_the_phone() {
        let dir = scratch("garbage");
        let devices = dir.join("devices");
        std::fs::write(&devices, "").expect("devices");
        let pairing = Pairing::new(HostIdentity {
            osewa_bin: stub_osewa(&dir, &devices, "garbage", "server"),
            ..identity(&dir)
        });
        let (token, _) = pairing.mint().expect("mint");
        let response = answer_pair(&pairing, &request(&token, "Android phone", MIGUEL)).await;
        let PairResponse::Refused { reason } = response else { panic!("{response:?}") };
        assert!(reason.contains("no enroll response"), "{reason}");
        assert!(!reason.contains("half a line"), "osewa's output reached the phone: {reason}");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn the_key_osewa_reports_replaces_a_stale_one() {
        let dir = scratch("serverkey");
        let devices = dir.join("devices");
        std::fs::write(&devices, "").expect("devices");
        let fresh = "IVL40Zt5HSRFMkLhXy6rbLfP+ntqXtMAl5YOBpiB2xI=";
        let pairing = Pairing::new(HostIdentity {
            osewa_bin: stub_osewa(&dir, &devices, "ok", fresh),
            ..identity(&dir)
        });
        assert_eq!(pairing.current_server_key().as_deref(), Some("k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA="));
        let response = pairing.enroll_into(&request("token", "Android phone", MIGUEL), &devices).await.expect("enroll");
        assert!(matches!(response, PairResponse::Paired { .. }));
        assert_eq!(pairing.current_server_key().as_deref(), Some(fresh), "the next pairing code carries it");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_token_pairs_exactly_one_of_eight_racing_requests() {
        let dir = scratch("race");
        let devices = dir.join("devices");
        std::fs::write(&devices, "").expect("devices");
        let pairing = Arc::new(Pairing::new(HostIdentity {
            osewa_bin: stub_osewa(&dir, &devices, "ok", "server"),
            ..identity(&dir)
        }));
        let (token, _) = pairing.mint().expect("mint");
        let mut tasks = Vec::new();
        for _ in 0..8 {
            let pairing = pairing.clone();
            let request = request(&token, "Android phone", MIGUEL);
            tasks.push(tokio::spawn(async move { answer_pair(&pairing, &request).await }));
        }
        let mut paired = 0;
        for task in tasks {
            match task.await.expect("task") {
                PairResponse::Paired { .. } => paired += 1,
                PairResponse::Refused { .. } => {}
                PairResponse::Expired => panic!("the token had just been minted"),
            }
        }
        assert_eq!(paired, 1, "one token, one device");
        assert_eq!(devices_lines(&devices).len(), 1);
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_token_is_held_while_it_is_being_used() {
        let dir = scratch("held");
        let pairing = pairing_in(&dir);
        let (token, _) = pairing.mint().expect("mint");
        let held = match pairing.claim(&token) {
            Claim::Granted(held) => held,
            _ => panic!("a fresh token is free"),
        };
        assert!(matches!(pairing.claim(&token), Claim::Unavailable), "two requests cannot share a token");
        drop(held);
        assert!(matches!(pairing.claim(&token), Claim::Granted(_)), "a released token is free again");
        if let Claim::Granted(held) = pairing.claim(&token) {
            held.commit();
        }
        assert!(matches!(pairing.claim(&token), Claim::Unavailable), "a paired token is spent");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn expired_tokens_are_reported_as_expired() {
        let dir = scratch("expired");
        let pairing = pairing_in(&dir);
        let (token, _) = pairing.mint().expect("mint");
        {
            let mut grants = pairing.grants.lock().expect("grants");
            grants[0].expires = now_secs() - 1;
        }
        assert!(matches!(pairing.claim(&token), Claim::Expired));
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn minted_tokens_last_two_minutes() {
        let dir = scratch("mint");
        let (_, expires) = pairing_in(&dir).mint().expect("mint");
        let ttl = expires - now_secs();
        assert!((119..=120).contains(&ttl), "a token lasts two minutes, got {ttl}s");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn device_keys_must_be_32_byte_base64() {
        assert!(validate_key(MIGUEL).is_ok());
        assert!(validate_key("short").is_err());
        assert!(validate_key("").is_err());
    }

    #[test]
    fn the_server_key_is_derived_from_osewas_own_pkcs8_file() {
        // PKCS#8 v1, exactly what `osewa enroll` writes and `openssl genpkey
        // -algorithm ed25519` produces, with a fixed seed.
        let mut der = vec![0x30, 0x2e, 0x02, 0x01, 0x00];
        der.extend(ED25519_ALGORITHM);
        der.extend([0x04, 0x22, 0x04, 0x20]);
        der.extend([0x42_u8; 32]);
        let pem = format!(
            "-----BEGIN PRIVATE KEY-----\n{}\n-----END PRIVATE KEY-----\n",
            STANDARD.encode(&der)
        );
        let key = server_key_from_pem(&pem).expect("an Ed25519 PKCS#8 key");
        assert_eq!(key, "IVL40Zt5HSRFMkLhXy6rbLfP+ntqXtMAl5YOBpiB2xI=");
        assert_eq!(STANDARD.decode(&key).expect("base64").len(), 32);
    }

    #[test]
    fn an_rsa_key_is_refused_with_a_message_that_names_ed25519() {
        // A PKCS#8 RSA header: osewa only speaks Ed25519.
        let mut rsa = vec![0x30, 0x82, 0x01, 0x22, 0x02, 0x01, 0x00, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86];
        rsa.extend([0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00, 0x04, 0x82, 0x01, 0x00]);
        rsa.extend([0_u8; 8]);
        let pem = format!("-----BEGIN PRIVATE KEY-----\n{}\n-----END PRIVATE KEY-----\n", STANDARD.encode(&rsa));
        let error = server_key_from_pem(&pem).expect_err("not Ed25519");
        assert!(format!("{error:#}").contains("Ed25519"), "{error:#}");
        assert!(server_key_from_pem("not a pem").is_err());
    }

    #[test]
    fn a_missing_server_key_is_not_an_error_but_a_wrong_one_is() {
        let dir = scratch("keys");
        assert!(optional_server_key(&dir.join("server.key")).expect("missing").is_none());

        let path = dir.join("server.key");
        std::fs::write(&path, "-----BEGIN PRIVATE KEY-----\nZm9v\n-----END PRIVATE KEY-----\n").expect("write");
        assert!(optional_server_key(&path).is_err(), "a key we cannot use must not pass as no key");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_second_host_will_not_take_a_live_mint_socket() {
        let dir = scratch("mint-live");
        let path = dir.join("pair.sock");
        let owner = Arc::new(Pairing::new(identity(&dir)));
        let listener = bind_mint(&path).await.expect("first bind");
        let serving = owner.clone();
        tokio::spawn(async move {
            if let Ok((stream, _)) = listener.accept().await {
                let _ = handle_mint(stream, &serving).await;
            }
        });

        let error = bind_mint(&path).await.expect_err("the socket is taken");
        let message = format!("{error:#}");
        assert!(message.contains("already serving"), "{message}");
        assert!(message.contains("host devbox"), "it names the running host: {message}");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_stale_mint_socket_is_replaced_and_the_new_one_is_private() {
        let dir = scratch("mint-stale");
        let path = dir.join("pair.sock");
        crate::testing::leftover_socket(&path);
        assert!(path.exists(), "a closed listener leaves its socket file");
        let _listener = bind_mint(&path).await.expect("a stale socket is ours to replace");
        let mode = std::fs::metadata(&path).expect("metadata").permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "only this user mints tokens");
        release_mint_socket(&path).expect("release");
        assert!(!path.exists(), "shutdown removes it");
        std::fs::remove_dir_all(&dir).ok();
    }

    /// A private folder short enough for a unix socket path on macOS too.
    fn short_private_dir(name: &str) -> PathBuf {
        use std::os::unix::fs::DirBuilderExt;
        let dir = PathBuf::from("/tmp").join(format!("rp-{}-{name}", std::process::id()));
        std::fs::remove_dir_all(&dir).ok();
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&dir).expect("dir");
        dir
    }

    #[tokio::test]
    async fn a_running_host_says_who_it_is_and_its_pair_port() {
        let dir = short_private_dir("who");
        let path = dir.join("pair.sock");
        let listener = bind_mint(&path).await.expect("bind");
        spawn_mint_loop(listener, Arc::new(pairing_in(&dir)));
        let who = who_from(&path).await.expect("who");
        assert_eq!(who, Who { host: "devbox".into(), session: "at-test".into() });
        let reply = mint_from(&path).await.expect("mint");
        assert_eq!(reply.pair_port, Some(7462), "pair finds the published URL from it");
        release_mint_socket(&path).ok();
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn mint_sockets_are_looked_for_one_folder_down_the_runtime_dir() {
        let dir = short_private_dir("cands");
        std::fs::create_dir_all(dir.join("redil-core")).expect("unit dir");
        std::fs::write(dir.join("redil-core/pair.sock"), "").expect("socket stand-in");
        std::fs::create_dir_all(dir.join("herdr-core")).expect("other dir");
        std::fs::create_dir_all(dir.join("redil")).expect("default dir");
        std::fs::write(dir.join("redil/pair.sock"), "").expect("the default, listed once");
        assert_eq!(
            mint_socket_candidates(&dir),
            vec![dir.join("redil/pair.sock"), dir.join("redil-core/pair.sock")],
        );
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn one_live_host_is_picked_and_none_or_several_say_what_to_do() {
        let who = |host: &str| Who { host: host.into(), session: "s".into() };
        let none = choose_host(&[]).expect_err("nothing running");
        assert!(none.to_string().contains("redil serve"), "{none}");
        let one = [(PathBuf::from("/run/a/pair.sock"), who("devbox"))];
        assert_eq!(choose_host(&one).expect("one"), PathBuf::from("/run/a/pair.sock"));
        let two = [(PathBuf::from("/run/a/pair.sock"), who("devbox")), (PathBuf::from("/run/b/pair.sock"), who("test"))];
        let many = choose_host(&two).expect_err("ambiguous").to_string();
        assert!(many.contains("--mint-socket /run/a/pair.sock") && many.contains("--mint-socket /run/b/pair.sock"), "{many}");
    }

    #[tokio::test]
    async fn a_mint_socket_path_holding_a_file_is_left_alone() {
        let dir = scratch("mint-file");
        let path = dir.join("pair.sock");
        std::fs::write(&path, "not a socket").expect("write");
        let error = bind_mint(&path).await.expect_err("a file is not ours to delete");
        assert!(format!("{error:#}").contains("not a socket"), "{error:#}");
        assert_eq!(std::fs::read_to_string(&path).expect("still there"), "not a socket");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_mint_socket_in_a_shared_folder_is_refused() {
        let dir = scratch("mint-shared");
        let shared = dir.join("shared");
        std::fs::create_dir_all(&shared).expect("shared dir");
        std::fs::set_permissions(&shared, std::fs::Permissions::from_mode(0o777)).expect("chmod");
        let error = bind_mint(&shared.join("pair.sock")).await.expect_err("others could swap the socket");
        assert!(format!("{error:#}").contains("writable by others"), "{error:#}");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_shared_socket_folder_is_refused_without_naming_the_mint_socket() {
        let dir = scratch("shared-folder");
        let shared = dir.join("drivers");
        std::fs::create_dir_all(&shared).expect("shared dir");
        std::fs::set_permissions(&shared, std::fs::Permissions::from_mode(0o777)).expect("chmod");
        let error = format!("{:#}", ensure_private_dir(&shared).expect_err("others could swap a socket in it"));
        assert!(error.contains("a socket folder must not be writable by others"), "{error}");
        assert!(!error.contains("mint"), "the folder may hold any of the host's sockets: {error}");
        std::fs::remove_dir_all(&dir).ok();
    }

    /// Talks to `handle_http` over a real socket, so the response has to
    /// survive the close (a RST would drop it).
    async fn http_round_trip(pairing: Arc<Pairing>, request: &[u8]) -> Vec<u8> {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.expect("bind");
        let port = listener.local_addr().expect("addr").port();
        let serving = pairing.clone();
        tokio::spawn(async move {
            if let Ok((stream, _)) = listener.accept().await {
                let _ = handle_http(stream, serving).await;
            }
        });
        let mut client = TcpStream::connect(("127.0.0.1", port)).await.expect("connect");
        client.write_all(request).await.expect("write");
        let mut response = Vec::new();
        client.read_to_end(&mut response).await.expect("read the whole answer");
        response
    }

    fn body_of(response: &[u8]) -> (String, serde_json::Value) {
        let split = response
            .windows(4)
            .position(|window| window == b"\r\n\r\n")
            .expect("a response head");
        let head = String::from_utf8_lossy(&response[..split]).to_string();
        let body = serde_json::from_slice(&response[split + 4..]).expect("a JSON body");
        (head, body)
    }

    fn post(body: &str) -> Vec<u8> {
        format!(
            "POST /pair HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{body}",
            body.len()
        )
        .into_bytes()
    }

    #[tokio::test]
    async fn a_half_sent_head_is_closed_at_the_deadline() {
        let dir = scratch("slowloris");
        let pairing = Arc::new(Pairing::with_limits(
            identity(&dir),
            Limits { request: Duration::from_millis(200), ..Limits::default() },
        ));
        let started = std::time::Instant::now();
        let response = http_round_trip(pairing, b"POST /pair HTTP/1.1\r\nhost: 127.0.0.1\r\n").await;
        assert!(started.elapsed() < Duration::from_secs(5), "the deadline did not fire");
        let (head, body) = body_of(&response);
        assert!(head.starts_with("HTTP/1.1 408"), "{head}");
        assert_eq!(body["error"], "request_timeout");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn an_oversized_head_is_refused_and_its_answer_still_arrives() {
        let dir = scratch("bighead");
        let pairing = Arc::new(pairing_in(&dir));
        let mut request = b"POST /pair HTTP/1.1\r\nx: ".to_vec();
        request.extend(vec![b'a'; MAX_HEAD_BYTES + 64]);
        let response = http_round_trip(pairing, &request).await;
        let (head, body) = body_of(&response);
        assert!(head.starts_with("HTTP/1.1 400"), "{head}");
        assert_eq!(body["detail"], "request head too large");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_body_without_a_content_length_answers_411_and_chunked_501() {
        let dir = scratch("length");
        let pairing = Arc::new(pairing_in(&dir));

        let response =
            http_round_trip(pairing.clone(), b"POST /pair HTTP/1.1\r\nhost: x\r\n\r\n").await;
        let (head, body) = body_of(&response);
        assert!(head.starts_with("HTTP/1.1 411"), "{head}");
        assert_eq!(body["error"], "length_required");

        let response = http_round_trip(
            pairing.clone(),
            b"POST /pair HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n",
        )
        .await;
        let (head, body) = body_of(&response);
        assert!(head.starts_with("HTTP/1.1 501"), "{head}");
        assert_eq!(body["error"], "not_implemented");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_bare_newline_head_is_read() {
        let dir = scratch("lf");
        let pairing = Arc::new(pairing_in(&dir));
        let response = http_round_trip(pairing, b"GET /pair HTTP/1.1\nhost: x\n\n").await;
        let (head, body) = body_of(&response);
        assert!(head.starts_with("HTTP/1.1 405"), "the head parsed: {head}");
        assert_eq!(body["error"], "method_not_allowed");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_pairing_over_http_pairs_and_spends_its_token() {
        let dir = scratch("http-pair");
        let devices = dir.join("devices");
        std::fs::write(&devices, "").expect("devices");
        let pairing = Arc::new(Pairing::new(HostIdentity {
            osewa_bin: stub_osewa(&dir, &devices, "ok", "server"),
            ..identity(&dir)
        }));
        let (token, _) = pairing.mint().expect("mint");
        let body = serde_json::to_string(&request(&token, "Android phone", MIGUEL)).expect("json");

        let response = http_round_trip(pairing.clone(), &post(&body)).await;
        let (head, answer) = body_of(&response);
        assert!(head.starts_with("HTTP/1.1 200"), "{head}");
        assert_eq!(answer["result"], "paired");

        let response = http_round_trip(pairing, &post(&body)).await;
        let (_, answer) = body_of(&response);
        assert_eq!(answer["result"], "refused", "a token pairs once");
        std::fs::remove_dir_all(&dir).ok();
    }

}
