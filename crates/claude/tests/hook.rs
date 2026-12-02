//! The hook's stdin as the harness really wrote it (captured in the access
//! presets spike), read into a command and refused in the harness's own words.

use std::path::PathBuf;

use at_harness::{guard, Adapter};
use at_claude::Claude;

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
