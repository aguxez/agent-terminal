//! One transcript line for a tool call, shared by every adapter: a short verb
//! for what the call did and one line naming what it touched.

/// A short verb for the transcript line: what the call did, not what it is called.
pub fn verb(name: &str) -> String {
    let lowered = name.to_lowercase();
    let lower = lowered.as_str();
    let has = |terms: &[&str]| terms.iter().any(|term| lower.contains(term));
    let verb = if has(&["terminal", "shell", "bash", "zsh", "exec"]) {
        "ran"
    } else if has(&["skill"]) {
        "loaded"
    } else if has(&["write", "create"]) {
        "wrote"
    } else if has(&["edit", "patch", "replace", "insert"]) {
        "edited"
    } else if has(&["read", "cat_file", "view"]) {
        "read"
    } else if has(&["search", "grep", "glob", "find"]) {
        "searched"
    } else if has(&["fetch", "browse", "extract", "web", "http"]) {
        "opened"
    } else if has(&["delegate", "spawn", "task", "subagent"]) {
        "delegated"
    } else if has(&["todo", "plan"]) {
        "planned"
    } else if has(&["memory", "remember"]) {
        "remembered"
    } else {
        return name.to_owned();
    };
    verb.to_owned()
}

/// One line from the call's arguments: the command, path, query or url it touched.
pub fn title(arguments: &serde_json::Value) -> String {
    first_line(arguments).map(elide).unwrap_or_default()
}

/// Known keys first, in order of how well they name the call; then any string, so a
/// tool whose argument names nobody listed still gets a line instead of a blank.
fn first_line(value: &serde_json::Value) -> Option<&str> {
    const KEYS: [&str; 20] = [
        "command",
        "path",
        "file_path",
        "pattern",
        "query",
        "url",
        "urls",
        "image_url",
        "prompt",
        "goal",
        "question",
        "skill",
        "name",
        "names",
        "queries",
        "description",
        "code",
        "calls",
        "tasks",
        "questions",
    ];
    match value {
        serde_json::Value::String(text) => text.lines().map(str::trim).find(|line| !line.is_empty()),
        serde_json::Value::Array(items) => items.iter().find_map(first_line),
        serde_json::Value::Object(fields) => KEYS
            .iter()
            .filter_map(|key| fields.get(*key))
            .chain(fields.values())
            .find_map(first_line),
        _ => None,
    }
}

pub fn elide(line: &str) -> String {
    if line.chars().count() <= 72 {
        line.to_owned()
    } else {
        let mut short: String = line.chars().take(71).collect();
        short.push('…');
        short
    }
}
