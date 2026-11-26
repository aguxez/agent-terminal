//! Sealing one `PushNote` to one phone (decision AL).
//!
//! The phone holds a static X25519 key pair, separate from its osewa Ed25519
//! key. Each note gets a fresh host key `e`; `shared = X25519(e, phone_pub)`;
//! HKDF-SHA256 with salt `epk ‖ phone_pub` and info `PUSH_INFO` gives the
//! 32-byte key; ChaCha20-Poly1305 with a random nonce and `PUSH_INFO` as
//! associated data seals the note's JSON. Google and Apple carry only
//! ciphertext. `app/lib/push/seal.dart` opens this byte for byte.

use at_proto::{PushEnvelope, PushNote, PUSH_INFO, PUSH_VERSION};
use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine;
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, CHACHA20_POLY1305};
use ring::agreement::{agree_ephemeral, EphemeralPrivateKey, UnparsedPublicKey, X25519};
use ring::error::Unspecified;
use ring::hkdf;
use ring::rand::{SecureRandom, SystemRandom};

/// Bytes of a phone's X25519 public key on the wire.
pub const PUSH_KEY_LEN: usize = 32;

/// Why a note could not be sealed. The reason goes to the phone and the log,
/// so it never carries the note.
#[derive(Debug)]
pub enum SealError {
    /// Not base64, or not exactly 32 bytes once decoded.
    Key,
    /// A note that does not encode, or the crypto itself failed.
    Seal,
}

impl std::fmt::Display for SealError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            SealError::Key => write!(formatter, "the push key is not 32 bytes of base64"),
            SealError::Seal => write!(formatter, "the note could not be sealed"),
        }
    }
}

impl std::error::Error for SealError {}

/// A registration's key as the raw bytes the agreement takes.
pub fn key_bytes(key: &str) -> Result<[u8; PUSH_KEY_LEN], SealError> {
    let bytes = BASE64.decode(key.trim()).map_err(|_| SealError::Key)?;
    bytes.try_into().map_err(|_| SealError::Key)
}

/// `PUSH_INFO` as an HKDF key length: 32 bytes, the ChaCha20-Poly1305 key.
struct KeyLen;

impl hkdf::KeyType for KeyLen {
    fn len(&self) -> usize {
        PUSH_KEY_LEN
    }
}

/// Seal one note to one phone's public key.
pub fn seal(note: &PushNote, phone_key: &str) -> Result<PushEnvelope, SealError> {
    let phone = key_bytes(phone_key)?;
    let plaintext = serde_json::to_vec(note).map_err(|_| SealError::Seal)?;
    let rng = SystemRandom::new();
    let ephemeral = EphemeralPrivateKey::generate(&X25519, &rng).map_err(|_| SealError::Seal)?;
    let epk = ephemeral.compute_public_key().map_err(|_| SealError::Seal)?.as_ref().to_vec();
    let mut salt = Vec::with_capacity(epk.len() + phone.len());
    salt.extend_from_slice(&epk);
    salt.extend_from_slice(&phone);
    let peer = UnparsedPublicKey::new(&X25519, phone);
    let agreed = agree_ephemeral(ephemeral, &peer, |shared| {
        let prk = hkdf::Salt::new(hkdf::HKDF_SHA256, &salt).extract(shared);
        let okm = prk.expand(&[PUSH_INFO], KeyLen)?;
        let mut key = [0u8; PUSH_KEY_LEN];
        okm.fill(&mut key)?;
        Ok::<_, Unspecified>(key)
    })
    .map_err(|_| SealError::Seal)?;
    let key = agreed.map_err(|_| SealError::Seal)?;
    let mut nonce = [0u8; 12];
    rng.fill(&mut nonce).map_err(|_| SealError::Seal)?;
    let aead = LessSafeKey::new(UnboundKey::new(&CHACHA20_POLY1305, &key).map_err(|_| SealError::Seal)?);
    let mut sealed = plaintext;
    aead.seal_in_place_append_tag(
        Nonce::assume_unique_for_key(nonce),
        Aad::from(PUSH_INFO),
        &mut sealed,
    )
    .map_err(|_| SealError::Seal)?;
    Ok(PushEnvelope {
        v: PUSH_VERSION,
        epk: BASE64.encode(&epk),
        nonce: BASE64.encode(nonce),
        ct: BASE64.encode(&sealed),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::{Harness, NotifyKind, PaneId, PushPlatform, PushRegistration, Question, QuestionKind};

    /// The phone's side, written independently of `seal`: x25519-dalek,
    /// HKDF and ChaCha20-Poly1305 straight from their crates.
    fn open(phone_private: &[u8; 32], envelope: &PushEnvelope) -> Result<PushNote, String> {
        use chacha20poly1305::aead::{Aead, KeyInit, Payload};
        use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
        use ::hkdf::Hkdf;
        use sha2::Sha256;
        use x25519_dalek::{PublicKey, StaticSecret};

        if envelope.v != PUSH_VERSION {
            return Err(format!("version {}", envelope.v));
        }
        let epk: [u8; 32] = BASE64.decode(&envelope.epk).map_err(|error| error.to_string())?.try_into().map_err(|_| "epk len")?;
        let nonce: [u8; 12] = BASE64.decode(&envelope.nonce).map_err(|error| error.to_string())?.try_into().map_err(|_| "nonce len")?;
        let ct = BASE64.decode(&envelope.ct).map_err(|error| error.to_string())?;
        let secret = StaticSecret::from(*phone_private);
        let shared = secret.diffie_hellman(&PublicKey::from(epk));
        let phone_public = PublicKey::from(&secret);
        let mut salt = Vec::new();
        salt.extend_from_slice(&epk);
        salt.extend_from_slice(phone_public.as_bytes());
        let mut key = [0u8; 32];
        Hkdf::<Sha256>::new(Some(&salt), shared.as_bytes())
            .expand(PUSH_INFO, &mut key)
            .map_err(|_| "hkdf".to_owned())?;
        let plaintext = ChaCha20Poly1305::new(Key::from_slice(&key))
            .decrypt(Nonce::from_slice(&nonce), Payload { msg: &ct, aad: PUSH_INFO })
            .map_err(|_| "the tag does not fit this key".to_owned())?;
        serde_json::from_slice(&plaintext).map_err(|error| error.to_string())
    }

    fn asked() -> PushNote {
        PushNote::Asked {
            host: "devbox".into(),
            session: "pi".into(),
            at: 1,
            harness: Harness::Claude,
            agent: "claude 01".into(),
            place: "screens › tab 1".into(),
            question: Question {
                pane: PaneId("w1:p1".into()),
                episode: 7,
                text: "Run the migration?".into(),
                kind: QuestionKind::Approve { command: Some("cargo sqlx migrate run".into()), more: Vec::new() },
            },
        }
    }

    fn sealed(phone_private: &[u8; 32]) -> PushEnvelope {
        let phone = x25519_dalek::PublicKey::from(&x25519_dalek::StaticSecret::from(*phone_private));
        let key = BASE64.encode(phone.as_bytes());
        seal(&asked(), &key).expect("it seals")
    }

    fn phone(private: [u8; 32]) -> [u8; 32] {
        private
    }

    #[test]
    fn the_phone_opens_what_the_host_sealed() {
        let private = phone([9u8; 32]);
        assert_eq!(open(&private, &sealed(&private)), Ok(asked()));
    }

    #[test]
    fn every_note_carries_its_own_ephemeral_key_and_nonce() {
        let private = phone([3u8; 32]);
        let first = sealed(&private);
        let second = sealed(&private);
        assert_ne!(first.epk, second.epk);
        assert_ne!(first.nonce, second.nonce);
        assert_ne!(first.ct, second.ct);
        assert_eq!(open(&private, &first), open(&private, &second));
    }

    #[test]
    fn another_phones_key_opens_nothing() {
        let target = phone([5u8; 32]);
        let other = phone([6u8; 32]);
        let envelope = sealed(&target);
        let epk: [u8; 32] = BASE64.decode(&envelope.epk).expect("epk").try_into().expect("32 bytes");
        let shared = x25519_dalek::StaticSecret::from(other).diffie_hellman(&x25519_dalek::PublicKey::from(epk));
        assert_ne!(shared.as_bytes(), &[0u8; 32], "a different secret does compute a secret");
        assert!(open(&other, &envelope).is_err());
    }

    #[test]
    fn a_tampered_ciphertext_is_refused() {
        let private = phone([7u8; 32]);
        let mut envelope = sealed(&private);
        let mut ct = BASE64.decode(&envelope.ct).expect("ct");
        ct[0] ^= 1;
        envelope.ct = BASE64.encode(&ct);
        assert!(open(&private, &envelope).is_err());
    }

    #[test]
    fn a_key_that_is_not_32_base64_bytes_is_refused() {
        assert!(matches!(key_bytes("AAAA"), Err(SealError::Key)));
        assert!(matches!(key_bytes("not base64 !!"), Err(SealError::Key)));
        assert!(key_bytes(&BASE64.encode([0u8; 32])).is_ok());
        assert_eq!(SealError::Key.to_string(), "the push key is not 32 bytes of base64");
    }

    /// `fixtures/push/sealed.json` is what the Dart side decrypts: a real note
    /// sealed to a key whose private half the file carries.
    #[test]
    fn the_committed_vector_opens_to_the_note_it_names() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../fixtures/push/sealed.json");
        let text = std::fs::read_to_string(&path).expect("fixtures/push/sealed.json (cargo run -p redil --example push-vector)");
        let vector: serde_json::Value = serde_json::from_str(&text).expect("the vector is JSON");
        let private: [u8; 32] = BASE64
            .decode(vector["phone_private"].as_str().expect("phone_private"))
            .expect("base64")
            .try_into()
            .expect("32 bytes");
        let public: [u8; 32] = BASE64
            .decode(vector["phone_public"].as_str().expect("phone_public"))
            .expect("base64")
            .try_into()
            .expect("32 bytes");
        assert_eq!(x25519_dalek::PublicKey::from(&x25519_dalek::StaticSecret::from(private)).as_bytes(), &public);
        let envelope: PushEnvelope = serde_json::from_value(vector["envelope"].clone()).expect("an envelope");
        let note: PushNote = serde_json::from_value(vector["note"].clone()).expect("a note");
        assert_eq!(open(&private, &envelope), Ok(note));
    }

    #[test]
    fn a_registration_carries_the_key_this_reads() {
        let private = phone([1u8; 32]);
        let registration = PushRegistration {
            platform: PushPlatform::Android,
            token: "token".into(),
            key: BASE64.encode(x25519_dalek::PublicKey::from(&x25519_dalek::StaticSecret::from(private)).as_bytes()),
            device: "device-key".into(),
            kinds: vec![NotifyKind::Approvals],
        };
        assert_eq!(open(&private, &seal(&asked(), &registration.key).expect("sealed")), Ok(asked()));
    }
}
