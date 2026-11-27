//! The OSC 7501 record a driver writes to its terminal so core reads its state.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OscState {
    Idle,
    Working,
    Blocked,
    Error,
}

impl OscState {
    fn word(self) -> &'static str {
        match self {
            Self::Idle => "idle",
            Self::Working => "working",
            Self::Blocked => "blocked",
            Self::Error => "error",
        }
    }
}

/// Core drops a root record whose `app` holds a `/`, and files a record that
/// carries an `id` under that id instead of the terminal's status. So the app
/// is written without `/` (`redil-agent-hermes`, which `hc::agent_of` still
/// matches) and no id is written at all.
fn clean(value: &str) -> String {
    value.chars().filter(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-')).collect()
}

pub fn record(state: OscState, app: &str, kind: Option<&str>) -> String {
    let mut body = format!("state={}", state.word());
    if let Some(kind) = kind.map(clean).filter(|kind| !kind.is_empty()) {
        body.push_str(&format!(":kind={kind}"));
    }
    body.push_str(&format!(":app={}", clean(app)));
    format!("\x1b]7501;{body}\x1b\\")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn working_record() {
        assert_eq!(
            record(OscState::Working, "redil-agent-hermes", None),
            "\x1b]7501;state=working:app=redil-agent-hermes\x1b\\"
        );
    }

    #[test]
    fn blocked_carries_kind() {
        let out = record(OscState::Blocked, "redil-agent-hermes", Some("permission"));
        assert!(out.contains("state=blocked") && out.contains("kind=permission"));
        assert!(record(OscState::Error, "x", None).contains("state=error"));
    }

    #[test]
    fn unsafe_bytes_are_dropped() {
        let out = record(OscState::Blocked, "a:b\x1b\x07/c", Some("k:\x1b\x07x"));
        let body = out.strip_prefix("\x1b]7501;").and_then(|o| o.strip_suffix("\x1b\\")).unwrap_or("");
        assert_eq!(body, "state=blocked:kind=kx:app=abc");
    }
}
