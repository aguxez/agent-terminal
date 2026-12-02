//! A claimant that went quiet: the worker or goal lead that holds a claimed
//! task and sits idle at its prompt.
//!
//! An agent that ends its turn on a question typed on its own screen is waiting
//! for an answer nobody gives: nobody reads a worker's screen, and a claim kept
//! alive by the agent's own renew loop makes the task look in progress for
//! hours (#289). The doorbell never rings a claimed task again, so this rule
//! watches the claimants instead: idle for [`STUCK`] in one stretch, the agent
//! is asked once to finish or to ask on the board; idle for [`STUCK`] more after
//! that, its lead hears with the end of its screen, and with no lead to hear it
//! the agent is asked again.
//!
//! A claimant that is waiting on others is not stuck: a goal's lead whose goal
//! still has unfinished tasks, waits on the person's Looks right or is about to
//! be completed by the host, or any claimant with a worker it started that is
//! not idle, is left alone until that is over. A driver worker has no prompt to
//! type into and ends its task over its socket, so it is never watched.
//!
//! Idle is read on the pane, never on the lease: the agent's status as the
//! runtime reports it (`Terminal.status`, which herdr and a harness reporting
//! OSC 7501 give, and the host derives from the screen through the adapter for
//! one that reports none, like Hermes). When a stretch began is the same record
//! the stalled reading keeps (`board::terms::Rests`), on the host's own clock,
//! since an episode is a time on core and a counter on herdr.
//!
//! What was already said is a label on the claimant's terminal, one per task,
//! with the claim's epoch (`board.stuck.<task>` = `nudged <epoch> <unix s>`),
//! so a restarted host neither nudges twice nor rings the lead again, and a new
//! claim of the task starts clean. What the host saw of a stretch is memory,
//! so a restart only makes it wait longer.

use std::collections::{BTreeMap, BTreeSet};

use crate::board::doorbell::Terminal;
use crate::board::leases::Claimed;
use crate::board::terms::{self, Rests};

/// How long a claimant sits idle before it is nudged, and again before its lead
/// hears, in seconds. A turn that is waiting on nothing ends with `vb tasks
/// complete` or a hold within minutes; the one ring an agent gets ends its idle
/// stretch, so a shorter wait would nudge an agent the person is still reading,
/// and a longer one leaves the task looking held for longer than one lease (15
/// min), the board's own measure of a claim gone quiet.
pub const STUCK: i64 = 15 * 60;

/// How long one line of a stuck worker's screen may be, and all of them
/// joined, in characters: enough for the question it ended on, short enough to
/// type as one line into its lead's composer.
const LINE_CHARS: usize = 160;
const TAIL_CHARS: usize = 600;

/// The label that keeps what was said about one task, on the claimant's
/// terminal: `board.stuck.<task>`.
pub fn mark_key(task: &str) -> String {
    format!("{MARK_PREFIX}{task}")
}

const MARK_PREFIX: &str = "board.stuck.";

/// What the host said about one claim.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Said {
    /// The claimant was asked to finish or ask.
    Nudged,
    /// Its lead heard it stayed stuck.
    Escalated,
}

/// What the host already said about one task on one terminal: for which claim
/// (its epoch) and when (unix seconds).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Mark {
    pub said: Said,
    pub epoch: u64,
    pub at: i64,
}

impl Mark {
    pub fn value(self) -> String {
        let word = match self.said {
            Said::Nudged => "nudged",
            Said::Escalated => "escalated",
        };
        format!("{word} {} {}", self.epoch, self.at)
    }

    /// A label's value; an empty one (a mark taken back or cleared) is none.
    pub fn of(value: &str) -> Option<Self> {
        let mut words = value.split_whitespace();
        let said = match words.next()? {
            "nudged" => Said::Nudged,
            "escalated" => Said::Escalated,
            _ => return None,
        };
        let epoch = words.next()?.parse().ok()?;
        let at = words.next()?.parse().ok()?;
        Some(Mark { said, epoch, at })
    }
}

/// The marks a terminal's labels hold, by task.
pub fn marks_of(labels: &BTreeMap<String, String>) -> BTreeMap<String, Mark> {
    labels
        .iter()
        .filter_map(|(key, value)| Some((key.strip_prefix(MARK_PREFIX)?.to_owned(), Mark::of(value)?)))
        .collect()
}

/// The marks to clear: on a bound terminal, for a claim it no longer holds
/// (completed, held, given up, or claimed again under a new epoch).
pub fn stale(terminals: &[Terminal], claims: &[Claimed], marks: &BTreeMap<String, BTreeMap<String, Mark>>) -> Vec<(String, String)> {
    let mut stale = Vec::new();
    for (pane, marks) in marks {
        let Some(terminal) = terminals.iter().find(|terminal| &terminal.pane == pane) else { continue };
        for (task, mark) in marks {
            let held = claims.iter().any(|claim| &claim.task == task && claim.actor == terminal.actor && claim.epoch == mark.epoch);
            if !held {
                stale.push((pane.clone(), task.clone()));
            }
        }
    }
    stale
}

/// What this run of the host saw of the terminals' rests and turns.
#[derive(Debug, Default)]
pub struct Watch {
    /// When each resting terminal began resting, which stalled reads too.
    rests: Rests,
    /// The last time the host saw each pane working, asking or not up.
    busy_at: BTreeMap<String, i64>,
}

impl Watch {
    pub fn new() -> Self {
        Self::default()
    }

    /// Bring the stretches up to date with the terminals as they are at `now`.
    /// A terminal that is gone is forgotten.
    pub fn observe(&mut self, terminals: &[Terminal], now: i64) {
        terms::note_rests(&mut self.rests, terminals, millis(now));
        self.busy_at.retain(|pane, _| terminals.iter().any(|terminal| &terminal.pane == pane));
        for terminal in terminals.iter().filter(|terminal| !idle(terminal)) {
            self.busy_at.insert(terminal.pane.clone(), now);
        }
    }

    pub fn rests(&self) -> &Rests {
        &self.rests
    }

    /// When the stretch `pane` is resting in began, not counting any of it the
    /// host saw before the agent's program was up.
    fn idle_from(&self, pane: &str) -> Option<i64> {
        let (_, from) = self.rests.get(pane)?;
        let from = i64::try_from(from / 1000).ok()?;
        Some(self.busy_at(pane).map_or(from, |busy| from.max(busy)))
    }

    fn busy_at(&self, pane: &str) -> Option<i64> {
        self.busy_at.get(pane).copied()
    }
}

/// Unix seconds as the rests keep them.
pub fn millis(seconds: i64) -> u64 {
    u64::try_from(seconds).unwrap_or_default().saturating_mul(1000)
}

/// Up, at its prompt, and not on a question: a status a harness reports
/// (Idle or Done) or the host derived from its screen.
fn idle(terminal: &Terminal) -> bool {
    terminal.ready && terms::resting(terminal.status)
}

/// One thing to say about a quiet claimant.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Act {
    /// Ask the claimant itself to finish or ask. `unled` when it was asked
    /// before and no lead is there to hear it stayed stuck.
    Nudge { pane: String, profile: String, task: String, epoch: u64, channel: String, unled: bool },
    /// Tell the claimant's lead it stayed stuck after the nudge.
    Escalate { pane: String, profile: String, task: String, epoch: u64, channel: String, lead: String, goal: Option<String> },
}

/// What to say this pass, given the claims, the claimants' terminals, their
/// marks (by pane, then task) and the goals whose leads are `waiting`: on their
/// tasks, on the person or on the host. A claimant two terminals share is left
/// alone, as the doorbell leaves it.
pub fn due(
    terminals: &[Terminal],
    claims: &[Claimed],
    marks: &BTreeMap<String, BTreeMap<String, Mark>>,
    waiting: &BTreeSet<String>,
    watch: &Watch,
    now: i64,
) -> Vec<Act> {
    let mut acts = Vec::new();
    for claim in claims {
        let mut holding = terminals.iter().filter(|terminal| terminal.actor == claim.actor);
        let (Some(terminal), None) = (holding.next(), holding.next()) else { continue };
        if terminal.driver || !idle(terminal) || waiting_on_others(terminal, &claim.task, terminals, waiting) {
            continue;
        }
        let Some(idle_from) = watch.idle_from(&terminal.pane) else { continue };
        let mark = marks.get(&terminal.pane).and_then(|marks| marks.get(&claim.task)).copied().filter(|mark| mark.epoch == claim.epoch);
        let nudge = |unled: bool| Act::Nudge {
            pane: terminal.pane.clone(),
            profile: terminal.profile.clone(),
            task: claim.task.clone(),
            epoch: claim.epoch,
            channel: terminal.channel.clone(),
            unled,
        };
        match mark {
            None if now - idle_from >= STUCK => acts.push(nudge(false)),
            None => {}
            // The nudge itself starts a turn, so the stretch after it is the
            // one that counts.
            Some(Mark { said: Said::Nudged, at, .. }) if now - idle_from.max(at) >= STUCK => match lead_of(terminal, terminals) {
                Some(lead) => acts.push(Act::Escalate {
                    pane: terminal.pane.clone(),
                    profile: terminal.profile.clone(),
                    task: claim.task.clone(),
                    epoch: claim.epoch,
                    channel: terminal.channel.clone(),
                    lead: lead.actor.clone(),
                    goal: terminal.goal.clone(),
                }),
                None => acts.push(nudge(true)),
            },
            Some(Mark { said: Said::Nudged, .. }) => {}
            // Once its lead heard, the claimant is nudged again only after it
            // worked since (the lead's answer reached it) and went quiet again.
            Some(Mark { said: Said::Escalated, at, .. })
                if watch.busy_at(&terminal.pane).is_some_and(|busy| busy > at) && now - idle_from >= STUCK =>
            {
                acts.push(nudge(false));
            }
            Some(Mark { said: Said::Escalated, .. }) => {}
        }
    }
    acts
}

/// A goal's lead that is `waiting` on its goal, or a claimant with a worker it
/// started that is not idle, is waiting for that, not stuck.
fn waiting_on_others(claimant: &Terminal, task: &str, terminals: &[Terminal], waiting: &BTreeSet<String>) -> bool {
    waiting.contains(task) || terminals.iter().any(|worker| worker.parent.as_deref() == Some(claimant.pane.as_str()) && !idle(worker))
}

/// Who hears about a stuck worker: the lead that started it, else its goal's
/// lead, else the channel's. Never the claimant itself.
fn lead_of<'a>(claimant: &Terminal, terminals: &'a [Terminal]) -> Option<&'a Terminal> {
    let parent = claimant.parent.as_deref()?;
    terminals
        .iter()
        .find(|candidate| candidate.pane == parent)
        .or_else(|| crate::board::workers::lead_for(&claimant.channel, claimant.goal.as_deref(), terminals))
        .or_else(|| crate::board::workers::lead_of(&claimant.channel, terminals))
        .filter(|lead| lead.pane != claimant.pane)
}

/// The end of a screen as a stuck worker's lead sees it: the last `lines` lines
/// above `top` (where the adapter says its composer and chrome begin) that hold
/// something besides box drawing, each cut to [`LINE_CHARS`], at most
/// [`TAIL_CHARS`] together, plain, and without any line that looks like it
/// holds a secret, since the line is typed into another agent's transcript.
pub fn tail(screen: &str, top: Option<usize>, lines: usize) -> Vec<String> {
    // Split as `at_harness::screen::lines` does, so `top` counts the same
    // lines, but cleaned here: that one leaves part of some escapes behind.
    let all: Vec<&str> = screen.split('\n').collect();
    let above = &all[..top.unwrap_or(all.len()).min(all.len())];
    let kept: Vec<String> = above
        .iter()
        .map(|line| plain(line).trim().to_owned())
        .filter(|line| line.chars().any(|character| !character.is_whitespace() && !drawing(character)))
        .filter(|line| !secret(line))
        .map(|line| cut(&line))
        .collect();
    let mut shown: Vec<String> = kept[kept.len().saturating_sub(lines)..].to_vec();
    while shown.len() > 1 && joined(&shown) > TAIL_CHARS {
        shown.remove(0);
    }
    shown
}

fn joined(lines: &[String]) -> usize {
    lines.iter().map(|line| line.chars().count()).sum::<usize>() + 3 * lines.len().saturating_sub(1)
}

fn cut(line: &str) -> String {
    if line.chars().count() <= LINE_CHARS {
        return line.to_owned();
    }
    let mut short: String = line.chars().take(LINE_CHARS - 1).collect();
    short.push('…');
    short
}

/// Box drawing and block elements, which TUIs draw their frames with.
fn drawing(character: char) -> bool {
    ('\u{2500}'..='\u{259f}').contains(&character)
}

/// Whether a line looks like it holds a credential: an assignment to a key,
/// token, secret or password, a bearer header, a GitHub, OpenAI-style or Slack
/// token, or a URL with a user and password in it.
fn secret(line: &str) -> bool {
    let upper = line.to_ascii_uppercase();
    if ["KEY=", "TOKEN=", "SECRET=", "PASSWORD=", "PASSWD="].iter().any(|assignment| upper.contains(assignment)) {
        return true;
    }
    if upper.contains("BEARER ") {
        return true;
    }
    let tokens = line
        .split(|character: char| !(character.is_ascii_alphanumeric() || character == '_' || character == '-'))
        .any(|word| word.len() >= 12 && ["ghp_", "gho_", "sk-", "xoxb-", "xoxp-", "xoxa-", "xoxs-", "xoxr-"].iter().any(|start| word.starts_with(start)));
    if tokens {
        return true;
    }
    line.match_indices("://").any(|(at, _)| {
        let rest = &line[at + 3..];
        let authority = rest.split(|character: char| character == '/' || character.is_whitespace()).next().unwrap_or_default();
        authority.split_once('@').is_some_and(|(user, _)| user.contains(':'))
    })
}

/// A line without its escape sequences (CSI `ESC [ … final`, OSC `ESC ] … BEL
/// or ESC \\`, two-byte and charset escapes like `ESC ( B`) and without control
/// characters or line and paragraph separators.
fn plain(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut characters = line.chars().peekable();
    while let Some(character) = characters.next() {
        if character != '\u{1b}' {
            if !character.is_control() && character != '\u{2028}' && character != '\u{2029}' {
                out.push(character);
            }
            continue;
        }
        match characters.next() {
            Some('[') => {
                for inside in characters.by_ref() {
                    if ('\u{40}'..='\u{7e}').contains(&inside) {
                        break;
                    }
                }
            }
            Some(']') => {
                while let Some(inside) = characters.next() {
                    if inside == '\u{7}' {
                        break;
                    }
                    if inside == '\u{1b}' {
                        characters.next_if_eq(&'\\');
                        break;
                    }
                }
            }
            // Intermediate bytes, then one final byte: `ESC ( B`, `ESC # 8`.
            Some(intermediate) if ('\u{20}'..='\u{2f}').contains(&intermediate) => {
                for inside in characters.by_ref() {
                    if ('\u{30}'..='\u{7e}').contains(&inside) {
                        break;
                    }
                }
            }
            _ => {}
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::Status;

    fn terminal(pane: &str, profile: &str, status: Status, episode: u64, parent: Option<&str>) -> Terminal {
        Terminal {
            kind: Some("hermes".into()),
            parent: parent.map(str::to_owned),
            status,
            since: episode,
            ..Terminal::test(pane, profile)
        }
    }

    fn claim(task: &str, profile: &str) -> Claimed {
        Claimed { task: task.into(), epoch: 1, actor: format!("local:user:ada+{profile}"), until: 0 }
    }

    fn team(worker: Status, episode: u64) -> Vec<Terminal> {
        vec![terminal("t2", "hermes", Status::Idle, 1, None), terminal("t7", "hermes-3", worker, episode, Some("t2"))]
    }

    fn nudge(unled: bool) -> Act {
        Act::Nudge { pane: "t7".into(), profile: "hermes-3".into(), task: "289".into(), epoch: 1, channel: "agent-terminal".into(), unled }
    }

    fn nudged(at: i64) -> Mark {
        Mark { said: Said::Nudged, epoch: 1, at }
    }

    fn escalated(at: i64) -> Mark {
        Mark { said: Said::Escalated, epoch: 1, at }
    }

    fn marked(task: &str, mark: Mark) -> BTreeMap<String, BTreeMap<String, Mark>> {
        [("t7".to_owned(), [(task.to_owned(), mark)].into())].into()
    }

    fn none() -> BTreeSet<String> {
        BTreeSet::new()
    }

    #[test]
    fn an_idle_claimant_is_nudged_once_its_stretch_reaches_stuck_and_not_before() {
        let terminals = team(Status::Done, 4);
        let mut watch = Watch::new();
        watch.observe(&terminals, 1_000);
        let claims = [claim("289", "hermes-3")];
        assert_eq!(due(&terminals, &claims, &BTreeMap::new(), &none(), &watch, 1_000 + STUCK - 1), Vec::new(), "a second short");
        watch.observe(&terminals, 1_000 + STUCK);
        assert_eq!(due(&terminals, &claims, &BTreeMap::new(), &none(), &watch, 1_000 + STUCK), [nudge(false)]);
        assert_eq!(due(&terminals, &claims, &marked("289", nudged(1_000 + STUCK)), &none(), &watch, 1_000 + STUCK + 60), Vec::new(), "once");
    }

    #[test]
    fn a_working_claimant_or_one_that_holds_nothing_is_left_alone() {
        let mut watch = Watch::new();
        let working = team(Status::Working, 4);
        watch.observe(&working, 1_000);
        assert_eq!(due(&working, &[claim("289", "hermes-3")], &BTreeMap::new(), &none(), &watch, 1_000 + 2 * STUCK), Vec::new());

        let blocked = team(Status::Blocked, 5);
        watch.observe(&blocked, 1_000);
        assert_eq!(due(&blocked, &[claim("289", "hermes-3")], &BTreeMap::new(), &none(), &watch, 1_000 + 2 * STUCK), Vec::new(), "on a question");

        let idle = team(Status::Idle, 6);
        watch.observe(&idle, 1_000);
        assert_eq!(due(&idle, &[], &BTreeMap::new(), &none(), &watch, 1_000 + 2 * STUCK), Vec::new(), "completed or held: no claim");
    }

    #[test]
    fn a_turn_starts_the_stretch_again() {
        let mut watch = Watch::new();
        watch.observe(&team(Status::Done, 4), 1_000);
        watch.observe(&team(Status::Working, 5), 1_000 + STUCK - 60);
        watch.observe(&team(Status::Done, 6), 1_000 + STUCK);
        let terminals = team(Status::Done, 6);
        assert_eq!(due(&terminals, &[claim("289", "hermes-3")], &BTreeMap::new(), &none(), &watch, 1_000 + STUCK + 60), Vec::new());
        assert_eq!(due(&terminals, &[claim("289", "hermes-3")], &BTreeMap::new(), &none(), &watch, 1_000 + 2 * STUCK), [nudge(false)]);
    }

    #[test]
    fn a_restarted_host_does_not_nudge_again_and_waits_a_whole_stretch_to_ring_the_lead() {
        let terminals = team(Status::Done, 9);
        let mut watch = Watch::new();
        let started = 50_000;
        watch.observe(&terminals, started);
        let marks = marked("289", nudged(10_000));
        assert_eq!(due(&terminals, &[claim("289", "hermes-3")], &marks, &none(), &watch, started + 60), Vec::new(), "not again");
        let rung = due(&terminals, &[claim("289", "hermes-3")], &marks, &none(), &watch, started + STUCK);
        assert!(matches!(rung.as_slice(), [Act::Escalate { lead, .. }] if lead == "local:user:ada+hermes"), "{rung:?}");
    }

    #[test]
    fn still_idle_a_stretch_after_the_nudge_rings_the_workers_lead_once() {
        let terminals = team(Status::Done, 7);
        let mut watch = Watch::new();
        watch.observe(&team(Status::Working, 6), 2_000);
        watch.observe(&terminals, 2_100);
        let marks = marked("289", nudged(2_000));
        assert_eq!(due(&terminals, &[claim("289", "hermes-3")], &marks, &none(), &watch, 2_100 + STUCK - 1), Vec::new());
        assert_eq!(
            due(&terminals, &[claim("289", "hermes-3")], &marks, &none(), &watch, 2_100 + STUCK),
            [Act::Escalate {
                pane: "t7".into(),
                profile: "hermes-3".into(),
                task: "289".into(),
                epoch: 1,
                channel: "agent-terminal".into(),
                lead: "local:user:ada+hermes".into(),
                goal: None,
            }]
        );
        let escalated = marked("289", escalated(2_100 + STUCK));
        assert_eq!(due(&terminals, &[claim("289", "hermes-3")], &escalated, &none(), &watch, 2_100 + 5 * STUCK), Vec::new(), "the lead has it");
    }

    #[test]
    fn after_its_lead_heard_a_claimant_that_worked_and_went_quiet_is_nudged_again() {
        let mut watch = Watch::new();
        watch.observe(&team(Status::Working, 8), 9_000);
        watch.observe(&team(Status::Done, 9), 9_060);
        let escalated = marked("289", escalated(8_000));
        assert_eq!(due(&team(Status::Done, 9), &[claim("289", "hermes-3")], &escalated, &none(), &watch, 9_060 + STUCK), [nudge(false)]);
    }

    #[test]
    fn a_goals_lead_waiting_on_its_goals_tasks_or_a_running_worker_is_not_stuck() {
        let mut lead = terminal("t5", "hermes-2", Status::Done, 3, None);
        lead.goal = Some("40".into());
        let mut worker = terminal("t8", "hermes-4", Status::Working, 2, Some("t5"));
        worker.goal = Some("40".into());
        let claims = [claim("40", "hermes-2")];
        let unfinished: BTreeSet<String> = ["40".to_owned()].into();
        let mut watch = Watch::new();
        watch.observe(&[lead.clone(), worker.clone()], 0);
        assert_eq!(due(&[lead.clone(), worker.clone()], &claims, &BTreeMap::new(), &unfinished, &watch, 3 * STUCK), Vec::new(), "its tasks are open");
        assert_eq!(due(&[lead.clone(), worker.clone()], &claims, &BTreeMap::new(), &none(), &watch, 3 * STUCK), Vec::new(), "its worker works");
        worker.status = Status::Done;
        watch.observe(&[lead.clone(), worker.clone()], 3 * STUCK);
        let acts = due(&[lead.clone(), worker], &claims, &BTreeMap::new(), &none(), &watch, 3 * STUCK);
        assert!(matches!(acts.as_slice(), [Act::Nudge { pane, unled: false, .. }] if pane == "t5"), "every task done and still idle: {acts:?}");
    }

    #[test]
    fn a_claimant_with_no_lead_to_hear_it_is_asked_again_on_its_next_stretch() {
        let mut lead = terminal("t5", "hermes-2", Status::Done, 3, None);
        lead.goal = Some("40".into());
        let terminals = vec![lead];
        let mut watch = Watch::new();
        watch.observe(&terminals, 0);
        let marks: BTreeMap<String, BTreeMap<String, Mark>> = [("t5".to_owned(), [("40".to_owned(), nudged(0))].into())].into();
        let claims = [claim("40", "hermes-2")];
        assert_eq!(due(&terminals, &claims, &marks, &none(), &watch, STUCK - 1), Vec::new());
        let acts = due(&terminals, &claims, &marks, &none(), &watch, STUCK);
        assert!(matches!(acts.as_slice(), [Act::Nudge { pane, unled: true, .. }] if pane == "t5"), "{acts:?}");

        let orphan = vec![terminal("t7", "hermes-3", Status::Done, 2, Some("t9"))];
        let mut watch = Watch::new();
        watch.observe(&orphan, 0);
        assert_eq!(due(&orphan, &[claim("289", "hermes-3")], &marked("289", nudged(0)), &none(), &watch, STUCK), [nudge(true)], "its lead was closed");
    }

    #[test]
    fn a_worker_whose_lead_closed_rings_the_channels_lead() {
        let terminals = vec![terminal("t2", "hermes", Status::Working, 1, None), terminal("t7", "hermes-3", Status::Done, 2, Some("t9"))];
        let mut watch = Watch::new();
        watch.observe(&terminals, 0);
        let rung = due(&terminals, &[claim("289", "hermes-3")], &marked("289", nudged(0)), &none(), &watch, STUCK);
        assert!(matches!(rung.as_slice(), [Act::Escalate { lead, .. }] if lead == "local:user:ada+hermes"), "{rung:?}");
    }

    #[test]
    fn a_mark_of_another_claim_is_no_mark_and_is_cleared() {
        let terminals = team(Status::Done, 4);
        let mut watch = Watch::new();
        watch.observe(&terminals, 0);
        let old = marked("289", Mark { said: Said::Escalated, epoch: 1, at: 0 });
        let reclaimed = [Claimed { epoch: 2, ..claim("289", "hermes-3") }];
        let acts = due(&terminals, &reclaimed, &old, &none(), &watch, STUCK);
        assert!(matches!(acts.as_slice(), [Act::Nudge { epoch: 2, .. }]), "a new claim starts clean: {acts:?}");
        assert_eq!(stale(&terminals, &reclaimed, &old), [("t7".to_owned(), "289".to_owned())]);
        assert_eq!(stale(&terminals, &[], &old), [("t7".to_owned(), "289".to_owned())], "completed or held");
        assert_eq!(stale(&terminals, &[claim("289", "hermes-3")], &old), Vec::<(String, String)>::new(), "still its claim");
    }

    #[test]
    fn a_terminal_not_up_yet_is_not_idle() {
        let mut terminals = team(Status::Idle, 1);
        terminals[1].ready = false;
        let mut watch = Watch::new();
        watch.observe(&terminals, 0);
        assert_eq!(due(&terminals, &[claim("289", "hermes-3")], &BTreeMap::new(), &none(), &watch, 3 * STUCK), Vec::new());
    }

    #[test]
    fn a_driver_worker_has_no_prompt_to_nudge() {
        let mut terminals = team(Status::Idle, 1);
        terminals[1].driver = true;
        let mut watch = Watch::new();
        watch.observe(&terminals, 0);
        assert_eq!(due(&terminals, &[claim("289", "hermes-3")], &BTreeMap::new(), &none(), &watch, 3 * STUCK), Vec::new());
    }

    #[test]
    fn a_stretch_counts_from_when_the_program_was_up() {
        let mut terminals = team(Status::Idle, 1);
        terminals[1].ready = false;
        let mut watch = Watch::new();
        watch.observe(&terminals, 0);
        watch.observe(&terminals, STUCK);
        terminals[1].ready = true;
        watch.observe(&terminals, STUCK + 60);
        let claims = [claim("289", "hermes-3")];
        assert_eq!(due(&terminals, &claims, &BTreeMap::new(), &none(), &watch, 2 * STUCK - 1), Vec::new());
        assert_eq!(due(&terminals, &claims, &BTreeMap::new(), &none(), &watch, 2 * STUCK), [nudge(false)]);
    }

    #[test]
    fn a_mark_reads_back_from_its_label_and_an_emptied_one_is_none() {
        let labels: BTreeMap<String, String> = [
            (mark_key("289"), nudged(1_795_400_000).value()),
            (mark_key("290"), Mark { said: Said::Escalated, epoch: 3, at: 5 }.value()),
            (mark_key("291"), String::new()),
            (mark_key("292"), "nudged 1795400000".to_owned()),
            ("goal".to_owned(), "40".to_owned()),
        ]
        .into();
        assert_eq!(labels[&mark_key("289")], "nudged 1 1795400000");
        assert_eq!(
            marks_of(&labels),
            [("289".to_owned(), nudged(1_795_400_000)), ("290".to_owned(), Mark { said: Said::Escalated, epoch: 3, at: 5 })].into()
        );
    }

    #[test]
    fn the_tail_is_the_last_lines_that_hold_something_plain() {
        let screen = "one\n\n\u{1b}[1;32mtwo\u{1b}[0m\u{7}\n   \n\u{1b}]0;title\u{7}three\tsteps\n\u{1b}]8;;x\u{1b}\\four\n";
        assert_eq!(tail(screen, None, 3), ["two", "threesteps", "four"]);
        assert_eq!(tail("", None, 10), Vec::<String>::new());
        assert_eq!(tail("\u{1b}(Bfive\u{2028}six\u{1b}#8", None, 10), ["fivesix"], "charset escapes and separators go");
    }

    #[test]
    fn the_tail_leaves_out_frames_the_composer_and_long_text() {
        let screen = "Should I push?\n┃                    ┃\n──────────\n ┊  ok   ┃\n─ ready │ opus\n❯ a draft\n";
        assert_eq!(tail(screen, Some(4), 10), ["Should I push?", "┊  ok   ┃"], "from the composer's top down is chrome");
        let long = "x".repeat(400);
        let cut = tail(&long, None, 10);
        assert_eq!(cut[0].chars().count(), LINE_CHARS);
        assert!(cut[0].ends_with('…'));
        let many: String = (0..10).map(|n| format!("{n}{}\n", "y".repeat(150))).collect();
        let shown = tail(&many, None, 10);
        assert!(joined(&shown) <= TAIL_CHARS, "{}", joined(&shown));
        assert!(shown.last().is_some_and(|line| line.starts_with('9')), "the newest lines stay");
    }

    #[test]
    fn a_line_that_looks_like_a_secret_never_leaves_the_screen() {
        let screen = [
            "export OPENAI_API_KEY=abc",
            "GH_TOKEN=x",
            "db password=hunter2",
            "Authorization: Bearer abc.def",
            "pushed with ghp_0123456789abcdef",
            "key sk-proj-0123456789",
            "slack xoxb-1234-5678-abcd",
            "git clone https://miguel:pat@forge.example/repo",
            "a task-list with sk-1 and https://example.com/a@b",
            "Should I go ahead and push?",
        ]
        .join("\n");
        assert_eq!(tail(&screen, None, 10), ["a task-list with sk-1 and https://example.com/a@b", "Should I go ahead and push?"]);
    }
}
