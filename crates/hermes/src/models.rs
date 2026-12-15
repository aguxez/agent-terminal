//! The models Hermes can run. Hermes has no list command; its model picker
//! caches each provider's list in `~/.hermes/provider_models_cache.json`
//! (an internal file), and a Hermes model goes with its provider.

use std::collections::BTreeMap;

use at_harness::launch::YamlEdit;
use at_harness::models::{Catalog, Efforts, Model, ModelsRead};
use serde_json::Value;

/// Where Hermes keeps its picker's lists, under the user's home.
pub const CACHE: &str = ".hermes/provider_models_cache.json";

/// What `hermes --help` names under `--reasoning LEVEL`.
pub const EFFORTS: [&str; 8] = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"];

pub const READ: ModelsRead = ModelsRead::File { path: CACHE, parse };

/// `{ "<provider>": { "models": ["<id>", ...], ... }, ... }` as provider and
/// model pairs, providers in name order and each provider's models in the
/// picker's order. Everything else in an entry (when it was read, a
/// fingerprint of the credentials) is not the host's.
pub fn parse(text: &str) -> Result<Catalog, String> {
    let providers: BTreeMap<String, Value> =
        serde_json::from_str(text).map_err(|error| format!("not a provider cache: {error}"))?;
    let mut models = Vec::new();
    for (provider, entry) in providers {
        let Some(ids) = entry.get("models").and_then(Value::as_array) else {
            return Err(format!("{provider} has no model list"));
        };
        for id in ids {
            let id = id.as_str().map(str::trim).filter(|id| !id.is_empty());
            let Some(id) = id else { return Err(format!("{provider} lists a model that is not a name")) };
            models.push(Model { provider: Some(provider.clone()), id: id.to_owned() });
        }
    }
    if models.is_empty() {
        return Err("no provider lists a model".to_owned());
    }
    Ok(Catalog::models_only(models))
}

/// `--provider <p> -m <id>`: the provider first, since a model id alone can
/// name a model on another provider.
pub fn args(model: &Model) -> Vec<String> {
    let mut args = Vec::new();
    if let Some(provider) = &model.provider {
        args.extend(["--provider".to_owned(), provider.clone()]);
    }
    args.extend(["-m".to_owned(), model.id.clone()]);
    args
}

/// `<provider>:<id>`, as `hermes acp` lists its models: a bare id stays on the
/// session's current provider. An id may hold colons of its own (`qwen:7b`).
pub fn acp_id(model: &Model) -> String {
    match &model.provider {
        Some(provider) if !model.id.strip_prefix(provider.as_str()).is_some_and(|rest| rest.starts_with(':')) => {
            format!("{provider}:{}", model.id)
        }
        _ => model.id.clone(),
    }
}

pub fn efforts() -> Efforts {
    Efforts::fixed(&EFFORTS)
}

/// None: `hermes --tui` refuses `--reasoning` ("Unsupported --tui options",
/// exit 2, no session) and `hermes acp` drops it, so every launch the host
/// makes takes its effort from [`effort_edits`] in its own home's `config.yaml`.
pub fn effort_args(_level: &str) -> Vec<String> {
    Vec::new()
}

/// The TUI and `hermes acp` both read `agent.reasoning_effort` (after
/// `agent.reasoning_overrides`) from `$HERMES_HOME/config.yaml`. These edits
/// put `level` into a launch's own `config.yaml` and clear per-model
/// overrides so the chosen effort wins.
pub fn effort_edits(level: &str) -> Vec<YamlEdit> {
    vec![
        YamlEdit {
            top: "agent".into(),
            key: "reasoning_effort".into(),
            lines: vec![format!("  reasoning_effort: {level}")],
            replace: true,
        },
        YamlEdit {
            top: "agent".into(),
            key: "reasoning_overrides".into(),
            lines: vec!["  reasoning_overrides: {}".into()],
            replace: true,
        },
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    const FIXTURE: &str = include_str!("../tests/fixtures/provider-models-cache.json");

    fn model(provider: &str, id: &str) -> Model {
        Model { provider: Some(provider.into()), id: id.into() }
    }

    #[test]
    fn the_picker_cache_is_provider_and_model_pairs() {
        let catalog = parse(FIXTURE).expect("the captured cache parses");
        assert_eq!(catalog.efforts, None);
        let models = catalog.models;
        assert_eq!(models.len(), 9);
        assert_eq!(models[0], model("anthropic", "claude-opus-4-5-20251101"));
        assert_eq!(models[3], model("copilot", "claude-fable-5.1"), "providers in name order");
        assert_eq!(models[8], model("opencode-go", "glm-5.3"), "each provider's models in the picker's order");
    }

    #[test]
    fn a_corrupt_or_empty_cache_says_why() {
        assert!(parse("{").is_err());
        assert!(parse("[]").is_err());
        assert_eq!(parse("{}"), Err("no provider lists a model".to_owned()));
        assert_eq!(parse(r#"{"anthropic":{"at":1}}"#), Err("anthropic has no model list".to_owned()));
        assert_eq!(parse(r#"{"anthropic":{"models":[3]}}"#), Err("anthropic lists a model that is not a name".to_owned()));
    }

    #[test]
    fn a_model_starts_hermes_with_its_provider() {
        assert_eq!(args(&model("anthropic", "claude-opus-5-5")), ["--provider", "anthropic", "-m", "claude-opus-5-5"]);
        assert_eq!(args(&Model { provider: None, id: "claude-opus-5-5".into() }), ["-m", "claude-opus-5-5"]);
    }

    #[test]
    fn hermes_acp_names_a_model_with_its_provider() {
        assert_eq!(acp_id(&model("opencode-go", "deepseek-v4.1-flash")), "opencode-go:deepseek-v4.1-flash");
        assert_eq!(acp_id(&model("opencode-go", "opencode-go:glm-5.3")), "opencode-go:glm-5.3");
        assert_eq!(acp_id(&model("ollama", "qwen:7b")), "ollama:qwen:7b");
        assert_eq!(acp_id(&Model { provider: None, id: "claude-opus-5-5".into() }), "claude-opus-5-5");
    }

    #[test]
    fn hermes_efforts_and_config_edits_match_its_cli_and_acp_reader() {
        assert_eq!(efforts().levels, ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]);
        assert!(efforts().by_model.is_empty());
        assert!(effort_args("xhigh").is_empty(), "the TUI refuses --reasoning");
        let base = "agent:\n  max_turns: 40\n  reasoning_effort: low\n  reasoning_overrides:\n    claude-opus-5-5:\n      effort: max\napprovals:\n  mode: smart\n";
        let merged = at_harness::launch::Merge::Yaml(effort_edits("high")).apply(base);
        assert_eq!(merged, "agent:\n  max_turns: 40\n  reasoning_effort: high\n  reasoning_overrides: {}\napprovals:\n  mode: smart\n");
    }
}
