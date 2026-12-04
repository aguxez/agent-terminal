//! The launch line per preset (goal #3726): what each preset passes `agy`, and
//! the hook it reads from the project.

use std::path::PathBuf;

use at_antigravity::Antigravity;
use at_harness::launch::Guard;
use at_harness::Adapter;
use at_proto::Access;

fn guard() -> Guard {
    Guard {
        program: PathBuf::from("/opt/redil/redil"),
        dir: PathBuf::from("/state/launch/branch/antigravity"),
        user_home: PathBuf::from("/home/u"),
        hermes_base: PathBuf::from("/home/u/.hermes"),
        tree: PathBuf::from("/work/tree"),
    }
}

fn words(args: &[String]) -> Vec<&str> {
    args.iter().map(String::as_str).collect()
}

fn settings(args: &[String]) -> serde_json::Value {
    let [.., flag, text] = args else { panic!("{args:?}") };
    assert_eq!(flag, "--settings");
    serde_json::from_str(text).expect("json")
}

#[test]
fn ask_launches_strict_and_trusts_only_the_folder_it_starts_in() {
    let launch = Antigravity.launch(Access::Ask, &guard());
    assert_eq!(launch.args.len(), 2);
    assert_eq!(settings(&launch.args), serde_json::json!({ "toolPermission": "strict", "trustedWorkspaces": ["/work/tree"] }));
}

#[test]
fn stay_on_the_branch_runs_auto_in_the_sandbox_in_a_trusted_folder() {
    let launch = Antigravity.launch(Access::Branch, &guard());
    assert_eq!(words(&launch.args[..3]), vec!["--mode", "auto", "--sandbox"]);
    assert_eq!(launch.args.len(), 5);
    assert_eq!(settings(&launch.args), serde_json::json!({ "trustedWorkspaces": ["/work/tree"] }));
}

#[test]
fn go_full_skips_permissions_in_a_trusted_folder() {
    let launch = Antigravity.launch(Access::Full, &guard());
    assert_eq!(words(&launch.args[..1]), vec!["--dangerously-skip-permissions"]);
    assert_eq!(launch.args.len(), 3);
    assert_eq!(settings(&launch.args), serde_json::json!({ "trustedWorkspaces": ["/work/tree"] }));
}

#[test]
fn the_trust_goes_on_the_line_and_into_no_file() {
    for access in [Access::Ask, Access::Branch, Access::Full] {
        assert!(Antigravity.launch(access, &guard()).files.is_empty(), "{access:?}");
    }
}

#[test]
fn every_preset_writes_a_named_hook_into_a_project_file_that_stays_out_of_the_repo() {
    for access in [Access::Ask, Access::Branch, Access::Full] {
        let launch = Antigravity.launch(access, &guard());
        let [hooks] = launch.in_tree.as_slice() else { panic!("{access:?}: one project file") };
        assert_eq!(hooks.rel, PathBuf::from(".agents/hooks.json"));
        let value: serde_json::Value = serde_json::from_str(&hooks.text).expect("json");
        assert_eq!(
            value,
            serde_json::json!({ "redil-guard": { "PreToolUse": [{
                "matcher": "run_command",
                "hooks": [{ "type": "command", "command": "/opt/redil/redil guard --harness antigravity" }],
            }] } }),
            "{access:?}"
        );
        assert!(launch.env.is_empty());
    }
}
