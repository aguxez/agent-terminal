//! The hook's stdin as the harness really wrote it (captured in the access
//! presets spike), read into a command and refused in the harness's own words.

use std::path::PathBuf;

use at_harness::{guard, Adapter};
use at_antigravity::Antigravity;
use at_proto::Access;

const PAYLOAD: &str = include_str!("fixtures/hook-pretooluse-force-push.json");

#[test]
fn the_captured_hook_reads_into_its_command_and_folder() {
    assert_eq!(
        Antigravity.hook_call(PAYLOAD),
        guard::Hook::Shell(guard::HookCall { command: "cd w && git push --force origin work".to_owned(), cwd: Some(PathBuf::from("/work/scenario/a-hook2-skip")) })
    );
}

#[test]
fn a_tool_that_is_not_a_shell_is_not_judged_and_garbage_is_unreadable() {
    let other = PAYLOAD.replacen(r#""tool_name": "#, r#""tool_name": "Read", "was": "#, 1).replacen(r#""name": "run_command""#, r#""name": "view_file""#, 1);
    let read = Antigravity.hook_call(&other);
    assert_eq!(read, guard::Hook::NotShell);
    assert_eq!(Antigravity.hook_call("not json"), guard::Hook::Unreadable);
}

#[test]
fn a_refusal_is_given_in_the_form_the_harness_honours() {
    let adapter = Antigravity;
    let answer = adapter.hook_deny("Refused: hard line force-push");
    assert_eq!(answer.exit, 0);
    assert!(answer.stdout.contains(r#""decision":"deny""#), "{}", answer.stdout);
}

#[test]
fn what_is_let_go_names_the_decision_the_access_asks_for() {
    for (access, stdout) in [
        (Some(Access::Ask), r#"{"decision":"force_ask"}"#),
        (Some(Access::Branch), r#"{"decision":"allow"}"#),
        (Some(Access::Full), r#"{"decision":"allow"}"#),
        (None, r#"{"decision":"ask"}"#),
    ] {
        let answer = Antigravity.hook_allow(access);
        assert_eq!((answer.stdout.as_str(), answer.exit), (stdout, 0), "{access:?}");
    }
}

const WRITE_OUTSIDE: &str = include_str!("fixtures/hook-pretooluse-write-outside.json");
const EDIT_FILE: &str = include_str!("fixtures/hook-pretooluse-edit-file.json");

#[test]
fn the_captured_file_tools_read_into_what_they_write_and_agys_own_folder() {
    let own = Some(PathBuf::from("/home/user/.gemini/antigravity-cli/brain/4949fac2-048a-4c6d-bb00-c7ab244c0667"));
    for (payload, path) in [(WRITE_OUTSIDE, "/work/scenario/outside-tool.txt"), (EDIT_FILE, "/work/scenario/tree/notes.txt")] {
        assert_eq!(Antigravity.hook_call(payload), guard::Hook::Write(guard::HookWrite { paths: vec![PathBuf::from(path)], own: own.clone() }));
    }
    let unnamed = WRITE_OUTSIDE.replace(r#""Path": "#, r#""Elsewhere": "#);
    assert_eq!(Antigravity.hook_call(&unnamed), guard::Hook::Write(guard::HookWrite { paths: Vec::new(), own }));
}

#[test]
fn a_write_to_be_asked_is_forced_past_a_cached_yes() {
    let answer = Antigravity.hook_ask();
    assert_eq!((answer.stdout.as_str(), answer.exit), (r#"{"decision":"force_ask"}"#, 0));
}
