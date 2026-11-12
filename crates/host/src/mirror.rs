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

use std::io::{Read, Write};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use tokio::sync::mpsc;
use unicode_width::UnicodeWidthChar;

use crate::herdr::Client as Herdr;

const POLL: Duration = Duration::from_millis(40);
/// A request sent while the client was reconnecting is lost, so ask again.
const ASK_AGAIN: Duration = Duration::from_secs(1);
const CLEAR: &[u8] = b"\x1b[H\x1b[2J";
const HIDE_CURSOR: &[u8] = b"\x1b[?25l";
const SHOW_CURSOR: &[u8] = b"\x1b[?25h";
const WRAP_OFF: &[u8] = b"\x1b[?7l";
const WRAP_ON: &[u8] = b"\x1b[?7h";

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

fn repaint(screen: &str) -> Result<()> {
    let mut out = std::io::stdout();
    out.write_all(CLEAR).context("clearing the terminal")?;
    out.write_all(frame(screen).as_bytes()).context("painting the pane")?;
    out.flush().context("flushing the pane")?;
    Ok(())
}

fn ask_for(grid: Grid) -> Result<()> {
    let mut out = std::io::stdout();
    out.write_all(resize_request(grid).as_bytes()).context("asking for the pane's size")?;
    out.flush().context("flushing the size request")?;
    Ok(())
}

/// Mirror one pane until it closes or stdin ends.
pub async fn run(session: &str, pane_id: &str, socket: Option<std::path::PathBuf>) -> Result<()> {
    let herdr = match socket {
        Some(path) => Herdr::new(path),
        None => Herdr::for_session(session)?,
    };
    // Fail early and loudly if the pane is gone, before seizing the terminal.
    herdr.pane(pane_id).await.with_context(|| format!("pane {pane_id} is not readable"))?;

    let _raw = RawMode::enable()?;
    let (sender, mut input) = mpsc::channel::<Vec<u8>>(64);
    spawn_stdin_relay(sender);

    let mut out = std::io::stdout();
    out.write_all(HIDE_CURSOR)?;
    out.write_all(WRAP_OFF)?;
    out.flush()?;

    let mut last = String::new();
    let mut pty = pty_grid();
    let mut asked: Option<(Grid, Instant)> = None;
    let mut pending: Vec<u8> = Vec::new();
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
                if let Some(text) = split_utf8(&mut pending) {
                    if let Err(error) = relay(&herdr, pane_id, &text).await {
                        eprintln!("mirror: writing to {pane_id} failed: {error:#}");
                        return Ok(());
                    }
                }
            }
            _ = ticker.tick() => {
                match herdr.pane_ansi(pane_id).await {
                    Ok(screen) => {
                        let now = pty_grid();
                        if now != pty {
                            // The client reflowed the old frame on resize.
                            pty = now;
                            last.clear();
                        }
                        if let Some(grid) = screen_grid(&screen).filter(|grid| Some(*grid) != pty) {
                            let due = asked.is_none_or(|(sent, at)| {
                                sent != grid || at.elapsed() >= ASK_AGAIN
                            });
                            if due {
                                ask_for(grid)?;
                                asked = Some((grid, Instant::now()));
                            }
                        }
                        if screen != last {
                            repaint(&screen)?;
                            last = screen;
                        }
                    }
                    Err(error) => {
                        eprintln!("mirror: {pane_id} is gone ({error:#})");
                        let mut out = std::io::stdout();
                        let _ = out.write_all(CLEAR);
                        let _ = out.flush();
                        return Ok(());
                    }
                }
            }
        }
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

    #[test]
    fn frame_places_every_row_without_line_feeds() {
        assert_eq!(frame("a\r\nb"), "\x1b[1;1Ha\x1b[2;1Hb");
        assert_eq!(resize_request(Grid { cols: 92, rows: 62 }), "\x1b[8;62;92t");
    }
}

/// Programs that negotiate a keyboard protocol (Hermes does) read a literal CR
/// as text, so each Enter goes through herdr's key encoder instead.
async fn relay(herdr: &Herdr, pane_id: &str, text: &str) -> anyhow::Result<()> {
    for piece in enter_split(text) {
        match piece {
            Piece::Text(t) => herdr.send_input(pane_id, t).await?,
            Piece::Enter => herdr.send_keys(pane_id, &["enter".to_owned()]).await?,
        }
    }
    Ok(())
}

#[derive(Debug, PartialEq)]
enum Piece<'a> {
    Text(&'a str),
    Enter,
}

fn enter_split(text: &str) -> Vec<Piece<'_>> {
    let mut out = Vec::new();
    let mut rest = text;
    while let Some(at) = rest.find(['\r', '\n']) {
        if at > 0 {
            out.push(Piece::Text(&rest[..at]));
        }
        out.push(Piece::Enter);
        let skip = if rest[at..].starts_with("\r\n") { 2 } else { 1 };
        rest = &rest[at + skip..];
    }
    if !rest.is_empty() {
        out.push(Piece::Text(rest));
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
        assert_eq!(enter_split("\x1b[A"), vec![Piece::Text("\x1b[A")]);
    }
}
