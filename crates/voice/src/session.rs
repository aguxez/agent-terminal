//! What the conductor and its fleet tools share during one voice session.
//!
//! Claude Code runs the fleet tools as its own MCP child, so the two are
//! separate processes. They share one folder and never write the same file:
//! the conductor writes `turn`, `cut` and `utterance`, the tools append to
//! `touched` and keep the one request waiting for a yes in `pending`.

use std::collections::BTreeSet;
use std::fs;
use std::io::{ErrorKind, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use at_proto::PaneId;

/// What started the conductor's current turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Origin {
    /// Miguel said something.
    Speech,
    /// A fleet event the filter let through; nobody spoke.
    Event,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Turn {
    /// Counts up from 1 within one voice session.
    pub n: u64,
    pub origin: Origin,
    /// Spoken turns so far, this one included: a confirmation answers the
    /// question only on the next spoken turn, whatever events came between.
    pub spoken: u64,
}

#[derive(Debug, Clone)]
pub struct SessionDir(PathBuf);

impl SessionDir {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self(path.into())
    }

    pub fn path(&self) -> &Path {
        &self.0
    }

    /// Forgets a voice session: its turn mark, the panes it touched, the words
    /// of its last turn and the brain's tool config. Run when one starts and
    /// when it ends, so a new session never speaks the finish of an agent an old
    /// one touched.
    pub fn clear(&self) -> Result<()> {
        for name in ["turn", "turn.tmp", "touched", "cut", "mcp.json", "utterance", "utterance.tmp", "pending", "pending.tmp", "query.txt"] {
            match fs::remove_file(self.0.join(name)) {
                Ok(()) => {}
                Err(error) if error.kind() == ErrorKind::NotFound => {}
                Err(error) => return Err(error).with_context(|| format!("removing {name}")),
            }
        }
        Ok(())
    }

    /// Forgets what a fresh conversation has no business remembering: the panes
    /// this session touched, the words of its last turn and the request waiting
    /// for a yes. The turn marks stay, so a tool can still tell which turn it is
    /// in.
    pub fn reset(&self) -> Result<()> {
        for name in ["touched", "utterance", "utterance.tmp", "pending", "pending.tmp"] {
            match fs::remove_file(self.0.join(name)) {
                Ok(()) => {}
                Err(error) if error.kind() == ErrorKind::NotFound => {}
                Err(error) => return Err(error).with_context(|| format!("removing {name}")),
            }
        }
        Ok(())
    }

    /// Writes `name` whole through a temp file, so a reader in another process
    /// never sees half of it. Private to the owner, like the folder itself.
    fn write_whole(&self, name: &str, text: &str) -> Result<()> {
        let tmp = self.0.join(format!("{name}.tmp"));
        let _ = fs::remove_file(&tmp);
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp)
            .with_context(|| format!("writing {}", tmp.display()))?;
        file.write_all(text.as_bytes()).with_context(|| format!("writing {}", tmp.display()))?;
        fs::rename(&tmp, self.0.join(name)).with_context(|| format!("publishing {name}"))
    }

    fn read_whole(&self, name: &str) -> Result<Option<String>> {
        match fs::read_to_string(self.0.join(name)) {
            Ok(text) => Ok(Some(text)),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error).with_context(|| format!("reading {name}")),
        }
    }

    /// Written by the conductor before each turn reaches the brain.
    pub fn mark_turn(&self, turn: Turn) -> Result<()> {
        let word = match turn.origin {
            Origin::Speech => "speech",
            Origin::Event => "event",
        };
        self.write_whole("turn", &format!("{} {word} {}\n", turn.n, turn.spoken))
    }

    /// What Miguel said in the turn the mark names: the tools read it to know
    /// whether a `confirm` is his yes. Written by the conductor, never by them.
    pub fn write_utterance(&self, text: &str) -> Result<()> {
        self.write_whole("utterance", text)
    }

    pub fn utterance(&self) -> Result<Option<String>> {
        self.read_whole("utterance")
    }

    /// A turn nobody spoke leaves no words behind.
    pub fn forget_utterance(&self) -> Result<()> {
        match fs::remove_file(self.0.join("utterance")) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error).context("removing the utterance"),
        }
    }

    /// The one request waiting for a spoken yes, as the fleet tools serialize
    /// it. Kept here, not in one process's memory: the Hermes brain spawns a
    /// tool server per turn.
    pub fn write_pending(&self, text: &str) -> Result<()> {
        self.write_whole("pending", text)
    }

    pub fn pending(&self) -> Result<Option<String>> {
        self.read_whole("pending")
    }

    pub fn forget_pending(&self) -> Result<()> {
        match fs::remove_file(self.0.join("pending")) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error).context("removing the pending request"),
        }
    }

    /// None before the first turn.
    pub fn turn(&self) -> Result<Option<Turn>> {
        let text = match fs::read_to_string(self.0.join("turn")) {
            Ok(text) => text,
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error).context("reading the turn mark"),
        };
        let [n, word, spoken] = text.split_whitespace().collect::<Vec<_>>()[..] else { bail!("turn mark {text:?} is not `<n> <origin> <spoken>`") };
        let n = n.parse().with_context(|| format!("turn number {n:?}"))?;
        let spoken = spoken.parse().with_context(|| format!("spoken turn count {spoken:?}"))?;
        let origin = match word {
            "speech" => Origin::Speech,
            "event" => Origin::Event,
            other => bail!("turn origin {other:?}"),
        };
        Ok(Some(Turn { n, origin, spoken }))
    }

    /// Written by the conductor when Miguel talks over a turn: what it said
    /// after that point was never heard, a confirmation question included.
    pub fn cut(&self, n: u64) -> Result<()> {
        let mut file = fs::OpenOptions::new().create(true).append(true).open(self.0.join("cut")).context("opening the cut list")?;
        writeln!(file, "{n}").context("appending to the cut list")
    }

    pub fn cut_turns(&self) -> Result<BTreeSet<u64>> {
        match fs::read_to_string(self.0.join("cut")) {
            Ok(text) => text.lines().filter(|l| !l.is_empty()).map(|l| l.parse().with_context(|| format!("cut turn {l:?}"))).collect(),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(BTreeSet::new()),
            Err(error) => Err(error).context("reading the cut list"),
        }
    }

    /// Written by the fleet tools when voice starts or prompts an agent, so
    /// its finish is spoken.
    pub fn touch(&self, pane: &PaneId) -> Result<()> {
        let mut file = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.0.join("touched"))
            .context("opening the touched list")?;
        writeln!(file, "{}", pane.0).context("appending to the touched list")
    }

    pub fn touched(&self) -> Result<BTreeSet<PaneId>> {
        match fs::read_to_string(self.0.join("touched")) {
            Ok(text) => Ok(text.lines().filter(|l| !l.is_empty()).map(|l| PaneId(l.to_owned())).collect()),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(BTreeSet::new()),
            Err(error) => Err(error).context("reading the touched list"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> SessionDir {
        let dir = std::env::temp_dir().join(format!("redil-voice-session-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("mkdir");
        SessionDir::new(dir)
    }

    #[test]
    fn clearing_forgets_the_turn_the_cuts_and_the_touched_panes() {
        let dir = scratch("clear");
        dir.mark_turn(Turn { n: 3, origin: Origin::Speech, spoken: 2 }).expect("mark");
        dir.touch(&PaneId("w1:p2".into())).expect("touch");
        dir.cut(3).expect("cut");
        dir.write_utterance("sí, confirmo").expect("utterance");
        dir.write_pending("{}").expect("pending");
        fs::write(dir.path().join("query.txt"), "Miguel dijo: hola").expect("query");
        dir.clear().expect("clear");
        assert_eq!(dir.turn().expect("read"), None);
        assert!(dir.touched().expect("read").is_empty());
        assert!(dir.cut_turns().expect("read").is_empty());
        assert_eq!(dir.utterance().expect("read"), None);
        assert_eq!(dir.pending().expect("read"), None);
        assert!(!dir.path().join("query.txt").exists(), "the brain's brief and his words go with the session");
        dir.clear().expect("clearing twice is fine");
    }

    #[test]
    fn a_reset_forgets_the_panes_the_words_and_the_waiting_request_but_keeps_the_turn_mark() {
        let dir = scratch("reset");
        dir.mark_turn(Turn { n: 3, origin: Origin::Speech, spoken: 2 }).expect("mark");
        dir.touch(&PaneId("w1:p2".into())).expect("touch");
        dir.write_utterance("sí, confirmo").expect("utterance");
        dir.write_pending("{}").expect("pending");
        dir.reset().expect("reset");
        assert!(dir.touched().expect("read").is_empty());
        assert_eq!(dir.utterance().expect("read"), None);
        assert_eq!(dir.pending().expect("read"), None);
        assert_eq!(dir.turn().expect("read"), Some(Turn { n: 3, origin: Origin::Speech, spoken: 2 }), "a tool still knows where in the session it is");
        fs::remove_dir_all(dir.path()).expect("cleanup");
    }

    #[test]
    fn the_words_of_a_turn_are_private_to_the_owner() {
        use std::os::unix::fs::PermissionsExt;
        let dir = scratch("utterance");
        assert_eq!(dir.utterance().expect("read"), None, "nothing before the first spoken turn");
        dir.write_utterance("sí, confirmo, ciérralo").expect("write");
        assert_eq!(dir.utterance().expect("read").as_deref(), Some("sí, confirmo, ciérralo"));
        let mode = fs::metadata(dir.path().join("utterance")).expect("stat").permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "only its owner reads what he said");
        dir.forget_utterance().expect("forget");
        assert_eq!(dir.utterance().expect("read"), None);
        dir.forget_utterance().expect("forgetting twice is fine");
        fs::remove_dir_all(dir.path()).expect("cleanup");
    }

    #[test]
    fn the_turn_mark_reads_back_and_is_absent_before_the_first_turn() {
        let dir = scratch("turn");
        assert_eq!(dir.turn().expect("read"), None);
        dir.mark_turn(Turn { n: 3, origin: Origin::Event, spoken: 2 }).expect("mark");
        dir.mark_turn(Turn { n: 4, origin: Origin::Speech, spoken: 3 }).expect("mark");
        assert_eq!(dir.turn().expect("read"), Some(Turn { n: 4, origin: Origin::Speech, spoken: 3 }));
        fs::remove_dir_all(dir.path()).expect("cleanup");
    }

    #[test]
    fn cut_turns_accumulate() {
        let dir = scratch("cut");
        assert!(dir.cut_turns().expect("read").is_empty());
        dir.cut(2).expect("cut");
        dir.cut(5).expect("cut");
        assert_eq!(dir.cut_turns().expect("read").into_iter().collect::<Vec<_>>(), [2, 5]);
        fs::remove_dir_all(dir.path()).expect("cleanup");
    }

    #[test]
    fn touched_panes_accumulate_without_duplicates() {
        let dir = scratch("touched");
        assert!(dir.touched().expect("read").is_empty());
        for pane in ["w1:p2", "w3:p1", "w1:p2"] {
            dir.touch(&PaneId(pane.into())).expect("touch");
        }
        let touched: Vec<String> = dir.touched().expect("read").into_iter().map(|p| p.0).collect();
        assert_eq!(touched, ["w1:p2", "w3:p1"]);
        fs::remove_dir_all(dir.path()).expect("cleanup");
    }
}
