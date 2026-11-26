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

/// A harness's text turned into its models, or why it is not a list.
pub type ParseModels = fn(&str) -> Result<Vec<Model>, String>;

/// One line of a session's output: the answer, or None for any other line.
pub type ParseAnswer = fn(&str) -> Option<Result<Vec<Model>, String>>;

/// Where a harness keeps its list of models and how it reads into
/// [`Model`]s. The adapter only names the source and parses what it gave;
/// the host runs it (with a timeout, in the user's home) and caches it.
#[derive(Debug, Clone, Copy)]
pub enum ModelsRead {
    /// A file under the user's home, `path` relative to it.
    File { path: &'static str, parse: ParseModels },
    /// A command whose standard output is the list.
    Command { argv: &'static [&'static str], parse: ParseModels },
    /// A process that is sent `request` as one line on its standard input and
    /// answers on its standard output, one message per line. `parse` is
    /// given each line until it says it is the answer.
    Session { argv: &'static [&'static str], request: &'static str, parse: ParseAnswer },
    /// The harness has no list the host can read; the reason says what it
    /// offers instead (`docs/HARNESSES.md`).
    NotListed(&'static str),
}

/// Why a harness gave no list of its models.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ModelsError {
    /// The harness has no list the host can read; the reason says what it
    /// offers instead (`docs/HARNESSES.md`).
    NotListed(&'static str),
    /// Where the list should be, nothing readable was: a missing or corrupt
    /// file, a command that failed or timed out, or an empty list.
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
