//! Hermes's slash list: its built-in commands and the skills it would load,
//! read from Hermes's own `command_catalog()` (what its TUI completes from).
//!
//! Hermes publishes how to run code in its environment through
//! `hermes --print-runtime-command --module <m>`: a Python argv whose last
//! statement runs `<m>`. [`catalog_argv`] swaps that statement for a dump of
//! the catalog, so the host never guesses Hermes's interpreter or paths.

use at_proto::{SlashCommand, SlashKind};
use serde_json::Value;

/// The module passed to `--print-runtime-command`; any importable one works.
pub const RUNTIME_MODULE: &str = "tui_gateway.command_discovery";

const DUMP: &str = "import json; from tui_gateway.command_discovery import command_catalog; \
c = command_catalog(); print(json.dumps({'pairs': c['pairs'], 'skills': sorted(c['skills'])}))";

/// The argv that prints the catalog as one JSON line, from the argv
/// `--print-runtime-command` printed. None when its shape is not the one this
/// adapter knows (an `-c` program ending in a `runpy.run_module(...)` call).
pub fn catalog_argv(runtime: &str) -> Option<Vec<String>> {
    let mut argv: Vec<String> = serde_json::from_str(runtime).ok()?;
    let at = argv.iter().position(|arg| arg == "-c")? + 1;
    let program = argv.get(at)?;
    let run = program.rfind("runpy.run_module(")?;
    if !program[run..].trim_end().ends_with(')') {
        return None;
    }
    argv[at] = format!("{}{DUMP}", &program[..run]);
    Some(argv)
}

/// The slash list in Hermes's order, from the dump [`catalog_argv`] prints.
/// Stray lines (Hermes logs warnings on stdout too) are skipped.
pub fn slash_commands(stdout: &str) -> Option<Vec<SlashCommand>> {
    let dump: Value = stdout.lines().rev().find_map(|line| {
        let value: Value = serde_json::from_str(line.trim()).ok()?;
        value.get("pairs").is_some().then_some(value)
    })?;
    let skills: Vec<&str> = dump.get("skills")?.as_array()?.iter().filter_map(Value::as_str).collect();
    let pairs = dump.get("pairs")?.as_array()?;
    let commands = pairs
        .iter()
        .filter_map(|pair| {
            let key = pair.get(0)?.as_str()?;
            let name = key.strip_prefix('/')?;
            let description = pair.get(1).and_then(Value::as_str).unwrap_or_default();
            let kind = if skills.contains(&key) { SlashKind::Skill } else { SlashKind::Command };
            Some(SlashCommand { name: name.to_owned(), description: summary(description), kind })
        })
        .collect();
    Some(commands)
}

/// The list shows one truncated line per entry, so only the first sentence travels,
/// without the `(usage: /name …)` Hermes appends to a command.
fn summary(description: &str) -> String {
    let text = match description.rfind(" (usage: ") {
        Some(at) if description.ends_with(')') => &description[..at],
        _ => description,
    };
    let first = text.split_once(". ").map_or(text, |(sentence, _)| sentence);
    let first = first.trim().trim_end_matches('.');
    match first.char_indices().nth(SUMMARY_CHARS) {
        Some((cut, _)) => format!("{}…", first[..cut].trim_end()),
        None => first.to_owned(),
    }
}

/// Wider than any phone line; keeps a long skill description off the wire.
const SUMMARY_CHARS: usize = 160;

#[cfg(test)]
mod tests {
    use super::*;

    const RUNTIME: &str = r#"["/opt/py/bin/python3", "-I", "-c", "import os, sys, runpy; sys.path.insert(0, '/h'); import hermes_bootstrap; runpy.run_module('tui_gateway.command_discovery', run_name='__main__', alter_sys=True)"]"#;

    #[test]
    fn the_runtime_program_keeps_its_bootstrap_and_dumps_the_catalog() {
        let argv = catalog_argv(RUNTIME).expect("known shape");
        assert_eq!(&argv[..3], ["/opt/py/bin/python3", "-I", "-c"]);
        assert!(argv[3].starts_with("import os, sys, runpy; sys.path.insert(0, '/h'); import hermes_bootstrap; import json;"));
        assert!(!argv[3].contains("run_module"));
    }

    #[test]
    fn an_unknown_runtime_shape_gives_no_argv() {
        assert_eq!(catalog_argv(r#"["/usr/bin/hermes-py", "main.py"]"#), None);
        assert_eq!(catalog_argv(r#"["python3", "-c", "print(1)"]"#), None);
        assert_eq!(catalog_argv("not json"), None);
    }

    #[test]
    fn commands_and_skills_keep_hermes_order_without_usage_hints() {
        let out = "Skill 'plan' generates slash command '/plan' which collides\n\
            {\"pairs\": [[\"/new\", \"Start a new session (usage: /new [name])\"], [\"/plan\", \"Write a plan\"], [\"/how\", \"Explain code. Use why for motivation.\"]], \"skills\": [\"/how\"]}\n";
        let list = slash_commands(out).expect("dump");
        let names: Vec<(&str, &str, SlashKind)> =
            list.iter().map(|c| (c.name.as_str(), c.description.as_str(), c.kind)).collect();
        assert_eq!(names, [
            ("new", "Start a new session", SlashKind::Command),
            ("plan", "Write a plan", SlashKind::Command),
            ("how", "Explain code", SlashKind::Skill),
        ]);
    }

    #[test]
    fn a_long_description_is_cut_on_a_character_boundary() {
        let long = "é".repeat(SUMMARY_CHARS + 20);
        let cut = summary(&long);
        assert_eq!(cut.chars().count(), SUMMARY_CHARS + 1);
        assert!(cut.ends_with('…'));
    }

    #[test]
    fn output_without_a_dump_is_none() {
        assert_eq!(slash_commands("Traceback (most recent call last):\n"), None);
    }
}
