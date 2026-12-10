//! The phones this host notifies, on disk so a host restart keeps them.
//!
//! `$XDG_STATE_HOME/redil/push.json`, mode 0600 in a 0700 folder: a
//! registration holds an FCM/APNs token, which is a capability to send to that
//! phone. Written whole through a temporary file and a rename, so a crash
//! leaves the old list rather than half of one.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use at_proto::{PushPlatform, PushRegistration};
use serde::{Deserialize, Serialize};

use crate::push::seal;
use crate::state;

/// Where the list lives, below the state folder.
pub const FILE: &str = "push.json";

/// One shape for the file, so a later field can be added beside the phones.
#[derive(Deserialize)]
struct File {
    v: u16,
    phones: Vec<PushRegistration>,
}

/// What goes into it, without a copy of the list.
#[derive(Serialize)]
struct Written<'a> {
    v: u16,
    phones: &'a [PushRegistration],
}

const VERSION: u16 = 1;

/// Phones one host notifies: past this a registration is refused.
pub const MAX_PHONES: usize = 8;

pub struct Store {
    /// None keeps the list in memory: tests, and a host that was told no path.
    path: Option<PathBuf>,
    phones: Vec<PushRegistration>,
}

impl Store {
    pub fn in_memory() -> Self {
        Self { path: None, phones: Vec::new() }
    }

    /// `$XDG_STATE_HOME/redil/push.json`, else `~/.local/state/…`.
    pub fn default_path() -> Option<PathBuf> {
        Some(state::dir().ok()?.join(FILE))
    }

    /// Read the list, or start empty when there is no file yet. A file that
    /// does not parse, this host's own version it is not, or one this host
    /// cannot read is an error: an empty list written over it would drop every
    /// phone the host could still reach.
    pub fn open(path: PathBuf) -> io::Result<Self> {
        let phones = match fs::read(&path) {
            Ok(bytes) => {
                let file: File = serde_json::from_slice(&bytes)
                    .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
                if file.v != VERSION {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!("this list is version {}, and this host writes version {VERSION}", file.v),
                    ));
                }
                file.phones
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => Vec::new(),
            Err(error) => return Err(error),
        };
        Ok(Self { path: Some(path), phones })
    }

    /// The list, or an empty one when the file cannot be read: one bad file
    /// must not take the gateway, pairing and mirror down with it. The file is
    /// set aside rather than overwritten, so the phones in it are still there
    /// to be recovered by hand.
    pub fn open_or_set_aside(path: PathBuf) -> Self {
        match Self::open(path.clone()) {
            Ok(store) => store,
            Err(error) => {
                match set_aside(&path) {
                    Ok(kept) => eprintln!(
                        "push: {} could not be read ({error}); it is kept as {}",
                        path.display(),
                        kept.display()
                    ),
                    Err(moved) => eprintln!(
                        "push: {} could not be read ({error}) and could not be set aside ({moved}); starting with no phone",
                        path.display()
                    ),
                }
                Self { path: Some(path), phones: Vec::new() }
            }
        }
    }

    pub fn phones(&self) -> &[PushRegistration] {
        &self.phones
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    /// The list this registration would leave: it replaces the phone that held
    /// its key, and the one that held its push token, because a reinstalled
    /// phone comes back with a new key and the same token, and two rows for one
    /// token would tell that phone everything twice. Every desktop sends the
    /// same token, so a desktop replaces the one on its own device instead.
    /// Answers the reason a registration cannot be kept.
    pub fn replaced_by(&self, phone: PushRegistration) -> Result<Vec<PushRegistration>, String> {
        validate(&phone)?;
        let mut phones = self.phones.clone();
        phones.retain(|kept| {
            let same_target = match phone.platform {
                PushPlatform::Desktop => kept.device == phone.device,
                PushPlatform::Android | PushPlatform::Ios => kept.token == phone.token,
            };
            kept.key != phone.key && !(kept.platform == phone.platform && same_target)
        });
        // Every phone costs a seal and a send per note.
        if phones.len() >= MAX_PHONES {
            return Err(format!("this host already notifies {MAX_PHONES} phones"));
        }
        phones.push(phone);
        Ok(phones)
    }

    /// The list without the phone that holds this key, or None when no row
    /// holds it: the app unregisters when notifications are switched off, and
    /// it may have unregistered already.
    pub fn without(&self, key: &str) -> Result<Option<Vec<PushRegistration>>, String> {
        seal::key_bytes(key).map_err(|error| error.to_string())?;
        let kept: Vec<PushRegistration> = self.phones.iter().filter(|kept| kept.key != key).cloned().collect();
        Ok((kept.len() != self.phones.len()).then_some(kept))
    }

    /// Holds a list the file already holds, so memory and disk cannot disagree.
    pub fn keep(&mut self, phones: Vec<PushRegistration>) {
        self.phones = phones;
    }

    /// Add a phone, replacing the one that held its key or its token.
    #[cfg(test)]
    pub fn register(&mut self, phone: PushRegistration) -> Result<(), String> {
        let phones = self.replaced_by(phone)?;
        save(self.path.as_deref(), &phones)?;
        self.keep(phones);
        Ok(())
    }

    /// Forget the phone that holds this key. Unknown keys are not an error.
    #[cfg(test)]
    pub fn unregister(&mut self, key: &str) -> Result<(), String> {
        let Some(phones) = self.without(key)? else { return Ok(()) };
        save(self.path.as_deref(), &phones)?;
        self.keep(phones);
        Ok(())
    }
}

/// Writes the list whole. Blocking, so a caller on an async worker hands it to
/// `spawn_blocking` with a list it no longer holds the store's lock for.
pub(crate) fn save(path: Option<&Path>, phones: &[PushRegistration]) -> Result<(), String> {
    let Some(path) = path else { return Ok(()) };
    let bytes = serde_json::to_vec(&Written { v: VERSION, phones })
        .map_err(|error| format!("the phone list does not encode: {error}"))?;
    let folder = path.parent().ok_or_else(|| format!("{} has no folder", path.display()))?;
    state::make_private_dir(folder).map_err(|error| format!("could not make {}: {error}", folder.display()))?;
    state::write_atomic(path, &bytes).map_err(|error| format!("could not write {}: {error}", path.display()))
}

/// `push.json.bad`, else `push.json.bad.1`, and so on: the first name nothing
/// holds, so an earlier bad list is kept too.
fn set_aside(path: &Path) -> io::Result<PathBuf> {
    let first = path.with_extension("json.bad");
    for attempt in 0..100 {
        let candidate = if attempt == 0 {
            first.clone()
        } else {
            PathBuf::from(format!("{}.{attempt}", first.display()))
        };
        if candidate.exists() {
            continue;
        }
        return fs::rename(path, &candidate).map(|()| candidate);
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        format!("{} holds a hundred bad lists already", first.display()),
    ))
}

/// A registration the host can use: a token to address and 32 bytes of X25519
/// to seal with. Kinds may be empty (that phone is told nothing).
pub fn validate(phone: &PushRegistration) -> Result<(), String> {
    if phone.token.trim().is_empty() {
        return Err("a push registration needs a token".into());
    }
    if phone.device.trim().is_empty() {
        return Err("a push registration needs the phone's device key".into());
    }
    seal::key_bytes(&phone.key).map_err(|error| error.to_string())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::NotifyKind;
    use base64::engine::general_purpose::STANDARD as BASE64;
    use base64::Engine;
    use std::os::unix::fs::MetadataExt;

    fn temp() -> PathBuf {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|span| span.as_nanos()).unwrap_or(0);
        let dir = std::env::temp_dir().join(format!("at-push-store-{}-{nanos}", std::process::id()));
        fs::create_dir_all(&dir).expect("a scratch folder");
        dir.join("push.json")
    }

    fn phone(key: u8) -> PushRegistration {
        PushRegistration {
            platform: PushPlatform::Android,
            token: format!("token-{key}"),
            key: BASE64.encode([key; 32]),
            device: "device-key".into(),
            kinds: vec![NotifyKind::Approvals],
        }
    }

    #[test]
    fn a_registration_survives_a_restart() {
        let path = temp();
        let mut store = Store::open(path.clone()).expect("it opens");
        store.register(phone(1)).expect("it keeps the phone");
        let reopened = Store::open(path.clone()).expect("it opens again");
        assert_eq!(reopened.phones(), &[phone(1)]);
        let mode = fs::metadata(&path).expect("the file exists").mode() & 0o777;
        assert_eq!(mode, 0o600, "a token is readable by this account only");
        let folder = fs::metadata(path.parent().expect("a folder")).expect("the folder exists").mode() & 0o777;
        assert_eq!(folder, 0o700);
        fs::remove_dir_all(path.parent().expect("a folder")).ok();
    }

    #[test]
    fn the_same_key_replaces_its_phone() {
        let mut store = Store::in_memory();
        store.register(phone(1)).expect("kept");
        let mut again = phone(1);
        again.token = "new-token".into();
        again.kinds = vec![NotifyKind::Questions, NotifyKind::Secrets];
        store.register(again.clone()).expect("replaced");
        assert_eq!(store.phones(), &[again]);
    }

    #[test]
    fn another_key_is_another_phone() {
        let mut store = Store::in_memory();
        store.register(phone(1)).expect("kept");
        store.register(phone(2)).expect("kept");
        assert_eq!(store.phones().len(), 2);
        store.unregister(&phone(1).key).expect("removed");
        assert_eq!(store.phones(), &[phone(2)]);
    }

    #[test]
    fn unregistering_a_key_nobody_holds_is_not_an_error() {
        let mut store = Store::in_memory();
        store.unregister(&phone(9).key).expect("nothing to remove");
        assert!(store.phones().is_empty());
    }

    #[test]
    fn a_key_that_is_not_32_base64_bytes_is_refused() {
        let mut store = Store::in_memory();
        let mut bad = phone(1);
        bad.key = BASE64.encode([1u8; 31]);
        assert_eq!(store.register(bad.clone()).expect_err("still 31 bytes"), "the push key is not 32 bytes of base64");
        bad.key = "not base64".into();
        assert!(store.register(bad).is_err());
        assert!(store.phones().is_empty());
        assert!(store.unregister("AAAA").is_err());
    }

    #[test]
    fn a_registration_without_a_token_is_refused() {
        let mut store = Store::in_memory();
        let mut bad = phone(1);
        bad.token = "  ".into();
        assert_eq!(store.register(bad).expect_err("no token"), "a push registration needs a token");
        assert!(store.phones().is_empty());
    }

    #[test]
    fn a_phone_with_every_kind_off_is_still_kept() {
        let mut store = Store::in_memory();
        let mut quiet = phone(1);
        quiet.kinds = Vec::new();
        store.register(quiet.clone()).expect("kept, just silent");
        assert_eq!(store.phones(), &[quiet]);
    }

    #[test]
    fn a_list_that_does_not_parse_is_an_error_rather_than_an_empty_list() {
        let path = temp();
        fs::write(&path, b"{ not json").expect("write");
        assert!(Store::open(path.clone()).is_err());
        fs::remove_dir_all(path.parent().expect("a folder")).ok();
    }

    #[test]
    fn an_unreadable_list_is_set_aside_and_the_host_starts_with_no_phones() {
        let path = temp();
        fs::write(&path, b"{ not json").expect("write");
        let store = Store::open_or_set_aside(path.clone());
        assert!(store.phones().is_empty(), "one bad file must not stop the host");
        assert!(!path.exists(), "the bad file is not left where a save would overwrite it");
        let kept = path.with_extension("json.bad");
        assert_eq!(fs::read(&kept).expect("it is kept"), b"{ not json");

        fs::write(&path, b"{ also not json").expect("write again");
        let _ = Store::open_or_set_aside(path.clone());
        assert_eq!(fs::read(&kept).expect("still the first list"), b"{ not json", "an earlier bad list is not overwritten");
        assert_eq!(fs::read(path.with_extension("json.bad.1")).expect("the second list"), b"{ also not json");
        fs::remove_dir_all(path.parent().expect("a folder")).ok();
    }

    #[test]
    fn a_list_another_version_wrote_is_set_aside_too() {
        let path = temp();
        fs::write(&path, br#"{"v":9,"phones":[]}"#).expect("write");
        let Err(reason) = Store::open(path.clone()) else { panic!("a version this host does not know") };
        assert!(reason.to_string().contains("version 9"), "{reason}");
        let store = Store::open_or_set_aside(path.clone());
        assert!(store.phones().is_empty());
        assert!(path.with_extension("json.bad").exists(), "it is set aside, not dropped");
        fs::remove_dir_all(path.parent().expect("a folder")).ok();
    }

    #[test]
    fn a_reinstalled_phone_with_a_new_key_and_the_same_token_replaces_its_row() {
        let mut store = Store::in_memory();
        store.register(phone(1)).expect("kept");
        let mut reinstalled = phone(2);
        reinstalled.token = phone(1).token;
        store.register(reinstalled.clone()).expect("replaced");
        assert_eq!(store.phones(), &[reinstalled], "one row, so the phone is told once");
    }

    #[test]
    fn desktops_share_a_token_and_each_keeps_its_row_until_its_own_device_returns() {
        let desktop = |key: u8, device: &str| PushRegistration {
            platform: PushPlatform::Desktop,
            token: "link".into(),
            device: device.into(),
            ..phone(key)
        };
        let mut store = Store::in_memory();
        store.register(desktop(1, "mac")).expect("kept");
        store.register(desktop(2, "mini")).expect("kept");
        assert_eq!(store.phones(), &[desktop(1, "mac"), desktop(2, "mini")]);
        store.register(desktop(3, "mac")).expect("replaced");
        assert_eq!(store.phones(), &[desktop(2, "mini"), desktop(3, "mac")]);
    }

    #[test]
    fn a_host_notifies_at_most_max_phones_and_a_known_phone_still_re_registers() {
        let mut store = Store::in_memory();
        for key in 1..=MAX_PHONES {
            store.register(phone(u8::try_from(key).expect("small"))).expect("room");
        }
        let full = store.register(phone(200)).expect_err("one phone too many");
        assert!(full.contains("already notifies"), "{full}");
        store.register(phone(1)).expect("a phone it holds replaces its own row");
        assert_eq!(store.phones().len(), MAX_PHONES);
    }

    #[test]
    fn a_list_that_cannot_be_written_is_not_kept_in_memory_either() {
        let path = temp();
        let folder = path.parent().expect("a folder").to_path_buf();
        let mut store = Store::open(path.clone()).expect("no file yet is an empty list");
        fs::remove_dir_all(&folder).expect("cleared");
        fs::write(&folder, b"a file where the folder was").expect("the folder is a file now");
        let reason = store.register(phone(1)).expect_err("nothing can be written there");
        assert!(reason.contains("could not make"), "{reason}");
        assert!(store.phones().is_empty(), "memory holds only what the file holds");
        fs::remove_file(&folder).ok();
    }

    #[test]
    fn no_file_yet_is_an_empty_list() {
        let path = temp();
        assert!(Store::open(path).expect("it opens").phones().is_empty());
    }

    #[test]
    fn the_state_folder_is_where_the_file_goes() {
        let path = Store::default_path().expect("a home folder");
        assert!(path.ends_with("redil/push.json"), "{}", path.display());
        assert!(path.is_absolute(), "{}", path.display());
    }
}
