//! The models Claude Code can run: the `models` array of the SDK `initialize`
//! answer the host already asks for the slash list (`commands.rs`). A model is
//! offered by its `value`, the alias or full name `--model` takes.

use at_harness::models::{Catalog, Efforts, Model, ModelsRead};
use serde_json::Value;

use crate::commands::{CATALOG_ARGV, CATALOG_REQUEST};

pub const READ: ModelsRead = ModelsRead::Session { argv: &CATALOG_ARGV, request: CATALOG_REQUEST, parse: from_line };

/// What `claude --help` names when an older Claude Code answers without `models`.
const ALIASES: [&str; 4] = ["fable", "opus", "sonnet", "haiku"];

/// What `claude --help` names under `--effort <level>`.
pub const EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

pub fn efforts() -> Efforts {
    Efforts::fixed(&EFFORTS)
}

/// The models from one line of Claude's output; None for any other line.
/// `default` is the harness's own choice, which the phone already offers as
/// `harness default`, so it is left out.
fn from_line(line: &str) -> Option<Result<Catalog, String>> {
    let message: Value = serde_json::from_str(line.trim()).ok()?;
    if message.get("type").and_then(Value::as_str) != Some("control_response") {
        return None;
    }
    let answer = message.get("response")?.get("response")?;
    let Some(listed) = answer.get("models").and_then(Value::as_array) else {
        return Some(Ok(Catalog::models_only(
            ALIASES.iter().map(|alias| Model { provider: None, id: (*alias).to_owned() }).collect(),
        )));
    };
    let models: Vec<Model> = listed
        .iter()
        .filter_map(|model| model.get("value")?.as_str())
        .map(str::trim)
        .filter(|id| !id.is_empty() && *id != "default")
        .map(|id| Model { provider: None, id: id.to_owned() })
        .collect();
    Some(if models.is_empty() { Err("the initialize answer lists no model".to_owned()) } else { Ok(Catalog::models_only(models)) })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn model(id: &str) -> Model {
        Model { provider: None, id: id.into() }
    }

    #[test]
    fn the_initialize_answer_lists_its_models_but_not_the_default() {
        let line = include_str!("../tests/fixtures/initialize-models.json");
        let catalog = from_line(line).expect("an answer").expect("a list");
        let ids: Vec<&str> = catalog.models.iter().map(|model| model.id.as_str()).collect();
        assert_eq!(ids, ["opus", "fable", "sonnet", "haiku", "claude-fable-5-1", "claude-haiku-4-5-20251001"]);
    }

    #[test]
    fn an_answer_without_models_offers_the_aliases_the_help_names() {
        let line = r#"{"type":"control_response","response":{"subtype":"success","request_id":"catalog","response":{"commands":[]}}}"#;
        assert_eq!(
            from_line(line),
            Some(Ok(Catalog::models_only(vec![model("fable"), model("opus"), model("sonnet"), model("haiku")])))
        );
    }

    #[test]
    fn other_lines_are_not_the_answer_and_an_empty_list_is_an_error() {
        assert_eq!(from_line(r#"{"type":"system","subtype":"init"}"#), None);
        assert_eq!(from_line("not json"), None);
        let empty = r#"{"type":"control_response","response":{"response":{"models":[{"value":"default"}]}}}"#;
        assert_eq!(from_line(empty), Some(Err("the initialize answer lists no model".to_owned())));
    }

    #[test]
    fn claude_efforts_match_its_help() {
        assert_eq!(efforts().levels, ["low", "medium", "high", "xhigh", "max"]);
        assert!(efforts().by_model.is_empty());
    }
}
