//! The core half of the mirror: herdr-core sends the program's own bytes over
//! an attach channel (a first paint, then live output), so nothing is painted
//! from a screen read here.

use std::io::Write;
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use tokio::sync::mpsc;

use crate::runtime::core::hc;
use crate::runtime::mirror::{
    ask_for, enter_split, pty_grid, spawn_stdin_relay, split_utf8, Grid, PhoneCommand, PhoneInput, Piece, RawMode,
    ENTER_GAP, PHONE_LEASE, WHEEL_OFF, WHEEL_ON,
};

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

#[cfg(test)]
mod tests {
    use super::*;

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
}
