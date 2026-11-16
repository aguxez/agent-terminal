//! redil-voice: the conductor that runs the fleet by voice. It is a gateway
//! client like the phone and never talks to herdr, so every harness rule the
//! host keeps (answer episodes, the send check, safe Stop keys) holds for it.

pub mod audio;
pub mod brain;
pub mod claude;
pub mod conductor;
pub mod fleet;
pub mod gateway;
pub mod log;
pub mod mcp;
pub mod say;
pub mod session;
pub mod tools;
