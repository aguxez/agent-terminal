//! The name a phone's enrollment takes in osewa's devices file.
//!
//! `osewa enroll` replaces any line holding the same name, whoever's key that
//! line belongs to (vendor/osewa `Devices::add`), so a name two devices can
//! pick is a way to revoke one of them by pairing the other. Every name here
//! ends with a fingerprint of the key being enrolled: two different keys
//! cannot produce the same name, and the same key always produces the same
//! one, so re-pairing a device rewrites its own line and nobody else's.

use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Context, Result};
use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use serde::{Deserialize, Serialize};

/// osewa's own bound on a device name (`MAX_NAME` in vendor/osewa).
pub const MAX_NAME_BYTES: usize = 64;
/// Shortest fingerprint: three key bytes, six hex characters.
const MIN_FINGERPRINT_BYTES: usize = 3;
/// What separates the name from its fingerprint.
const FINGERPRINT_SEPARATOR: &str = " · ";
/// A test marker long enough to be legible and short enough to leave room.
const MAX_PREFIX_BYTES: usize = 24;
/// Used when the app's own label carries nothing printable.
const FALLBACK_LABEL: &str = "device";

/// One line of the devices file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceLine {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub key: String,
}

/// osewa's config directory: `$OSEWA_CONFIG_DIR`, else `$XDG_CONFIG_HOME/osewa`,
/// else `~/.config/osewa`. It is read here, never written.
pub fn config_dir() -> Result<PathBuf> {
    if let Some(dir) = std::env::var_os("OSEWA_CONFIG_DIR").filter(|value| !value.is_empty()) {
        return Ok(PathBuf::from(dir));
    }
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".config")))
        .ok_or_else(|| anyhow!("neither HOME nor XDG_CONFIG_HOME is set"))?;
    Ok(base.join("osewa"))
}

/// The devices file every host on this machine enrolls into.
pub fn devices_path() -> Result<PathBuf> {
    Ok(config_dir()?.join("devices"))
}

/// Every line of the devices file. A missing file is an empty list; a line
/// that will not parse is skipped, since this is only read to avoid names
/// that are taken (osewa itself refuses the file it cannot read).
pub fn read_devices(path: &Path) -> Result<Vec<DeviceLine>> {
    let bytes = match std::fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error).with_context(|| format!("reading {}", path.display())),
    };
    Ok(String::from_utf8_lossy(&bytes)
        .lines()
        .filter(|line| !line.trim().is_empty())
        .filter_map(|line| serde_json::from_str::<DeviceLine>(line.trim()).ok())
        .collect())
}

/// A prefix is glued to the front of every name, so it must fit beside one.
pub fn validate_prefix(prefix: &str) -> Result<()> {
    if prefix.chars().any(char::is_control) {
        bail!("a device name prefix must be printable");
    }
    if prefix.trim().len() > MAX_PREFIX_BYTES {
        bail!("a device name prefix must be at most {MAX_PREFIX_BYTES} bytes");
    }
    Ok(())
}

/// The name to enroll `key` under: the app's label, behind an optional test
/// prefix, followed by a fingerprint of the key itself. The fingerprint grows
/// when another device already holds the shorter form, so a name is never
/// handed to a key it does not name.
pub fn enrollment_name(
    label: &str,
    key: &str,
    prefix: Option<&str>,
    taken: &[DeviceLine],
) -> Result<String> {
    let bytes = STANDARD.decode(key.trim()).context("device key is not base64")?;
    if bytes.len() != 32 {
        bail!("device key must be the raw 32 bytes of an Ed25519 public key");
    }
    let label = label_without_own_fingerprint(label, &bytes);
    let head = match prefix.map(str::trim).filter(|prefix| !prefix.is_empty()) {
        Some(prefix) => format!("{prefix}{label}"),
        None => label,
    };
    for width in MIN_FINGERPRINT_BYTES..=bytes.len() {
        let suffix = format!("{FINGERPRINT_SEPARATOR}{}", fingerprint(&bytes, width));
        let room = MAX_NAME_BYTES.saturating_sub(suffix.len());
        let candidate = format!("{}{suffix}", truncate(&head, room));
        let clash = taken
            .iter()
            .any(|line| line.name == candidate && !same_key(&line.key, key));
        if !clash {
            return Ok(candidate);
        }
    }
    // Wider than the whole key: only a line naming this very key can clash,
    // and `same_key` has already excused it.
    bail!("no free device name fits {MAX_NAME_BYTES} bytes")
}

/// Compares keys by their bytes, so a differently padded line is still the
/// same device.
pub fn same_key(left: &str, right: &str) -> bool {
    match (STANDARD.decode(left.trim()), STANDARD.decode(right.trim())) {
        (Ok(left), Ok(right)) => left == right,
        _ => left.trim() == right.trim(),
    }
}

fn fingerprint(bytes: &[u8], width: usize) -> String {
    bytes
        .iter()
        .take(width)
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// The label as one line of printable text; the app's own label is untrusted.
fn clean_label(label: &str) -> String {
    // Whitespace stays long enough to collapse into single spaces; every other
    // control character and every invisible one goes.
    let visible: String = label
        .chars()
        .filter(|character| !is_invisible(*character))
        .filter(|character| !character.is_control() || character.is_whitespace())
        .collect();
    let collapsed = visible.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        FALLBACK_LABEL.to_owned()
    } else {
        collapsed
    }
}

/// Characters Unicode files under `Cf` (plus the separators beside them): they
/// draw nothing, but they reorder or hide the text around them, and a device
/// name is something a person reads in osewa's output to tell phones apart.
fn is_invisible(character: char) -> bool {
    matches!(
        character as u32,
        0x00AD
            | 0x061C
            | 0x070F
            | 0x180E
            | 0x200B..=0x200F
            | 0x2028..=0x202E
            | 0x2060..=0x2064
            | 0x2066..=0x206F
            | 0xFEFF
            | 0xFFF9..=0xFFFB
            | 0xE0001
            | 0xE0020..=0xE007F
    )
}

/// Drops a fingerprint this key itself would be given, so a label that
/// already carries one is not given a second.
fn label_without_own_fingerprint(label: &str, bytes: &[u8]) -> String {
    let cleaned = clean_label(label);
    let Some((rest, tail)) = cleaned.rsplit_once(FINGERPRINT_SEPARATOR) else {
        return cleaned;
    };
    let is_hex_prefix = tail.len() >= MIN_FINGERPRINT_BYTES * 2
        && tail.len() % 2 == 0
        && tail.len() <= bytes.len() * 2
        && tail.chars().all(|character| character.is_ascii_hexdigit())
        && fingerprint(bytes, tail.len() / 2) == tail.to_ascii_lowercase();
    if is_hex_prefix && !rest.trim().is_empty() {
        rest.trim().to_owned()
    } else {
        cleaned
    }
}

/// Cuts to `max` bytes without splitting a character or leaving a space.
fn truncate(value: &str, max: usize) -> &str {
    if value.len() <= max {
        return value;
    }
    let mut end = max;
    while end > 0 && !value.is_char_boundary(end) {
        end -= 1;
    }
    value[..end].trim_end()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(byte: u8) -> String {
        STANDARD.encode([byte; 32])
    }

    fn line(name: &str, key: &str) -> DeviceLine {
        DeviceLine { name: name.to_owned(), key: key.to_owned() }
    }

    #[test]
    fn the_name_carries_a_fingerprint_of_the_key_it_enrolls() {
        let named = enrollment_name("Android phone", &key(1), None, &[]).expect("a name");
        assert_eq!(named, "Android phone · 010101", "three key bytes in hex");
    }

    #[test]
    fn two_keys_never_share_a_name_even_with_the_same_label() {
        let mut seen = Vec::new();
        let mut names = Vec::new();
        for byte in 0_u8..64 {
            let enrolled = key(byte);
            let taken: Vec<DeviceLine> = seen.clone();
            let name = enrollment_name("Android phone", &enrolled, None, &taken).expect("a name");
            assert!(!names.contains(&name), "{name} was handed to two keys");
            names.push(name);
            seen.push(line(&format!("irrelevant {byte}"), &enrolled));
        }
        assert_eq!(names.len(), 64);
    }

    #[test]
    fn a_label_that_already_names_another_key_cannot_borrow_its_line() {
        let miguel = key(0xaa);
        let taken = vec![line("Android phone · aaaaaa", &miguel)];
        let test_device = enrollment_name("Android phone · aaaaaa", &key(0xbb), None, &taken)
            .expect("a name");
        assert_ne!(test_device, "Android phone · aaaaaa");
        assert!(test_device.ends_with(" · bbbbbb"), "{test_device}");
    }

    #[test]
    fn a_fingerprint_taken_by_another_key_grows_until_it_is_free() {
        let bytes = |third: u8, rest: u8| {
            STANDARD.encode([1_u8, 1, third].iter().chain([rest; 29].iter()).copied().collect::<Vec<_>>())
        };
        // Both keys start 01 01 02, so six hex characters name them both.
        let taken = vec![line("Android phone · 010102", &bytes(2, 9))];
        let name = enrollment_name("Android phone", &bytes(2, 8), None, &taken).expect("a name");
        assert_eq!(name, "Android phone · 01010208", "one more byte tells them apart");
    }

    #[test]
    fn re_pairing_the_same_key_keeps_its_own_name() {
        let enrolled = key(7);
        let first = enrollment_name("Android phone", &enrolled, None, &[]).expect("a name");
        let taken = vec![line(&first, &enrolled)];
        let again = enrollment_name("Android phone", &enrolled, None, &taken).expect("a name");
        assert_eq!(first, again, "the same device keeps one line");
    }

    #[test]
    fn a_label_already_carrying_this_keys_fingerprint_is_not_given_two() {
        let enrolled = key(0x2f);
        let label = format!("Pixel 8 · {}", fingerprint(&STANDARD.decode(&enrolled).expect("key"), 3));
        let name = enrollment_name(&label, &enrolled, None, &[]).expect("a name");
        assert_eq!(name, "Pixel 8 · 2f2f2f");
    }

    #[test]
    fn a_test_prefix_marks_the_name_and_still_fits_the_bound() {
        let named = enrollment_name("Android phone", &key(3), Some("at-dev-"), &[]).expect("a name");
        assert_eq!(named, "at-dev-Android phone · 030303");

        let long = "Pixel 8 Pro Fold Whatever The Long Marketing Name Is Really Quite Long Indeed";
        let named = enrollment_name(long, &key(3), Some("at-dev-"), &[]).expect("a name");
        assert!(named.len() <= MAX_NAME_BYTES, "{named} is {} bytes", named.len());
        assert!(named.starts_with("at-dev-"), "{named}");
        assert!(named.ends_with(" · 030303"), "{named}");
    }

    #[test]
    fn a_multibyte_label_is_cut_on_a_character_boundary() {
        let label = "Teléfono de Miguel Ángel con un nombre larguísimo que no cabe de ninguna manera";
        let named = enrollment_name(label, &key(3), None, &[]).expect("a name");
        assert!(named.len() <= MAX_NAME_BYTES, "{named} is {} bytes", named.len());
        assert!(named.ends_with(" · 030303"));
        assert!(named.is_char_boundary(named.len() - " · 030303".len()));
    }

    #[test]
    fn an_empty_or_control_only_label_falls_back_instead_of_failing() {
        let named = enrollment_name(" \t\n ", &key(3), None, &[]).expect("a name");
        assert_eq!(named, "device · 030303");

        let named = enrollment_name("", &key(3), Some("at-dev-"), &[]).expect("a name");
        assert_eq!(named, "at-dev-device · 030303", "the app sent no label at all");

        let named = enrollment_name("\u{7}\u{1b}", &key(3), None, &[]).expect("a name");
        assert_eq!(named, "device · 030303", "control characters are not a name");
    }

    #[test]
    fn bidi_and_zero_width_characters_never_reach_the_devices_file() {
        // U+202E reverses the text after it, U+200B draws nothing: a name
        // carrying either reads as a different device in osewa's output.
        let named = enrollment_name("Pixel \u{202e}8\u{200b} Pro\u{feff}", &key(3), None, &[])
            .expect("a name");
        assert_eq!(named, "Pixel 8 Pro · 030303");

        let named = enrollment_name("\u{2066}Android\u{2069} phone\u{00ad}", &key(3), None, &[])
            .expect("a name");
        assert_eq!(named, "Android phone · 030303");

        let named = enrollment_name("\u{202e}", &key(3), None, &[]).expect("a name");
        assert_eq!(named, "device · 030303", "nothing visible left");
    }

    #[test]
    fn prefixes_are_bounded_and_printable() {
        assert!(validate_prefix("at-dev-").is_ok());
        assert!(validate_prefix("").is_ok());
        assert!(validate_prefix("at-dev\n").is_err());
        assert!(validate_prefix(&"x".repeat(MAX_PREFIX_BYTES + 1)).is_err());
    }

    #[test]
    fn devices_lines_round_trip_and_a_missing_file_is_empty() {
        let dir = std::env::temp_dir().join(format!("at-devices-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("temp dir");
        let path = dir.join("devices");

        assert!(read_devices(&path).expect("missing file").is_empty());

        std::fs::write(
            &path,
            "{\"name\":\"Android phone\",\"key\":\"AAAA\"}\n\nnot json\n{\"key\":\"BBBB\"}\n",
        )
        .expect("write");
        let lines = read_devices(&path).expect("read");
        assert_eq!(lines.len(), 2, "blank and broken lines are skipped");
        assert_eq!(lines[0].name, "Android phone");
        assert_eq!(lines[1].name, "", "a line without a name still parses");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_key_with_the_wrong_shape_is_refused() {
        assert!(enrollment_name("Android phone", "short", None, &[]).is_err());
        assert!(same_key(&key(1), &key(1)));
        assert!(!same_key(&key(1), &key(2)));
    }
}
