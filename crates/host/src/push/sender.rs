//! Where a sealed note goes.
//!
//! The real senders (FCM HTTP v1, APNs HTTP/2) wait on credentials tied to the
//! app's final name, so what ships today is the trait plus an outbox: every
//! send becomes one JSON file in a folder, which is how the tests and a dev
//! host prove the whole chain without a phone.

use std::future::Future;
use std::io;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use at_proto::{NotifyKind, PaneId, PushEnvelope, PushRegistration};
use serde::Serialize;

use crate::state;

/// One note, sealed for one phone, on its way to a push service.
#[derive(Debug, Clone, Serialize)]
pub struct Delivery {
    /// The kind, for the channel (Android) and for a log line that names no text.
    pub kind: NotifyKind,
    /// The pane the note is about, for logs and for grouping.
    pub pane: PaneId,
    pub registration: PushRegistration,
    pub envelope: PushEnvelope,
    /// Android `collapse_key` / APNs `apns-collapse-id`: an ask and its
    /// resolution share one, so answering replaces the notification.
    pub collapse: String,
    /// iOS `thread_identifier`: one thread per host.
    pub thread: String,
}

/// Why a note did not go.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SendError {
    /// The push service says this phone's token will never take a note again
    /// (the app was uninstalled, or its token was replaced): the host forgets
    /// the registration.
    Gone(String),
    /// Anything else: the registration stays and the next note tries again.
    Failed(String),
}

impl std::fmt::Display for SendError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Gone(why) => write!(f, "the phone is gone: {why}"),
            Self::Failed(why) => f.write_str(why),
        }
    }
}

pub type SendFuture<'a> = Pin<Box<dyn Future<Output = Result<(), SendError>> + Send + 'a>>;

pub trait PushSender: Send + Sync {
    fn send<'a>(&'a self, delivery: &'a Delivery) -> SendFuture<'a>;

    /// Where this sender puts notes, for a log line. Never a token.
    fn describe(&self) -> String;
}

/// Several senders, each handed every note: the outbox beside FCM, say. One
/// that fails does not keep the others from sending, and the note counts as
/// sent when any took it, unless one said the phone is gone: an outbox that
/// kept a copy does not bring an uninstalled app back.
pub struct Fanout(pub Vec<Box<dyn PushSender>>);

impl PushSender for Fanout {
    fn send<'a>(&'a self, delivery: &'a Delivery) -> SendFuture<'a> {
        Box::pin(async move {
            let mut failures = Vec::new();
            let mut gone = None;
            let mut sent = false;
            for sender in &self.0 {
                match sender.send(delivery).await {
                    Ok(()) => sent = true,
                    Err(SendError::Gone(why)) => gone = Some(format!("{}: {why}", sender.describe())),
                    Err(error) => failures.push(format!("{}: {error}", sender.describe())),
                }
            }
            if let Some(why) = gone {
                if !failures.is_empty() {
                    eprintln!("push: {}", failures.join("; "));
                }
                Err(SendError::Gone(why))
            } else if sent || failures.is_empty() {
                if !failures.is_empty() {
                    eprintln!("push: {}", failures.join("; "));
                }
                Ok(())
            } else {
                Err(SendError::Failed(failures.join("; ")))
            }
        })
    }

    fn describe(&self) -> String {
        self.0.iter().map(|sender| sender.describe()).collect::<Vec<_>>().join(" and ")
    }
}

/// Writes every delivery into a folder as `{nanos}-{n}-{kind}.json`, 0600, and
/// returns once it is on disk. Sorted by name, the files are in send order.
pub struct Outbox {
    dir: PathBuf,
    /// Shared with the copy each send moves off the worker, so the file names
    /// keep the order the notes were decided in.
    count: Arc<AtomicU64>,
}

impl Outbox {
    pub fn new(dir: PathBuf) -> io::Result<Self> {
        state::make_private_dir(&dir)?;
        Ok(Self { dir, count: Arc::new(AtomicU64::new(0)) })
    }

    pub fn dir(&self) -> &std::path::Path {
        &self.dir
    }

    fn write(&self, delivery: &Delivery) -> Result<(), String> {
        let bytes = serde_json::to_vec_pretty(delivery).map_err(|error| format!("the delivery does not encode: {error}"))?;
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|span| span.as_nanos())
            .unwrap_or(0);
        let seq = self.count.fetch_add(1, Ordering::Relaxed);
        let name = format!("{nanos:020}-{seq:04}-{}.json", delivery.kind.as_str());
        state::write_atomic(&self.dir.join(name), &bytes)
            .map_err(|error| format!("could not write into {}: {error}", self.dir.display()))
    }
}

impl PushSender for Outbox {
    fn send<'a>(&'a self, delivery: &'a Delivery) -> SendFuture<'a> {
        // One note is a small file and an fsync; that must not stop a tokio
        // worker the gateway's clients are waiting on.
        let outbox = Self { dir: self.dir.clone(), count: Arc::clone(&self.count) };
        let delivery = delivery.clone();
        Box::pin(async move {
            tokio::task::spawn_blocking(move || outbox.write(&delivery))
                .await
                .map_err(|error| SendError::Failed(format!("writing to the outbox failed: {error}")))?
                .map_err(SendError::Failed)
        })
    }

    fn describe(&self) -> String {
        format!("the outbox {}", self.dir.display())
    }
}

/// Keeps every delivery in memory, so a host test can see what would have
/// gone to the push service.
#[cfg(test)]
#[derive(Default)]
pub struct Recorder {
    sent: std::sync::Mutex<Vec<Delivery>>,
}

#[cfg(test)]
impl Recorder {
    pub fn sent(&self) -> Vec<Delivery> {
        self.sent.lock().map(|sent| sent.clone()).unwrap_or_default()
    }
}

#[cfg(test)]
impl PushSender for std::sync::Arc<Recorder> {
    fn send<'a>(&'a self, delivery: &'a Delivery) -> SendFuture<'a> {
        let this = std::sync::Arc::clone(self);
        let delivery = delivery.clone();
        Box::pin(async move {
            this.sent
                .lock()
                .map_err(|_| SendError::Failed("the recorder is poisoned".to_owned()))?
                .push(delivery);
            Ok(())
        })
    }

    fn describe(&self) -> String {
        "the recorder".to_owned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use at_proto::PushPlatform;
    use base64::engine::general_purpose::STANDARD as BASE64;
    use base64::Engine;
    use std::os::unix::fs::MetadataExt;

    fn temp() -> PathBuf {
        // Counted, not timed: two tests can read the clock at the same instant, and one would remove the other's folder.
        static MADE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let nth = MADE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        std::env::temp_dir().join(format!("at-push-outbox-{}-{nth}", std::process::id()))
    }

    fn delivery(kind: NotifyKind) -> Delivery {
        Delivery {
            kind,
            pane: PaneId("w1:p1".into()),
            registration: PushRegistration {
                platform: PushPlatform::Android,
                token: "token".into(),
                key: BASE64.encode([4u8; 32]),
                device: "device-key".into(),
                kinds: vec![kind],
            },
            envelope: PushEnvelope { v: 1, epk: BASE64.encode([1u8; 32]), nonce: BASE64.encode([2u8; 12]), ct: BASE64.encode([3u8; 40]) },
            collapse: "ask:w1:p1:7".into(),
            thread: "devbox".into(),
        }
    }

    fn files(dir: &std::path::Path) -> Vec<PathBuf> {
        let mut names: Vec<PathBuf> = fs::read_dir(dir).expect("the folder reads").filter_map(|entry| Some(entry.ok()?.path())).collect();
        names.sort();
        names
    }

    #[tokio::test]
    async fn every_send_lands_as_one_file_in_send_order() {
        let dir = temp();
        let outbox = Outbox::new(dir.clone()).expect("an outbox");
        outbox.send(&delivery(NotifyKind::Approvals)).await.expect("sent");
        outbox.send(&delivery(NotifyKind::Failed)).await.expect("sent");
        let names: Vec<String> = files(&dir)
            .iter()
            .filter_map(|path| Some(path.file_name()?.to_string_lossy().into_owned()))
            .collect();
        assert_eq!(names.len(), 2);
        assert!(names[0].ends_with("-0000-approvals.json"), "{names:?}");
        assert!(names[1].ends_with("-0001-failed.json"), "{names:?}");
        for path in files(&dir) {
            assert_eq!(fs::metadata(&path).expect("it exists").mode() & 0o777, 0o600);
        }
        let folder = fs::metadata(&dir).expect("the folder exists").mode() & 0o777;
        assert_eq!(folder, 0o700);
        let read: serde_json::Value = serde_json::from_slice(&fs::read(&files(&dir)[0]).expect("it reads")).expect("json");
        assert_eq!(read["kind"], serde_json::json!("approvals"));
        assert_eq!(read["collapse"], serde_json::json!("ask:w1:p1:7"));
        assert_eq!(read["envelope"]["v"], serde_json::json!(1));
        fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn the_outbox_names_itself_and_never_a_token() {
        let dir = temp();
        let outbox = Outbox::new(dir.clone()).expect("an outbox");
        assert!(outbox.describe().contains(&dir.display().to_string()));
        fs::remove_dir_all(&dir).ok();
    }

    struct Refuses;

    impl PushSender for Refuses {
        fn send<'a>(&'a self, _: &'a Delivery) -> SendFuture<'a> {
            Box::pin(async { Err(SendError::Failed("no".to_owned())) })
        }

        fn describe(&self) -> String {
            "a refusing service".into()
        }
    }

    #[tokio::test]
    async fn a_fanout_sends_to_the_rest_when_one_refuses_and_fails_only_when_all_do() {
        let recorder = Arc::new(Recorder::default());
        let fanout = Fanout(vec![Box::new(Refuses), Box::new(Arc::clone(&recorder))]);
        fanout.send(&delivery(NotifyKind::Approvals)).await.expect("one took it");
        assert_eq!(recorder.sent().len(), 1);

        let all = Fanout(vec![Box::new(Refuses), Box::new(Refuses)]);
        let error = all.send(&delivery(NotifyKind::Approvals)).await.expect_err("none took it").to_string();
        assert!(error.contains("a refusing service: no"), "{error}");
        assert_eq!(all.describe(), "a refusing service and a refusing service");
    }

    struct SaysGone;

    impl PushSender for SaysGone {
        fn send<'a>(&'a self, _: &'a Delivery) -> SendFuture<'a> {
            Box::pin(async { Err(SendError::Gone("UNREGISTERED".to_owned())) })
        }

        fn describe(&self) -> String {
            "FCM".into()
        }
    }

    #[tokio::test]
    async fn a_fanout_reports_a_gone_phone_even_when_the_outbox_kept_a_copy() {
        let recorder = Arc::new(Recorder::default());
        let fanout = Fanout(vec![Box::new(SaysGone), Box::new(Arc::clone(&recorder))]);
        let error = fanout.send(&delivery(NotifyKind::Approvals)).await.expect_err("the phone is gone");
        assert_eq!(error, SendError::Gone("FCM: UNREGISTERED".into()));
        assert_eq!(recorder.sent().len(), 1, "the others still got it");
    }
}
