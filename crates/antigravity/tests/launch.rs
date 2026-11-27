//! The launch line per preset (goal #3726): what each preset passes `agy`, and
//! the hook it reads from the project.

use std::path::{Path, PathBuf};

use at_antigravity::Antigravity;
use at_harness::launch::{Body, Guard};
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

const SETTINGS: &str = "/state/launch/branch/antigravity/agy-settings.json";

#[test]
fn every_preset_launches_strict_since_no_hook_or_rule_of_its_own_holds() {
    for access in [Access::Ask, Access::Branch, Access::Full] {
        assert_eq!(words(&Antigravity.launch(access, &guard()).args), vec!["--settings", SETTINGS], "{access:?}: no mode that skips asking");
        let settings = settings(access);
        assert_eq!(settings["toolPermission"], "strict", "{access:?}");
        assert!(settings.get("permissions").is_none(), "{access:?}: a deny rule would beat a grant, and 1.5.18 ignored it anyway");
    }
}

fn settings(access: Access) -> serde_json::Value {
    let launch = Antigravity.launch(access, &guard());
    let file = launch.files.iter().find(|file| file.path.as_path() == Path::new(SETTINGS)).expect("settings");
    let Body::Text(text) = &file.body else { panic!("text") };
    serde_json::from_str(text).expect("json")
}

#[test]
fn the_hook_is_a_grouped_project_file_that_stays_out_of_the_repo() {
    let launch = Antigravity.launch(Access::Branch, &guard());
    let [hooks] = launch.in_tree.as_slice() else { panic!("one project file") };
    assert_eq!(hooks.rel, PathBuf::from(".agents/hooks.json"));
    let value: serde_json::Value = serde_json::from_str(&hooks.text).expect("json");
    let entry = &value["PreToolUse"][0];
    assert_eq!(entry["matcher"], "run_command");
    assert_eq!(entry["hooks"][0]["type"], "command");
    assert_eq!(entry["hooks"][0]["command"], "/opt/redil/redil guard --harness antigravity");
    assert!(launch.env.is_empty());
}
