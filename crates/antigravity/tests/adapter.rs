// Helpers outside `#[test]` fns, which clippy.toml's test allowance does not reach.
#![allow(clippy::unwrap_used, clippy::expect_used)]

use at_antigravity::Antigravity;
use at_harness::{Adapter, AnswerError, KeyAction, PaneView};
use at_proto::{Answer, QuestionKind};

fn fixture(name: &str) -> String {
    std::fs::read_to_string(format!("{}/tests/fixtures/{name}.txt", env!("CARGO_MANIFEST_DIR"))).expect("captured screen")
}

fn view(screen: &str) -> PaneView<'_> {
    PaneView { herdr_session: "at-antigravity-auth", pane_id: "w1:p1", cwd: "/tmp/agent-terminal-antigravity", agent_name: None, session: None, title: "", screen }
}

#[test]
fn approvals_keep_the_command_and_answer_from_either_cursor_position() {
    for (name, cursor) in [("approval", 0), ("approval-deny-selected", 1)] {
        let screen = fixture(name);
        let view = view(&screen);
        let question = Antigravity.question(&view, 42).expect("approval");
        assert_eq!(question.episode, 42);
        assert_eq!(question.kind, QuestionKind::Approve { command: Some("printf ANTIGRAVITY_TOOL_OK".into()), more: vec![] });
        for (answer, target) in [(Answer::Allow, 0), (Answer::Deny, 1)] {
            let actions = Antigravity.answer(&view, &answer).expect("answer");
            let keys: Vec<&str> = actions.iter().filter_map(|action| match action { KeyAction::Keys(keys) => Some(keys), _ => None })
                .flatten().map(String::as_str).collect();
            let expected = if cursor == target { vec!["enter"] } else if cursor < target { vec!["down", "enter"] } else { vec!["up", "enter"] };
            assert_eq!(keys, expected, "{name}: {answer:?}");
        }
        assert_eq!(Antigravity.answer(&view, &Answer::Reply("yes".into())), Err(AnswerError::Mismatch));
        assert_eq!(Antigravity.working(&view), None, "an approval is not a running turn");
    }
}

#[test]
fn trust_and_structured_questions_preserve_every_choice_including_write_in() {
    for (name, options) in [
        ("trust", vec!["Yes, I trust this folder", "No, exit"]),
        ("question-pending", vec!["(Recommended) Red", "Blue", "Write-in..."]),
    ] {
        let screen = fixture(name);
        let question = Antigravity.question(&view(&screen), 7).expect("question");
        assert_eq!(question.kind, QuestionKind::Choose { options: options.into_iter().map(str::to_owned).collect() });
        assert_eq!(Antigravity.answer(&view(&screen), &Answer::Pick(99)), Err(AnswerError::Mismatch));
    }
    let screen = fixture("question-pending");
    let actions = Antigravity.answer(&view(&screen), &Answer::Reply("Purple".into())).expect("write-in");
    assert!(matches!(&actions[0], KeyAction::Keys(keys) if keys == &["down", "down"]));
    assert!(actions.contains(&KeyAction::Paste("Purple".into())));
    assert_eq!(actions.last(), Some(&KeyAction::Keys(vec!["enter".into()])));
    let screen = fixture("text-question");
    assert_eq!(Antigravity.question(&view(&screen), 7).expect("text field").kind, QuestionKind::Text);
    assert_eq!(Antigravity.answer(&view(&screen), &Answer::Pick(0)), Err(AnswerError::Mismatch));
    for name in ["question-pending", "text-question"] {
        let screen = fixture(name);
        let reply = "Purple\nand blue";
        let actions = Antigravity.answer(&view(&screen), &Answer::Reply(reply.into())).expect("multiline answer");
        assert!(actions.contains(&KeyAction::Paste(reply.into())), "newlines must remain inside one answer");
        assert!(!actions.iter().any(|action| matches!(action, KeyAction::Text(text) if text.contains('\n'))));
    }
}

#[test]
fn composer_confirmation_distinguishes_drafts_from_sent_messages_and_placeholders() {
    let prompt = "Reply with exactly ANTIGRAVITY_ADAPTER_OK. No tools.";
    for (name, expected) in [("composer-held-strict", true), ("completed", false), ("working", false)] {
        let screen = fixture(name);
        assert_eq!(Antigravity.unsent(&view(&screen), prompt), Some(expected), "{name}");
    }
    let screen = fixture("composer-working-held");
    assert_eq!(Antigravity.unsent(&view(&screen), "After that, reply with QUEUED_OK."), Some(true));
    let screen = fixture("approval");
    assert_eq!(Antigravity.unsent(&view(&screen), "Yes, run command"), None, "a picker is not the composer");
}

#[test]
fn an_empty_composer_is_told_from_a_draft_and_from_a_photo_waiting_above_it() {
    for (name, empty) in [("completed", true), ("photo-sent", true), ("composer-held-strict", false), ("composer-working-held", false), ("photo-held", false), ("interrupted", false)] {
        let screen = fixture(name);
        assert_eq!(Antigravity.composer_empty(&view(&screen)), Some(empty), "{name}");
    }
    let screen = fixture("approval");
    assert_eq!(Antigravity.composer_empty(&view(&screen)), None, "a picker is not the composer");
}

#[test]
fn the_composer_and_its_chrome_start_at_the_rule_above_it() {
    let screen = fixture("completed");
    let lines = at_harness::screen::lines(&screen);
    let top = Antigravity.composer_top(&view(&screen)).expect("a composer");
    assert!(lines[top].starts_with('─') && lines[top + 1].starts_with('>'), "{:?}", &lines[top..]);
    assert!(lines[..top].iter().any(|line| line.contains("ANTIGRAVITY_ADAPTER_OK")), "the reply is above it");
}

#[test]
fn queued_turns_stay_working_and_escape_returns_the_queue_to_the_composer() {
    let screen = fixture("queued");
    assert_eq!(Antigravity.queued(&view(&screen)), 1);
    assert!(Antigravity.working(&view(&screen)).is_some());
    let screen = fixture("interrupted");
    assert_eq!(Antigravity.working(&view(&screen)), None);
    assert_eq!(Antigravity.queued(&view(&screen)), 0);
    assert_eq!(Antigravity.unsent(&view(&screen), "After that, reply with QUEUED_OK."), Some(true));
}

#[test]
fn idle_and_command_popups_never_become_questions_or_working_turns() {
    for name in ["completed", "interrupted", "slash"] {
        let screen = fixture(name);
        assert_eq!(Antigravity.question(&view(&screen), 1), None, "{name}");
        assert_eq!(Antigravity.working(&view(&screen)), None, "{name}");
    }
}

#[test]
fn a_fresh_pane_never_reads_another_conversation_from_its_folder() {
    assert_eq!(Antigravity.turns(&view("")), Some(vec![]));
    let mut pane = view("");
    pane.session = Some("../../someone-else");
    assert_eq!(Antigravity.turns(&pane), None);
}

#[test]
fn native_photos_live_above_the_composer_until_sent() {
    for name in ["photo-held", "photo-caption-held"] {
        let screen = fixture(name);
        assert_eq!(Antigravity.unsent(&view(&screen), ""), Some(true), "{name}");
    }
    let screen = fixture("photo-caption-held");
    assert_eq!(Antigravity.unsent(&view(&screen), "Reply with only IMAGE_OK. No tools."), Some(true));
    let screen = fixture("photo-sent");
    assert_eq!(Antigravity.unsent(&view(&screen), ""), Some(false));
    assert_eq!(Antigravity.unsent(&view(&screen), "Reply with only IMAGE_OK. No tools."), Some(false));

    let queued_media = "\
⡿  Working...
▸ (attached media) (alt+m to send immediately)
────────────────────────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────────────────────────
  Press up to edit queued messages                         auto · Gemini Neon · medium";
    assert_eq!(Antigravity.unsent(&view(queued_media), ""), Some(false));
    assert_eq!(Antigravity.composer_empty(&view(queued_media)), Some(true));
}

#[test]
fn children_of_an_idle_parent_keep_their_goal_clock_and_activity() {
    let screen = fixture("subagents");
    let children = Antigravity.subagents(&view(&screen));
    assert_eq!(children.live, 1);
    assert_eq!(children.shown[0].goal, "Adapter Probe");
    assert_eq!(children.shown[0].elapsed, Some(55));
    assert!(children.shown[0].activity.as_deref().is_some_and(|text| text.starts_with("The core issue")));
    assert_eq!(Antigravity.working(&view(&screen)), None);
    assert_eq!(Antigravity.unsent(&view(&screen), ""), Some(false));
    let screen = fixture("subagents-finished");
    assert_eq!(Antigravity.subagents(&view(&screen)).live, 0);
}

#[test]
fn multi_select_is_left_to_the_terminal_instead_of_sending_an_incomplete_answer() {
    let screen = fixture("multi-select");
    assert!(matches!(Antigravity.question(&view(&screen), 1).expect("blocked question").kind, QuestionKind::Unreadable { .. }));
    assert_eq!(Antigravity.answer(&view(&screen), &Answer::Pick(0)), Err(AnswerError::Mismatch));
    assert_eq!(Antigravity.answer(&view(&screen), &Answer::Reply("Red".into())), Err(AnswerError::Mismatch));
    assert_eq!(Antigravity.working(&view(&screen)), None);
}

#[test]
fn a_file_approval_keeps_its_target_at_every_captured_terminal_width() {
    for name in ["file-approval-45", "file-approval-80", "file-approval-120"] {
        let screen = fixture(name);
        assert_eq!(Antigravity.question(&view(&screen), 1).expect("permission").kind,
            QuestionKind::Approve { command: Some("Read: /tmp/agent-terminal-antigravity/adapter-public-fixture.txt".into()), more: vec![] }, "{name}");
        assert_eq!(Antigravity.answer(&view(&screen), &Answer::Allow).expect("allow").last(), Some(&KeyAction::Keys(vec!["enter".into()])));
    }
}

#[test]
fn background_processes_outlive_the_parent_turn_and_leave_when_the_footer_stops_counting() {
    for name in ["background-starting", "background-running"] {
        let screen = fixture(name);
        let processes = Antigravity.processes(&view(&screen));
        assert_eq!(processes.live, 1);
        assert_eq!(processes.shown[0].command, "sleep 40");
        assert_eq!(processes.shown[0].elapsed, None, "the dock draws a start timestamp, not an elapsed clock");
    }
    let screen = fixture("background-running");
    assert_eq!(Antigravity.working(&view(&screen)), None);
    let screen = fixture("background-starting");
    let busy = Antigravity.working(&view(&screen)).expect("parent still running");
    assert!(!busy.extras.iter().any(|extra| extra.contains("task(s)")));
    let screen = fixture("background-ended");
    assert_eq!(Antigravity.processes(&view(&screen)).live, 0);
}

#[test]
fn a_file_edit_and_a_file_creation_are_approvals_that_name_the_file() {
    for (name, file) in [("file-edit-approval", "/work/scenario/tree/notes.txt"), ("file-create-approval", "/work/scenario/tree/new.txt")] {
        let screen = fixture(name);
        let view = view(&screen);
        let kind = Antigravity.question(&view, 1).expect("approval").kind;
        let QuestionKind::Approve { command: Some(command), more } = &kind else { panic!("{name}: {kind:?}") };
        assert!(command.starts_with(file) && more.is_empty(), "{name}: {kind:?}");
        for (answer, keys) in [(Answer::Allow, vec!["enter"]), (Answer::Deny, vec!["down", "enter"])] {
            let actions = Antigravity.answer(&view, &answer).expect("answer");
            let sent: Vec<&str> = actions.iter().filter_map(|action| match action { KeyAction::Keys(keys) => Some(keys), _ => None })
                .flatten().map(String::as_str).collect();
            assert_eq!(sent, keys, "{name}: {answer:?}");
        }
    }
}
