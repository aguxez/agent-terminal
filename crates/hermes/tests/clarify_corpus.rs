//! The TUI clarify reader against Hermes's own renderer.
//!
//! `fixtures/tui/clarify-corpus.jsonl` holds random asks that
//! `scripts/hermes-clarify-corpus.sh` drew with the installed Hermes's
//! `ClarifyPrompt`: every width from a narrow phone to a wide desktop, long
//! questions, line breaks, wrapped choices, batches with answered questions,
//! and words that look like the prompt's own markers (`·`, `▸`, `1.`, `>`).
//! Each case carries what the reader must recover. The property tests then
//! put those screens inside a pane the way Hermes does (transcript above,
//! composer and status bar below, any left margin) and expect the same read.
//!
//! `CLARIFY_CORPUS=<file>` runs a bigger corpus made with another seed.

// Helpers outside `#[test]` fns, which clippy.toml's test allowance does not reach.
#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::sync::OnceLock;

use at_harness::{Adapter, KeyAction, PaneView};
use at_hermes::Hermes;
use at_proto::{Answer, QuestionKind};
use proptest::prelude::*;
use serde_json::Value;

const CORPUS: &str = include_str!("fixtures/tui/clarify-corpus.jsonl");
const TRANSCRIPT: &str = include_str!("fixtures/tui/clarify-choices.txt");

struct Case {
    cols: usize,
    screen: String,
    text: String,
    choices: Option<Vec<String>>,
    multi: bool,
}

fn corpus() -> &'static [Case] {
    static CASES: OnceLock<Vec<Case>> = OnceLock::new();
    CASES.get_or_init(|| {
        let text = match std::env::var("CLARIFY_CORPUS") {
            Ok(path) => std::fs::read_to_string(&path).unwrap_or_else(|error| panic!("{path}: {error}")),
            Err(_) => CORPUS.to_owned(),
        };
        text.lines().skip(1).filter(|line| !line.trim().is_empty()).map(case).collect()
    })
}

fn case(line: &str) -> Case {
    let value: Value = serde_json::from_str(line).expect("a corpus line is JSON");
    let expect = &value["expect"];
    let strings = |value: &Value| -> Vec<String> {
        value.as_array().expect("a list").iter().map(|item| item.as_str().expect("a string").to_owned()).collect()
    };
    Case {
        cols: usize::try_from(value["cols"].as_u64().expect("cols")).expect("cols fit"),
        screen: value["screen"].as_str().expect("screen").to_owned(),
        text: expect["text"].as_str().expect("text").to_owned(),
        choices: expect["choices"].as_array().map(|_| strings(&expect["choices"])),
        multi: expect["multi"].as_bool().expect("multi"),
    }
}

fn view(screen: &str) -> PaneView<'_> {
    PaneView {
        session: None,
        herdr_session: "at-test",
        pane_id: "w1:p1",
        cwd: "/tmp",
        agent_name: Some("hermes-1"),
        title: "hermes",
        screen,
    }
}

/// Words, so a reader is not held to where the renderer broke a row.
fn words(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// A word wider than the prompt is cut mid-word; the reader cannot tell
/// that cut from a wrap at a space without the pane's width, so it reads as
/// a space. Those cases only have to hold the same characters.
fn same(got: &str, want: &str, cols: usize) -> bool {
    let cut = want.split_whitespace().any(|word| word.chars().count() + 6 > cols);
    words(got) == words(want) || (cut && got.split_whitespace().collect::<String>() == want.split_whitespace().collect::<String>())
}

/// What is wrong with the read of `screen`, or nothing.
fn check(case: &Case, screen: &str) -> Option<String> {
    let Some(question) = Hermes.question(&view(screen), 1) else {
        return Some("no question".to_owned());
    };
    if !same(&question.text, &case.text, case.cols) {
        return Some(format!("text {:?}, want {:?}", question.text, words(&case.text)));
    }
    match (&question.kind, &case.choices) {
        (QuestionKind::Text, None) => None,
        (QuestionKind::Choose { options }, Some(choices)) => {
            if options.len() != choices.len() || options.iter().zip(choices).any(|(got, want)| !same(got, want, case.cols)) {
                return Some(format!("options {options:?}, want {choices:?}"));
            }
            let mut keys = vec![KeyAction::Keys(vec!["1".to_owned()])];
            if case.multi {
                keys.push(KeyAction::Keys(vec!["enter".to_owned()]));
            }
            let picked = Hermes.answer(&view(screen), &Answer::Pick(0));
            (picked.as_ref() != Ok(&keys)).then(|| format!("first pick sends {picked:?}, want {keys:?}"))
        }
        (kind, want) => Some(format!("kind {kind:?}, want choices {want:?}")),
    }
}

/// The rows a TUI pane holds above and below the prompt zone.
fn surroundings() -> (Vec<&'static str>, Vec<&'static str>) {
    let lines: Vec<&str> = TRANSCRIPT.lines().collect();
    let heading = lines.iter().position(|line| line.trim() == "ask 1 question").expect("the fixture's heading");
    let footer = lines.iter().position(|line| line.trim_start().starts_with("0/1 answered")).expect("its footer");
    (lines[..heading].to_vec(), lines[footer + 1..].to_vec())
}

fn in_pane(case: &Case, above: usize, margin: usize) -> String {
    let (transcript, composer) = surroundings();
    let pad = " ".repeat(margin);
    let mut rows: Vec<String> = transcript[transcript.len().saturating_sub(above)..].iter().map(|row| (*row).to_owned()).collect();
    rows.push(String::new());
    rows.extend(case.screen.lines().map(|row| if row.is_empty() { String::new() } else { format!("{pad}{row}") }));
    rows.extend(composer.iter().map(|row| (*row).to_owned()));
    rows.join("\n")
}

#[test]
fn every_corpus_ask_reads_back_as_hermes_drew_it() {
    let cases = corpus();
    assert!(cases.len() >= 100, "the corpus has {} cases", cases.len());
    let failures: Vec<String> = cases
        .iter()
        .enumerate()
        .filter_map(|(index, case)| check(case, &case.screen).map(|why| format!("case {index} (cols {}): {why}\n{}", case.cols, case.screen)))
        .collect();
    assert!(
        failures.is_empty(),
        "{} of {} asks read wrong; first ones:\n\n{}",
        failures.len(),
        cases.len(),
        failures.iter().take(5).cloned().collect::<Vec<_>>().join("\n\n")
    );
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(512))]

    /// Where the ask sits in the pane does not change what it asks.
    #[test]
    fn an_ask_reads_the_same_anywhere_in_a_pane(index in any::<prop::sample::Index>(), above in 0usize..40, margin in 0usize..4) {
        let case = &corpus()[index.index(corpus().len())];
        let screen = in_pane(case, above, margin);
        prop_assert_eq!(check(case, &screen), None, "in pane:\n{}", screen);
    }

    /// A screen that lost its footer or heading (scrolled, half drawn) is not
    /// an ask: answering it would send keys to whatever is there instead.
    #[test]
    fn a_partial_ask_is_not_a_question(index in any::<prop::sample::Index>(), cut_top in any::<bool>()) {
        let case = &corpus()[index.index(corpus().len())];
        let rows: Vec<&str> = case.screen.lines().collect();
        let footer = rows.iter().rposition(|row| row.contains(" answered · ")).expect("a footer");
        let partial = if cut_top { rows[1..].join("\n") } else { rows[..footer].join("\n") };
        prop_assert!(Hermes.question(&view(&partial), 1).is_none(), "read a question from:\n{}", partial);
    }
}
