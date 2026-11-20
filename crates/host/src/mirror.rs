//! `mirror <pane>`: repaint a herdr pane into this process's terminal and relay
//! its stdin back to the pane. Runs inside an osewa session, so stdin/stdout is
//! a PTY.
//!
//! herdr 0.9.5 has no output-change subscription (`pane.output_changed` is not a
//! subscribable event), so the loop reads the visible screen and repaints only
//! when it differs. `POLL` is the debounce.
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
use std::io::{Read, Write};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde::Deserialize;
use tokio::io::AsyncWriteExt;
use tokio::sync::mpsc;
use unicode_width::UnicodeWidthChar;

use crate::hc;
use crate::herdr::{Client as Herdr, PaneInfo, RECENT_LINES};

const POLL: Duration = Duration::from_millis(40);
/// A request sent while the client was reconnecting is lost, so ask again.
const ASK_AGAIN: Duration = Duration::from_secs(1);
const CLEAR: &[u8] = b"\x1b[H\x1b[2J";
const HIDE_CURSOR: &[u8] = b"\x1b[?25l";
const SHOW_CURSOR: &[u8] = b"\x1b[?25h";
const WRAP_OFF: &[u8] = b"\x1b[?7l";
const WRAP_ON: &[u8] = b"\x1b[?7h";
/// Clears the screen and the client's scrollback before history is pushed again.
const RESEED: &[u8] = b"\x1b[H\x1b[2J\x1b[3J";
/// Mouse reports in SGR form, so the client sends its wheel as
/// `ESC [ < 64|65 ; col ; row M`, which the relay hands to the pane unchanged.
const WHEEL_ON: &[u8] = b"\x1b[?1000h\x1b[?1006h";
const WHEEL_OFF: &[u8] = b"\x1b[?1006l\x1b[?1000l";
/// Re-read history this often while output changes the screen, even when
/// herdr's scrollback count holds still.
const HISTORY_EVERY: Duration = Duration::from_secs(1);

/// A terminal size in cells.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Grid {
    cols: u16,
    rows: u16,
}

/// Width in cells of one screen line, skipping escape sequences.
fn display_width(line: &str) -> usize {
    let mut width = 0;
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        if c != '\x1b' {
            width += c.width().unwrap_or(0);
            continue;
        }
        match chars.next() {
            Some('[') => {
                for c in chars.by_ref() {
                    if ('\x40'..='\x7e').contains(&c) {
                        break;
                    }
                }
            }
            Some(']') => {
                while let Some(c) = chars.next() {
                    if c == '\x07' || (c == '\x1b' && chars.next_if_eq(&'\\').is_some()) {
                        break;
                    }
                }
            }
            _ => {}
        }
    }
    width
}

/// The grid a screen fills: one row per line, as wide as the widest line
/// (herdr pads each row to the pane's width).
fn screen_grid(screen: &str) -> Option<Grid> {
    let lines: Vec<&str> = screen.split("\r\n").collect();
    let cols = lines.iter().map(|line| display_width(line)).max().unwrap_or(0);
    let cols = u16::try_from(cols).ok().filter(|cols| *cols > 0)?;
    let rows = u16::try_from(lines.len()).ok()?;
    Some(Grid { cols, rows })
}

/// Each row at its own position: a row the client measures wider than herdr
/// did is clipped (autowrap is off) instead of wrapping and scrolling the rest.
fn frame(screen: &str) -> String {
    let mut out = String::with_capacity(screen.len() + 512);
    for (row, line) in screen.split("\r\n").enumerate() {
        out.push_str(&format!("\x1b[{};1H", row + 1));
        out.push_str(line);
    }
    out
}

/// Whether to ask the client for `grid` now. The first measurement is always
/// asked, even at the size the client already has: the app waits for a size
/// request before it draws, so it never shows the size it opened at.
fn ask_due(grid: Grid, pty: Option<Grid>, asked: Option<(Grid, Instant)>) -> bool {
    asked.is_none_or(|(sent, at)| Some(grid) != pty && (sent != grid || at.elapsed() >= ASK_AGAIN))
}

fn resize_request(grid: Grid) -> String {
    format!("\x1b[8;{};{}t", grid.rows, grid.cols)
}

fn pty_grid() -> Option<Grid> {
    let mut size = std::mem::MaybeUninit::<libc::winsize>::uninit();
    // SAFETY: TIOCGWINSZ fills the winsize it is given when fd 1 is a terminal.
    let status = unsafe { libc::ioctl(libc::STDOUT_FILENO, libc::TIOCGWINSZ, size.as_mut_ptr()) };
    if status != 0 {
        return None;
    }
    // SAFETY: the ioctl succeeded, so the winsize is initialised.
    let size = unsafe { size.assume_init() };
    Some(Grid { cols: size.ws_col, rows: size.ws_row })
}

/// Terminal raw mode, restored on drop.
struct RawMode {
    saved: libc::termios,
}

impl RawMode {
    fn enable() -> Result<Self> {
        let mut saved = std::mem::MaybeUninit::<libc::termios>::uninit();
        // SAFETY: tcgetattr fills the termios we hand it when fd 0 is a terminal.
        let status = unsafe { libc::tcgetattr(libc::STDIN_FILENO, saved.as_mut_ptr()) };
        if status != 0 {
            anyhow::bail!("stdin is not a terminal");
        }
        // SAFETY: the call above succeeded, so the termios is initialised.
        let saved = unsafe { saved.assume_init() };
        let mut raw = saved;
        // SAFETY: cfmakeraw only rewrites the flags of a valid termios.
        unsafe { libc::cfmakeraw(&mut raw) };
        // SAFETY: raw was derived from a live terminal's termios.
        let status = unsafe { libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &raw) };
        if status != 0 {
            anyhow::bail!("could not put the terminal in raw mode");
        }
        Ok(Self { saved })
    }
}

impl Drop for RawMode {
    fn drop(&mut self) {
        // SAFETY: restoring the termios captured from this terminal.
        unsafe { libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &self.saved) };
        let mut out = std::io::stdout();
        let _ = out.write_all(SHOW_CURSOR);
        let _ = out.write_all(WRAP_ON);
        let _ = out.write_all(WHEEL_OFF);
        let _ = out.flush();
    }
}

/// Relay raw stdin bytes, keeping incomplete UTF-8 sequences for the next read:
/// herdr takes text, so a split code point must not be mangled into replacement chars.
fn split_utf8(pending: &mut Vec<u8>) -> Option<String> {
    let mut ready = Vec::new();
    loop {
        match std::str::from_utf8(pending) {
            Ok(valid) => {
                ready.extend_from_slice(valid.as_bytes());
                pending.clear();
                break;
            }
            Err(error) => {
                let valid = error.valid_up_to();
                ready.extend_from_slice(&pending[..valid]);
                match error.error_len() {
                    Some(bad) => {
                        // An invalid byte: drop it and carry on from there.
                        pending.drain(..valid + bad);
                        if pending.is_empty() {
                            break;
                        }
                    }
                    None => {
                        // An incomplete sequence: keep the tail for the next read.
                        pending.drain(..valid);
                        break;
                    }
                }
            }
        }
    }
    if ready.is_empty() {
        None
    } else {
        Some(String::from_utf8_lossy(&ready).into_owned())
    }
}

fn spawn_stdin_relay(sender: mpsc::Sender<Vec<u8>>) {
    std::thread::spawn(move || {
        let mut stdin = std::io::stdin();
        let mut buffer = [0_u8; 4096];
        loop {
            match stdin.read(&mut buffer) {
                Ok(0) => break,
                Ok(read) => {
                    if sender.blocking_send(buffer[..read].to_vec()).is_err() {
                        break;
                    }
                }
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
        let _ = sender.blocking_send(Vec::new());
    });
}

fn repaint(out: &mut impl Write, screen: &str) -> Result<()> {
    out.write_all(CLEAR).context("clearing the terminal")?;
    out.write_all(frame(screen).as_bytes()).context("painting the pane")?;
    Ok(())
}

fn ask_for(grid: Grid) -> Result<()> {
    let mut out = std::io::stdout();
    out.write_all(resize_request(grid).as_bytes()).context("asking for the pane's size")?;
    out.flush().context("flushing the size request")?;
    Ok(())
}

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
fn push_lines(lines: &[&str]) -> String {
    let mut out = String::with_capacity(lines.iter().map(|line| line.len() + 24).sum());
    for line in lines {
        out.push_str("\x1b[1;1H\x1b[2K");
        out.push_str(line);
        out.push_str("\x1b[0m\x1b[999;1H\n");
    }
    out
}

/// The client's copy of herdr's history.
struct History {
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
    fn new() -> Self {
        Self { delivered: VecDeque::new(), widest: 0, count: None, synced: Instant::now() }
    }

    fn measure(&mut self, recent: &str) {
        let widest = recent.split("\r\n").map(display_width).max().unwrap_or(0);
        self.widest = u16::try_from(widest).unwrap_or(u16::MAX);
    }

    /// herdr's count is the cheap signal; it stops growing once its byte cap
    /// is reached, so output that changes the screen also syncs now and then.
    fn due(&self, count: u64, screen_changed: bool) -> bool {
        self.count != Some(count) || (screen_changed && self.synced.elapsed() >= HISTORY_EVERY)
    }

    /// Writes what brings the client up to `recent`; true when it started over.
    fn sync(&mut self, out: &mut impl Write, recent: &str, count: u64, screen_rows: usize) -> Result<bool> {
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

/// A CR right behind typed text reads as part of a paste to some agents
/// (Codex keeps it in the draft), so Enter waits this long after the text.
/// `terminal.keys` would encode it properly but waits out ~3 s of quiet.
const ENTER_GAP: Duration = Duration::from_millis(150);

/// How often a core mirror checks its own terminal's size.
const SIZE_POLL: Duration = Duration::from_millis(250);

/// How often a core mirror re-reads what its terminal runs, to know whether
/// the program takes the mouse wheel.
const WHEEL_POLL: Duration = Duration::from_secs(2);

/// A recognised agent draws on the alternate screen (Hermes TUI, Claude Code,
/// Codex, Antigravity), so its history is reached with the mouse wheel and not
/// with the client's scrollback. `takes_wheel` reads that off herdr's scroll
/// count; core keeps no host scrollback at all, which makes every agent here
/// take the wheel and every shell keep its own.
fn core_takes_wheel(terminal: &hc::Terminal) -> bool {
    hc::agent_of(terminal).is_some()
}

/// The client's grid, back to core as a RESIZE frame on the attach channel.
async fn resize_frame(attached: &mut hc::Attached, grid: Grid) -> Result<()> {
    let mut payload = Vec::with_capacity(4);
    payload.extend_from_slice(&grid.cols.to_le_bytes());
    payload.extend_from_slice(&grid.rows.to_le_bytes());
    attached.write(hc::FRAME_RESIZE, &payload).await
}

/// Mirror one herdr-core terminal: core sends the program's own bytes (a first
/// paint, then live output), so nothing is repainted here. Keys go back as
/// they arrive, and the client's size follows it as RESIZE.
pub async fn run_core(socket: std::path::PathBuf, terminal: &str, phone_size: bool) -> Result<()> {
    let core = hc::Client::new(socket);
    // Fail early and loudly if the terminal is gone, before seizing the terminal.
    let found = core.get(terminal).await.with_context(|| format!("terminal {terminal} is not readable"))?;
    let mut size = pty_grid().unwrap_or(Grid { cols: found.cols, rows: found.rows });
    let mut attached = core.attach(terminal, size.cols, size.rows).await?;
    // The program takes the client's size here, so the app's wait for a size
    // request ends at once instead of on its timeout.
    ask_for(size)?;

    let _raw = RawMode::enable()?;
    let (sender, mut input) = mpsc::channel::<Vec<u8>>(64);
    spawn_stdin_relay(sender);
    let mut out = std::io::stdout();
    let mut pending: Vec<u8> = Vec::new();
    let mut sizing = CoreSizing::new();
    let mut wheel: Option<bool> = None;
    let mut wheel_at = Instant::now().checked_sub(WHEEL_POLL);
    let mut ticker = tokio::time::interval(SIZE_POLL);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        tokio::select! {
            bytes = input.recv() => {
                let Some(bytes) = bytes.filter(|bytes| !bytes.is_empty()) else {
                    let _ = attached.write(hc::FRAME_CLOSE, &[]).await;
                    return Ok(());
                };
                pending.extend_from_slice(&bytes);
                let text = if phone_size {
                    match sizing.receive(&mut pending)? {
                        PhoneInput::Text(text) => text,
                        PhoneInput::Idle => String::new(),
                        PhoneInput::Release => {
                            let _ = attached.write(hc::FRAME_CLOSE, &[]).await;
                            return Ok(());
                        }
                    }
                } else {
                    split_utf8(&mut pending).unwrap_or_default()
                };
                if let Some(grid) = sizing.take_grid() {
                    if grid != size {
                        size = grid;
                        resize_frame(&mut attached, grid).await?;
                    }
                    ask_for(grid)?;
                }
                for piece in enter_split(&text) {
                    match piece {
                        Piece::Text(text) | Piece::Keys(text) => attached.write(hc::FRAME_DATA, text.as_bytes()).await?,
                        Piece::Enter => {
                            tokio::time::sleep(ENTER_GAP).await;
                            attached.write(hc::FRAME_DATA, b"\r").await?;
                        }
                    }
                }
            }
            frame = attached.frames.recv() => {
                let Some(frame) = frame else {
                    eprintln!("mirror: herdr-core hung up on {terminal}");
                    return Ok(());
                };
                if frame.channel != attached.channel {
                    continue;
                }
                match frame.kind {
                    hc::FRAME_DATA => {
                        out.write_all(&frame.payload)?;
                        out.flush()?;
                        let consumed = u32::try_from(frame.payload.len()).unwrap_or(u32::MAX);
                        attached.write(hc::FRAME_CREDIT, &consumed.to_le_bytes()).await?;
                    }
                    hc::FRAME_CLOSE => {
                        eprintln!("mirror: {terminal} ended");
                        return Ok(());
                    }
                    _ => {}
                }
            }
            _ = ticker.tick() => {
                if phone_size {
                    if sizing.expired() {
                        return Ok(());
                    }
                } else if let Some(now) = pty_grid().filter(|now| *now != size) {
                    size = now;
                    resize_frame(&mut attached, now).await?;
                }
                if wheel_at.is_none_or(|at| at.elapsed() >= WHEEL_POLL) {
                    wheel_at = Some(Instant::now());
                    if let Ok(now) = core.get(terminal).await {
                        let wants = core_takes_wheel(&now);
                        if wheel != Some(wants) {
                            out.write_all(if wants { WHEEL_ON } else { WHEEL_OFF })?;
                            out.flush()?;
                            wheel = Some(wants);
                        }
                    }
                }
            }
        }
    }
}

/// Mirror one pane until it closes or stdin ends.
pub async fn run(session: &str, pane_id: &str, socket: Option<std::path::PathBuf>, phone_size: bool) -> Result<()> {
    let herdr = match socket {
        Some(path) => Herdr::new(path),
        None => Herdr::for_session(session)?,
    };
    if phone_size {
        anyhow::ensure!(crate::herdr::socket_path(session)? == herdr.socket(), "phone sizing requires the named session socket");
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

const PHONE_LEASE: Duration = Duration::from_secs(15);

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum PhoneCommand {
    Resize { cols: u16, rows: u16 },
    Input { bytes: String },
    Keep,
    Release,
}

enum PhoneInput {
    Text(String),
    Idle,
    Release,
}

/// The phone's grid and lease for a core mirror. There is no herdr controller
/// to hand a resize to: the phone's `resize` becomes a RESIZE frame on the
/// attach channel, and its prompts arrive as `input` commands, so no phone
/// JSON ever reaches the program.
struct CoreSizing {
    grid: Option<Grid>,
    renewed: Instant,
}

impl CoreSizing {
    fn new() -> Self {
        Self { grid: None, renewed: Instant::now() }
    }

    /// The grid the phone asked for since this was last called.
    fn take_grid(&mut self) -> Option<Grid> {
        self.grid.take()
    }

    fn expired(&self) -> bool {
        self.renewed.elapsed() >= PHONE_LEASE
    }

    /// Reads whole commands off `pending`: what the program should receive
    /// comes back as `Text`, and a resize waits in `take_grid`.
    fn receive(&mut self, pending: &mut Vec<u8>) -> Result<PhoneInput> {
        anyhow::ensure!(pending.len() <= 2 * 1024 * 1024, "phone terminal input exceeded its buffer");
        let mut text = String::new();
        while let Some(end) = pending.iter().position(|byte| *byte == b'\n') {
            let command = serde_json::from_slice::<PhoneCommand>(&pending[..end])?;
            pending.drain(..=end);
            self.renewed = Instant::now();
            match command {
                PhoneCommand::Resize { cols, rows } => {
                    anyhow::ensure!(
                        (8..=512).contains(&cols) && (4..=256).contains(&rows),
                        "unsupported phone terminal size"
                    );
                    self.grid = Some(Grid { cols, rows });
                }
                PhoneCommand::Input { bytes } => text.push_str(std::str::from_utf8(&STANDARD.decode(bytes)?)?),
                PhoneCommand::Keep => {}
                PhoneCommand::Release => return Ok(PhoneInput::Release),
            }
        }
        Ok(if text.is_empty() { PhoneInput::Idle } else { PhoneInput::Text(text) })
    }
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_an_incomplete_code_point_for_the_next_read() {
        let mut pending = b"ab".to_vec();
        pending.extend_from_slice(&[0xe2, 0x82]);
        assert_eq!(split_utf8(&mut pending).as_deref(), Some("ab"));
        assert_eq!(pending, vec![0xe2, 0x82]);
        pending.push(0xac);
        assert_eq!(split_utf8(&mut pending).as_deref(), Some("€"));
        assert!(pending.is_empty());
    }

    #[test]
    fn drops_invalid_bytes_and_keeps_the_rest() {
        let mut pending = vec![b'a', 0xff, b'b'];
        assert_eq!(split_utf8(&mut pending).as_deref(), Some("ab"));
        assert!(pending.is_empty());
    }

    #[test]
    fn escape_sequences_are_passed_through() {
        let mut pending = b"\x1b[A".to_vec();
        assert_eq!(split_utf8(&mut pending).as_deref(), Some("\u{1b}[A"));
    }

    #[test]
    fn a_core_mirror_reads_the_phones_resize_and_its_text() {
        let mut sizing = CoreSizing::new();
        let mut pending = concat!(
            "{\"type\":\"resize\",\"cols\":100,\"rows\":40}\n",
            "{\"type\":\"input\",\"bytes\":\"aGk=\"}\n",
            "{\"type\":\"keep\"}\n"
        )
        .as_bytes()
        .to_vec();
        match sizing.receive(&mut pending) {
            Ok(PhoneInput::Text(text)) => assert_eq!(text, "hi"),
            Ok(_) => panic!("expected the phone's text"),
            Err(error) => panic!("commands should parse: {error:#}"),
        }
        assert!(pending.is_empty(), "every whole command is consumed");
        assert_eq!(sizing.take_grid(), Some(Grid { cols: 100, rows: 40 }));
        assert_eq!(sizing.take_grid(), None, "a grid is handed over once");
    }

    #[test]
    fn a_core_mirror_waits_for_the_rest_of_a_split_command() {
        let mut sizing = CoreSizing::new();
        let mut pending = b"{\"type\":\"resi".to_vec();
        assert!(matches!(sizing.receive(&mut pending), Ok(PhoneInput::Idle)));
        pending.extend_from_slice(b"ze\",\"cols\":90,\"rows\":30}\n");
        assert!(matches!(sizing.receive(&mut pending), Ok(PhoneInput::Idle)));
        assert_eq!(sizing.take_grid(), Some(Grid { cols: 90, rows: 30 }));
    }

    #[test]
    fn a_core_mirror_refuses_a_grid_outside_the_terminal_limits() {
        let mut sizing = CoreSizing::new();
        let mut pending = b"{\"type\":\"resize\",\"cols\":4,\"rows\":40}\n".to_vec();
        assert!(sizing.receive(&mut pending).is_err());
    }

    #[test]
    fn an_agent_takes_the_wheel_in_core_and_a_shell_does_not() {
        let labelled = serde_json::json!({ "address": "t1", "labels": { "agent": "agy" } });
        let agent: hc::Terminal = serde_json::from_value(labelled).expect("a labelled terminal");
        let shell: hc::Terminal = serde_json::from_value(serde_json::json!({ "address": "t2" })).expect("a shell");
        assert!(core_takes_wheel(&agent));
        assert!(!core_takes_wheel(&shell));
    }

    #[test]
    fn width_skips_escapes_and_counts_wide_chars_twice() {
        assert_eq!(display_width("\x1b[0m\x1b[38;2;1;2;3mab\x1b[0m"), 2);
        assert_eq!(display_width("\x1b]8;;https://x\x1b\\link\x1b]8;;\x07"), 4);
        assert_eq!(display_width("你⏳─"), 5);
    }

    #[test]
    fn grid_is_the_line_count_by_the_widest_line() {
        let screen = "\x1b[0mab   \x1b[0m\r\n\r\nabcdef";
        assert_eq!(screen_grid(screen), Some(Grid { cols: 6, rows: 3 }));
        assert_eq!(screen_grid(""), None);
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

    #[test]
    fn a_pushed_line_scrolls_off_the_top_row() {
        assert_eq!(push_lines(&["one"]), "\x1b[1;1H\x1b[2Kone\x1b[0m\x1b[999;1H\n");
    }

    #[test]
    fn frame_places_every_row_without_line_feeds() {
        assert_eq!(frame("a\r\nb"), "\x1b[1;1Ha\x1b[2;1Hb");
        assert_eq!(resize_request(Grid { cols: 92, rows: 62 }), "\x1b[8;62;92t");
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

#[derive(Debug, PartialEq)]
enum Piece<'a> {
    Text(&'a str),
    Keys(&'a str),
    Enter,
}

fn typed(text: &str) -> Piece<'_> {
    if text.chars().any(char::is_control) {
        Piece::Keys(text)
    } else {
        Piece::Text(text)
    }
}

fn enter_split(text: &str) -> Vec<Piece<'_>> {
    let mut out = Vec::new();
    let mut rest = text;
    while let Some(at) = rest.find(['\r', '\n']) {
        if at > 0 {
            out.push(typed(&rest[..at]));
        }
        out.push(Piece::Enter);
        let skip = if rest[at..].starts_with("\r\n") { 2 } else { 1 };
        rest = &rest[at + skip..];
    }
    if !rest.is_empty() {
        out.push(typed(rest));
    }
    out
}

#[cfg(test)]
mod enter_tests {
    use super::{enter_split, Piece};

    #[test]
    fn splits_each_enter_out_of_the_text() {
        assert_eq!(enter_split("ls\r"), vec![Piece::Text("ls"), Piece::Enter]);
        assert_eq!(enter_split("\r"), vec![Piece::Enter]);
        assert_eq!(enter_split("a\r\nb"), vec![Piece::Text("a"), Piece::Enter, Piece::Text("b")]);
    }

    #[test]
    fn key_and_wheel_sequences_are_kept_apart_from_text() {
        assert_eq!(enter_split("\x1b[A"), vec![Piece::Keys("\x1b[A")]);
        assert_eq!(enter_split("\x1b[<64;10;5M"), vec![Piece::Keys("\x1b[<64;10;5M")]);
        assert_eq!(enter_split("\x03"), vec![Piece::Keys("\x03")]);
        assert_eq!(enter_split("hi\r\x1b"), vec![Piece::Text("hi"), Piece::Enter, Piece::Keys("\x1b")]);
    }
}
