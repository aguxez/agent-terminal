//! Reading questions out of captured Hermes screens.

use at_hermes::{read_question, PaneView};
use at_proto::{PaneId, QuestionKind};

const APPROVAL_4: &str = include_str!("fixtures/approval-4option.txt");
const APPROVAL_3: &str = include_str!("fixtures/approval-3option.txt");
const APPROVAL_2: &str = include_str!("fixtures/approval-2option.txt");
const APPROVAL_5: &str = include_str!("fixtures/approval-5option-view.txt");
const APPROVAL_RESOLVED: &str = include_str!("fixtures/approval-resolved.txt");
const CLARIFY_CHOICES: &str = include_str!("fixtures/clarify-choices.txt");
const CLARIFY_PLAIN: &str = include_str!("fixtures/clarify-no-recommended.txt");
const CLARIFY_OPEN: &str = include_str!("fixtures/clarify-open.txt");
const CLARIFY_OTHER: &str = include_str!("fixtures/clarify-other-freetext.txt");
const IDLE: &str = include_str!("fixtures/idle.txt");
const WORKING: &str = include_str!("fixtures/working.txt");

const COMMAND: &str = "chmod -R 777 /home/aguxez/.hermes/cache/scratch/hermes-capture/appr/t";

fn view(screen: &str) -> PaneView<'_> {
    PaneView {
        pane_id: "w2:p1",
        cwd: "/home/aguxez/.hermes/cache/scratch/hermes-capture/appr",
        agent_name: Some("hermes-66210"),
        title: "hermes",
        screen,
    }
}

fn question(screen: &str) -> at_proto::Question {
    read_question(&view(screen), 7).expect("a question")
}

fn options(kind: &QuestionKind) -> &[String] {
    match kind {
        QuestionKind::Choose { options } => options,
        other => panic!("expected a choose question, got {other:?}"),
    }
}

#[test]
fn reads_the_captured_four_option_approval() {
    let asked = question(APPROVAL_4);
    assert_eq!(asked.pane, PaneId("w2:p1".to_owned()));
    assert_eq!(asked.episode, 7);
    assert_eq!(asked.text, format!("Run this command?\n\n{COMMAND}"));
    assert_eq!(
        options(&asked.kind),
        [
            "Allow once",
            "Allow for this session",
            "Add to permanent allowlist",
            "Deny",
        ]
    );
}

#[test]
fn some_approvals_are_not_plain_yes_or_no() {
    // Three choices (no permanent allowlist) cannot be an Approve.
    let asked = question(APPROVAL_3);
    assert_eq!(options(&asked.kind), ["Allow once", "Allow for this session", "Deny"]);
    assert_eq!(asked.text, "Run this command?\n\ngit push origin main");
}

#[test]
fn a_two_choice_approval_is_an_approve() {
    let asked = question(APPROVAL_2);
    assert_eq!(
        asked.kind,
        QuestionKind::Approve { command: Some("rm -rf build".to_owned()) }
    );
    assert_eq!(asked.text, "Run this command?\n\nrm -rf build");
}

#[test]
fn a_long_command_adds_the_view_choice() {
    let asked = question(APPROVAL_5);
    assert_eq!(
        options(&asked.kind),
        [
            "Allow once",
            "Allow for this session",
            "Add to permanent allowlist",
            "Deny",
            "Show full command",
        ]
    );
    assert_eq!(
        asked.text,
        "Run this command?\n\ngit commit -am 'fix: read the panel from the bottom of the screen and keep every row'"
    );
}

#[test]
fn a_resolved_panel_is_not_a_question() {
    // The box is left in the scrollback, its hint line too, and the prompt is normal again.
    assert!(read_question(&view(APPROVAL_RESOLVED), 7).is_none());
}

#[test]
fn a_panel_with_no_live_region_is_not_a_question() {
    let lines: Vec<&str> = APPROVAL_4.lines().collect();
    let bottom = lines.iter().position(|line| line.starts_with('╰')).expect("a box bottom");
    let history = lines[..=bottom].join("\n");
    assert!(read_question(&view(&history), 7).is_none());
}

#[test]
fn reads_the_captured_clarify_choices() {
    let asked = question(CLARIFY_CHOICES);
    assert_eq!(asked.text, "Which deploy target should I use?");
    assert_eq!(
        options(&asked.kind),
        [
            "staging (Recommended)",
            "production",
            "canary",
            "Other (type your answer)",
        ]
    );
}

#[test]
fn other_stays_the_last_choice() {
    let asked = question(CLARIFY_PLAIN);
    let options = options(&asked.kind);
    assert_eq!(options.len(), 4);
    assert_eq!(options.last().map(String::as_str), Some("Other (type your answer)"));
    assert_eq!(options[0], "staging");
}

#[test]
fn an_open_question_is_free_text() {
    let asked = question(CLARIFY_OPEN);
    assert_eq!(asked.text, "What should the release tag be?");
    assert_eq!(asked.kind, QuestionKind::Text);
}

#[test]
fn other_typing_mode_is_free_text() {
    // The digits do nothing while the composer has the answer, so a pick would be lost.
    let asked = question(CLARIFY_OTHER);
    assert_eq!(asked.text, "Which deploy target should I use?");
    assert_eq!(asked.kind, QuestionKind::Text);
}

#[test]
fn idle_and_working_screens_ask_nothing() {
    assert!(read_question(&view(IDLE), 1).is_none());
    assert!(read_question(&view(WORKING), 2).is_none());
}
