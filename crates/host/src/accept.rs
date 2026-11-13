//! Pacing for an accept loop whose `accept` keeps failing (out of fds): every
//! listener the host runs shares it, since one spinning loop starves the rest.

use std::time::{Duration, Instant};

/// How long the accept loop waits after a failed accept, doubled per failure up to the max.
const BACKOFF_MIN: Duration = Duration::from_millis(50);
const BACKOFF_MAX: Duration = Duration::from_secs(1);
/// A failing accept storm (`EMFILE`) writes at most one line per window.
pub(crate) const LOG_EVERY: Duration = Duration::from_secs(5);

/// Whether `LOG_EVERY` has passed since `logged`, and marks it now.
pub(crate) fn log_window_due(logged: &mut Option<Instant>, now: Instant) -> bool {
    if logged.is_some_and(|last| now.saturating_duration_since(last) < LOG_EVERY) {
        return false;
    }
    *logged = Some(now);
    true
}

/// Paces the accept loop around a persistent failure: each failure doubles the
/// wait up to `BACKOFF_MAX`, and the log rides `LOG_EVERY`, so a
/// storm costs one line and a second of stalling instead of a core and 33 MB.
pub(crate) struct AcceptBackoff {
    what: &'static str,
    delay: Duration,
    failures: u64,
    logged_at: Option<Instant>,
}

impl AcceptBackoff {
    pub(crate) fn new(what: &'static str) -> Self {
        Self { what, delay: BACKOFF_MIN, failures: 0, logged_at: None }
    }

    /// Records a failed accept: how long to wait, and the line to log when one is due.
    pub(crate) fn failed(&mut self, now: Instant) -> (Duration, Option<String>) {
        self.failures += 1;
        let wait = self.delay;
        self.delay = (self.delay * 2).min(BACKOFF_MAX);
        let since = self.logged_at.map_or(Duration::ZERO, |logged| now.saturating_duration_since(logged));
        if !log_window_due(&mut self.logged_at, now) {
            return (wait, None);
        }
        let line = format!(
            "{} accept failed {} times in {since:?}; waiting {wait:?} before the next one",
            self.what,
            self.failures
        );
        self.failures = 0;
        (wait, Some(line))
    }

    /// Logs a failed accept when a line is due and waits out the backoff.
    pub(crate) async fn pause(&mut self, error: &std::io::Error) {
        let (wait, line) = self.failed(Instant::now());
        if let Some(line) = line {
            eprintln!("{line}: {error}");
        }
        tokio::time::sleep(wait).await;
    }

    pub(crate) fn accepted(&mut self) {
        self.delay = BACKOFF_MIN;
        self.failures = 0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_accept_error_storm_backs_off_and_logs_once_a_window() {
        let mut backoff = AcceptBackoff::new("gateway");
        let start = Instant::now();
        let (wait, line) = backoff.failed(start);
        assert_eq!(wait, BACKOFF_MIN, "the first failure waits the minimum");
        assert!(line.expect("the first failure is always logged").contains("1 times"), "the line counts the storm");

        let mut logged = 0;
        let mut last = wait;
        for step in 1..=200_u64 {
            let (wait, line) = backoff.failed(start + Duration::from_millis(step));
            last = wait;
            if line.is_some() {
                logged += 1;
            }
        }
        assert_eq!(logged, 0, "200 failures inside one window write no lines");
        assert_eq!(last, BACKOFF_MAX, "the wait caps instead of growing");

        backoff.accepted();
        let (wait, _) = backoff.failed(start + Duration::from_millis(250));
        assert_eq!(wait, BACKOFF_MIN, "a served client resets the wait");

        let (_, line) = backoff.failed(start + LOG_EVERY);
        assert!(line.is_some(), "a later storm gets its own line");
    }
}
