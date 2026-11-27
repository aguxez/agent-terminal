//! `redil`: the devbox side of the phone client.
//!
//! `serve` reads a terminal runtime over its socket API and serves the
//! `at-proto` gateway plus the pairing endpoint; `pair` mints a pairing code;
//! `mirror` repaints one pane into an osewa session's PTY.

mod accept;
pub mod adapters;
pub mod agent;
pub mod a2a;
pub mod agents;
pub mod asked;
pub mod attachments;
pub(crate) mod board;
pub(crate) mod channel_settings;
pub mod checkout;
pub mod commands;
pub mod enroll_name;
pub mod failures;
pub mod fleet;
pub mod follow;
pub mod guard;
pub mod launch;
pub mod media_store;
pub mod model_lists;
pub mod pair;
pub mod pairing;
pub mod runtime;
pub mod push;
pub mod sent_media;
pub mod serve;
pub mod state;
pub mod stops;
#[cfg(test)]
mod testing;
pub mod uploads;
pub mod waiting;

pub use runtime::{core::hc, mirror};
