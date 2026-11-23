//! The agents config: the harness and model the host starts each role on,
//! and the model lists it offers when a harness gives none (goal-threads
//! plan, phase 2; Decided 1 and 3). A TOML file named by `--agents-config`;
//! without one the host starts agents exactly as it always did.
//!
//! ```toml
//! [worker]
//! harness = "hermes"
//! model = { provider = "anthropic", id = "claude-sonnet-5-5" }
//!
//! [harness.hermes]
//! models = [{ provider = "anthropic", id = "claude-opus-5-5" }]
//! ```

use std::collections::BTreeMap;
use std::path::Path;

use anyhow::{Context, Result};
use at_harness::models::{Model, ModelsError};
use at_harness::Adapter;
use serde::Deserialize;

/// What one role starts on: a harness the host knows, and a model, or the
/// harness's own default without one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Role {
    pub harness: String,
    pub model: Option<Model>,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct AgentsConfig {
    /// Read now, used once leads start per goal (phase 3).
    pub lead: Option<Role>,
    pub worker: Option<Role>,
    /// Per harness, the models to offer when the harness lists none.
    pub fallback: BTreeMap<String, Vec<Model>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FileShape {
    lead: Option<RoleShape>,
    worker: Option<RoleShape>,
    #[serde(default)]
    harness: BTreeMap<String, HarnessShape>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RoleShape {
    harness: String,
    model: Option<ModelShape>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ModelShape {
    provider: Option<String>,
    id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HarnessShape {
    #[serde(default)]
    models: Vec<ModelShape>,
}

/// The config at `path`; a file that does not say what it should is an
/// error naming the field.
pub fn load(path: &Path) -> Result<AgentsConfig> {
    let text = std::fs::read_to_string(path).with_context(|| format!("reading the agents config {}", path.display()))?;
    parse(&text).map_err(|why| anyhow::anyhow!("agents config {}: {why}", path.display()))
}

pub fn parse(text: &str) -> Result<AgentsConfig, String> {
    let shape: FileShape = toml::from_str(text).map_err(|error| error.message().to_owned() + &at_line(text, &error))?;
    let mut fallback = BTreeMap::new();
    for (harness, listed) in shape.harness {
        known(&harness, &format!("harness.{harness}"))?;
        let models = listed
            .models
            .into_iter()
            .enumerate()
            .map(|(index, model)| model_of(model, &format!("harness.{harness}.models[{index}]")))
            .collect::<Result<Vec<_>, _>>()?;
        fallback.insert(harness, models);
    }
    Ok(AgentsConfig {
        lead: shape.lead.map(|role| role_of(role, "lead")).transpose()?,
        worker: shape.worker.map(|role| role_of(role, "worker")).transpose()?,
        fallback,
    })
}

fn at_line(text: &str, error: &toml::de::Error) -> String {
    error
        .span()
        .map(|span| format!(" (line {})", text.as_bytes()[..span.start.min(text.len())].iter().filter(|byte| **byte == b'\n').count() + 1))
        .unwrap_or_default()
}

fn role_of(role: RoleShape, field: &str) -> Result<Role, String> {
    let harness = role.harness.trim().to_owned();
    known(&harness, &format!("{field}.harness"))?;
    let model = role.model.map(|model| model_of(model, &format!("{field}.model"))).transpose()?;
    Ok(Role { harness, model })
}

fn model_of(model: ModelShape, field: &str) -> Result<Model, String> {
    let id = model.id.trim();
    if id.is_empty() {
        return Err(format!("{field}.id is empty"));
    }
    let provider = match model.provider.as_deref().map(str::trim) {
        Some("") => return Err(format!("{field}.provider is empty")),
        provider => provider.map(str::to_owned),
    };
    Ok(Model { provider, id: id.to_owned() })
}

fn known(harness: &str, field: &str) -> Result<(), String> {
    if crate::adapters::by_agent(harness).is_some() {
        return Ok(());
    }
    let kinds: Vec<&str> = crate::adapters::ALL.iter().map(|adapter| adapter.agent()).collect();
    Err(format!("{field}: `{harness}` is not a harness this host starts ({})", kinds.join(", ")))
}

/// Where a list of models came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Source {
    Harness,
    Config,
    /// Neither gave one.
    Nothing,
}

/// The models the host would offer for one harness, and why the harness's
/// own list was not used when it was not.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Offer {
    pub models: Vec<Model>,
    pub source: Source,
    pub failed: Option<ModelsError>,
}

/// The harness's own list, else the config's for it.
pub fn offer(adapter: &dyn Adapter, home: &Path, config: Option<&AgentsConfig>) -> Offer {
    match adapter.models(home) {
        Ok(models) => Offer { models, source: Source::Harness, failed: None },
        Err(failed) => match config.and_then(|config| config.fallback.get(adapter.agent())).filter(|models| !models.is_empty()) {
            Some(models) => Offer { models: models.clone(), source: Source::Config, failed: Some(failed) },
            None => Offer { models: Vec::new(), source: Source::Nothing, failed: Some(failed) },
        },
    }
}

/// One offer as a log line: how many models, from where, and why the
/// harness's own list was not used.
pub fn summary(offer: &Offer) -> String {
    let count = offer.models.len();
    match (&offer.source, &offer.failed) {
        (Source::Harness, _) => format!("{count} from the harness"),
        (Source::Config, Some(failed)) => format!("{count} from the agents config ({failed})"),
        (Source::Config, None) => format!("{count} from the agents config"),
        (Source::Nothing, Some(failed)) => format!("none ({failed})"),
        (Source::Nothing, None) => "none".to_owned(),
    }
}

/// Every adapter's offer, in the launchers' order.
pub fn offers(home: &Path, config: Option<&AgentsConfig>) -> Vec<(&'static str, Offer)> {
    crate::adapters::ALL.iter().map(|adapter| (adapter.agent(), offer(*adapter, home, config))).collect()
}

/// The labels of a ready task that the configured worker overrules: a
/// `agent=` or `model=` that disagrees with it is ignored (Decided 4). Each
/// comes back as `key=value` for the log.
pub fn overruled(labels: &BTreeMap<String, String>, worker: &Role) -> Vec<String> {
    let mut overruled = Vec::new();
    if let Some(kind) = crate::board::wanted_kind(labels).filter(|kind| *kind != worker.harness) {
        overruled.push(format!("{}={kind}", crate::board::KIND_LABEL));
    }
    let asked = labels.get(MODEL_LABEL).map(|model| model.trim()).filter(|model| !model.is_empty());
    if let Some(model) = asked.filter(|model| worker.model.as_ref().is_none_or(|configured| configured.id != *model)) {
        overruled.push(format!("{MODEL_LABEL}={model}"));
    }
    overruled
}

/// The kind a ready task asks for, and the labels the configured worker
/// overrules: with a worker configured, an `agent=` that disagrees asks for
/// nothing, so the doorbell does not hold the task for a harness no worker
/// will run. Without one, the label as it always was.
pub fn wanted(labels: &BTreeMap<String, String>, worker: Option<&Role>) -> (Option<String>, Vec<String>) {
    let kind = crate::board::wanted_kind(labels);
    match worker {
        Some(worker) => (kind.filter(|kind| *kind == worker.harness), overruled(labels, worker)),
        None => (kind, Vec::new()),
    }
}

/// The board task label a lead might use to ask for a model.
pub const MODEL_LABEL: &str = "model";

#[cfg(test)]
mod tests {
    use super::*;

    fn model(provider: &str, id: &str) -> Model {
        Model { provider: Some(provider.into()), id: id.into() }
    }

    const FULL: &str = r#"
[lead]
harness = "hermes"
model = { provider = "anthropic", id = "claude-opus-5-5" }

[worker]
harness = "hermes"
model = { provider = "anthropic", id = "claude-sonnet-5-5" }

[harness.codex]
models = [{ id = "gpt-6.2-sol" }]

[harness.hermes]
models = [{ provider = "anthropic", id = "claude-opus-5-5" }, { provider = "copilot", id = "claude-fable-5" }]
"#;

    #[test]
    fn a_config_names_each_role_and_the_fallback_lists() {
        let config = parse(FULL).expect("the config parses");
        assert_eq!(config.lead, Some(Role { harness: "hermes".into(), model: Some(model("anthropic", "claude-opus-5-5")) }));
        assert_eq!(config.worker, Some(Role { harness: "hermes".into(), model: Some(model("anthropic", "claude-sonnet-5-5")) }));
        assert_eq!(config.fallback["codex"], vec![Model { provider: None, id: "gpt-6.2-sol".into() }]);
        assert_eq!(config.fallback["hermes"].len(), 2);
        assert_eq!(parse("").expect("an empty file is no config"), AgentsConfig::default());
        let bare = parse("[worker]\nharness = \"codex\"\n").expect("a model is optional");
        assert_eq!(bare.worker, Some(Role { harness: "codex".into(), model: None }));
    }

    #[test]
    fn a_bad_config_names_the_field() {
        let error = |text: &str| parse(text).expect_err("refused");
        assert!(error("[worker]\nharness = \"bash\"\n").starts_with("worker.harness: `bash` is not a harness this host starts (hermes, claude, codex, agy)"));
        assert_eq!(error("[lead]\nharness = \"hermes\"\nmodel = { id = \" \" }\n"), "lead.model.id is empty");
        assert_eq!(error("[worker]\nharness = \"hermes\"\nmodel = { provider = \"\", id = \"x\" }\n"), "worker.model.provider is empty");
        assert!(error("[harness.vim]\nmodels = []\n").starts_with("harness.vim: `vim` is not a harness"));
        assert!(error("[harness.hermes]\nmodels = [{ provider = \"a\" }]\n").contains("missing field `id`"));
        let unknown = error("[worker]\nharness = \"hermes\"\nmodle = \"x\"\n");
        assert!(unknown.contains("unknown field `modle`") && unknown.contains("line 3"), "{unknown}");
        assert!(error("[worker]\n").contains("missing field `harness`"));
    }

    #[test]
    fn a_missing_config_file_is_a_startup_error_naming_it() {
        let path = std::env::temp_dir().join("at-host-no-agents-config.toml");
        let error = load(&path).expect_err("no file");
        assert!(format!("{error:#}").contains("at-host-no-agents-config.toml"), "{error:#}");
    }

    #[test]
    fn the_offer_is_the_harness_list_else_the_configs_with_the_reason() {
        let hermes = crate::adapters::by_agent("hermes").expect("hermes");
        let codex = crate::adapters::by_agent("codex").expect("codex");
        let claude = crate::adapters::by_agent("claude").expect("claude");
        let config = parse(FULL).expect("the config parses");

        let home = std::env::temp_dir().join("at-host-offer-home");
        let cache = home.join(HERMES_CACHE);
        std::fs::create_dir_all(cache.parent().expect("a folder")).expect("the folder");
        std::fs::write(&cache, r#"{"anthropic":{"models":["claude-haiku-5-5"]}}"#).expect("the cache");
        let listed = offer(hermes, &home, Some(&config));
        assert_eq!(listed, Offer { models: vec![model("anthropic", "claude-haiku-5-5")], source: Source::Harness, failed: None });

        std::fs::write(&cache, "{ corrupt").expect("the cache");
        let fallen = offer(hermes, &home, Some(&config));
        assert_eq!(fallen.source, Source::Config);
        assert_eq!(fallen.models, config.fallback["hermes"]);
        assert!(matches!(&fallen.failed, Some(ModelsError::Unreadable(why)) if why.contains("not a provider cache")), "{fallen:?}");

        std::fs::remove_file(&cache).expect("no cache");
        let missing = offer(hermes, &home, None);
        assert_eq!(missing.source, Source::Nothing);
        assert!(matches!(missing.failed, Some(ModelsError::Unreadable(_))));

        let unlisted = offer(codex, &home, Some(&config));
        assert_eq!((unlisted.source, unlisted.models.len()), (Source::Config, 1));
        assert!(matches!(unlisted.failed, Some(ModelsError::NotListed(_))));
        assert_eq!(offer(claude, &home, Some(&config)).source, Source::Nothing, "no list from Claude Code or the config");
        assert!(summary(&unlisted).starts_with("1 from the agents config (not listed yet: `codex debug models`"), "{}", summary(&unlisted));
        assert_eq!(summary(&listed), "1 from the harness");
        assert_eq!(offers(&home, Some(&config)).iter().map(|(kind, _)| *kind).collect::<Vec<_>>(), ["hermes", "claude", "codex", "agy"]);
        std::fs::remove_dir_all(&home).expect("clean up");
    }

    /// Where Hermes's adapter reads its picker's cache under a home.
    const HERMES_CACHE: &str = ".hermes/provider_models_cache.json";

    #[test]
    fn a_task_label_that_disagrees_with_the_worker_is_overruled() {
        let worker = Role { harness: "hermes".into(), model: Some(model("anthropic", "claude-sonnet-5-5")) };
        let labels = |pairs: &[(&str, &str)]| pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect::<BTreeMap<_, _>>();
        assert_eq!(overruled(&labels(&[("agent", "codex"), ("model", "gpt-6.2-sol")]), &worker), ["agent=codex", "model=gpt-6.2-sol"]);
        assert!(overruled(&labels(&[("agent", "hermes"), ("model", "claude-sonnet-5-5")]), &worker).is_empty(), "agreeing labels stay quiet");
        assert!(overruled(&labels(&[]), &worker).is_empty());
        assert_eq!(
            wanted(&labels(&[("agent", "codex")]), Some(&worker)),
            (None, vec!["agent=codex".to_owned()]),
            "a disagreeing label asks for nothing"
        );
        assert_eq!(wanted(&labels(&[("agent", "hermes")]), Some(&worker)), (Some("hermes".to_owned()), Vec::new()));
        assert_eq!(wanted(&labels(&[("agent", "codex")]), None), (Some("codex".to_owned()), Vec::new()), "no config, as before");
        let no_model = Role { harness: "hermes".into(), model: None };
        assert_eq!(overruled(&labels(&[("model", "x")]), &no_model), ["model=x"], "the harness's default is the configured model");
    }
}
