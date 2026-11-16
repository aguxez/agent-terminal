//! What the conductor and its fleet tools share during one voice session.
//!
//! Claude Code runs the fleet tools as its own MCP child, so the two are
//! separate processes. They share one folder and never write the same file:
//! the conductor writes `turn` and `cut`, the tools append to `touched`.

use std::collections::BTreeSet;
use std::fs;
use std::io::{ErrorKind, Write};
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

    /// Forgets a voice session: its turn mark, the panes it touched and the
    /// brain's tool config. Run when one starts and when it ends, so a new
    /// session never speaks the finish of an agent an old one touched.
    pub fn clear(&self) -> Result<()> {
        for name in ["turn", "turn.tmp", "touched", "cut", "mcp.json"] {
            match fs::remove_file(self.0.join(name)) {
                Ok(()) => {}
                Err(error) if error.kind() == ErrorKind::NotFound => {}
                Err(error) => return Err(error).with_context(|| format!("removing {name}")),
            }
        }
        Ok(())
    }

    /// Written by the conductor before each turn reaches the brain.
    pub fn mark_turn(&self, turn: Turn) -> Result<()> {
        let word = match turn.origin {
            Origin::Speech => "speech",
            Origin::Event => "event",
        };
        let tmp = self.0.join("turn.tmp");
        fs::write(&tmp, format!("{} {word} {}\n", turn.n, turn.spoken)).with_context(|| format!("writing {}", tmp.display()))?;
        fs::rename(&tmp, self.0.join("turn")).context("publishing the turn mark")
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
        dir.clear().expect("clear");
        assert_eq!(dir.turn().expect("read"), None);
        assert!(dir.touched().expect("read").is_empty());
        assert!(dir.cut_turns().expect("read").is_empty());
        dir.clear().expect("clearing twice is fine");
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
