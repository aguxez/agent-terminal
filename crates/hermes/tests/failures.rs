//! Failed turns read off captured TUI screens: one per cause (no key, no
//! endpoint, a provider error the store keeps as a bare notice), at the
//! phone's width and wide, with a prompt that wraps.

use at_harness::{Adapter, Failure, PaneView};
use at_hermes::Hermes;

const NOT_PROCESSED: &str = "Your request was not processed. Send it again if you still want me to carry it out.";
const DID_NOT_COMPLETE: &str =
    "This turn did not complete. Some actions may already have run; verify their effects before resending.";
const LONG_PROMPT: &str = "ok, if thats safe lets change the role and also check that the guard still records all four devices as the baseline afterwards";
const NO_KEY: &str = "⚠️ No usable credentials found for provider 'zai'. Set GLM_API_KEY, ZAI_API_KEY, Z_AI_API_KEY.";
const SOMETHING_WENT_WRONG: &str = "⚠️ Something went wrong and I couldn't finish this reply. Use /retry to try again, or /new to start a fresh conversation. Technical details are in the gateway log (hermes logs).";

fn failure(screen: &str) -> Option<Failure> {
    Hermes.failure(&PaneView {
        session: None,
        herdr_session: "at-test",
        pane_id: "w1:p1",
        cwd: "/home/aguxez/.hermes/cache/scratch/tf/work",
        agent_name: Some("hermes-1"),
        title: "hermes",
        screen,
    })
}

fn expect(prompt: &str, reason: &str, notice: &str) -> Failure {
    Failure {
        prompt: prompt.to_owned(),
        photos: 0,
        text: format!("{reason}\n\n{notice}"),
        notice: notice.to_owned(),
    }
}

#[test]
fn a_provider_without_a_key_fails_before_the_turn() {
    assert_eq!(
        failure(include_str!("fixtures/tui/failed-no-key.txt")),
        Some(expect("say hi", NO_KEY, NOT_PROCESSED))
    );
}

#[test]
fn a_provider_without_an_endpoint_fails_before_the_turn() {
    let reason = "⚠️ provider 'ollama' has no endpoint configured, so the request is not sent anywhere (it would otherwise fall back to OpenRouter). Set providers.ollama.base_url or model.base_url in config.yaml.";
    assert_eq!(
        failure(include_str!("fixtures/tui/failed-no-endpoint.txt")),
        Some(expect("say hi", reason, NOT_PROCESSED))
    );
}

#[test]
fn a_provider_error_keeps_its_reason_beside_the_stored_notice() {
    for screen in [
        include_str!("fixtures/tui/failed-stored.txt"),
        include_str!("fixtures/tui/failed-stored-bad-key.txt"),
    ] {
        assert_eq!(failure(screen), Some(expect("say hi", SOMETHING_WENT_WRONG, DID_NOT_COMPLETE)));
    }
}

#[test]
fn a_wrapped_prompt_reads_whole_at_any_width() {
    assert_eq!(
        failure(include_str!("fixtures/tui/failed-long.txt")),
        Some(expect(LONG_PROMPT, NO_KEY, NOT_PROCESSED))
    );
    assert_eq!(
        failure(include_str!("fixtures/tui/failed-wide.txt")),
        Some(expect(&format!("{LONG_PROMPT}, then tell me"), NO_KEY, NOT_PROCESSED))
    );
}

#[test]
fn screens_without_a_failed_turn_have_none() {
    for screen in [
        include_str!("fixtures/tui/approval.txt"),
        include_str!("fixtures/tui/clarify-choices.txt"),
        include_str!("fixtures/tui/subagents.txt"),
        include_str!("fixtures/tui/sudo.txt"),
        include_str!("fixtures/idle.txt"),
        include_str!("fixtures/working.txt"),
    ] {
        assert_eq!(failure(screen), None);
    }
}
