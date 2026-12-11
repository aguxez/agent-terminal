//! `redil`: the devbox side of the phone client.
//!
//! `serve` reads a terminal runtime over its socket API and serves the
//! `at-proto` gateway plus the pairing endpoint; `pair` mints a pairing code;
//! `mirror` repaints one pane into an osewa session's PTY.

mod accept;
pub(crate) mod adapters;
pub mod agent;
pub mod a2a;
pub mod a2a_dashboard;
pub mod a2a_events;
pub mod a2a_log;
pub(crate) mod agents;
pub(crate) mod asked;
pub(crate) mod attachments;
pub(crate) mod board;
pub(crate) mod channel_settings;
pub(crate) mod checkout;
pub(crate) mod commands;
pub mod config;
pub mod discover;
pub(crate) mod enroll_name;
pub(crate) mod failures;
pub(crate) mod fleet;
pub(crate) mod follow;
pub mod guard;
pub(crate) mod launch;
pub(crate) mod media_store;
pub(crate) mod model_lists;
pub mod pair;
pub(crate) mod pairing;
pub(crate) mod runtime;
pub mod push;
pub(crate) mod sent_media;
pub mod serve;
pub mod setup;
pub mod skills;
pub(crate) mod state;
pub(crate) mod stops;
#[cfg(test)]
mod testing;
pub(crate) mod uploads;
pub(crate) mod waiting;

pub use runtime::{core::hc, mirror};
