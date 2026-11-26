//! The models Codex can run, from `codex debug models`: JSON
//! `{"models":[{"slug","display_name","visibility","priority",...}]}`. A model
//! is offered by its slug, which `--model` takes, when its `visibility` is
//! `list` (the others are internal), in `priority` order.

use at_harness::models::{Model, ModelsRead};
use serde_json::Value;

pub const READ: ModelsRead = ModelsRead::Command { argv: &["codex", "debug", "models"], parse };

pub fn parse(text: &str) -> Result<Vec<Model>, String> {
    let catalog: Value = serde_json::from_str(text).map_err(|error| format!("not a model catalog: {error}"))?;
    let listed = catalog.get("models").and_then(Value::as_array).ok_or("the catalog has no models")?;
    let mut pickable: Vec<(i64, &str)> = listed
        .iter()
        .filter(|model| model.get("visibility").and_then(Value::as_str) == Some("list"))
        .filter_map(|model| {
            let slug = model.get("slug")?.as_str()?.trim();
            let priority = model.get("priority").and_then(Value::as_i64).unwrap_or(i64::MAX);
            (!slug.is_empty()).then_some((priority, slug))
        })
        .collect();
    pickable.sort_by_key(|(priority, _)| *priority);
    if pickable.is_empty() {
        return Err("the catalog lists no model to pick".to_owned());
    }
    Ok(pickable.into_iter().map(|(_, slug)| Model { provider: None, id: slug.to_owned() }).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    const FIXTURE: &str = include_str!("../tests/fixtures/debug-models.json");

    #[test]
    fn the_catalog_offers_its_listed_models_by_priority() {
        let ids: Vec<String> = parse(FIXTURE).expect("the captured catalog parses").into_iter().map(|model| model.id).collect();
        assert_eq!(ids, ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6.1-sol"], "hidden models and the file's order do not count");
    }

    #[test]
    fn a_catalog_that_is_not_one_says_why() {
        assert!(parse("Error: not logged in").unwrap_err().starts_with("not a model catalog"));
        assert_eq!(parse("{}"), Err("the catalog has no models".to_owned()));
        assert_eq!(parse(r#"{"models":[{"slug":"x","visibility":"hide","priority":1}]}"#), Err("the catalog lists no model to pick".to_owned()));
    }
}
