//! Zen turns from rows of the Hermes session store.

use at_hermes::{turns_from_messages, StoredMessage};
use at_proto::Turn;

fn row(role: &str, content: Option<&str>) -> StoredMessage {
    StoredMessage {
        role: role.to_owned(),
        content: content.map(str::to_owned),
        tool_calls: None,
        timestamp: 1_794_423_000.0,
        finish_reason: None,
        display_kind: None,
        display_metadata: None,
        compressed: false,
    }
}

fn user(text: &str) -> StoredMessage {
    row("user", Some(text))
}

fn agent(text: &str) -> StoredMessage {
    let mut message = row("assistant", Some(text));
    message.finish_reason = Some("stop".to_owned());
    message
}

fn calls(name: &str, arguments: &str) -> StoredMessage {
    let mut message = row("assistant", None);
    message.finish_reason = Some("tool_calls".to_owned());
    message.tool_calls = Some(format!(
        r#"[{{"id":"call_1","type":"function","function":{{"name":"{name}","arguments":{}}}}}]"#,
        serde_json::Value::String(arguments.to_owned())
    ));
    message
}

#[test]
fn user_and_assistant_become_you_and_agent() {
    let turns = turns_from_messages(&[user("run the tests"), agent("They pass.")]);
    assert_eq!(
        turns,
        vec![
            Turn::You { text: "run the tests".to_owned(), at: Some(1_794_423_000), answered: true, queued: false, media: Vec::new() },
            Turn::Agent { text: "They pass.".to_owned(), complete: true, media: Vec::new() },
        ]
    );
}

#[test]
fn a_tool_call_becomes_one_short_line() {
    let turns = turns_from_messages(&[
        user("clean the build"),
        calls("terminal", r#"{"command":"rm -rf build"}"#),
        row("tool", Some(r#"{"output":"","exit_code":0}"#)),
        agent("Done."),
    ]);
    assert_eq!(
        turns,
        vec![
            Turn::You { text: "clean the build".to_owned(), at: Some(1_794_423_000), answered: true, queued: false, media: Vec::new() },
            Turn::Tool { verb: "ran".to_owned(), title: "rm -rf build".to_owned() },
            Turn::Agent { text: "Done.".to_owned(), complete: true, media: Vec::new() },
        ]
    );
}

#[test]
fn verbs_follow_the_tool_name() {
    let turns = turns_from_messages(&[
        calls("read_file", r#"{"path":"/home/aguxez/notes.md"}"#),
        calls("write_file", r#"{"path":"/tmp/out.md"}"#),
        calls("patch", r#"{"file_path":"src/lib.rs"}"#),
        calls("search_files", r#"{"pattern":"sessionLabel"}"#),
        calls("web_search", r#"{"query":"herdr send-keys"}"#),
        calls("delegate_task", r#"{"prompt":"find the flake"}"#),
        calls("some_new_tool", r#"{"whatever":1}"#),
    ]);
    let verbs: Vec<String> = turns
        .into_iter()
        .map(|turn| match turn {
            Turn::Tool { verb, title } => format!("{verb} {title}"),
            other => panic!("expected a tool turn, got {other:?}"),
        })
        .collect();
    assert_eq!(
        verbs,
        [
            "read /home/aguxez/notes.md",
            "wrote /tmp/out.md",
            "edited src/lib.rs",
            "searched sessionLabel",
            "searched herdr send-keys",
            "delegated find the flake",
            "some_new_tool ",
        ]
    );
}

#[test]
fn a_long_command_title_is_elided_to_one_line() {
    let command = format!("git commit -am '{}'", "x".repeat(120));
    let turns = turns_from_messages(&[calls("terminal", &format!(r#"{{"command":"{command}"}}"#))]);
    match &turns[0] {
        Turn::Tool { title, .. } => {
            assert_eq!(title.chars().count(), 72);
            assert!(title.ends_with('…'));
        }
        other => panic!("expected a tool turn, got {other:?}"),
    }
}

#[test]
fn tool_output_and_system_rows_are_skipped_and_a_summary_marks_the_compaction() {
    let mut summary = row("user", Some("[compacted summary]"));
    summary.compressed = true;
    let mut hidden = row("assistant", Some("internal note"));
    hidden.display_kind = Some("hidden".to_owned());
    let turns = turns_from_messages(&[
        row("system", Some("you are Hermes")),
        summary,
        hidden,
        row("tool", Some("output nobody reads")),
        user("hello"),
    ]);
    assert_eq!(
        turns,
        vec![
            Turn::Compacted { at: Some(1_794_423_000) },
            Turn::You { text: "hello".to_owned(), at: Some(1_794_423_000), answered: false, queued: false, media: Vec::new() },
        ]
    );
}

#[test]
fn a_you_turn_is_answered_once_the_agent_replies() {
    let turns = turns_from_messages(&[user("first"), agent("one"), user("second")]);
    let answered: Vec<bool> = turns
        .iter()
        .filter_map(|turn| match turn {
            Turn::You { answered, .. } => Some(*answered),
            _ => None,
        })
        .collect();
    assert_eq!(answered, [true, false]);
}

#[test]
fn a_streaming_reply_is_incomplete() {
    let mut streaming = row("assistant", Some("half a sen"));
    streaming.finish_reason = None;
    assert_eq!(
        turns_from_messages(&[user("hi"), streaming]),
        vec![
            Turn::You { text: "hi".to_owned(), at: Some(1_794_423_000), answered: true, queued: false, media: Vec::new() },
            Turn::Agent { text: "half a sen".to_owned(), complete: false, media: Vec::new() },
        ]
    );

    let unfinished_but_followed = {
        let mut message = row("assistant", Some("a whole reply"));
        message.finish_reason = None;
        message
    };
    let turns = turns_from_messages(&[unfinished_but_followed, user("next")]);
    assert_eq!(turns[0], Turn::Agent { text: "a whole reply".to_owned(), complete: true, media: Vec::new() });
}

#[test]
fn every_tool_call_gets_a_title_from_its_arguments() {
    let turns = turns_from_messages(&[
        calls("skill_view", r#"{"name":"agent-terminal-dev"}"#),
        calls("execute_code", r#"{"code":"\nimport sqlite3, json\ndb = 1"}"#),
        calls("browser_exec", r##"{"code":"# Searching Amazon for paper towels\nnew_tab(1)","timeout_s":60}"##),
        calls("vision_analyze", r#"{"image_url":"/tmp/shot.png","question":"what is on the left?"}"#),
        calls("web_extract", r#"{"urls":["https://example.com/a","https://example.com/b"],"char_limit":8000}"#),
        calls("tool_call", r#"{"calls":[{"name":"chat_history_lookup","arguments":{"query":"raw view"}}]}"#),
        calls("clarify", r#"{"questions":[{"question":"Which deploy target?","choices":["staging"]}]}"#),
        calls("delegate_task", r#"{"tasks":[{"goal":"Implement the start menu","context":"repo"}]}"#),
        calls("manage_connections", r#"{"action":"status"}"#),
    ]);
    let lines: Vec<String> = turns
        .into_iter()
        .map(|turn| match turn {
            Turn::Tool { verb, title } => format!("{verb} {title}"),
            other => panic!("expected a tool turn, got {other:?}"),
        })
        .collect();
    assert_eq!(
        lines,
        [
            "loaded agent-terminal-dev",
            "ran import sqlite3, json",
            "ran # Searching Amazon for paper towels",
            "vision_analyze /tmp/shot.png",
            "opened https://example.com/a",
            "tool_call chat_history_lookup",
            "clarify Which deploy target?",
            "delegated Implement the start menu",
            "manage_connections status",
        ]
    );
}

#[test]
fn a_reply_that_shows_files_keeps_its_markdown_for_the_host_to_read() {
    let turns = turns_from_messages(&[user("show me"), agent("Saved it.\n\n![shot](/tmp/shot.png)\nMEDIA:/tmp/clip.mp4")]);
    let Some(Turn::Agent { text, .. }) = turns.last() else { panic!("an agent turn") };
    let (shown, found) = at_harness::reply_media::read_reply(text, |target| {
        let at_harness::reply_media::Target::Path(path) = target else { return None };
        Some(at_proto::Media { id: path.bytes().map(|byte| format!("{byte:02x}")).collect::<String>().repeat(3)[..64].to_owned(), kind: at_harness::reply_media::path_kind(path)?, file: None })
    });
    assert_eq!(shown, "Saved it.");
    assert_eq!(found.iter().map(|item| item.kind).collect::<Vec<_>>(), [at_proto::MediaKind::Photo, at_proto::MediaKind::Video]);
}
