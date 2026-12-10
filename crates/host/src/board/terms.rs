//! A goal's terms on the board (decisions BX, BY): the labels they are kept in
//! on the goal's root, the words its lead is given, the read-back and the
//! person's Looks right, and when a lead reads stalled.

use std::collections::{BTreeMap, BTreeSet};

use at_harness::guard::HardLine;
use at_proto::{Access, AskWhen, DoneMeans, GoalTerms};

use crate::board::doorbell::Terminal;
use crate::board::goals::Goal;
use crate::board::hardline::LABEL;
use crate::runtime::Status;

pub const DONE_LABEL: &str = "terms.done";
pub const ACCESS_LABEL: &str = "terms.access";
pub const BACK_LABEL: &str = "terms.back";
pub const ASK_LABEL: &str = "terms.ask";
/// On the lead's reply that says the goal back.
pub const READBACK_LABEL: &str = "goal.readback";
/// On the person's reply that says Looks right: the read-back's id.
pub const AGREES_LABEL: &str = "goal.agrees";
/// On the goal's root once agreed, `<read-back id>@<unix seconds>`, so the
/// agreement reads back whatever page of the log holds the reply.
pub const AGREED_LABEL: &str = "goal.agreed";

/// How long a lead stays idle, with nothing of its goal working, before it
/// reads stalled. Long enough that the pause between a lead's turns (a ring
/// typed, a worker about to start) never shows as stalled.
pub const STALL_GRACE_MS: u64 = 3 * 60 * 1000;

pub fn labels(terms: &GoalTerms) -> BTreeMap<String, String> {
    let mut labels = BTreeMap::from([
        (DONE_LABEL.to_owned(), done_word(terms.done).to_owned()),
        (ACCESS_LABEL.to_owned(), access_word(terms.access).to_owned()),
        (ASK_LABEL.to_owned(), ask_word(terms.ask).to_owned()),
    ]);
    if let Some(back) = terms.back {
        labels.insert(BACK_LABEL.to_owned(), back.to_string());
    }
    labels
}

/// The terms a goal's root carries; None when it carries none or one the
/// host does not know, which reads as a goal sent before terms.
pub fn from_labels(labels: &BTreeMap<String, String>) -> Option<GoalTerms> {
    let done = match labels.get(DONE_LABEL)?.as_str() {
        "merge" => DoneMeans::Merge,
        "pr" => DoneMeans::Pr,
        "draft" => DoneMeans::Draft,
        "report" => DoneMeans::Report,
        _ => return None,
    };
    let access = match labels.get(ACCESS_LABEL)?.as_str() {
        "ask" => Access::Ask,
        "branch" => Access::Branch,
        "full" => Access::Full,
        _ => return None,
    };
    let ask = match labels.get(ASK_LABEL).map(String::as_str) {
        Some("right_away") => AskWhen::RightAway,
        _ => AskWhen::AtBack,
    };
    let back = labels.get(BACK_LABEL).and_then(|back| back.parse().ok());
    Some(GoalTerms { done, access, back, ask })
}

fn done_word(done: DoneMeans) -> &'static str {
    match done {
        DoneMeans::Merge => "merge",
        DoneMeans::Pr => "pr",
        DoneMeans::Draft => "draft",
        DoneMeans::Report => "report",
    }
}

fn access_word(access: Access) -> &'static str {
    match access {
        Access::Ask => "ask",
        Access::Branch => "branch",
        Access::Full => "full",
    }
}

fn ask_word(ask: AskWhen) -> &'static str {
    match ask {
        AskWhen::AtBack => "at_back",
        AskWhen::RightAway => "right_away",
    }
}

/// The agreement on a goal's root: the read-back's id and when.
pub fn agreed(labels: &BTreeMap<String, String>) -> Option<(String, i64)> {
    let (id, at) = labels.get(AGREED_LABEL)?.split_once('@')?;
    Some((id.to_owned(), at.parse().ok()?))
}

pub fn agreed_label(readback: &str, at: i64) -> BTreeMap<String, String> {
    BTreeMap::from([(AGREED_LABEL.to_owned(), format!("{readback}@{at}"))])
}

/// What the lead is told the terms mean, after its first line. `now` is unix
/// seconds: the check-back is said as how far off it is, since the lead's
/// clock and zone need not be the phone's.
pub fn lead_words(goal: &str, terms: &GoalTerms, now: i64) -> String {
    let done = match terms.done {
        DoneMeans::Merge => "merge the work into main once its checks are green",
        DoneMeans::Pr => "open a pull request for the person to review, and do not merge it",
        DoneMeans::Draft => "leave the work as a draft pull request, and do not merge it",
        DoneMeans::Report => "report back what you found in the goal's thread; change nothing that ships",
    };
    let access = match terms.access {
        Access::Ask => "ask before each command you run",
        Access::Branch => "stay on the goal's branch: do anything there that can be undone without asking",
        Access::Full => "go ahead without asking, short of the hard lines",
    };
    let off_branch = if terms.access == Access::Branch { ", or anything off the goal's branch" } else { "" };
    let back = match terms.back {
        Some(back) if back > now => format!("The person looks back in about {} minutes.", (back - now).div_euclid(60).max(1)),
        Some(_) => "The person's check-back time has come.".to_owned(),
        None => "The person said no rush.".to_owned(),
    };
    let ask = match terms.ask {
        AskWhen::AtBack => "keep working on what it does not block; the person answers at the check-back time",
        AskWhen::RightAway => "the person answers right away",
    };
    let kinds: Vec<&str> = [HardLine::ForcePush, HardLine::MergeToMain, HardLine::DeleteData, HardLine::ProductionOrSecrets, HardLine::OffBranch]
        .into_iter()
        .map(HardLine::kind)
        .collect();
    format!(
        " Its terms: done means {done}. Access: {access}. Hard lines always stop, whatever the access: \
         force-push, merging to main yourself (unless done means merge), deleting data, production or secrets, spending money{off_branch}. \
         Spending money is a plain question: ask before you spend. Do not ask about a hard line first: run the command and let \
         the guard decide. When it refuses one, ask once: first run vb label {goal} {LABEL}=<kind>, with <kind> one of \
         {kinds}, then vb tasks block {goal} \"what you wanted to run and why\" --kind awaiting_approval (the label first, so \
         the hold is never a plain one); {ask}. {back}",
        kinds = kinds.join(", ")
    )
}

/// Compact terms summary for a lead that has the `redil-lead` skill installed.
pub fn lead_words_compact(terms: &GoalTerms, now: i64) -> String {
    let back = match terms.back {
        Some(back) if back > now => format!("~{}m", (back - now).div_euclid(60).max(1)),
        Some(_) => "now".to_owned(),
        None => "no_rush".to_owned(),
    };
    format!(
        " Terms: done={}, access={}, ask={}, back={back}.",
        done_word(terms.done),
        access_word(terms.access),
        ask_word(terms.ask),
    )
}

/// When each resting terminal was first seen resting in its current state,
/// by pane: `(episode, first seen ms)`. herdr's `since` counts state changes
/// rather than time, so the time a rest began is the host's own.
pub type Rests = BTreeMap<String, (u64, u64)>;

/// At its prompt: not mid-turn and on no question.
pub fn resting(status: Status) -> bool {
    matches!(status, Status::Idle | Status::Done)
}

/// Keep `rests` up to what `terminals` show at `now_ms`.
pub fn note_rests(rests: &mut Rests, terminals: &[Terminal], now_ms: u64) {
    rests.retain(|pane, (episode, _)| {
        terminals.iter().any(|terminal| &terminal.pane == pane && terminal.since == *episode && resting(terminal.status))
    });
    for terminal in terminals.iter().filter(|terminal| resting(terminal.status)) {
        rests.entry(terminal.pane.clone()).or_insert((terminal.since, now_ms));
    }
}

/// The claimed goals whose lead has rested past the grace, with no terminal
/// of the goal working or asking.
pub fn stalled(goals: &[Goal], terminals: &[Terminal], rests: &Rests, now_ms: u64) -> BTreeSet<String> {
    goals
        .iter()
        .filter(|goal| goal.state == "claimed")
        .filter(|goal| {
            let of_goal: Vec<&Terminal> =
                terminals.iter().filter(|terminal| terminal.goal.as_deref() == Some(goal.id.as_str())).collect();
            let Some(lead) = of_goal.iter().find(|terminal| terminal.parent.is_none()) else { return false };
            let busy = of_goal.iter().any(|terminal| !resting(terminal.status));
            let rested = rests.get(&lead.pane).is_some_and(|(_, from)| now_ms.saturating_sub(*from) > STALL_GRACE_MS);
            !busy && rested
        })
        .map(|goal| goal.id.clone())
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn terms() -> GoalTerms {
        GoalTerms { done: DoneMeans::Pr, access: Access::Branch, back: Some(10_000), ask: AskWhen::AtBack }
    }

    #[test]
    fn terms_round_trip_through_labels() {
        for terms in [
            terms(),
            GoalTerms { done: DoneMeans::Merge, access: Access::Full, back: None, ask: AskWhen::RightAway },
            GoalTerms { done: DoneMeans::Report, access: Access::Ask, back: Some(1), ask: AskWhen::AtBack },
            GoalTerms { done: DoneMeans::Draft, access: Access::Branch, back: None, ask: AskWhen::AtBack },
        ] {
            assert_eq!(from_labels(&labels(&terms)), Some(terms));
        }
    }

    #[test]
    fn a_root_without_terms_or_with_unknown_ones_has_none() {
        assert_eq!(from_labels(&BTreeMap::new()), None);
        let mut odd = labels(&terms());
        odd.insert(ACCESS_LABEL.into(), "everything".into());
        assert_eq!(from_labels(&odd), None);
    }

    #[test]
    fn the_agreement_reads_back_its_read_back_and_time() {
        assert_eq!(agreed(&agreed_label("31", 1_795_340_080)), Some(("31".into(), 1_795_340_080)));
        assert_eq!(agreed(&BTreeMap::from([(AGREED_LABEL.into(), "31".into())])), None);
    }

    #[test]
    fn the_lead_is_told_the_terms_and_the_hard_lines_with_no_read_back() {
        let words = lead_words("40", &terms(), 10_000 - 72 * 60);
        assert!(words.contains("open a pull request"), "{words}");
        assert!(words.contains("stay on the goal's branch"), "{words}");
        assert!(words.contains("force-push") && words.contains("off the goal's branch"), "{words}");
        assert!(
            words.contains("vb tasks block 40 \"what you wanted to run and why\" --kind awaiting_approval"),
            "{words}"
        );
        assert!(words.contains("vb label 40 hardline=<kind>"), "{words}");
        for kind in ["force-push", "merge-to-main", "delete-data", "production-or-secrets", "off-branch"] {
            assert!(words.contains(kind), "the kind {kind} is named: {words}");
        }
        assert!(words.contains("run the command and let the guard decide"), "{words}");
        assert!(words.contains("Spending money is a plain question"), "{words}");
        assert!(words.contains("about 72 minutes"), "{words}");
        assert!(!words.contains(READBACK_LABEL), "{words}");
        let full = lead_words("40", &GoalTerms { access: Access::Full, back: None, ..terms() }, 0);
        assert!(!full.contains("off the goal's branch") && full.contains("no rush"), "{full}");
    }

    #[test]
    fn compact_terms_keep_every_dynamic_setting_without_boilerplate() {
        assert_eq!(
            lead_words_compact(&terms(), 10_000 - 72 * 60),
            " Terms: done=pr, access=branch, ask=at_back, back=~72m."
        );
        assert_eq!(
            lead_words_compact(&GoalTerms { done: DoneMeans::Merge, access: Access::Full, ask: AskWhen::RightAway, back: None }, 0),
            " Terms: done=merge, access=full, ask=right_away, back=no_rush."
        );
        assert_eq!(
            lead_words_compact(&GoalTerms { done: DoneMeans::Report, access: Access::Ask, ask: AskWhen::AtBack, back: Some(50) }, 100),
            " Terms: done=report, access=ask, ask=at_back, back=now."
        );
    }

    fn terminal(pane: &str, goal: &str, parent: Option<&str>, status: Status, since: u64) -> Terminal {
        Terminal {
            actor: format!("me+{pane}"),
            channel: "c".into(),
            parent: parent.map(str::to_owned),
            status,
            since,
            goal: Some(goal.into()),
            ..Terminal::test(pane, pane)
        }
    }

    fn goal(id: &str, state: &str) -> Goal {
        Goal { id: id.into(), state: state.into(), claim: None, assigned: None, parked: false }
    }

    #[test]
    fn a_lead_rested_past_the_grace_with_nothing_working_is_stalled() {
        let goals = [goal("1", "claimed"), goal("2", "claimed"), goal("3", "claimed"), goal("4", "blocked"), goal("5", "claimed")];
        let early = [
            terminal("a", "1", None, Status::Idle, 9),
            terminal("b", "2", None, Status::Idle, 9),
            terminal("b1", "2", Some("b"), Status::Working, 9),
            terminal("c", "3", None, Status::Working, 9),
            terminal("d", "4", None, Status::Idle, 9),
            terminal("e", "5", None, Status::Working, 9),
        ];
        let mut rests = Rests::new();
        note_rests(&mut rests, &early, 0);
        assert!(stalled(&goals, &early, &rests, 1000).is_empty(), "inside the grace nothing stalls");
        let mut late = early.clone();
        late[3] = terminal("c", "3", None, Status::Idle, 10);
        let now = STALL_GRACE_MS + 1;
        note_rests(&mut rests, &late, now);
        assert_eq!(stalled(&goals, &late, &rests, now), BTreeSet::from(["1".to_owned()]), "c only began resting now");
        let mut moved = late.clone();
        moved[0] = terminal("a", "1", None, Status::Idle, 11);
        note_rests(&mut rests, &moved, now);
        assert!(stalled(&goals, &moved, &rests, now).is_empty(), "a new turn's rest starts the grace again");
    }
}
