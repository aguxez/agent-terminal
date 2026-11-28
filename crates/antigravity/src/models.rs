//! The models Antigravity can run, from `agy models`: `id<TAB>name` lines.
//! A model is offered by its id, which `--model` takes.

use at_harness::models::{Catalog, Model, ModelsRead};

pub const READ: ModelsRead = ModelsRead::Command { argv: &["agy", "models"], parse };

/// The first column of every line that has a name beside it; a progress line
/// (`Fetching available models...`) has none.
pub fn parse(text: &str) -> Result<Catalog, String> {
    let models: Vec<Model> = text
        .lines()
        .filter_map(|line| line.split_once('\t'))
        .map(|(id, _)| id.trim())
        .filter(|id| !id.is_empty())
        .map(|id| Model { provider: None, id: id.to_owned() })
        .collect();
    if models.is_empty() {
        return Err("`agy models` printed no `id<TAB>name` line".to_owned());
    }
    Ok(Catalog::models_only(models))
}

#[cfg(test)]
mod tests {
    use super::*;

    const FIXTURE: &str = include_str!("../tests/fixtures/models.txt");

    #[test]
    fn every_id_name_line_is_a_model() {
        let catalog = parse(FIXTURE).expect("the captured list parses");
        assert_eq!(catalog.efforts, None);
        let ids: Vec<String> = catalog.models.into_iter().map(|model| model.id).collect();
        assert_eq!(ids.len(), 10);
        assert_eq!(ids[0], "gemini-4-hydrogen-high");
        assert_eq!(ids[9], "gpt-oss-120b-medium");
    }

    #[test]
    fn a_progress_line_or_nothing_is_not_a_list() {
        assert_eq!(parse("Fetching available models...\nm1\tOne\n").map(|catalog| catalog.models.len()), Ok(1));
        assert!(parse("Fetching available models...\n").is_err());
        assert!(parse("").is_err());
    }
}
