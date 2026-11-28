//! The models and per-model reasoning efforts Codex can run, from
//! `~/.codex/models_cache.json`: JSON
//! `{"models":[{"slug","display_name","visibility","priority","supported_reasoning_levels":[{"effort",...}],...}]}`.
//! A model is offered by its slug, which `--model` takes, when its `visibility`
//! is `list` (the others are internal), in `priority` order, and its reasoning
//! levels come from `supported_reasoning_levels[].effort` in the same pass.

use at_harness::models::{Catalog, Efforts, Model, ModelEfforts, ModelsRead};
use serde_json::Value;

pub const CACHE: &str = ".codex/models_cache.json";

/// Codex's levels for its default model when the cache has not been read yet.
pub const EFFORTS: [&str; 6] = ["low", "medium", "high", "xhigh", "max", "ultra"];

pub const READ: ModelsRead = ModelsRead::File { path: CACHE, parse };

pub fn efforts() -> Efforts {
    Efforts::fixed(&EFFORTS)
}

pub fn effort_args(level: &str) -> Vec<String> {
    vec!["-c".to_owned(), format!("model_reasoning_effort=\"{level}\"")]
}

pub fn parse(text: &str) -> Result<Catalog, String> {
    let catalog: Value = serde_json::from_str(text).map_err(|error| format!("not a model catalog: {error}"))?;
    let listed = catalog.get("models").and_then(Value::as_array).ok_or("the catalog has no models")?;
    let mut pickable: Vec<(i64, &str, Vec<String>)> = listed
        .iter()
        .filter(|model| model.get("visibility").and_then(Value::as_str) == Some("list"))
        .filter_map(|model| {
            let slug = model.get("slug")?.as_str()?.trim();
            let priority = model.get("priority").and_then(Value::as_i64).unwrap_or(i64::MAX);
            let levels = reasoning_levels(model);
            (!slug.is_empty()).then_some((priority, slug, levels))
        })
        .collect();
    pickable.sort_by_key(|(priority, _, _)| *priority);
    if pickable.is_empty() {
        return Err("the catalog lists no model to pick".to_owned());
    }
    let default_levels = pickable
        .iter()
        .find_map(|(_, _, levels)| (!levels.is_empty()).then(|| levels.clone()))
        .unwrap_or_else(|| EFFORTS.iter().map(|level| (*level).to_owned()).collect());
    let mut models = Vec::with_capacity(pickable.len());
    let mut by_model = Vec::new();
    for (_, slug, levels) in pickable {
        let model = Model { provider: None, id: slug.to_owned() };
        if !levels.is_empty() {
            by_model.push(ModelEfforts { model: model.clone(), levels });
        }
        models.push(model);
    }
    Ok(Catalog { models, efforts: Some(Efforts { levels: default_levels, by_model }) })
}

fn reasoning_levels(model: &Value) -> Vec<String> {
    model
        .get("supported_reasoning_levels")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|entry| entry.get("effort")?.as_str())
        .map(str::trim)
        .filter(|level| !level.is_empty())
        .map(str::to_owned)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const CACHE_FIXTURE: &str = include_str!("../tests/fixtures/models-cache.json");
    const DEBUG_FIXTURE: &str = include_str!("../tests/fixtures/debug-models.json");

    #[test]
    fn the_cache_offers_listed_models_by_priority_and_per_model_efforts() {
        let catalog = parse(CACHE_FIXTURE).expect("the captured cache parses");
        let ids: Vec<&str> = catalog.models.iter().map(|model| model.id.as_str()).collect();
        assert_eq!(ids, ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6.1-sol", "gpt-6-luna"], "hidden models and the file's order do not count");
        let read_efforts = catalog.efforts.expect("efforts read in the same pass");
        assert_eq!(read_efforts.levels, ["low", "medium", "high", "xhigh", "max", "ultra"]);
        let sol = Model { provider: None, id: "gpt-6.2-sol".into() };
        let luna = Model { provider: None, id: "gpt-6-luna".into() };
        assert_eq!(read_efforts.levels_for(Some(&sol)), ["low", "medium", "high", "xhigh", "max", "ultra"]);
        assert_eq!(read_efforts.levels_for(Some(&luna)), ["low", "medium", "high", "xhigh", "max"]);
        assert!(!read_efforts.allows(Some(&luna), "ultra"));
    }

    #[test]
    fn a_catalog_without_reasoning_levels_falls_back_to_codexs_defaults() {
        let catalog = parse(DEBUG_FIXTURE).expect("trimmed catalog parses");
        let ids: Vec<String> = catalog.models.into_iter().map(|model| model.id).collect();
        assert_eq!(ids, ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6.1-sol"]);
        let read_efforts = catalog.efforts.expect("efforts");
        assert_eq!(read_efforts.levels, EFFORTS);
        assert!(read_efforts.by_model.is_empty());
    }

    #[test]
    fn effort_args_pass_a_config_override() {
        assert_eq!(effort_args("xhigh"), ["-c", "model_reasoning_effort=\"xhigh\""]);
    }

    #[test]
    fn a_catalog_that_is_not_one_says_why() {
        assert!(parse("Error: not logged in").unwrap_err().starts_with("not a model catalog"));
        assert_eq!(parse("{}"), Err("the catalog has no models".to_owned()));
        assert_eq!(parse(r#"{"models":[{"slug":"x","visibility":"hide","priority":1}]}"#), Err("the catalog lists no model to pick".to_owned()));
    }
}
