//! The models a harness can run, as every adapter reports them: a model id,
//! with the provider it goes with for a harness where the choice is both
//! (Hermes, `anthropic · claude-opus-5-5`).

use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct Model {
    pub provider: Option<String>,
    pub id: String,
}

impl fmt::Display for Model {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.provider {
            Some(provider) => write!(f, "{provider} · {}", self.id),
            None => f.write_str(&self.id),
        }
    }
}

/// Why a harness gave no list of its models.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ModelsError {
    /// The host does not read this harness's models yet; the reason says
    /// what the harness offers instead (`docs/HARNESSES.md`).
    NotListed(&'static str),
    /// Where the list should be, nothing readable was: a missing or corrupt
    /// file, or an empty one.
    Unreadable(String),
}

impl fmt::Display for ModelsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotListed(why) => write!(f, "not listed yet: {why}"),
            Self::Unreadable(why) => f.write_str(why),
        }
    }
}

impl std::error::Error for ModelsError {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_model_reads_with_its_provider_when_it_has_one() {
        let hermes = Model { provider: Some("anthropic".into()), id: "claude-opus-5-5".into() };
        assert_eq!(hermes.to_string(), "anthropic · claude-opus-5-5");
        assert_eq!(Model { provider: None, id: "gpt-6.2-sol".into() }.to_string(), "gpt-6.2-sol");
    }
}
