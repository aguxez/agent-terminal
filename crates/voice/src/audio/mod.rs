//! Voice on the host: the audio stream to the phone, speech in and out, and
//! the server that runs a conductor per connection.

pub mod capture;
pub mod ending;
pub mod frame;
pub mod ort_ffi;
pub mod server;
pub mod speech;
pub mod turn;
