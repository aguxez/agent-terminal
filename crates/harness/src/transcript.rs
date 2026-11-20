//! Reading a harness's own JSONL transcript (Claude Code's project logs, Codex
//! rollouts): only the end of the file, because the zen view shows a window
//! and the files grow to many megabytes of tool output.

use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::SystemTime;

/// How much of a transcript's end is read: enough for the zen window.
pub const TAIL_BYTES: u64 = 4 * 1024 * 1024;

/// The most turns a transcript yields, newest kept.
pub const WINDOW: usize = 200;

/// How many transcripts stay parsed: one per watched pane, with room to spare.
const CACHED_FILES: usize = 16;

type Parsed = ((u64, SystemTime), Arc<Vec<serde_json::Value>>);

static CACHE: OnceLock<Mutex<HashMap<PathBuf, Parsed>>> = OnceLock::new();

/// [`tail`] of the last [`TAIL_BYTES`], parsed again only once the file's size
/// or modification time changed: the host rereads a watched pane every few
/// hundred milliseconds, and a large tail takes tens of milliseconds to parse.
pub fn records(path: &Path) -> Option<Arc<Vec<serde_json::Value>>> {
    let meta = std::fs::metadata(path).ok()?;
    let key = (meta.len(), meta.modified().ok()?);
    let cache = CACHE.get_or_init(Default::default);
    if let Some((_, parsed)) = cache.lock().ok()?.get(path).filter(|(seen, _)| *seen == key) {
        return Some(Arc::clone(parsed));
    }
    let parsed = Arc::new(tail(path, TAIL_BYTES)?);
    if let Ok(mut cached) = cache.lock() {
        if cached.len() >= CACHED_FILES && !cached.contains_key(path) {
            cached.clear();
        }
        cached.insert(path.to_owned(), (key, Arc::clone(&parsed)));
    }
    Some(parsed)
}

/// The JSON records in the last `max_bytes` of a file, oldest first. A line
/// cut by the window's start, or still being written, is skipped. None when
/// the file cannot be read.
pub fn tail(path: &Path, max_bytes: u64) -> Option<Vec<serde_json::Value>> {
    let mut file = File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let start = len.saturating_sub(max_bytes);
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).ok()?;
    let text = String::from_utf8_lossy(&bytes);
    let mut lines = text.split('\n');
    if start > 0 {
        lines.next();
    }
    Some(lines.filter_map(|line| serde_json::from_str(line).ok()).collect())
}

/// Keep the newest [`WINDOW`] turns.
pub fn window<T>(mut turns: Vec<T>) -> Vec<T> {
    let extra = turns.len().saturating_sub(WINDOW);
    turns.drain(..extra);
    turns
}

/// Mark user messages answered once an agent response or tool follows them.
pub fn mark_answered(turns: &mut [at_proto::Turn]) {
    let mut answered = false;
    for turn in turns.iter_mut().rev() {
        match turn {
            at_proto::Turn::You { answered: mark, .. } => *mark = answered,
            at_proto::Turn::Agent { .. } | at_proto::Turn::Tool { .. } => answered = true,
            at_proto::Turn::Note { .. } | at_proto::Turn::Compacted { .. } => {}
        }
    }
}

/// Unix seconds of a UTC RFC 3339 stamp as both harnesses write it
/// (`2026-11-12T16:28:22.518Z`).
pub fn unix_seconds(stamp: &str) -> Option<i64> {
    let (date, time) = stamp.trim_end_matches('Z').split_once('T')?;
    let mut date = date.splitn(3, '-').map(str::parse::<i64>);
    let (year, month, day) = (date.next()?.ok()?, date.next()?.ok()?, date.next()?.ok()?);
    let mut time = time.splitn(3, ':');
    let hour: i64 = time.next()?.parse().ok()?;
    let minute: i64 = time.next()?.parse().ok()?;
    let second: i64 = time.next()?.split('.').next()?.parse().ok()?;
    Some(days_from_civil(year, month, day) * 86_400 + hour * 3_600 + minute * 60 + second)
}

/// Days since 1970-01-01 (Howard Hinnant's `days_from_civil`).
fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let year = if month <= 2 { year - 1 } else { year };
    let era = year.div_euclid(400);
    let year_of_era = year - era * 400;
    let day_of_year = (153 * (month + if month > 2 { -3 } else { 9 }) + 2) / 5 + day - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    era * 146_097 + day_of_era - 719_468
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stamps_become_unix_seconds() {
        assert_eq!(unix_seconds("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(unix_seconds("2026-11-12T16:28:22.518Z"), Some(1_794_500_902));
        assert_eq!(unix_seconds("2000-02-29T12:00:00Z"), Some(951_825_600));
        assert_eq!(unix_seconds("yesterday"), None);
    }

    #[test]
    fn the_window_keeps_the_newest() {
        let kept = window((0..250).collect::<Vec<_>>());
        assert_eq!((kept.len(), kept[0]), (WINDOW, 50));
    }

    #[test]
    fn a_tail_drops_the_cut_first_line_and_a_half_written_last_one() {
        let dir = std::env::temp_dir().join(format!("at-harness-tail-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("temp dir");
        let path = dir.join("t.jsonl");
        std::fs::write(&path, "{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n{\"n\":").expect("write");
        let all = tail(&path, 1_000).expect("read");
        assert_eq!(all.len(), 3);
        let end = tail(&path, 14).expect("read");
        assert_eq!(end, vec![serde_json::json!({"n": 3})]);
        std::fs::remove_dir_all(&dir).expect("cleanup");
    }
}
