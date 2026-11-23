//! The models Hermes can run. Hermes has no list command; its model picker
//! caches each provider's list in `~/.hermes/provider_models_cache.json`
//! (an internal file), and a Hermes model goes with its provider.

use std::collections::BTreeMap;
use std::path::Path;

use at_harness::models::{Model, ModelsError};
use serde_json::Value;

/// Where Hermes keeps its picker's lists, under the user's home.
pub const CACHE: &str = ".hermes/provider_models_cache.json";

/// The cache under `home`, read as provider and model pairs.
pub fn read(home: &Path) -> Result<Vec<Model>, ModelsError> {
    let path = home.join(CACHE);
    let text = std::fs::read_to_string(&path)
        .map_err(|error| ModelsError::Unreadable(format!("reading {}: {error}", path.display())))?;
    parse(&text).map_err(|why| ModelsError::Unreadable(format!("{}: {why}", path.display())))
}

/// `{ "<provider>": { "models": ["<id>", ...], ... }, ... }` as provider and
/// model pairs, providers in name order and each provider's models in the
/// picker's order. Everything else in an entry (when it was read, a
/// fingerprint of the credentials) is not the host's.
pub fn parse(text: &str) -> Result<Vec<Model>, String> {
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
    Ok(models)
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

#[cfg(test)]
mod tests {
    use super::*;

    const FIXTURE: &str = include_str!("../tests/fixtures/provider-models-cache.json");

    fn model(provider: &str, id: &str) -> Model {
        Model { provider: Some(provider.into()), id: id.into() }
    }

    #[test]
    fn the_picker_cache_is_provider_and_model_pairs() {
        let models = parse(FIXTURE).expect("the captured cache parses");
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
    fn a_missing_cache_is_unreadable_and_names_the_file() {
        let home = std::env::temp_dir().join("at-hermes-models-nowhere");
        match read(&home) {
            Err(ModelsError::Unreadable(why)) => assert!(why.contains("provider_models_cache.json"), "{why}"),
            other => panic!("expected an unreadable cache, got {other:?}"),
        }
    }

    #[test]
    fn a_model_starts_hermes_with_its_provider() {
        assert_eq!(args(&model("anthropic", "claude-opus-5-5")), ["--provider", "anthropic", "-m", "claude-opus-5-5"]);
        assert_eq!(args(&Model { provider: None, id: "claude-opus-5-5".into() }), ["-m", "claude-opus-5-5"]);
    }
}
