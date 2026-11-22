//! Which claims to renew, and when.
//!
//! A claim is a lease: the board hands one out for 15 minutes by default and
//! takes it back when it runs out, whatever the agent is doing. A long turn
//! outlives that, so the host renews the claims of agents it can see working,
//! and only those: an idle agent is not working on its task, and a blocked one
//! is waiting on a person.
//!
//! When is a third of the lease from its end. The board's views never say how
//! long a lease was, only when it ends, so the length is learned from the jump
//! a renewal leaves behind; until one has been seen, the rule is five minutes.

use std::collections::BTreeMap;

/// A task the board says someone holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Claimed {
    pub task: String,
    pub epoch: u64,
    /// The actor holding it, which is `<principal>+<profile>` for a worker.
    pub actor: String,
    /// When the lease ends, in unix seconds.
    pub until: i64,
}

/// One claim to renew, as the profile that holds it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Renew {
    pub task: String,
    pub profile: String,
}

/// How long a lease is, per claim, as far as the host has seen.
#[derive(Debug, Default)]
pub struct Leases {
    /// The last `until` seen for a claim, and the length a jump taught.
    seen: BTreeMap<(String, u64), (i64, Option<i64>)>,
}

impl Leases {
    pub fn new() -> Self {
        Self::default()
    }

    /// The claims due for a renewal, for the actors whose terminals are working.
    pub fn due(&mut self, claims: &[Claimed], working: &BTreeMap<String, String>, now: i64) -> Vec<Renew> {
        let mut seen = BTreeMap::new();
        let mut due = Vec::new();
        for claim in claims {
            let key = (claim.task.clone(), claim.epoch);
            let length = match self.seen.get(&key) {
                // A renewal is a whole lease from now, so the first time `until`
                // moves it names how long one is.
                Some((before, _)) if claim.until > *before => Some(claim.until - now).filter(|length| *length > 0),
                Some((_, known)) => *known,
                None => None,
            };
            seen.insert(key, (claim.until, length));
            let Some(profile) = working.get(&claim.actor) else {
                continue;
            };
            let left = claim.until - now;
            if left <= 0 {
                // The lease is over: the board will refuse a renewal, and the
                // task is claimable again. Nothing to do but let it go.
                continue;
            }
            let threshold = length.filter(|length| *length > 0).map_or(UNKNOWN_LEASE, |length| length / 3);
            if left <= threshold {
                due.push(Renew { task: claim.task.clone(), profile: profile.clone() });
            }
        }
        // Only the claims this pass saw are kept, so a board read for weeks
        // does not remember every task it ever showed.
        self.seen = seen;
        due
    }
}

/// What a lease is assumed to be when the host has not seen one: five minutes,
/// the shortest the board hands out.
const UNKNOWN_LEASE: i64 = 300;

/// The unix seconds an ISO time names (`2026-11-22T09:28:35.443Z`), which is
/// what a claim's `until` is.
pub fn at_seconds(text: &str) -> Option<i64> {
    let date = text.get(0..10)?;
    let time = text.get(11..19)?;
    let mut date = date.split('-');
    let year: i64 = date.next()?.parse().ok()?;
    let month: i64 = date.next()?.parse().ok()?;
    let day: i64 = date.next()?.parse().ok()?;
    let mut time = time.split(':');
    let hour: i64 = time.next()?.parse().ok()?;
    let minute: i64 = time.next()?.parse().ok()?;
    let second: i64 = time.next()?.parse().ok()?;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) || hour > 23 || minute > 59 || second > 60 {
        return None;
    }
    Some(days_from_civil(year, month, day) * 86_400 + hour * 3_600 + minute * 60 + second)
}

/// Days since 1970-01-01 for a civil date (Howard Hinnant's algorithm).
fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let year = if month <= 2 { year - 1 } else { year };
    let era = if year >= 0 { year } else { year - 399 } / 400;
    let year_of_era = year - era * 400;
    let day_of_year = (153 * if month > 2 { month - 3 } else { month + 9 } + 2) / 5 + day - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    era * 146_097 + day_of_era - 719_468
}

#[cfg(test)]
mod tests {
    use super::*;

    fn claim(task: &str, actor: &str, until: i64) -> Claimed {
        Claimed { task: task.into(), epoch: 1, actor: actor.into(), until }
    }

    fn working(actor: &str, profile: &str) -> BTreeMap<String, String> {
        [(actor.to_owned(), profile.to_owned())].into_iter().collect()
    }

    #[test]
    fn a_working_agent_gets_its_claim_renewed_under_five_minutes_left() {
        let now = 1_000_000;
        let working = working("local:user:ada+codex", "codex");
        let mut leases = Leases::new();
        assert_eq!(leases.due(&[claim("12", "local:user:ada+codex", now + 400)], &working, now), Vec::new());
        assert_eq!(
            leases.due(&[claim("12", "local:user:ada+codex", now + 200)], &working, now),
            vec![Renew { task: "12".into(), profile: "codex".into() }]
        );
    }

    #[test]
    fn an_idle_or_blocked_agent_keeps_no_lease_alive() {
        let now = 1_000_000;
        let mut leases = Leases::new();
        let idle: BTreeMap<String, String> = BTreeMap::new();
        assert!(leases.due(&[claim("12", "local:user:ada+codex", now + 10)], &idle, now).is_empty());
        let other = working("local:user:ada+claude", "claude");
        assert!(leases.due(&[claim("12", "local:user:ada+codex", now + 10)], &other, now).is_empty());
    }

    #[test]
    fn a_lease_that_already_ran_out_is_not_renewed() {
        let now = 1_000_000;
        let working = working("local:user:ada+codex", "codex");
        let mut leases = Leases::new();
        assert!(leases.due(&[claim("12", "local:user:ada+codex", now - 5)], &working, now).is_empty());
    }

    #[test]
    fn the_length_of_a_lease_is_learned_when_it_moves() {
        let now = 1_000_000;
        let working = working("local:user:ada+codex", "codex");
        let mut leases = Leases::new();
        // 900 seconds are handed out: first sight is 900 out, and the learned
        // third is 300, which is what the fallback already was.
        assert!(leases.due(&[claim("12", "local:user:ada+codex", now + 900)], &working, now).is_empty());
        assert_eq!(leases.due(&[claim("12", "local:user:ada+codex", now + 900)], &working, now + 600).len(), 1, "300 left");
        // The renewal left 900 from that moment, which is one whole lease.
        leases.due(&[claim("12", "local:user:ada+codex", now + 1500)], &working, now + 600);
        assert!(leases.due(&[claim("12", "local:user:ada+codex", now + 1500)], &working, now + 1199).is_empty(), "301 left, over a third");
        assert_eq!(leases.due(&[claim("12", "local:user:ada+codex", now + 1500)], &working, now + 1200).len(), 1, "300 left, a third");
    }

    #[test]
    fn a_long_lease_is_renewed_from_its_own_third_once_one_was_learned() {
        let now = 1_000_000;
        let working = working("local:user:ada+codex", "codex");
        let mut leases = Leases::new();
        // 30 minutes are handed out. Until a jump names that, the fallback
        // renews at five minutes left.
        assert!(leases.due(&[claim("12", "local:user:ada+codex", now + 1800)], &working, now).is_empty());
        assert_eq!(leases.due(&[claim("12", "local:user:ada+codex", now + 1800)], &working, now + 1500).len(), 1);
        // The renewal left 1800 from that moment, which is one whole lease.
        leases.due(&[claim("12", "local:user:ada+codex", now + 3300)], &working, now + 1500);
        assert!(leases.due(&[claim("12", "local:user:ada+codex", now + 3300)], &working, now + 2400).is_empty(), "900 left, over a third");
        assert_eq!(leases.due(&[claim("12", "local:user:ada+codex", now + 3300)], &working, now + 2800).len(), 1, "500 left, under a third");
    }

    #[test]
    fn a_claim_the_board_dropped_is_forgotten() {
        let now = 1_000_000;
        let working = working("local:user:ada+codex", "codex");
        let mut leases = Leases::new();
        leases.due(&[claim("12", "local:user:ada+codex", now + 900)], &working, now);
        leases.due(&[], &working, now);
        assert!(leases.seen.is_empty(), "the read is the whole truth");
    }

    #[test]
    fn an_iso_time_reads_as_unix_seconds() {
        assert_eq!(at_seconds("1970-01-01T00:00:00.000Z"), Some(0));
        assert_eq!(at_seconds("2026-11-22T09:28:35.443Z"), Some(1_795_339_715));
        assert_eq!(at_seconds("2026-01-01T00:00:00.000Z"), Some(1_767_225_600));
        assert_eq!(at_seconds("2024-02-29T12:00:00Z"), Some(1_709_208_000));
        assert_eq!(at_seconds("not a time"), None);
        assert_eq!(at_seconds("2026-13-01T00:00:00Z"), None);
    }

    /// A `vb serve` a test started, with the folder it keeps its work in, and
    /// the process is killed when the test's scope ends.
    struct Served {
        child: std::process::Child,
        dir: std::path::PathBuf,
        url: String,
    }

    impl Served {
        /// A board on a free loopback port, its log under `dir`, its token and
        /// its CLI's claim files under `dir/.xdg`.
        fn start(vb: &std::path::Path, dir: &std::path::Path) -> Self {
            let port = {
                let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
                listener.local_addr().expect("the port it took").port()
            };
            // The CLI's token and claim files live under XDG, and the host reads
            // the token from there too: this process points at the scratch dir.
            std::env::set_var("XDG_CONFIG_HOME", dir.join(".xdg"));
            let child = std::process::Command::new(vb)
                .args(["serve", "--port", &port.to_string(), "--dir"])
                .arg(dir.join(".board"))
                .args(["--no-open", "--no-inspect"])
                .current_dir(dir)
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .spawn()
                .expect("vb serve starts");
            Self { child, dir: dir.to_owned(), url: format!("http://127.0.0.1:{port}/api/board") }
        }

        /// `vb <args>` against this board, as the profile it names.
        fn cli(&self, vb: &std::path::Path, args: &[&str]) -> String {
            let output = std::process::Command::new(vb)
                .args(args)
                .env("BOARD_URL", &self.url)
                .current_dir(&self.dir)
                .output()
                .expect("vb runs");
            assert!(
                output.status.success(),
                "vb {args:?} failed: {}",
                String::from_utf8_lossy(&output.stderr)
            );
            String::from_utf8_lossy(&output.stdout).into_owned()
        }

        async fn wait_ready(&self) {
            let http = reqwest::Client::new();
            for _ in 0..100 {
                if http.get(&self.url).send().await.is_ok_and(|response| response.status().is_success()) {
                    return;
                }
                tokio::time::sleep(std::time::Duration::from_millis(200)).await;
            }
            panic!("the board at {} did not answer", self.url);
        }
    }

    impl Drop for Served {
        fn drop(&mut self) {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }

    /// The same path as the unit tests, against a real board: a task one profile
    /// creates, a second claims for a minute (short enough to be due at once),
    /// and the host's own renewal runs `vb tasks renew` on it, which moves
    /// `until` a whole lease later.
    ///
    /// Opt-in, because it starts a server and needs the CLI of a local
    /// `@vercel/board` 0.54.0:
    ///
    /// ```sh
    /// AT_TEST_VB=/path/to/node_modules/.bin/vb \
    ///   cargo test -p agent-terminal-host -- --ignored board
    /// ```
    #[tokio::test]
    #[ignore = "starts a real vb serve: name its binary in AT_TEST_VB"]
    async fn a_real_board_moves_its_until_after_a_renewal() {
        let Some(vb) = std::env::var_os("AT_TEST_VB").map(std::path::PathBuf::from) else {
            eprintln!("AT_TEST_VB is not set: name the vb binary of a local @vercel/board 0.54.0");
            return;
        };
        let dir = std::env::temp_dir().join(format!("at-board-lease-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("a scratch dir");
        let board = Served::start(&vb, &dir);
        board.wait_ready().await;

        let created = board.cli(&vb, &["tasks", "create", "work", "renew the lease", "--as", "codex-1"]);
        let id = created.split_whitespace().last().expect("the task's id").trim_start_matches('#').to_owned();
        let client = crate::board::client::Client::open(&board.url, None).await.expect("the host reaches the board").client;
        let ready = client.tasks("ready", Some("work")).await.expect("the ready tasks");
        assert!(ready.iter().any(|task| task.id == id), "the host's client sees task #{id} ready: {ready:?}");

        board.cli(&vb, &["tasks", "claim", &id, "--as", "codex-2", "--lease", "1m"]);
        let before = until_of(&client, &id).await;
        let glue = crate::board::glue::Glue::new(client.clone(), vb.clone(), crate::board::channels::Shared::new());
        let terminal = crate::board::doorbell::Terminal {
            pane: "t1".into(),
            profile: "codex-2".into(),
            actor: format!("{}+codex-2", client.principal()),
            channel: "work".into(),
            kind: Some("codex".into()),
            parent: None,
            lead: None,
            cwd: Some("/work".into()),
            status: crate::runtime::Status::Working,
            ready: true,
            since: 1,
        };
        glue.renew(&[terminal], &mut Leases::new()).await;
        let after = until_of(&client, &id).await;
        assert!(after > before, "the renewal moved until: {before} -> {after}");
        assert!(after - before > 300, "a whole lease later, not a second: {before} -> {after}");

        // The person posts, a profile puts the task on hold, and the board is
        // read back through the host's own channel paths.
        let host = crate::serve::Host::new(
            std::sync::Arc::new(crate::runtime::fake::FakeRuntime::new(crate::runtime::fake::fleet_with(
                Vec::new(),
                Vec::new(),
                Vec::new(),
            ))),
            "at-test".into(),
            "test".into(),
            crate::uploads::Uploads::new(dir.join("uploads")),
            std::sync::Arc::default(),
            Some(client.clone()),
        );
        let channel = at_proto::ChannelId("work".into());
        let posted = host
            .post(crate::serve::Posting { channel: &channel, text: "the hold is lifted", thread: None, mentions: &[], media: &[], files: &[], resume: false })
            .await
            .expect("the person posts");
        assert!(!posted.is_empty(), "the board named the post");

        board.cli(
            &vb,
            &["tasks", "block", &id, "commit it? the sandbox cannot write .git", "--as", "codex-2"],
        );

        let entries = host.channel_log("work").await.expect("the channel's log");
        let held = |entries: &[at_proto::ChannelEntry]| {
            entries
                .iter()
                .find_map(|entry| match entry {
                    at_proto::ChannelEntry::Task { id: task, state, hold, .. } if task.0 == id => {
                        Some((*state, hold.clone()))
                    }
                    _ => None,
                })
                .expect("the task in the log")
        };
        let (state, hold) = held(&entries);
        assert_eq!(state, at_proto::TaskState::Blocked);
        let hold = hold.expect("a hold");
        assert!(!hold.answered);
        assert_eq!(hold.by, at_proto::Author::Agent { pane: None, profile: "codex-2".into() });
        assert_eq!(hold.text, "commit it? the sandbox cannot write .git");
        assert!(
            entries.iter().any(|entry| matches!(
                entry,
                at_proto::ChannelEntry::Message { id, by: at_proto::Author::You, .. } if id == &posted
            )),
            "the person's post is in the log: {entries:?}"
        );

        // Reply as the design's Reply does: in the task's thread, lifting the
        // hold, with a photo and a file from the phone.
        let sha = |bytes: &[u8]| -> String {
            use sha2::Digest as _;
            sha2::Sha256::digest(bytes).iter().map(|byte| format!("{byte:02x}")).collect()
        };
        let (photo, notes) = (b"not really a png".to_vec(), b"the notes".to_vec());
        let (photo_name, notes_name) = (format!("{}.png", sha(&photo)), format!("{}.txt", sha(&notes)));
        let uploads = crate::uploads::Uploads::new(dir.join("uploads"));
        for (name, bytes) in [(&photo_name, &photo), (&notes_name, &notes)] {
            use base64::Engine as _;
            let data = base64::engine::general_purpose::STANDARD.encode(bytes);
            uploads.write(name, 0, &data, true).await.expect("the upload lands");
        }
        let files = [at_proto::SentFile { upload: notes_name.clone(), name: "notes.txt".into() }];
        let reply = host
            .post(crate::serve::Posting {
                channel: &channel,
                text: "Committed as a1c9e3.",
                thread: Some(&id),
                mentions: &[],
                media: &[photo_name.clone(), notes_name.clone()],
                files: &files,
                resume: true,
            })
            .await
            .expect("the reply posts and lifts the hold");

        // A host started after the lift, which never saw the hold, reads the
        // question back from the board's history and draws it answered.
        let restarted = crate::serve::Host::new(
            std::sync::Arc::new(crate::runtime::fake::FakeRuntime::new(crate::runtime::fake::fleet_with(
                Vec::new(),
                Vec::new(),
                Vec::new(),
            ))),
            "at-test".into(),
            "test".into(),
            crate::uploads::Uploads::new(dir.join("uploads-2")),
            std::sync::Arc::default(),
            Some(client.clone()),
        );
        let entries = restarted.channel_log("work").await.expect("the channel's log after the lift");
        let (state, hold) = held(&entries);
        assert_eq!(state, at_proto::TaskState::Ready, "the board lifted the task");
        let hold = hold.expect("the question stays");
        assert!(hold.answered, "the lifted hold is drawn answered: {hold:?}");
        assert_eq!(hold.by, at_proto::Author::Agent { pane: None, profile: "codex-2".into() });
        assert_eq!(hold.text, "commit it? the sandbox cannot write .git");
        // Its attachments come back under the ids the phone keeps them by,
        // the file read back from the board since its name is the picked one.
        let media = entries
            .iter()
            .find_map(|entry| match entry {
                at_proto::ChannelEntry::Message { id, media, .. } if id == &reply => Some(media.clone()),
                _ => None,
            })
            .expect("the reply in the log");
        assert_eq!(
            media,
            vec![
                at_proto::Media { id: sha(&photo), kind: at_proto::MediaKind::Photo, file: None },
                at_proto::Media {
                    id: sha(&notes),
                    kind: at_proto::MediaKind::File,
                    file: Some(at_proto::FileInfo { name: "notes.txt".into(), bytes: notes.len() as u64 }),
                },
            ]
        );

        drop(board);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// When the board says the lease of task `id` ends, in unix seconds.
    async fn until_of(client: &crate::board::client::Client, id: &str) -> i64 {
        let claimed = client.tasks("claimed", Some("work")).await.expect("the claimed tasks");
        let until = claimed
            .iter()
            .find(|task| task.id == id)
            .and_then(|task| task.task.as_ref())
            .and_then(|task| task.claim.as_ref())
            .map(|claim| claim.until.clone())
            .expect("the claim");
        at_seconds(&until).expect("an ISO time")
    }
}
