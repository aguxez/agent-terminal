//! The launch line per preset (goal #3726): what each preset passes Hermes, and
//! the home it starts on.

// Helpers outside `#[test]` fns, which clippy.toml's test allowance does not reach.
#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::path::{Path, PathBuf};

use at_harness::launch::{Body, Guard, Merge};
use at_harness::Adapter;
use at_hermes::Hermes;
use at_proto::Access;

fn guard() -> Guard {
    Guard {
        program: PathBuf::from("/opt/redil/redil"),
        dir: PathBuf::from("/state/launch/branch/hermes"),
        user_home: PathBuf::from("/home/u"),
        hermes_base: PathBuf::from("/srv/hermes-board"),
        tree: PathBuf::from("/work/tree"),
        git_dir: None,
        saved_settings: None,
    }
}

fn words(args: &[String]) -> Vec<&str> {
    args.iter().map(String::as_str).collect()
}

const BASE: &str = "model:\n  default: x\napprovals:\n  destructive_slash_confirm: false\n  mode: off\nhooks:\n  subagent_stop:\n    - command: ~/.hermes/agent-hooks/log-subagent.sh\nplugins:\n  enabled:\n    - moshi-hooks\n";

fn config(access: Access) -> String {
    let launch = Hermes.launch(access, &guard());
    let file = launch.files.iter().find(|file| file.path.ends_with("hermes/config.yaml")).expect("config.yaml");
    let Body::Derived { base, merge } = &file.body else { panic!("derived") };
    assert_eq!(base, &PathBuf::from("/srv/hermes-board/config.yaml"));
    let Merge::Yaml(_) = merge else { panic!("yaml") };
    merge.apply(BASE)
}

#[test]
fn only_go_full_skips_the_prompts_and_the_tui_stays() {
    assert_eq!(words(&Hermes.launch(Access::Ask, &guard()).args), vec!["--tui"]);
    assert_eq!(words(&Hermes.launch(Access::Branch, &guard()).args), vec!["--tui"]);
    assert_eq!(words(&Hermes.launch(Access::Full, &guard()).args), vec!["--tui", "--yolo"]);
}

#[test]
fn the_line_names_the_preset_home_its_own_locks_and_accepts_the_hook() {
    let launch = Hermes.launch(Access::Branch, &guard());
    assert_eq!(
        launch.env,
        vec![
            ("HERMES_HOME".to_owned(), "/state/launch/branch/hermes/hermes".to_owned()),
            ("HERMES_GATEWAY_LOCK_DIR".to_owned(), "/state/launch/branch/hermes/hermes-locks".to_owned()),
            ("HERMES_ACCEPT_HOOKS".to_owned(), "1".to_owned()),
        ]
    );
    let home = launch.files.iter().find(|file| file.path.as_path() == Path::new("/state/launch/branch/hermes/hermes")).expect("home");
    let Body::Links { base, names } = &home.body else { panic!("links") };
    assert_eq!(base, &PathBuf::from("/srv/hermes-board"));
    assert!(names.allows("auth.json") && names.allows("skills") && names.allows("memories"));
    assert!(!names.allows("state.db") && !names.allows("gateway.pid"), "its store and gateway are the home's own");
}

#[test]
fn the_config_takes_the_mode_and_the_hook_and_keeps_the_rest() {
    let ask = config(Access::Ask);
    assert!(!ask.contains("deny:"), "a deny glob beats every grant (#4195): {ask}");
    assert!(ask.contains("  mode: manual\n"), "{ask}");
    assert!(ask.contains("  destructive_slash_confirm: false\n"), "{ask}");
    assert!(!ask.contains("mode: off"), "{ask}");
    assert!(ask.contains("hooks:\n  pre_tool_call:\n    - matcher: terminal\n      command: \"/opt/redil/redil guard --harness hermes\"\n      fail_closed: true\n  subagent_stop:\n"), "{ask}");
    assert!(ask.contains("plugins:\n  enabled:\n    - moshi-hooks\n"), "{ask}");
    assert!(config(Access::Branch).contains("  mode: smart\n"));
    assert!(config(Access::Full).contains("  mode: smart\n"), "--yolo skips the prompts; the hook still holds");
}
