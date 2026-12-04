//! The launch line per preset (goal #3726): what each preset passes the
//! harness, and that the files it points at carry the rules and the guard's hook.

use std::path::PathBuf;

use at_harness::launch::{Body, Guard};
use at_harness::Adapter;
use at_proto::Access;
use at_claude::Claude;

fn guard() -> Guard {
    Guard {
        program: PathBuf::from("/opt/redil/redil"),
        dir: PathBuf::from("/state/launch/branch/claude"),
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

#[test]
fn each_preset_names_its_mode_and_the_settings_file() {
    let settings = "/state/launch/branch/claude/claude-settings.json";
    for (access, mode) in [(Access::Ask, "manual"), (Access::Branch, "acceptEdits"), (Access::Full, "bypassPermissions")] {
        let launch = Claude.launch(access, &guard());
        assert_eq!(words(&launch.args), vec!["--permission-mode", mode, "--settings", settings]);
        assert!(launch.env.is_empty());
    }
}

#[test]
fn the_settings_hold_the_guards_hook_and_no_deny_rule_for_a_hard_line() {
    for access in [Access::Ask, Access::Branch, Access::Full] {
        let launch = Claude.launch(access, &guard());
        let [file] = launch.files.as_slice() else { panic!("one settings file, got {:?}", launch.files) };
        assert_eq!(file.path, PathBuf::from("/state/launch/branch/claude/claude-settings.json"));
        let Body::Text(text) = &file.body else { panic!("text") };
        let settings: serde_json::Value = serde_json::from_str(text).expect("valid json");
        let deny: Vec<&str> = settings["permissions"]["deny"].as_array().expect("deny").iter().filter_map(|rule| rule.as_str()).collect();
        assert!(deny.contains(&"Read(./.env)"), "secret files stay unread: {deny:?}");
        assert!(!deny.iter().any(|rule| rule.starts_with("Bash(")), "a Bash deny beats every grant (#4226): {deny:?}");
        let hook = &settings["hooks"]["PreToolUse"][0];
        assert_eq!(hook["matcher"], "Bash");
        assert_eq!(hook["hooks"][0]["command"], "/opt/redil/redil guard --harness claude");
        assert_eq!(hook["hooks"][0]["type"], "command");
    }
}

#[test]
fn the_launch_writes_nothing_into_a_repo() {
    let launch = Claude.launch(Access::Branch, &guard());
    assert!(launch.in_tree.is_empty());
    assert!(launch.files.iter().all(|file| file.path.starts_with("/state/launch")));
}
