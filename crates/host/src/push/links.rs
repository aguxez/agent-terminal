//! Desktop delivery: a desktop has no push service, so its sealed notes go down
//! the gateway connections it holds open.
//!
//! The gateway cannot tell who is on a connection (osewa forwards from
//! loopback), so a connection stands for the device named in the `Desktop`
//! registration the host accepted from it. A note is sealed to that
//! registration's key, so a connection claiming another device reads nothing.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use at_proto::PushEnvelope;
use tokio::sync::mpsc;

/// How many notes may wait for one connection to write them; the next is
/// dropped, as one for a closed app is.
const DEPTH: usize = 64;

#[derive(Default)]
struct Open {
    next: u64,
    links: HashMap<u64, Link>,
}

struct Link {
    /// None until the connection registers as a desktop.
    device: Option<String>,
    notes: mpsc::Sender<PushEnvelope>,
}

/// Every gateway connection that may receive a note, in every session.
#[derive(Clone, Default)]
pub struct Links(Arc<Mutex<Open>>);

impl Links {
    /// One connection's place: its notes arrive on the receiver until the
    /// handle is dropped.
    pub fn open(&self) -> (LinkHandle, mpsc::Receiver<PushEnvelope>) {
        let (notes, waiting) = mpsc::channel(DEPTH);
        let mut open = crate::state::lock(&self.0);
        open.next += 1;
        let id = open.next;
        open.links.insert(id, Link { device: None, notes });
        (LinkHandle { links: self.clone(), id }, waiting)
    }

    /// Hands the note to every connection of `device`, and says how many took
    /// it. None is not an error: nothing is kept for later.
    pub fn deliver(&self, device: &str, envelope: &PushEnvelope) -> usize {
        crate::state::lock(&self.0)
            .links
            .values()
            .filter(|link| link.device.as_deref() == Some(device))
            .filter(|link| link.notes.try_send(envelope.clone()).is_ok())
            .count()
    }
}

pub struct LinkHandle {
    links: Links,
    id: u64,
}

impl LinkHandle {
    /// This connection is `device`'s desktop app.
    pub fn bind(&self, device: &str) {
        if let Some(link) = crate::state::lock(&self.links.0).links.get_mut(&self.id) {
            link.device = Some(device.to_owned());
        }
    }
}

impl Drop for LinkHandle {
    fn drop(&mut self) {
        crate::state::lock(&self.links.0).links.remove(&self.id);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn note() -> PushEnvelope {
        PushEnvelope { v: 1, epk: "e".into(), nonce: "n".into(), ct: "c".into() }
    }

    #[test]
    fn a_note_reaches_the_devices_connections_and_no_others() {
        let links = Links::default();
        let (mac, mut mac_notes) = links.open();
        let (other, mut other_notes) = links.open();
        let (_unregistered, mut unregistered_notes) = links.open();
        mac.bind("mac");
        other.bind("other");
        assert_eq!(links.deliver("mac", &note()), 1);
        assert_eq!(mac_notes.try_recv().ok(), Some(note()));
        assert!(other_notes.try_recv().is_err());
        assert!(unregistered_notes.try_recv().is_err());
    }

    #[test]
    fn a_closed_connection_takes_nothing() {
        let links = Links::default();
        let (mac, notes) = links.open();
        mac.bind("mac");
        drop((mac, notes));
        assert_eq!(links.deliver("mac", &note()), 0);
        assert!(crate::state::lock(&links.0).links.is_empty());
    }
}
