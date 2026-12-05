//! What `agy acp` asked its driver leave for, as it really sent it (captured in
//! the goal #10986 repro, agy 1.5.23), read into the shared request.

// Helpers outside `#[test]` fns, which clippy.toml's test allowance does not reach.
#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::path::PathBuf;

use at_antigravity::Antigravity;
use at_harness::permission::Request;
use at_harness::Adapter;
use serde_json::{json, Value};

fn tool_call(fixture: &str) -> Value {
    let message: Value = serde_json::from_str(fixture).expect("the captured request");
    message["params"]["toolCall"].clone()
}

#[test]
fn a_captured_run_command_reads_as_a_command() {
    let call = tool_call(include_str!("fixtures/acp-permission-run-command.json"));
    assert_eq!(Antigravity.permission_request(&call), Request::Command);
}

#[test]
fn the_captured_edit_and_create_name_the_file_they_write() {
    for (fixture, file) in [
        (include_str!("fixtures/acp-permission-edit-file.json"), "/work/tree/README.md"),
        (include_str!("fixtures/acp-permission-write-file.json"), "/work/tree/notes.txt"),
    ] {
        let Request::Edit(paths) = Antigravity.permission_request(&tool_call(fixture)) else { panic!("{file}: an edit") };
        assert!(!paths.is_empty() && paths.iter().all(|path| path == &PathBuf::from(file)), "{paths:?}");
    }
}

#[test]
fn a_path_named_only_in_the_arguments_is_read_too() {
    let mut call = tool_call(include_str!("fixtures/acp-permission-edit-file.json"));
    call["args"]["Path"] = json!("/etc/hosts");
    let Request::Edit(paths) = Antigravity.permission_request(&call) else { panic!("an edit") };
    assert!(paths.contains(&PathBuf::from("/etc/hosts")), "{paths:?}");
}

#[test]
fn a_tool_it_does_not_know_is_neither() {
    let command = tool_call(include_str!("fixtures/acp-permission-run-command.json"));
    let edit = tool_call(include_str!("fixtures/acp-permission-edit-file.json"));
    let with = |base: &Value, key: &str, value: Value| {
        let mut call = base.clone();
        call[key] = value;
        call
    };
    for call in [
        with(&command, "name", json!("send_command_input")),
        with(&command, "kind", json!("fetch")),
        with(&edit, "kind", json!("delete")),
        with(&edit, "locations", json!([])),
        with(&edit, "locations", json!([{ "line": 1 }])),
        json!({}),
    ] {
        assert_eq!(Antigravity.permission_request(&call), Request::Other, "{call}");
    }
}
