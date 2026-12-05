//! The models and reasoning efforts a harness can run, as every adapter
//! reports them: a model id, with the provider it goes with for a harness
//! where the choice is both (Hermes, `anthropic · claude-opus-5-5`), and the
//! effort levels the harness takes beside it.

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

/// The reasoning efforts a harness offers beside its model (decision CE).
/// `levels` are the harness's levels for its default model and for any model
/// not named in `by_model`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Efforts {
    pub levels: Vec<String>,
    pub by_model: Vec<ModelEfforts>,
}

/// The efforts one model takes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelEfforts {
    pub model: Model,
    pub levels: Vec<String>,
}

impl Efforts {
    /// Fixed levels shared by every model of the harness.
    pub fn fixed(levels: &[&str]) -> Self {
        Self {
            levels: levels.iter().map(|level| (*level).to_owned()).collect(),
            by_model: Vec::new(),
        }
    }

    /// The levels `model` (or the harness's default model when None) takes.
    pub fn levels_for(&self, model: Option<&Model>) -> &[String] {
        model
            .and_then(|wanted| self.by_model.iter().find(|entry| &entry.model == wanted))
            .map_or(self.levels.as_slice(), |entry| entry.levels.as_slice())
    }

    /// Whether `level` is an effort `model` (or the harness's default) takes.
    pub fn allows(&self, model: Option<&Model>, level: &str) -> bool {
        self.levels_for(model).iter().any(|allowed| allowed == level)
    }
}

/// What a harness's model source reads into: its models, plus per-model
/// efforts when the same source carries them (Codex). `None` keeps
/// [`Adapter::efforts`](crate::Adapter::efforts).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Catalog {
    pub models: Vec<Model>,
    pub efforts: Option<Efforts>,
}

impl Catalog {
    pub fn models_only(models: Vec<Model>) -> Self {
        Self { models, efforts: None }
    }
}

/// A harness's text turned into its catalog, or why it is not a list.
pub type ParseModels = fn(&str) -> Result<Catalog, String>;

/// One line of a session's output: the answer, or None for any other line.
pub type ParseAnswer = fn(&str) -> Option<Result<Catalog, String>>;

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
    /// offers instead (`docs/architecture/HARNESSES.md`).
    NotListed(&'static str),
}

/// Why a harness gave no list of its models.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ModelsError {
    /// The harness has no list the host can read; the reason says what it
    /// offers instead (`docs/architecture/HARNESSES.md`).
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

    #[test]
    fn efforts_resolve_per_model_or_fall_back_to_the_harness_levels() {
        let luna = Model { provider: None, id: "gpt-6-luna".into() };
        let typed = Model { provider: None, id: "gpt-5".into() };
        let efforts = Efforts {
            levels: vec!["low".into(), "high".into(), "ultra".into()],
            by_model: vec![ModelEfforts { model: luna.clone(), levels: vec!["low".into(), "high".into()] }],
        };
        assert!(efforts.allows(None, "ultra"));
        assert!(efforts.allows(Some(&typed), "ultra"), "a model not in by_model takes the harness levels");
        assert!(efforts.allows(Some(&luna), "high"));
        assert!(!efforts.allows(Some(&luna), "ultra"), "by_model narrows that model's levels");
    }
}
