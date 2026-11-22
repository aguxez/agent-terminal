//! The TUI half of the mirror: repaint a herdr pane into this process's
//! terminal and relay its stdin back to the pane.
//!
//! herdr 0.9.5 has no output-change subscription (`pane.output_changed` is not
//! a subscribable event), so the loop reads the visible screen and repaints
//! only when it differs. `POLL` is the debounce.
//!
//! The pane's grid is not the PTY's: herdr reports the layout area, while a
//! pane keeps its old grid until it is drawn again. So the mirror measures the
//! screen it reads and asks the client for that size with XTWINOPS
//! `CSI 8 ; rows ; cols t`, which terminals that cannot resize ignore.
//!
//! History reaches the client's own scrollback, so it scrolls like any
//! terminal: lines herdr moved into its host scrollback are scrolled off the
//! client's top row too. Programs on the alternate screen keep their history
//! to themselves; for those the client is put in SGR mouse mode, and its
//! wheel goes to the program as it would from herdr's own client.

use std::collections::VecDeque;
use std::io::Write;
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use tokio::io::AsyncWriteExt;
use tokio::sync::mpsc;

use crate::runtime::mirror::{
    ask_due, ask_for, enter_split, pty_grid, repaint, screen_grid, spawn_stdin_relay, split_utf8, display_width, Grid,
    PhoneCommand, PhoneInput, Piece, RawMode, CLEAR, HIDE_CURSOR, PHONE_LEASE, RESEED, WHEEL_OFF, WHEEL_ON, WRAP_OFF,
};
use crate::runtime::tui::herdr::{Client as Herdr, PaneInfo, RECENT_LINES};

#[cfg(test)]
use crate::runtime::mirror::ASK_AGAIN;

/// How often the visible screen is read, and how long a burst of output waits.
const POLL: Duration = Duration::from_millis(40);

/// Re-read history this often while output changes the screen, even when
/// herdr's scrollback count holds still.
const HISTORY_EVERY: Duration = Duration::from_secs(1);

/// A recognised agent with no host scrollback draws on the alternate screen
/// (Hermes TUI, Claude Code, Codex): its history is its own, reached with the
/// mouse wheel, which is what herdr's own history reads assume of them.
fn takes_wheel(pane: &PaneInfo) -> bool {
    pane.agent.is_some() && pane.scroll.as_ref().is_none_or(|scroll| scroll.max_offset_from_bottom == 0)
}

/// How many leading lines of a `recent` read are host scrollback. herdr
/// trims blank rows off the bottom of the screen, so below the cap the
/// count it reported decides; at the cap the screen is full.
fn history_len(total: usize, count: u64, screen_rows: usize) -> usize {
    if total < RECENT_LINES as usize {
        usize::try_from(count).map_or(total, |count| count.min(total))
    } else {
        total.saturating_sub(screen_rows)
    }
}

/// What the client's scrollback needs for herdr's history to show.
#[derive(Debug, PartialEq, Eq)]
enum HistoryStep {
    /// Push the lines from this index on.
    Append(usize),
    /// The history was rewritten (cleared, reflowed): start the scrollback over.
    Reseed,
}

/// `fresh` is herdr's history window now; `delivered` is what the client got.
/// The window slides once herdr's cap is reached, so the delivered lines may
/// start anywhere in it; the longest overlap wins.
fn history_step(delivered: &VecDeque<String>, fresh: &[&str]) -> HistoryStep {
    if delivered.is_empty() {
        return HistoryStep::Append(0);
    }
    for skip in 0..delivered.len() {
        let overlap = delivered.len() - skip;
        if overlap <= fresh.len() && delivered.iter().skip(skip).zip(fresh).all(|(old, new)| old == new) {
            return HistoryStep::Append(overlap);
        }
    }
    HistoryStep::Reseed
}

/// Each line is painted on the top row, then a line feed on the bottom row
/// scrolls it into the client's scrollback.
pub(crate) fn push_lines(lines: &[&str]) -> String {
    let mut out = String::with_capacity(lines.iter().map(|line| line.len() + 24).sum());
    for line in lines {
        out.push_str("\x1b[1;1H\x1b[2K");
        out.push_str(line);
        out.push_str("\x1b[0m\x1b[999;1H\n");
    }
    out
}

/// The client's copy of herdr's history.
pub(crate) struct History {
    delivered: VecDeque<String>,
    /// The widest line in herdr's `recent` window as last read, in cells. The
    /// grid must be at least this wide so that no line is pushed into a client
    /// narrower than it (a clipped line stays clipped). It is replaced on each
    /// read, not kept as a maximum, so a line that has left the window stops
    /// widening the grid.
    widest: u16,
    /// herdr's scrollback count at the last sync.
    count: Option<u64>,
    synced: Instant,
}

impl History {
    pub(crate) fn new() -> Self {
        Self { delivered: VecDeque::new(), widest: 0, count: None, synced: Instant::now() }
    }

    pub(crate) fn measure(&mut self, recent: &str) {
        let widest = recent.split("\r\n").map(display_width).max().unwrap_or(0);
        self.widest = u16::try_from(widest).unwrap_or(u16::MAX);
    }

    /// herdr's count is the cheap signal; it stops growing once its byte cap
    /// is reached, so output that changes the screen also syncs now and then.
    pub(crate) fn due(&self, count: u64, screen_changed: bool) -> bool {
        self.count != Some(count) || (screen_changed && self.synced.elapsed() >= HISTORY_EVERY)
    }

    /// Writes what brings the client up to `recent`; true when it started over.
    pub(crate) fn sync(&mut self, out: &mut impl Write, recent: &str, count: u64, screen_rows: usize) -> Result<bool> {
        let lines: Vec<&str> = if recent.is_empty() { Vec::new() } else { recent.split("\r\n").collect() };
        let fresh = &lines[..history_len(lines.len(), count, screen_rows)];
        let reseed = match history_step(&self.delivered, fresh) {
            HistoryStep::Append(from) => {
                out.write_all(push_lines(&fresh[from..]).as_bytes()).context("pushing history")?;
                self.delivered.extend(fresh[from..].iter().map(|line| (*line).to_owned()));
                false
            }
            HistoryStep::Reseed => {
                out.write_all(RESEED).context("clearing the scrollback")?;
                out.write_all(push_lines(fresh).as_bytes()).context("pushing history")?;
                self.delivered = fresh.iter().map(|line| (*line).to_owned()).collect();
                true
            }
        };
        let excess = self.delivered.len().saturating_sub(RECENT_LINES as usize);
        self.delivered.drain(..excess);
        self.count = Some(count);
        self.synced = Instant::now();
        Ok(reseed)
    }
}

/// Mirror one pane until it closes or stdin ends.
pub async fn run(session: &str, pane_id: &str, socket: Option<std::path::PathBuf>, phone_size: bool) -> Result<()> {
    let herdr = match socket {
        Some(path) => Herdr::new(path),
        None => Herdr::for_session(session)?,
    };
    if phone_size {
        anyhow::ensure!(crate::runtime::tui::herdr::socket_path(session)? == herdr.socket(), "phone sizing requires the named session socket");
    }
    // Fail early and loudly if the pane is gone, before seizing the terminal.
    herdr.pane(pane_id).await.with_context(|| format!("pane {pane_id} is not readable"))?;

    let _raw = RawMode::enable()?;
    let (sender, mut input) = mpsc::channel::<Vec<u8>>(64);
    spawn_stdin_relay(sender);

    let mut out = std::io::stdout();
    out.write_all(HIDE_CURSOR)?;
    out.write_all(WRAP_OFF)?;
    out.write_all(RESEED)?;
    out.flush()?;

    let mut last = String::new();
    let mut pty = pty_grid();
    let mut asked: Option<(Grid, Instant)> = None;
    let mut wheel: Option<bool> = None;
    let mut history = History::new();
    let mut pending: Vec<u8> = Vec::new();
    let mut sizing = PhoneSizing::new();
    let mut ticker = tokio::time::interval(POLL);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        tokio::select! {
            bytes = input.recv() => {
                let Some(bytes) = bytes else { return Ok(()) };
                if bytes.is_empty() {
                    return Ok(());
                }
                pending.extend_from_slice(&bytes);
                let text = if phone_size {
                    match sizing.receive(&mut pending, session, pane_id).await? {
                        PhoneInput::Text(text) => text,
                        PhoneInput::Idle => continue,
                        PhoneInput::Release => break,
                    }
                } else {
                    split_utf8(&mut pending).unwrap_or_default()
                };
                if !text.is_empty() {
                    if let Err(error) = relay(&herdr, pane_id, &text).await {
                        eprintln!("mirror: writing to {pane_id} failed: {error:#}");
                        return Ok(());
                    }
                }
            }
            _ = ticker.tick() => {
                if phone_size {
                    if sizing.expired()? {
                        break;
                    }
                    if sizing.grid.is_none() {
                        continue;
                    }
                }
                let read = async {
                    let pane = herdr.pane(pane_id).await?;
                    let screen = herdr.pane_ansi(pane_id).await?;
                    anyhow::Ok((pane, screen))
                };
                let (pane, screen) = match read.await {
                    Ok(read) => read,
                    Err(error) => {
                        eprintln!("mirror: {pane_id} is gone ({error:#})");
                        let _ = out.write_all(CLEAR);
                        let _ = out.flush();
                        return Ok(());
                    }
                };
                let wants_wheel = takes_wheel(&pane);
                if wheel != Some(wants_wheel) {
                    out.write_all(if wants_wheel { WHEEL_ON } else { WHEEL_OFF })?;
                    wheel = Some(wants_wheel);
                }
                let now = pty_grid();
                if now != pty {
                    // The client reflowed the old frame on resize.
                    pty = now;
                    last.clear();
                }
                let count = pane.scroll.as_ref().map_or(0, |scroll| scroll.max_offset_from_bottom);
                // A failed history read leaves the history to the next tick.
                let recent = if history.due(count, screen != last) {
                    herdr.pane_recent_ansi(pane_id).await.ok()
                } else {
                    None
                };
                if let Some(recent) = &recent {
                    history.measure(recent);
                }
                let screen_grid = screen_grid(&screen);
                // herdr trims a shell's blank rows and doesn't pad its lines,
                // so the screen alone can read smaller than the pane. A pushed
                // line that is clipped stays clipped in the client's scrollback,
                // and a client that loses rows scrolls its screen into it.
                let viewport = pane.scroll.as_ref().and_then(|scroll| scroll.viewport_rows);
                let grid = sizing.grid.or_else(|| screen_grid.map(|grid| Grid {
                    cols: grid.cols.max(history.widest),
                    rows: viewport.and_then(|rows| u16::try_from(rows).ok()).map_or(grid.rows, |rows| grid.rows.max(rows)),
                }));
                if let Some(grid) = grid.filter(|grid| ask_due(*grid, pty, asked)) {
                    ask_for(grid)?;
                    asked = Some((grid, Instant::now()));
                }
                if let Some(recent) = &recent {
                    let rows = screen_grid.map_or(0, |grid| usize::from(grid.rows));
                    if history.sync(&mut out, recent, count, rows)? {
                        last.clear();
                    }
                }
                if screen != last {
                    repaint(&mut out, &screen)?;
                    last = screen;
                }
                out.flush().context("flushing the pane")?;
            }
        }
    }
    sizing.release().await
}


struct PhoneSizing {
    grid: Option<Grid>,
    controller: Option<tokio::process::Child>,
    renewed: Instant,
}

impl PhoneSizing {
    fn new() -> Self {
        Self { grid: None, controller: None, renewed: Instant::now() }
    }

    fn expired(&mut self) -> Result<bool> {
        if let Some(controller) = &mut self.controller {
            if let Some(status) = controller.try_wait()? {
                anyhow::bail!("herdr terminal controller stopped ({status})");
            }
        }
        Ok(self.renewed.elapsed() >= PHONE_LEASE)
    }

    async fn receive(&mut self, pending: &mut Vec<u8>, session: &str, pane: &str) -> Result<PhoneInput> {
        anyhow::ensure!(pending.len() <= 2 * 1024 * 1024, "phone terminal input exceeded its buffer");
        let mut text = String::new();
        while let Some(end) = pending.iter().position(|byte| *byte == b'\n') {
            let command = serde_json::from_slice::<PhoneCommand>(&pending[..end])?;
            pending.drain(..=end);
            self.renewed = Instant::now();
            match command {
                PhoneCommand::Resize { cols, rows } => self.resize(session, pane, Grid { cols, rows }).await?,
                PhoneCommand::Input { bytes } => {
                    if self.controller.is_some() {
                        text.push_str(std::str::from_utf8(&STANDARD.decode(bytes)?)?);
                    }
                }
                PhoneCommand::Keep => {}
                PhoneCommand::Release => return Ok(PhoneInput::Release),
            }
        }
        Ok(if text.is_empty() { PhoneInput::Idle } else { PhoneInput::Text(text) })
    }

    async fn resize(&mut self, session: &str, pane: &str, grid: Grid) -> Result<()> {
        anyhow::ensure!((8..=512).contains(&grid.cols) && (4..=256).contains(&grid.rows), "unsupported phone terminal size");
        if self.grid == Some(grid) {
            return Ok(());
        }
        if let Some(controller) = &mut self.controller {
            let stdin = controller.stdin.as_mut().context("herdr terminal controller has no input")?;
            let command = format!("{{\"type\":\"terminal.resize\",\"cols\":{},\"rows\":{}}}\n", grid.cols, grid.rows);
            stdin.write_all(command.as_bytes()).await?;
        } else {
            let executable = std::env::var_os("HOME")
                .map(|home| std::path::PathBuf::from(home).join(".local/bin/herdr"))
                .filter(|path| path.is_file())
                .unwrap_or_else(|| "herdr".into());
            let controller = tokio::process::Command::new(executable)
                .args(["--session", session, "terminal", "session", "control", pane, "--cols"])
                .arg(grid.cols.to_string()).arg("--rows").arg(grid.rows.to_string())
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .kill_on_drop(true)
                .spawn()
                .context("starting herdr terminal controller")?;
            self.controller = Some(controller);
        }
        self.grid = Some(grid);
        ask_for(grid)
    }

    async fn release(mut self) -> Result<()> {
        if let Some(mut controller) = self.controller.take() {
            if let Some(mut stdin) = controller.stdin.take() {
                let _ = stdin.write_all(b"{\"type\":\"terminal.release\"}\n").await;
            }
            tokio::time::timeout(Duration::from_secs(2), controller.wait()).await??;
        }
        Ok(())
    }
}

/// Programs that negotiate a keyboard protocol (Hermes does) read a literal CR
/// as text, so each Enter goes through herdr's key encoder instead. herdr
/// wraps `send_input` in a bracketed paste when the program asked for one
/// (Hermes TUI does), which turns an arrow or a wheel report into typed text,
/// so control bytes and escape sequences go through `send_text`, which
/// writes them as they are.
async fn relay(herdr: &Herdr, pane_id: &str, text: &str) -> anyhow::Result<()> {
    for piece in enter_split(text) {
        match piece {
            Piece::Text(t) => herdr.send_input(pane_id, t).await?,
            Piece::Keys(k) => herdr.send_text(pane_id, k).await?,
            Piece::Enter => herdr.send_keys(pane_id, &["enter".to_owned()]).await?,
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pane(agent: Option<&str>, scrollback: u64) -> PaneInfo {
        serde_json::from_value(serde_json::json!({
            "pane_id": "w1:p1",
            "agent": agent,
            "scroll": { "max_offset_from_bottom": scrollback, "offset_from_bottom": 0 },
        }))
        .expect("pane")
    }
    #[test]
    fn only_agents_without_host_scrollback_take_the_wheel() {
        assert!(takes_wheel(&pane(Some("hermes"), 0)));
        assert!(!takes_wheel(&pane(Some("hermes"), 1071)));
        assert!(!takes_wheel(&pane(None, 0)));
    }
    #[test]
    fn the_first_measurement_is_asked_even_at_the_client_size() {
        let grid = Grid { cols: 139, rows: 62 };
        assert!(ask_due(grid, Some(grid), None));
        assert!(!ask_due(grid, Some(grid), Some((grid, Instant::now()))));
    }
    #[test]
    fn a_grid_the_client_lacks_is_asked_once_a_second() {
        let grid = Grid { cols: 139, rows: 62 };
        let client = Some(Grid { cols: 65, rows: 53 });
        assert!(!ask_due(grid, client, Some((grid, Instant::now()))));
        assert!(ask_due(Grid { cols: 92, rows: 62 }, client, Some((grid, Instant::now()))));
        let long_ago = Instant::now().checked_sub(ASK_AGAIN).unwrap_or_else(Instant::now);
        assert!(ask_due(grid, client, Some((grid, long_ago))));
    }
    #[test]
    fn a_line_that_left_the_window_stops_widening_the_grid() {
        let wide = "a-much-wider-line-from-before";
        let mut history = History::new();
        history.measure(&format!("{wide}\r\nshort\r\nscreen"));
        assert_eq!(usize::from(history.widest), wide.len());
        history.measure("short\r\nscreen");
        assert_eq!(usize::from(history.widest), "screen".len());
        history.measure("");
        assert_eq!(history.widest, 0);
    }
    #[test]
    fn the_grid_is_never_narrower_than_a_line_pushed_from_the_window() {
        let mut history = History::new();
        let mut out = Vec::new();
        let recent = "wide-history-line-of-thirty-chars\r\nmiddle\r\nscreen";
        history.measure(recent);
        history.sync(&mut out, recent, 2, 1).expect("sync");
        let pushed = String::from_utf8_lossy(&out);
        let widest_pushed = pushed.split("\x1b[0m").map(display_width).max().unwrap_or(0);
        assert!(usize::from(history.widest) >= widest_pushed);
        assert!(usize::from(history.widest) >= "wide-history-line-of-thirty-chars".len());
    }
    fn delivered(lines: &[&str]) -> VecDeque<String> {
        lines.iter().map(|line| (*line).to_owned()).collect()
    }
    #[test]
    fn new_history_is_what_follows_the_delivered_lines() {
        assert_eq!(history_step(&delivered(&[]), &["a", "b"]), HistoryStep::Append(0));
        assert_eq!(history_step(&delivered(&["a", "b"]), &["a", "b", "c"]), HistoryStep::Append(2));
        assert_eq!(history_step(&delivered(&["a", "b"]), &["a", "b"]), HistoryStep::Append(2));
    }
    #[test]
    fn a_window_that_slid_past_the_cap_still_lines_up() {
        assert_eq!(history_step(&delivered(&["a", "b", "c"]), &["b", "c", "d", "e"]), HistoryStep::Append(2));
        assert_eq!(history_step(&delivered(&["a", "b", "c"]), &["c", "d"]), HistoryStep::Append(1));
    }
    #[test]
    fn rewritten_or_cleared_history_starts_over() {
        assert_eq!(history_step(&delivered(&["a", "b"]), &[]), HistoryStep::Reseed);
        assert_eq!(history_step(&delivered(&["a", "b"]), &["x", "y", "z"]), HistoryStep::Reseed);
    }
    #[test]
    fn history_length_trusts_the_count_below_the_cap_and_the_screen_at_it() {
        assert_eq!(history_len(30, 2, 28), 2);
        assert_eq!(history_len(30, 40, 28), 30);
        assert_eq!(history_len(1000, 4962, 40), 960);
    }
    #[test]
    fn sync_pushes_only_new_lines_and_reseeds_on_a_rewrite() {
        let mut history = History::new();
        let mut out = Vec::new();
        assert!(!history.sync(&mut out, "h1\r\nh2\r\nscreen", 2, 1).expect("sync"));
        assert_eq!(String::from_utf8_lossy(&out), push_lines(&["h1", "h2"]));

        out.clear();
        assert!(!history.sync(&mut out, "h1\r\nh2\r\nh3\r\nscreen", 3, 1).expect("sync"));
        assert_eq!(String::from_utf8_lossy(&out), push_lines(&["h3"]));

        out.clear();
        assert!(history.sync(&mut out, "screen", 0, 1).expect("sync"));
        assert_eq!(out, RESEED);
    }
    #[test]
    fn a_pushed_line_scrolls_off_the_top_row() {
        assert_eq!(push_lines(&["one"]), "\x1b[1;1H\x1b[2Kone\x1b[0m\x1b[999;1H\n");
    }
}
