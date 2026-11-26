//! Reads a pane screen from a file and prints what the adapter makes of it.
//!
//! ```text
//! herdr --session at-hermes2 pane read w1:p1 --source visible > /tmp/screen.txt
//! cargo run -q -p at-hermes --example zen -- /tmp/screen.txt
//! ```
//!
//! `ZEN_HERDR_SESSION` and `ZEN_PANE` name the live pane, so the store and
//! session come from its Hermes process as the host finds them; `ZEN_TITLE`
//! is the pane's terminal title.
//!
//! Prints the question (if any) with the keys each answer would send, the
//! status bar, a failed turn, the subagent dock, the session the pane maps
//! to, the zen turns, and how long the store read took. Text is cut to 40 characters.

use std::time::Instant;

use at_harness::{Adapter, PaneView};
use at_hermes::{Hermes, Store};
use at_proto::{Answer, Question, QuestionKind, Turn};

fn main() {
    let path = match std::env::args().nth(1) {
        Some(path) => path,
        None => {
            eprintln!("usage: zen <screen-file>");
            std::process::exit(2);
        }
    };
    if let Err(error) = run(&path) {
        eprintln!("zen: {error}");
        std::process::exit(1);
    }
}

fn run(path: &str) -> Result<(), String> {
    let screen = std::fs::read_to_string(path).map_err(|error| format!("{path}: {error}"))?;
    let cwd = std::env::var("ZEN_CWD").unwrap_or_default();
    let herdr_session = std::env::var("ZEN_HERDR_SESSION").unwrap_or_default();
    let pane_id = std::env::var("ZEN_PANE").unwrap_or_else(|_| "w1:p1".to_owned());
    let title = std::env::var("ZEN_TITLE").unwrap_or_default();
    let view = PaneView {
        session: None,
        herdr_session: &herdr_session,
        pane_id: &pane_id,
        cwd: &cwd,
        agent_name: None,
        title: &title,
        screen: &screen,
    };

    match Hermes.question(&view, 1) {
        Some(question) => {
            println!("question: {}", describe(&question));
            for answer in answers(&question) {
                println!(
                    "  {:?}: {}",
                    answer,
                    match Hermes.answer(&view, &answer) {
                        Ok(actions) => format!("{actions:?}"),
                        Err(error) => format!("{error:?}"),
                    }
                );
            }
        }
        None => println!("question: none"),
    }
    println!("working: {:?}", Hermes.working(&view));
    let subagents = Hermes.subagents(&view);
    match Hermes.failure(&view) {
        Some(failure) => println!("failure: {} -> {}", redact(&failure.prompt, 40), redact(&failure.text, 40)),
        None => println!("failure: none"),
    }
    println!("subagents: {} live", subagents.live);
    for subagent in &subagents.shown {
        println!("  {} {:?} {:?}", redact(&subagent.goal, 40), subagent.elapsed, subagent.activity);
    }

    let store = Store::for_pane(&view).ok_or("no Hermes store for this pane")?;
    println!("store: {}", store.path().display());
    let session = store.session_id(&view);
    println!("session: {}", session.as_deref().unwrap_or("-"));

    let started = Instant::now();
    let turns = store.turns_for(&view).unwrap_or_default();
    let elapsed = started.elapsed().as_secs_f64() * 1000.0;
    let rows = session.as_deref().map_or(0, |session| store.messages_for(session).len());
    println!("store: {rows} rows, {} turns, {elapsed:.1} ms", turns.len());

    for turn in turns.iter().take(5) {
        println!("  turn: {}", redact(&show(turn), 40));
    }
    Ok(())
}

fn describe(question: &Question) -> String {
    match &question.kind {
        QuestionKind::Approve { command, .. } => format!(
            "Approve({:?}) {:?}",
            command.as_deref().map(|command| redact(command, 40)),
            redact(&question.text, 80)
        ),
        QuestionKind::Choose { options } => {
            format!("Choose{options:?} {:?}", redact(&question.text, 80))
        }
        QuestionKind::Text => format!("Text {:?}", redact(&question.text, 80)),
        QuestionKind::Secret { need, .. } => format!("Secret {need:?}"),
        QuestionKind::Unreadable { tail } => format!("Unreadable{{{} lines}}", tail.len()),
    }
}

fn answers(question: &Question) -> Vec<Answer> {
    match &question.kind {
        QuestionKind::Approve { .. } => vec![Answer::Allow, Answer::Deny],
        QuestionKind::Choose { options } => {
            let mut answers: Vec<Answer> = (0..options.len())
                .filter_map(|index| u16::try_from(index).ok())
                .map(Answer::Pick)
                .collect();
            if options.last().is_some_and(|label| label.to_lowercase().starts_with("other")) {
                answers.push(Answer::Reply("typed answer".to_owned()));
            }
            answers
        }
        QuestionKind::Text | QuestionKind::Secret { .. } => vec![Answer::Reply("typed answer".to_owned())],
        QuestionKind::Unreadable { .. } => Vec::new(),
    }
}

fn show(turn: &Turn) -> String {
    match turn {
        Turn::You { text, answered, queued, .. } => format!("you({answered}, queued {queued}) {text}"),
        Turn::Agent { text, complete, .. } => format!("agent({complete}) {text}"),
        Turn::Tool { verb, title } => format!("tool {verb} {title}"),
        Turn::Note { text } => format!("note {text}"),
        Turn::Compacted { at } => format!("compacted {at:?}"),
    }
}

fn redact(text: &str, limit: usize) -> String {
    let line = text.replace('\n', " ⏎ ");
    if line.chars().count() <= limit {
        line
    } else {
        let mut short: String = line.chars().take(limit).collect();
        short.push('…');
        short
    }
}
