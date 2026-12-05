//! The launch line per preset (goal #3726): what each preset passes `agy`, and
//! the hook it reads from the project.

// Helpers outside `#[test]` fns, which clippy.toml's test allowance does not reach.
#![allow(clippy::unwrap_used, clippy::expect_used)]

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
        git_dir: None,
        saved_settings: None,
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

fn linked(saved: Option<&str>) -> Guard {
    Guard { git_dir: Some(PathBuf::from("/work/main/.git")), saved_settings: saved.map(str::to_owned), ..guard() }
}

#[test]
fn stay_on_the_branch_lets_the_sandbox_read_a_linked_trees_git_folder() {
    let launch = Antigravity.launch(Access::Branch, &linked(None));
    assert_eq!(words(&launch.args[..3]), vec!["--mode", "auto", "--sandbox"]);
    assert_eq!(launch.args.len(), 5, "no folder joins the workspace, which would make it writable");
    assert_eq!(
        settings(&launch.args),
        serde_json::json!({ "permissions": { "allow": ["read_file(/work/main/.git)"] }, "trustedWorkspaces": ["/work/tree"] })
    );
}

#[test]
fn the_saved_permission_rules_go_along_since_an_inline_list_replaces_them() {
    let saved = "\u{feff}{\"model\": \"m\", \"permissions\": {\"allow\": [\"command(git)\"], \"deny\": [\"command(rm)\"], \"ask\": [\"command(curl)\"]}}";
    let launch = Antigravity.launch(Access::Branch, &linked(Some(saved)));
    assert_eq!(
        settings(&launch.args),
        serde_json::json!({
            "permissions": { "allow": ["command(git)", "read_file(/work/main/.git)"], "deny": ["command(rm)"], "ask": ["command(curl)"] },
            "trustedWorkspaces": ["/work/tree"],
        })
    );
}

#[test]
fn saved_settings_with_no_rules_or_that_do_not_read_leave_only_the_read_rule() {
    for saved in ["{\"model\": \"m\"}", "{\"permissions\": null}", "not json"] {
        let launch = Antigravity.launch(Access::Branch, &linked(Some(saved)));
        assert_eq!(settings(&launch.args)["permissions"], serde_json::json!({ "allow": ["read_file(/work/main/.git)"] }), "{saved}");
    }
}

#[test]
fn the_presets_with_no_sandbox_in_the_way_pass_no_rules() {
    let saved = "{\"permissions\": {\"allow\": [\"command(git)\"]}}";
    for access in [Access::Ask, Access::Full] {
        assert_eq!(Antigravity.launch(access, &linked(Some(saved))), Antigravity.launch(access, &guard()), "{access:?}");
    }
}

#[test]
fn antigravity_names_its_settings_file() {
    assert_eq!(Antigravity.settings_file(), Some(".gemini/antigravity-cli/settings.json"));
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
                "matcher": "run_command|write_file|edit_file",
                "hooks": [{ "type": "command", "command": "/opt/redil/redil guard --harness antigravity" }],
            }] } }),
            "{access:?}"
        );
        assert!(launch.env.is_empty());
    }
}
