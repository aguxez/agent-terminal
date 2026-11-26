//! Writes `fixtures/push/sealed.json`: one real note sealed to a test phone
//! key whose private half the file carries, so the app's Dart decryptor can be
//! checked against what the host actually produces.
//!
//! `cargo run -q -p redil --example push-vector`

use std::path::Path;

use at_host::push::seal;
use at_proto::{Harness, PaneId, PushNote, Question, QuestionKind};
use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine;
use x25519_dalek::{PublicKey, StaticSecret};

/// A fixed test key: the vector must be regenerable to the same public half.
const PHONE_PRIVATE: [u8; 32] = [42; 32];

fn main() -> anyhow::Result<()> {
    let secret = StaticSecret::from(PHONE_PRIVATE);
    let public = PublicKey::from(&secret);
    let note = PushNote::Asked {
        host: "devbox".into(),
        session: "pi".into(),
        at: 1,
        harness: Harness::Claude,
        agent: "claude 01".into(),
        place: "screens › tab 1".into(),
        question: Question {
            pane: PaneId("w1:p1".into()),
            episode: 7,
            text: "Run the migration on the dev database?".into(),
            kind: QuestionKind::Approve { command: Some("cargo sqlx migrate run".into()), more: Vec::new() },
        },
    };
    let envelope = seal(&note, &BASE64.encode(public.as_bytes()))?;
    let vector = serde_json::json!({
        "note": note,
        "phone_private": BASE64.encode(PHONE_PRIVATE),
        "phone_public": BASE64.encode(public.as_bytes()),
        "envelope": envelope,
    });
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../fixtures/push/sealed.json");
    if let Some(folder) = path.parent() {
        std::fs::create_dir_all(folder)?;
    }
    std::fs::write(&path, format!("{}\n", serde_json::to_string_pretty(&vector)?))?;
    println!("wrote {}", path.display());
    Ok(())
}
