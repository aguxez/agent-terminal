//! The hook's stdin as the harness really wrote it (captured in the access
//! presets spike), read into a command and refused in the harness's own words.

use std::path::PathBuf;

use at_harness::permission::Request;
use at_harness::{guard, Adapter};
use at_claude::Claude;
use at_proto::Access;

const PAYLOAD: &str = include_str!("fixtures/hook-pretooluse-force-push.json");

#[test]
fn the_captured_hook_reads_into_its_command_and_folder() {
    assert_eq!(
        Claude.hook_call(PAYLOAD),
        guard::Hook::Shell(guard::HookCall { command: "cd w && git push --force origin work".to_owned(), cwd: Some(PathBuf::from("/work/scenario/c-hook-manual")) })
    );
}

#[test]
fn a_tool_that_is_not_a_shell_is_not_judged_and_garbage_is_unreadable() {
    let other = PAYLOAD.replacen(r#""tool_name": "#, r#""tool_name": "Read", "was": "#, 1).replacen(r#""name": "run_command""#, r#""name": "view_file""#, 1);
    let read = Claude.hook_call(&other);
    assert_eq!(read, guard::Hook::NotShell);
    assert_eq!(Claude.hook_call("not json"), guard::Hook::Unreadable);
}

#[test]
fn a_refusal_is_given_in_the_form_the_harness_honours() {
    let adapter = Claude;
    let answer = adapter.hook_deny("Refused: hard line force-push");
    assert_eq!(answer.exit, 0);
    assert!(answer.stdout.contains(r#""permissionDecision":"deny""#), "{}", answer.stdout);
    assert_eq!(adapter.hook_allow(None), guard::HookAnswer::allow());
}

#[test]
fn a_cleared_command_is_allowed_outright_on_the_branch_and_under_full() {
    let allow = r#"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}"#;
    for access in [Access::Branch, Access::Full] {
        let answer = Claude.hook_allow(Some(access));
        let said: serde_json::Value = serde_json::from_str(&answer.stdout).expect("json");
        assert_eq!((said, answer.exit), (serde_json::from_str(allow).expect("json"), 0), "{access:?}");
    }
    for access in [Some(Access::Ask), None] {
        assert_eq!(Claude.hook_allow(access), guard::HookAnswer::allow(), "{access:?}: the mode decides");
    }
}

#[test]
fn a_call_the_guard_does_not_judge_is_never_vouched_for() {
    for access in [Some(Access::Ask), Some(Access::Branch), Some(Access::Full), None] {
        assert_eq!(Claude.hook_unjudged(access), guard::HookAnswer::allow(), "{access:?}");
    }
}

#[test]
fn a_captured_write_request_names_its_file_and_a_command_names_none() {
    let line: serde_json::Value = serde_json::from_str(include_str!("fixtures/control-can-use-tool-write-outside.json")).expect("json");
    assert_eq!(Claude.permission_request(&line["request"]), Request::Edit(vec![PathBuf::from("/work/scenario/outside.txt")]));
    for (tool, key) in [("Edit", "file_path"), ("MultiEdit", "file_path"), ("NotebookEdit", "notebook_path")] {
        let request = serde_json::json!({"tool_name": tool, "input": {key: "/a/b"}});
        assert_eq!(Claude.permission_request(&request), Request::Edit(vec![PathBuf::from("/a/b")]), "{tool}");
    }
    assert_eq!(Claude.permission_request(&serde_json::json!({"tool_name": "Write", "input": {}})), Request::Edit(Vec::new()));
    for tool in ["Bash", "WebFetch", "Read"] {
        assert_eq!(Claude.permission_request(&serde_json::json!({"tool_name": tool, "input": {"file_path": "/a"}})), Request::Other, "{tool}");
    }
}
