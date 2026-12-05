//! The FCM HTTP v1 sender: one sealed note becomes one data message to one
//! Android phone.
//!
//! The service account is a JSON file the operator names (`--fcm-service-account`),
//! read once at start; its key never reaches argv, the repo or a log line. The
//! host signs a short-lived JWT with it, trades that for an OAuth access token
//! at Google's token endpoint, and sends with the token as a bearer until a
//! minute before it expires. The message is data only: Google carries the
//! ciphertext and nothing it could read, and the app opens it (decision AL).

use std::path::Path;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};
use at_proto::PushPlatform;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use ring::rand::SystemRandom;
use ring::signature::{RsaKeyPair, RSA_PKCS1_SHA256};
use serde::Deserialize;
use serde_json::json;
use tokio::sync::Mutex;

use super::sender::{Delivery, PushSender, SendError, SendFuture};

const SCOPE: &str = "https://www.googleapis.com/auth/firebase.messaging";
const TOKEN_URI: &str = "https://oauth2.googleapis.com/token";
const SEND_BASE: &str = "https://fcm.googleapis.com";

/// A note older than this is not worth a phone's attention (the app drops one
/// that old anyway), so FCM may let it go instead of delivering it late.
const TIME_TO_LIVE: &str = "600s";

/// How long a request to Google may take.
const REQUEST_PATIENCE: Duration = Duration::from_secs(15);

/// The access token is replaced this long before it expires.
const REFRESH_AHEAD: Duration = Duration::from_secs(60);

/// What a service account file holds that the sender needs.
#[derive(Deserialize)]
struct ServiceAccount {
    project_id: String,
    client_email: String,
    private_key: String,
    #[serde(default)]
    token_uri: Option<String>,
}

struct AccessToken {
    value: String,
    until: Instant,
}

pub struct FcmSender {
    http: reqwest::Client,
    project: String,
    email: String,
    key: RsaKeyPair,
    token_uri: String,
    send_base: String,
    token: Mutex<Option<AccessToken>>,
}

impl FcmSender {
    /// The sender for the service account in `path`.
    pub fn open(path: &Path) -> Result<Self> {
        let text = std::fs::read_to_string(path).with_context(|| format!("reading the FCM service account {}", path.display()))?;
        Self::from_json(&text, None, None).with_context(|| format!("the FCM service account {} is not usable", path.display()))
    }

    /// The same, from the file's text; `token_uri` and `send_base` stand in for
    /// Google's endpoints, so a test can answer them itself.
    pub fn from_json(text: &str, token_uri: Option<String>, send_base: Option<String>) -> Result<Self> {
        let account: ServiceAccount = serde_json::from_str(text).context("it is not a service account file")?;
        if account.project_id.trim().is_empty() || account.client_email.trim().is_empty() {
            bail!("it names no project or no client email");
        }
        let key = RsaKeyPair::from_pkcs8(&pem_der(&account.private_key)?)
            .map_err(|error| anyhow!("its private key is not an RSA PKCS#8 key: {error}"))?;
        let http = reqwest::Client::builder().timeout(REQUEST_PATIENCE).build().context("building the HTTP client")?;
        Ok(Self {
            http,
            project: account.project_id,
            email: account.client_email,
            key,
            token_uri: token_uri.or(account.token_uri).unwrap_or_else(|| TOKEN_URI.to_owned()),
            send_base: send_base.unwrap_or_else(|| SEND_BASE.to_owned()),
            token: Mutex::new(None),
        })
    }

    /// The signed JWT Google trades for an access token.
    fn assertion(&self, issued: u64) -> Result<String> {
        let header = URL_SAFE_NO_PAD.encode(json!({ "alg": "RS256", "typ": "JWT" }).to_string());
        let claims = URL_SAFE_NO_PAD.encode(
            json!({ "iss": self.email, "scope": SCOPE, "aud": self.token_uri, "iat": issued, "exp": issued + 3600 }).to_string(),
        );
        let signing = format!("{header}.{claims}");
        let mut signature = vec![0u8; self.key.public().modulus_len()];
        self.key
            .sign(&RSA_PKCS1_SHA256, &SystemRandom::new(), signing.as_bytes(), &mut signature)
            .map_err(|_| anyhow!("signing the assertion failed"))?;
        Ok(format!("{signing}.{}", URL_SAFE_NO_PAD.encode(signature)))
    }

    async fn access_token(&self) -> Result<String> {
        let mut held = self.token.lock().await;
        if let Some(token) = held.as_ref().filter(|token| token.until > Instant::now()) {
            return Ok(token.value.clone());
        }
        let assertion = self.assertion(super::now())?;
        let response = self
            .http
            .post(&self.token_uri)
            .form(&[("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"), ("assertion", assertion.as_str())])
            .send()
            .await
            .context("asking for an access token")?;
        let status = response.status();
        let body: serde_json::Value = response.json().await.unwrap_or_default();
        if !status.is_success() {
            bail!("the token endpoint answered {status}: {}", error_text(&body));
        }
        let value = body["access_token"].as_str().ok_or_else(|| anyhow!("the token endpoint sent no access token"))?.to_owned();
        let lives = Duration::from_secs(body["expires_in"].as_u64().unwrap_or(3600));
        *held = Some(AccessToken { value: value.clone(), until: Instant::now() + lives.saturating_sub(REFRESH_AHEAD) });
        Ok(value)
    }

    async fn deliver(&self, delivery: &Delivery) -> Result<(), SendError> {
        let failed = |error: anyhow::Error| SendError::Failed(format!("{error:#}"));
        if delivery.registration.platform != PushPlatform::Android {
            return Err(SendError::Failed("FCM sends to Android phones only".to_owned()));
        }
        let token = self.access_token().await.map_err(failed)?;
        let envelope = serde_json::to_string(&delivery.envelope).context("encoding the envelope").map_err(failed)?;
        let message = json!({
            "message": {
                "token": delivery.registration.token,
                // The whole sealed envelope, as one string: the app hands it to the inbox as is.
                "data": { "envelope": envelope },
                "android": { "priority": "HIGH", "collapse_key": delivery.collapse, "ttl": TIME_TO_LIVE },
            }
        });
        let url = format!("{}/v1/projects/{}/messages:send", self.send_base, self.project);
        let response =
            self.http.post(url).bearer_auth(&token).json(&message).send().await.context("sending the message").map_err(failed)?;
        let status = response.status();
        if status.is_success() {
            return Ok(());
        }
        let body: serde_json::Value = response.json().await.unwrap_or_default();
        if status == reqwest::StatusCode::UNAUTHORIZED {
            // The token Google gave is not good any more: ask for a new one next time.
            *self.token.lock().await = None;
        }
        let why = format!("FCM answered {status}: {}", error_text(&body));
        Err(if token_is_dead(status, &body) { SendError::Gone(why) } else { SendError::Failed(why) })
    }
}

impl PushSender for FcmSender {
    fn send<'a>(&'a self, delivery: &'a Delivery) -> SendFuture<'a> {
        Box::pin(self.deliver(delivery))
    }

    fn describe(&self) -> String {
        format!("FCM project {}", self.project)
    }
}

/// Google's own words for what went wrong, never anything of ours.
fn error_text(body: &serde_json::Value) -> String {
    let error = &body["error"];
    match (error["status"].as_str(), error["message"].as_str(), body["error_description"].as_str()) {
        (Some(status), Some(message), _) => format!("{status}: {message}"),
        (_, _, Some(description)) => description.to_owned(),
        _ => error.as_str().unwrap_or("no reason given").to_owned(),
    }
}

/// Whether Google says this token will never take a message again: its
/// `UNREGISTERED` code (the app was uninstalled or the token replaced, sent as
/// 404), or a 400 that names the registration token as what is wrong. Any other
/// 400 is about the message, which is ours to fix, so the phone stays.
fn token_is_dead(status: reqwest::StatusCode, body: &serde_json::Value) -> bool {
    let error = &body["error"];
    let unregistered = error["details"]
        .as_array()
        .is_some_and(|details| details.iter().any(|detail| detail["errorCode"].as_str() == Some("UNREGISTERED")));
    let bad_token = status == reqwest::StatusCode::BAD_REQUEST
        && error["status"].as_str() == Some("INVALID_ARGUMENT")
        && error["message"].as_str().is_some_and(|message| message.to_ascii_lowercase().contains("registration token"));
    unregistered || (status == reqwest::StatusCode::NOT_FOUND && error["status"].as_str() == Some("NOT_FOUND")) || bad_token
}

/// The DER inside a PEM block.
fn pem_der(pem: &str) -> Result<Vec<u8>> {
    let body: String = pem.lines().filter(|line| !line.starts_with("-----")).map(str::trim).collect();
    STANDARD.decode(body).context("it is not PEM")
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::{NotifyKind, PaneId, PushEnvelope, PushRegistration};
    use std::sync::{Arc, Mutex as StdMutex};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    /// A throwaway RSA key, made by openssl for this test only: its PKCS#8 PEM
    /// and the matching public key in PKCS#1 DER.
    fn throwaway_key() -> (String, Vec<u8>) {
        use std::process::{Command, Stdio};
        static KEYS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let n = KEYS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("at-fcm-key-{}-{n}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a scratch folder");
        let private = dir.join("key.pem");
        let status = Command::new("openssl")
            .args(["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out"])
            .arg(&private)
            .stderr(Stdio::null())
            .status()
            .expect("openssl runs");
        assert!(status.success());
        let public = Command::new("openssl")
            .args(["rsa", "-RSAPublicKey_out", "-outform", "DER", "-in"])
            .arg(&private)
            .stderr(Stdio::null())
            .output()
            .expect("openssl runs");
        let pem = std::fs::read_to_string(&private).expect("the key");
        std::fs::remove_dir_all(&dir).ok();
        (pem, public.stdout)
    }

    fn account(pem: &str) -> String {
        json!({ "type": "service_account", "project_id": "demo-project", "client_email": "push@demo-project.iam.example", "private_key": pem })
            .to_string()
    }

    /// One request the stand-in for Google saw.
    #[derive(Debug, Clone)]
    struct Saw {
        path: String,
        authorization: Option<String>,
        body: String,
    }

    /// A stand-in for Google's two endpoints, answering `reply` per path.
    async fn google(reply: impl Fn(&str, usize) -> (u16, String) + Send + Sync + 'static) -> (String, Arc<StdMutex<Vec<Saw>>>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("a port");
        let base = format!("http://{}", listener.local_addr().expect("an address"));
        let seen = Arc::new(StdMutex::new(Vec::new()));
        let log = Arc::clone(&seen);
        let reply = Arc::new(reply);
        tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else { return };
                let (log, reply) = (Arc::clone(&log), Arc::clone(&reply));
                tokio::spawn(async move {
                    let mut raw = Vec::new();
                    let mut chunk = [0u8; 4096];
                    let (head, body) = loop {
                        let Ok(read) = stream.read(&mut chunk).await else { return };
                        if read == 0 {
                            return;
                        }
                        raw.extend_from_slice(&chunk[..read]);
                        let Some(end) = raw.windows(4).position(|w| w == b"\r\n\r\n") else { continue };
                        let head = String::from_utf8_lossy(&raw[..end]).into_owned();
                        let wanted = head
                            .lines()
                            .find_map(|line| line.to_ascii_lowercase().strip_prefix("content-length:").map(|n| n.trim().parse::<usize>().unwrap_or(0)))
                            .unwrap_or(0);
                        if raw.len() >= end + 4 + wanted {
                            break (head, String::from_utf8_lossy(&raw[end + 4..end + 4 + wanted]).into_owned());
                        }
                    };
                    if crate::testing::is_port_probe(&head) {
                        return;
                    }
                    let path = head.split_whitespace().nth(1).unwrap_or_default().to_owned();
                    let authorization = head.lines().find_map(|line| line.strip_prefix("authorization: ").map(str::to_owned));
                    let nth = {
                        let mut log = log.lock().expect("the log");
                        log.push(Saw { path: path.clone(), authorization, body });
                        log.iter().filter(|saw| saw.path == path).count()
                    };
                    let (status, answer) = reply(&path, nth);
                    let response = format!(
                        "HTTP/1.1 {status} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{answer}",
                        answer.len()
                    );
                    let _ = stream.write_all(response.as_bytes()).await;
                });
            }
        });
        (base, seen)
    }

    fn delivery(platform: PushPlatform) -> Delivery {
        Delivery {
            kind: NotifyKind::Approvals,
            pane: PaneId("w1:p1".into()),
            registration: PushRegistration {
                platform,
                token: "device-token-1".into(),
                key: STANDARD.encode([4u8; 32]),
                device: "device-key".into(),
                kinds: vec![NotifyKind::Approvals],
            },
            envelope: PushEnvelope { v: 1, epk: STANDARD.encode([1u8; 32]), nonce: STANDARD.encode([2u8; 12]), ct: STANDARD.encode([3u8; 40]) },
            collapse: "ask:abc123:w1:p1".into(),
            thread: "devbox".into(),
        }
    }

    fn sender(base: &str, pem: &str) -> FcmSender {
        FcmSender::from_json(&account(pem), Some(format!("{base}/token")), Some(base.to_owned())).expect("a sender")
    }

    fn token_then_ok(path: &str, _: usize) -> (u16, String) {
        match path {
            "/token" => (200, json!({ "access_token": "ya29.test", "expires_in": 3600 }).to_string()),
            _ => (200, json!({ "name": "projects/demo-project/messages/1" }).to_string()),
        }
    }

    #[tokio::test]
    async fn a_note_goes_as_one_data_message_signed_for_the_service_account() {
        let (pem, public) = throwaway_key();
        let (base, seen) = google(token_then_ok).await;
        sender(&base, &pem).send(&delivery(PushPlatform::Android)).await.expect("sent");

        let seen = seen.lock().expect("the log").clone();
        let token = &seen[0];
        assert_eq!(token.path, "/token");
        assert!(token.body.contains("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer"), "{}", token.body);
        let assertion = token.body.split("assertion=").nth(1).expect("an assertion");
        let (signing, signature) = assertion.rsplit_once('.').expect("a signed token");
        let claims: serde_json::Value =
            serde_json::from_slice(&URL_SAFE_NO_PAD.decode(signing.split('.').nth(1).expect("claims")).expect("base64")).expect("json");
        assert_eq!(claims["iss"], "push@demo-project.iam.example");
        assert_eq!(claims["scope"], SCOPE);
        assert_eq!(claims["aud"], format!("{base}/token"));
        ring::signature::UnparsedPublicKey::new(&ring::signature::RSA_PKCS1_2048_8192_SHA256, public)
            .verify(signing.as_bytes(), &URL_SAFE_NO_PAD.decode(signature).expect("base64"))
            .expect("the assertion is signed by the service account's key");

        let send = &seen[1];
        assert_eq!(send.path, "/v1/projects/demo-project/messages:send");
        assert_eq!(send.authorization.as_deref(), Some("Bearer ya29.test"));
        let message: serde_json::Value = serde_json::from_str(&send.body).expect("json");
        assert_eq!(message["message"]["token"], "device-token-1");
        assert_eq!(message["message"]["android"]["priority"], "HIGH");
        assert_eq!(message["message"]["android"]["collapse_key"], "ask:abc123:w1:p1");
        assert!(message["message"].get("notification").is_none(), "Google is given nothing it could show or read");
        let envelope: serde_json::Value = serde_json::from_str(message["message"]["data"]["envelope"].as_str().expect("a string")).expect("json");
        assert_eq!(envelope["v"], 1);
        assert_eq!(envelope["ct"], STANDARD.encode([3u8; 40]));
    }

    #[tokio::test]
    async fn the_access_token_is_asked_for_once_and_reused() {
        let (pem, _) = throwaway_key();
        let (base, seen) = google(token_then_ok).await;
        let fcm = sender(&base, &pem);
        fcm.send(&delivery(PushPlatform::Android)).await.expect("sent");
        fcm.send(&delivery(PushPlatform::Android)).await.expect("sent");
        let seen = seen.lock().expect("the log").clone();
        assert_eq!(seen.iter().filter(|saw| saw.path == "/token").count(), 1);
        assert_eq!(seen.iter().filter(|saw| saw.path.ends_with("messages:send")).count(), 2);
    }

    #[tokio::test]
    async fn a_token_google_turns_down_is_asked_for_again() {
        let (pem, _) = throwaway_key();
        let (base, seen) = google(|path, nth| match (path, nth) {
            ("/token", _) => (200, json!({ "access_token": "ya29.test", "expires_in": 3600 }).to_string()),
            (_, 1) => (401, json!({ "error": { "status": "UNAUTHENTICATED", "message": "expired" } }).to_string()),
            _ => (200, "{}".into()),
        })
        .await;
        let fcm = sender(&base, &pem);
        let failed = fcm.send(&delivery(PushPlatform::Android)).await.expect_err("refused");
        assert!(matches!(failed, SendError::Failed(_)), "an expired access token is ours, not the phone's: {failed}");
        let failed = failed.to_string();
        assert!(failed.contains("401") && failed.contains("UNAUTHENTICATED: expired"), "{failed}");
        fcm.send(&delivery(PushPlatform::Android)).await.expect("sent");
        assert_eq!(seen.lock().expect("the log").iter().filter(|saw| saw.path == "/token").count(), 2);
    }

    #[tokio::test]
    async fn a_dead_registration_is_reported_gone_in_googles_words_without_the_token() {
        let (pem, _) = throwaway_key();
        let (base, _) = google(|path, _| match path {
            "/token" => (200, json!({ "access_token": "ya29.test", "expires_in": 3600 }).to_string()),
            _ => (
                404,
                json!({ "error": { "status": "NOT_FOUND", "message": "Requested entity was not found.",
                    "details": [{ "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError", "errorCode": "UNREGISTERED" }] } })
                .to_string(),
            ),
        })
        .await;
        let error = sender(&base, &pem).send(&delivery(PushPlatform::Android)).await.expect_err("refused");
        assert!(matches!(error, SendError::Gone(_)), "{error}");
        let error = error.to_string();
        assert!(error.contains("NOT_FOUND"), "{error}");
        assert!(!error.contains("device-token-1"), "a token is a capability: {error}");
    }

    #[test]
    fn only_a_dead_token_is_gone() {
        use reqwest::StatusCode;
        let error = |status: &str, message: &str, code: Option<&str>| {
            let details: Vec<serde_json::Value> = code.map(|code| json!({ "errorCode": code })).into_iter().collect();
            json!({ "error": { "status": status, "message": message, "details": details } })
        };
        assert!(token_is_dead(StatusCode::NOT_FOUND, &error("NOT_FOUND", "Requested entity was not found.", Some("UNREGISTERED"))));
        assert!(token_is_dead(StatusCode::NOT_FOUND, &error("NOT_FOUND", "Requested entity was not found.", None)));
        assert!(token_is_dead(
            StatusCode::BAD_REQUEST,
            &error("INVALID_ARGUMENT", "The registration token is not a valid FCM registration token", Some("INVALID_ARGUMENT"))
        ));
        assert!(!token_is_dead(StatusCode::BAD_REQUEST, &error("INVALID_ARGUMENT", "Invalid value at 'message.android.ttl'", None)));
        assert!(!token_is_dead(StatusCode::INTERNAL_SERVER_ERROR, &error("INTERNAL", "try again", Some("INTERNAL"))));
        assert!(!token_is_dead(StatusCode::SERVICE_UNAVAILABLE, &error("UNAVAILABLE", "overloaded", Some("UNAVAILABLE"))));
        assert!(!token_is_dead(StatusCode::FORBIDDEN, &error("PERMISSION_DENIED", "SenderId mismatch", Some("SENDER_ID_MISMATCH"))));
    }

    #[tokio::test]
    async fn only_android_phones_are_sent_to() {
        let (pem, _) = throwaway_key();
        let (base, seen) = google(token_then_ok).await;
        let error = sender(&base, &pem).send(&delivery(PushPlatform::Ios)).await.expect_err("refused").to_string();
        assert!(error.contains("Android"), "{error}");
        assert!(seen.lock().expect("the log").is_empty(), "nothing was asked of Google");
    }

    #[test]
    fn a_file_that_is_not_a_service_account_is_refused_with_why() {
        for (text, why) in [
            ("not json", "service account"),
            (r#"{"project_id":"p","client_email":"e","private_key":"-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----"}"#, "RSA PKCS#8"),
            (r#"{"project_id":"","client_email":"e","private_key":""}"#, "no project"),
        ] {
            let error = FcmSender::from_json(text, None, None).err().expect("refused");
            assert!(format!("{error:#}").contains(why), "{text}: {error:#}");
        }
    }

    #[test]
    fn the_sender_names_its_project_and_no_credential() {
        let (pem, _) = throwaway_key();
        let described = sender("http://127.0.0.1:1", &pem).describe();
        assert_eq!(described, "FCM project demo-project");
    }
}
