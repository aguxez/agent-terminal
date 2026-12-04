//! What an `agy acp` `session/request_permission` asks leave for, from its
//! `toolCall`: `run_command` is the one command tool the guard's hook matches,
//! and an `edit` names the files it writes.

use std::path::PathBuf;

use at_harness::permission::Request;
use serde_json::Value;

pub fn read(tool_call: &Value) -> Request {
    let word = |key: &str| tool_call.get(key).and_then(Value::as_str);
    match (word("kind"), word("name")) {
        (Some("execute"), Some("run_command")) => Request::Command,
        (Some("edit"), _) => paths(tool_call).map_or(Request::Other, Request::Edit),
        _ => Request::Other,
    }
}

/// Every file the call names, wherever it names it: the locations, the diffs
/// and the arguments. None when it names no location, or one that is no path.
fn paths(tool_call: &Value) -> Option<Vec<PathBuf>> {
    let list = |key: &str| tool_call.get(key).and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
    let locations = list("locations");
    if locations.is_empty() {
        return None;
    }
    let mut named: Vec<&Value> = Vec::new();
    for location in locations {
        named.push(location.get("path")?);
    }
    named.extend(list("content").iter().filter_map(|content| content.get("path")));
    named.extend(["args", "rawInput"].iter().filter_map(|key| tool_call.get(key)?.get("Path")));
    named.into_iter().map(|path| path.as_str().map(PathBuf::from)).collect()
}
