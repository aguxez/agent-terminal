//! The ask reader against Codex's own screens.
//!
//! `fixtures/ask-corpus.jsonl` holds every ask shape a live Codex 0.166 drew
//! (command, script and edit approvals, folder trust, the update prompt, the
//! `/model` and `/permissions` pickers, a picker with its cursor moved), each
//! redrawn at widths from a desktop to a narrow phone
//! (`scripts/codex-ask-corpus/`). Every case carries what a reader must
//! recover. Codex cuts a word that does not fit at the last column, so text is
//! compared without whitespace: what matters is that every character the
//! user approves is on the phone. The property tests move the screens under
//! a transcript and cut their footer.

// Helpers outside `#[test]` fns, which clippy.toml's test allowance does not reach.
#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::sync::OnceLock;

use at_codex::Codex;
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
    PaneView { session: None, herdr_session: "at-test", pane_id: "w1:p1", cwd: "/tmp", agent_name: Some("codex-1"), title: "codex", screen }
}

fn squashed(text: &str) -> String {
    text.split_whitespace().collect()
}

fn strings(value: &Value) -> Vec<String> {
    value.as_array().map(|items| items.iter().filter_map(Value::as_str).map(str::to_owned).collect()).unwrap_or_default()
}

/// What is wrong with the read of `screen` for `case`, or nothing.
fn check(case: &Case, screen: &str) -> Option<String> {
    let expect = &case.expect;
    let question = Codex.question(&view(screen), 1);
    if expect["unanswerable"].as_bool() == Some(true) {
        return match question {
            None => None,
            Some(question) if matches!(question.kind, QuestionKind::Unreadable { .. }) => None,
            Some(question) => Some(format!("answerable without its heading: {:?}", question.kind)),
        };
    }
    let Some(question) = question else { return Some("no question".to_owned()) };
    let text = squashed(&question.text);
    for want in strings(&expect["text_contains"]) {
        if !text.contains(&squashed(&want)) {
            return Some(format!("text {:?} lacks {want:?}", question.text));
        }
    }
    for stray in strings(&expect["text_lacks"]) {
        if text.contains(&squashed(&stray)) {
            return Some(format!("text {:?} holds {stray:?}", question.text));
        }
    }
    match (&question.kind, expect["approve"].as_str()) {
        (QuestionKind::Approve { command, .. }, Some(want)) => {
            if command.as_deref().map(squashed) != Some(squashed(want)) {
                return Some(format!("command {command:?}, want {want:?}"));
            }
        }
        (QuestionKind::Choose { options }, None) => {
            let want = strings(&expect["options"]);
            if options.iter().map(|option| squashed(option)).collect::<Vec<_>>() != want.iter().map(|option| squashed(option)).collect::<Vec<_>>() {
                return Some(format!("options {options:?}, want {want:?}"));
            }
        }
        (QuestionKind::Approve { more, .. }, None) => {
            let want = strings(&expect["options"]);
            let middle = want.get(1..want.len().saturating_sub(1)).unwrap_or_default();
            let fits = want.len() >= 2
                && want.first().is_some_and(|row| row.starts_with("Yes"))
                && want.last().is_some_and(|row| row.starts_with("No"))
                && more.iter().map(|way| squashed(way)).collect::<Vec<_>>() == middle.iter().map(|way| squashed(way)).collect::<Vec<_>>();
            if !fits {
                return Some(format!("approval with more {more:?}, want rows {want:?}"));
            }
        }
        (kind, want) => return Some(format!("kind {kind:?}, want approve {want:?}")),
    }
    let cursor = expect["cursor"].as_u64().and_then(|cursor| u16::try_from(cursor).ok()).unwrap_or(0);
    let answer = match &question.kind {
        QuestionKind::Approve { more, .. } => match usize::from(cursor) {
            0 => Answer::Allow,
            row if row > more.len() => Answer::Deny,
            _ => Answer::Pick(cursor.saturating_sub(1)),
        },
        _ => Answer::Pick(cursor),
    };
    let keys = Codex.answer(&view(screen), &answer);
    (keys != Ok(vec![KeyAction::Keys(vec!["enter".to_owned()])])).then(|| format!("answering the cursor row sends {keys:?}"))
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
            let kind = Codex.question(&view(&case.screen), 1).map(|question| question.kind);
            (!matches!(kind, Some(QuestionKind::Approve { .. }))).then(|| format!("{}: {kind:?}", case.name))
        })
        .collect();
    assert!(missed.is_empty(), "{} approvals did not read as one:\n{}", missed.len(), missed.join("\n"));
}

#[test]
fn every_captured_ask_reads_back_as_codex_drew_it() {
    let cases = corpus();
    assert!(cases.len() >= 100, "the corpus has {} cases", cases.len());
    let failures: Vec<String> = cases.iter().filter_map(|case| check(case, &case.screen).map(|why| format!("{}: {why}", case.name))).collect();
    assert!(failures.is_empty(), "{} of {} asks read wrong:\n{}", failures.len(), cases.len(), failures.join("\n"));
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(512))]

    /// Transcript above the ask does not change what it asks.
    #[test]
    fn an_ask_reads_the_same_under_any_transcript(index in any::<prop::sample::Index>(), above in 0usize..30) {
        let case = &corpus()[index.index(corpus().len())];
        let transcript: Vec<&str> = IDLE.lines().collect();
        let mut rows: Vec<&str> = transcript[transcript.len().saturating_sub(above)..].to_vec();
        rows.extend(case.screen.lines());
        let screen = rows.join("\n");
        prop_assert_eq!(check(case, &screen), None, "{}", screen);
    }

    /// A screen whose footer is gone (scrolled, half drawn) asks nothing.
    #[test]
    fn an_ask_without_its_footer_is_not_a_question(index in any::<prop::sample::Index>()) {
        let case = &corpus()[index.index(corpus().len())];
        let rows: Vec<&str> = case.screen.lines().collect();
        let Some(last) = rows.iter().rposition(|row| !row.trim().is_empty()) else { return Ok(()) };
        let cut = rows[..last].iter().rposition(|row| row.trim().is_empty()).unwrap_or(last);
        let screen = rows[..cut].join("\n");
        prop_assert!(Codex.question(&view(&screen), 1).is_none(), "{}", screen);
    }
}
