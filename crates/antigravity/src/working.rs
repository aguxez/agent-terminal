use at_harness::screen;
use at_proto::Busy;

pub(crate) fn read(value: &str) -> Option<Busy> {
    if super::ask::read(value).is_some() { return None; }
    let lines = screen::lines(value);
    let footer = lines.iter().rev().find(|line| !line.trim().is_empty())?;
    if lines.iter().rev().take(4).any(|line| line.contains("Navigate")) { return None; }
    let verb = lines.iter().rev().find_map(|line| {
        let first = line.chars().next()?;
        ('\u{2800}'..='\u{28ff}').contains(&first).then(|| line[first.len_utf8()..].trim().to_owned())
    });
    if verb.is_none() && !footer.starts_with("esc to cancel") { return None; }
    let model = footer.rsplit("  ").next()?.trim().split(" · ")
        .filter(|part| !part.ends_with(" task(s)") && !part.ends_with(" subagent(s)") && *part != "/tasks")
        .collect::<Vec<_>>().join(" · ");
    Some(Busy { verb, elapsed: None, extras: (!model.is_empty()).then_some(model).into_iter().collect() })
}
