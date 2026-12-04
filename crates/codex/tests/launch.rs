//! The launch line per preset (goal #3726): what each preset passes Codex, and
//! that its home carries the rule, the hook and the hook's trust.

use std::path::{Path, PathBuf};

use at_codex::Codex;
use at_harness::launch::{Body, Guard, Merge, Names};
use at_harness::Adapter;
use at_proto::Access;

fn guard() -> Guard {
    Guard {
        program: PathBuf::from("/opt/redil/redil"),
        dir: PathBuf::from("/state/launch/branch/codex"),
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
fn each_preset_names_its_approval_and_sandbox() {
    let hooks = ["-c", "features.hooks=true", "-c", "check_for_update_on_startup=false"];
    let ask = Codex.launch(Access::Ask, &guard());
    assert_eq!(words(&ask.args), [vec!["-a", "on-request", "-s", "workspace-write"], hooks.to_vec()].concat());
    let branch = Codex.launch(Access::Branch, &guard());
    assert_eq!(words(&branch.args), [vec!["--approve-for-me"], hooks.to_vec()].concat(), "today's launch, plus the hook");
    let full = Codex.launch(Access::Full, &guard());
    assert_eq!(words(&full.args), [vec!["-a", "never", "-s", "danger-full-access"], hooks.to_vec()].concat());
}

#[test]
fn every_preset_trusts_the_folder_it_starts_in() {
    for access in [Access::Ask, Access::Branch, Access::Full] {
        let launch = Codex.launch(access, &guard());
        let config = launch.files.iter().find(|file| file.path.ends_with("codex/config.toml")).expect("config");
        let Body::Derived { merge, .. } = &config.body else { panic!("derived") };
        let written = merge.apply("model = \"m\"\n");
        assert!(written.ends_with("\n[projects.\"/work/tree\"]\ntrust_level = \"trusted\"\n"), "{access:?}: {written}");
    }
}

#[test]
fn codex_starts_on_a_home_of_the_presets_own() {
    let launch = Codex.launch(Access::Branch, &guard());
    assert_eq!(launch.env, vec![("CODEX_HOME".to_owned(), "/state/launch/branch/codex/codex".to_owned())]);
    let home = launch.files.iter().find(|file| file.path.as_path() == Path::new("/state/launch/branch/codex/codex")).expect("the home");
    let Body::Links { base, names } = &home.body else { panic!("links") };
    assert_eq!(base, &PathBuf::from("/home/u/.codex"));
    assert!(names.allows("sessions") && names.allows("auth.json"), "login and history stay Miguel's");
    assert!(!names.allows("config.toml") && !names.allows("hooks.json"));
    assert!(names.allows("rules"), "his own rules, and no forbidden rule of ours: it beats every grant (#4195)");
    assert!(!launch.files.iter().any(|file| file.path.starts_with("/state/launch/branch/codex/codex/rules")));
    assert!(matches!(names, Names::Except(_)));
    assert!(launch.in_tree.is_empty());
}

#[test]
fn the_hook_is_written_and_marked_trusted_under_the_homes_own_path() {
    let launch = Codex.launch(Access::Full, &guard());
    let text = |path: &str| match &launch.files.iter().find(|file| file.path.as_path() == Path::new(path)).unwrap_or_else(|| panic!("{path}")).body {
        Body::Text(text) => text.clone(),
        other => panic!("{other:?}"),
    };
    let hooks: serde_json::Value = serde_json::from_str(&text("/state/launch/branch/codex/codex/hooks.json")).expect("json");
    let entry = &hooks["hooks"]["PreToolUse"][0];
    assert_eq!(entry["matcher"], "Bash");
    assert_eq!(entry["hooks"][0]["command"], "/opt/redil/redil guard --harness codex");
    assert_eq!(entry["hooks"][0]["timeout"], 600);

    let config = launch.files.iter().find(|file| file.path.ends_with("codex/config.toml")).expect("config");
    let Body::Derived { base, merge: Merge::Trusting { append: added, .. } } = &config.body else { panic!("derived") };
    assert_eq!(base, &PathBuf::from("/home/u/.codex/config.toml"));
    assert!(added.starts_with("[hooks.state.\"/state/launch/branch/codex/codex/hooks.json:pre_tool_use:0:0\"]\ntrusted_hash = \"sha256:"), "{added}");
    let merged = Merge::Append(added.clone()).apply("[features]\nhooks = true\n\n[hooks.state]\n");
    assert!(merged.starts_with("[features]\nhooks = true\n\n[hooks.state]\n\n[hooks.state.\"/state"), "{merged}");

}

