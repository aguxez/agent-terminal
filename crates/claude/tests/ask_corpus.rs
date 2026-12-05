//! The ask reader against Claude Code's own screens.
//!
//! `fixtures/ask-corpus.jsonl` holds every ask shape `scripts/claude-ask-corpus.py`
//! raised in a live Claude Code (trust prompt, single and batched
//! `AskUserQuestion`, multi-select, Spanish text, labels that look like list
//! markers, Bash and edit approvals), each redrawn at 21 widths from 24 to 140
//! columns. Every case carries what a reader must recover. The property tests
//! then move those screens around a pane and cut them.
//!
//! Choice labels are held to their first words: an `AskUserQuestion` label that
//! wraps continues at the same column as its description, and the screen text
//! alone cannot tell the two apart. Answers go by row, never by label.

// Helpers outside `#[test]` fns, which clippy.toml's test allowance does not reach.
#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::sync::OnceLock;

use at_claude::Claude;
use at_harness::{Adapter, KeyAction, PaneView};
use at_proto::{Answer, QuestionKind};
use proptest::prelude::*;
use serde_json::Value;

const CORPUS: &str = include_str!("fixtures/ask-corpus.jsonl");
const IDLE: &str = include_str!("fixtures/idle.txt");

struct Case {
    name: String,
    screen: String,
    expect: Value,
}

fn corpus() -> &'static [Case] {
    static CASES: OnceLock<Vec<Case>> = OnceLock::new();
    CASES.get_or_init(|| {
        CORPUS
            .lines()
            .filter(|line| !line.trim().is_empty())
            .map(|line| {
                let value: Value = serde_json::from_str(line).expect("a corpus line is JSON");
                Case {
                    name: value["name"].as_str().expect("name").to_owned(),
                    screen: value["screen"].as_str().expect("screen").to_owned(),
                    expect: value["expect"].clone(),
                }
            })
            .collect()
    })
}

fn view(screen: &str) -> PaneView<'_> {
    PaneView { session: None, herdr_session: "at-test", pane_id: "w1:p1", cwd: "/tmp", agent_name: Some("claude-1"), title: "claude", screen }
}

fn words(text: &str) -> String {
    text.replace('│', " ").split_whitespace().collect::<Vec<_>>().join(" ")
}

fn strings(value: &Value) -> Vec<String> {
    value.as_array().map(|items| items.iter().filter_map(Value::as_str).map(words).collect()).unwrap_or_default()
}

/// Whether the screen still shows the ask's footer: a panel taller than the
/// pane scrolls it away, and then nothing on screen can be answered.
fn has_footer(screen: &str) -> bool {
    let rows: Vec<&str> = screen.lines().collect();
    let Some(last) = rows.iter().rposition(|row| !row.trim().is_empty()) else { return false };
    let first = rows[..=last].iter().rposition(|row| row.trim().is_empty()).map_or(0, |blank| blank + 1);
    words(&rows[first..=last].join(" ")).contains("Esc to cancel")
}

/// What is wrong with the read of `screen` for `case`, or nothing.
fn check(case: &Case, screen: &str) -> Option<String> {
    let expect = &case.expect;
    let question = Claude.question(&view(screen), 1);
    if !has_footer(&case.screen) {
        return question.map(|question| format!("read {:?} from a screen whose footer scrolled away", question.kind));
    }
    let Some(question) = question else { return Some("no question".to_owned()) };
    if expect["multi"].as_bool() == Some(true) {
        // A multi-select is answered by ticking rows and walking to Submit,
        // which the adapter does not do: the phone sends the user to raw.
        return (!matches!(question.kind, QuestionKind::Unreadable { .. })).then(|| format!("multi-select read as {:?}", question.kind));
    }
    let text = words(&question.text);
    if let Some(want) = expect["text"].as_str() {
        if !text.contains(&words(want)) {
            return Some(format!("text {text:?}, want {:?}", words(want)));
        }
    }
    if let Some(stray) = ["Tip:", "☐", "←", "→", "Esc to cancel", "Enter to select"].iter().find(|stray| text.contains(**stray)) {
        return Some(format!("text holds {stray:?}: {text:?}"));
    }
    for want in strings(&expect["text_contains"]) {
        if !text.contains(&want) {
            return Some(format!("text {text:?} lacks {want:?}"));
        }
    }
    let options = match &question.kind {
        QuestionKind::Choose { options } => options.iter().map(|option| words(option)).collect::<Vec<_>>(),
        QuestionKind::Approve { more, .. } => std::iter::once("Yes".to_owned())
            .chain(more.iter().map(|way| words(way)))
            .chain(["No".to_owned()])
            .collect::<Vec<_>>(),
        other => return Some(format!("kind {other:?}")),
    };
    let want = strings(&expect["options"]);
    if !want.is_empty() {
        let fits = options.len() == want.len() && options.iter().zip(&want).all(|(got, want)| !got.is_empty() && (want == got || want.starts_with(&format!("{got} "))));
        if !fits {
            return Some(format!("options {options:?}, want {want:?}"));
        }
    }
    for want in strings(&expect["options_contains"]) {
        if !options.iter().any(|got| want == *got || want.starts_with(&format!("{got} ")) || got.starts_with(&want)) {
            return Some(format!("options {options:?} lack {want:?}"));
        }
    }
    if expect["cursor"].as_u64() == Some(0) && matches!(question.kind, QuestionKind::Choose { .. } | QuestionKind::Approve { .. }) {
        let cursor_row = if matches!(question.kind, QuestionKind::Approve { .. }) { Answer::Allow } else { Answer::Pick(0) };
        let first = Claude.answer(&view(screen), &cursor_row);
        if first != Ok(vec![KeyAction::Keys(vec!["enter".to_owned()])]) {
            return Some(format!("picking the cursor row sends {first:?}"));
        }
    }
    None
}

/// Decision AM: every captured approval, at every width, is an approval, so
/// the phone and the notification answer it with Allow / Deny.
#[test]
fn every_captured_approval_reads_as_an_approval() {
    let approvals: Vec<&Case> = corpus().iter().filter(|case| case.name.starts_with("approval")).collect();
    assert!(approvals.len() >= 40, "the corpus has {} approvals", approvals.len());
    let missed: Vec<String> = approvals
        .iter()
        .filter_map(|case| {
            let kind = Claude.question(&view(&case.screen), 1).map(|question| question.kind);
            (!matches!(kind, Some(QuestionKind::Approve { .. }))).then(|| format!("{}: {kind:?}", case.name))
        })
        .collect();
    assert!(missed.is_empty(), "{} approvals did not read as one:\n{}", missed.len(), missed.join("\n"));
}

#[test]
fn every_captured_ask_reads_back_as_claude_drew_it() {
    let cases = corpus();
    assert!(cases.len() >= 100, "the corpus has {} cases", cases.len());
    let failures: Vec<String> = cases.iter().filter_map(|case| check(case, &case.screen).map(|why| format!("{}: {why}", case.name))).collect();
    assert!(failures.is_empty(), "{} of {} asks read wrong:\n{}", failures.len(), cases.len(), failures.join("\n"));
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(512))]

    /// Transcript above the ask and a left margin do not change what it asks.
    #[test]
    fn an_ask_reads_the_same_under_any_transcript(index in any::<prop::sample::Index>(), above in 0usize..30, margin in 0usize..3) {
        let case = &corpus()[index.index(corpus().len())];
        let transcript: Vec<&str> = IDLE.lines().collect();
        let pad = " ".repeat(margin);
        let mut rows: Vec<String> = transcript[transcript.len().saturating_sub(above)..].iter().map(|row| (*row).to_owned()).collect();
        rows.extend(case.screen.lines().map(|row| if row.is_empty() { String::new() } else { format!("{pad}{row}") }));
        let screen = rows.join("\n");
        prop_assert_eq!(check(case, &screen), None, "{}", screen);
    }

    /// A screen whose footer is gone (scrolled, half drawn) asks nothing.
    #[test]
    fn an_ask_without_its_footer_is_not_a_question(index in any::<prop::sample::Index>()) {
        let case = &corpus()[index.index(corpus().len())];
        let rows: Vec<&str> = case.screen.lines().collect();
        let Some(last) = rows.iter().rposition(|row| row.contains("Esc to")) else { return Ok(()) };
        let cut = rows[..last].iter().rposition(|row| row.trim().is_empty()).unwrap_or(last);
        let screen = rows[..cut].join("\n");
        prop_assert!(Claude.question(&view(&screen), 1).is_none(), "{}", screen);
    }
}
