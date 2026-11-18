//! `agent-terminal-host`: the devbox side of the phone client.
//!
//! `serve` reads a herdr session over its socket API and serves the `at-proto`
//! gateway plus the pairing endpoint; `pair` mints a pairing code; `mirror`
//! repaints one pane into an osewa session's PTY.

#[cfg(test)]
mod fake_herdr;

mod accept;
pub mod adapters;
pub mod asked;
pub mod checkout;
pub mod commands;
pub mod enroll_name;
pub mod failures;
pub mod fleet;
pub mod follow;
pub mod hc;
pub mod attachments;
pub mod herdr;
pub mod launch;
pub mod mirror;
pub mod pair;
pub mod pairing;
pub mod runtime;
pub mod sent_media;
pub mod serve;
pub mod sessions;
pub mod stops;
pub mod uploads;
pub mod waiting;
