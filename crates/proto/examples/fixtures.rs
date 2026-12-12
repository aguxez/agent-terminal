//! Prints one JSON line per message shape, so other languages (the Dart app)
//! test their decoders against what serde actually produces.
//! `cargo run -q -p at-proto --example fixtures > fixtures/proto/messages.jsonl`

use at_proto::*;

fn pane(id: &str, kind: PaneKind) -> Pane {
    Pane { id: PaneId(id.into()), tab: 1, kind, title: "Fix the build".into(), size: Some(GridSize { cols: 120, rows: 40 }), seen: false, subagents: 0, member: None }
}

fn standing(id: &str, title: &str, state: TaskState, at: i64) -> GoalStanding {
    GoalStanding { id: TaskId(id.into()), title: title.into(), state, at, stalled: false, parked: None, waits: None, reviewed: None, fresh: false, finished_at: None, result: None, pr: None, moved_at: at + 100, moves: Vec::new(), links: Vec::new() }
}

fn canvas() -> Canvas {
    let thinker = Author::Agent { pane: None, profile: "codex-think-70".into() };
    let note = |id: &str, at, text: &str| CanvasNote { id: id.into(), by: Author::You, at, text: text.into(), media: Vec::new(), goal: None, told: false, brought: None };
    let said = |at, by: &Author, kind, text: &str| Said { at, by: by.clone(), kind, text: text.into(), goal: None, choices: Vec::new() };
    let thought = |id: &str, kind, state| Thought { id: id.into(), at: 600, kind, notes: vec!["61".into()], state, by: None, said: Vec::new(), bundles: Vec::new() };
    Canvas {
        goals: vec![
            GoalStanding { stalled: true, moves: vec![Move { at: 150, what: Moved::Started, task: Some(TaskId("99".into())) }, Move { at: 170, what: Moved::Asked, task: Some(TaskId("98".into())) }, Move { at: 180, what: Moved::Failed, task: Some(TaskId("97".into())) }, Move { at: 200, what: Moved::Done, task: Some(TaskId("96".into())) }], links: vec![TaskId("45".into())], ..standing("21", "Add Spanish to the booking page", TaskState::Working, 100) },
            GoalStanding { waits: Some(Waits::Review), finished_at: Some(300), result: Some("PR #61 open for your review".into()), pr: Some(PullRequest { number: 61, url: "https://forge.example/a/b/pulls/61".into(), state: PullState::Open }), moves: vec![Move { at: 300, what: Moved::Finished, task: None }], ..standing("50", "Add a no-show counter", TaskState::Done, 90) },
            GoalStanding { waits: Some(Waits::Read), finished_at: Some(310), ..standing("53", "Translate the reminder email", TaskState::Done, 91) },
            GoalStanding { fresh: true, finished_at: Some(250), ..standing("48", "Fix the double booking", TaskState::Done, 80) },
            GoalStanding { parked: Some(400), ..standing("45", "Move images", TaskState::Ready, 70) },
            GoalStanding { reviewed: Some(410), finished_at: Some(220), ..standing("52", "Archive old appointments", TaskState::Done, 60) },
        ],
        notes: vec![
            note("61", 500, "Staff photos on the team page"),
            CanvasNote { brought: Some(Brought { what: BroughtIn { kind: BroughtKind::Link, from: Some("Chrome".into()) }, waiting: true, suggested: Some(TaskId("21".into())) }), ..note("62", 501, "stripe.com · Apple Pay on the web") },
            CanvasNote { by: Author::Agent { pane: None, profile: "hermes-9".into() }, goal: Some(TaskId("21".into())), told: true, brought: Some(Brought { what: BroughtIn { kind: BroughtKind::File, from: None }, waiting: false, suggested: None }), ..note("63", 502, "Thumbnails are 2 MB each") },
        ],
        thoughts: vec![
            Thought {
                by: Some(thinker.clone()),
                said: vec![
                    Said { goal: Some(TaskId("21".into())), ..said(601, &thinker, SaidKind::Option, "SMS only without email") },
                    said(601, &thinker, SaidKind::Risk, "It touches what #21 is changing."),
                    Said { choices: vec!["Out soon".into(), "Every case".into()], ..said(601, &thinker, SaidKind::Asks, "Out soon or every case?") },
                    said(602, &Author::You, SaidKind::You, "Out soon"),
                    said(603, &thinker, SaidKind::Then, "One goal for the smallest version."),
                    said(603, &thinker, SaidKind::Plain, "That is all."),
                ],
                ..thought("70", ThinkKind::Think, ThoughtState::Answered)
            },
            Thought {
                bundles: vec![
                    Bundle { notes: vec!["61".into()], into: BundleInto::Goal { goal: TaskId("21".into()) } },
                    Bundle { notes: vec!["62".into()], into: BundleInto::New { title: "Tidy the public site".into() } },
                    Bundle { notes: vec!["63".into()], into: BundleInto::Keep },
                ],
                ..thought("71", ThinkKind::Sort, ThoughtState::Answered)
            },
            thought("72", ThinkKind::Think, ThoughtState::Failed { reason: "codex did not start".into() }),
            thought("73", ThinkKind::Sort, ThoughtState::Thinking),
        ],
    }
}

fn main() -> serde_json::Result<()> {
    let agent = |status| PaneKind::Agent { harness: Harness::Hermes, status, completion_seq: 12, state_change_seq: 40 };
    let fleet = Fleet {
        revision: Revision(3),
        workspaces: vec![Workspace {
            id: WorkspaceId("w1".into()),
            label: "datfit".into(),
            repo: Some("datfit".into()),
            linked_worktree: false,
            path: Some("/home/u/src/datfit".into()),
            channel: None,
            panes: vec![
                Pane { subagents: 2, ..pane("w1:p1", agent(AgentStatus::Blocked)) },
                pane("w1:p2", PaneKind::Agent { harness: Harness::Claude, status: AgentStatus::Working, completion_seq: 0, state_change_seq: 2 }),
                Pane { size: None, ..pane("w1:p3", PaneKind::Shell) },
                pane("w1:p4", PaneKind::Agent { harness: Harness::Codex, status: AgentStatus::Idle, completion_seq: 3, state_change_seq: 5 }),
                pane("w1:p5", PaneKind::Agent { harness: Harness::Other("opencode".into()), status: AgentStatus::Idle, completion_seq: 0, state_change_seq: 1 }),
                pane("w1:p6", PaneKind::Agent { harness: Harness::Antigravity, status: AgentStatus::Idle, completion_seq: 0, state_change_seq: 1 }),
            ],
        }],
    };
    let q = |kind| Question { pane: PaneId("w1:p1".into()), episode: 40, text: "Run this command?".into(), kind };
    let server = vec![
        ServerMsg::Welcome { proto: PROTO_VERSION, host: "devbox".into(), session: "pi".into(), mirror_argv: vec!["/home/u/.local/bin/redil".into(), "mirror".into(), "{pane}".into()], phone_sizing: false, goal_done_notes: true, launchers: vec![Launcher { kind: "hermes".into(), args: vec!["--tui".into()] }] },
        ServerMsg::Fleet(fleet),
        ServerMsg::Changed { revision: Revision(4), workspace: WorkspaceId("w1".into()), pane: pane("w1:p1", agent(AgentStatus::Done)) },
        ServerMsg::Gone { revision: Revision(5), pane: PaneId("w1:p3".into()) },
        ServerMsg::Asked(q(QuestionKind::Approve { command: Some("git push".into()), more: Vec::new() })),
        ServerMsg::Asked(q(QuestionKind::Approve { command: Some("chmod -R 755 ./dist".into()), more: vec!["Allow this session".into(), "Always allow".into()] })),
        ServerMsg::Asked(q(QuestionKind::Choose { options: vec!["Allow once".into(), "Allow for this session".into(), "Deny".into()] })),
        ServerMsg::Asked(q(QuestionKind::Text)),
        ServerMsg::Asked(q(QuestionKind::Unreadable { tail: vec!["last line".into()] })),
        ServerMsg::Asked(q(QuestionKind::Secret { need: "your sudo password".into(), lines: vec!["🔐 sudo password required".into()] })),
        ServerMsg::Resolved { pane: PaneId("w1:p1".into()), episode: 40 },
        ServerMsg::Turns { pane: PaneId("w1:p1".into()), from: 0, turns: vec![
            Turn::You { text: "build it".into(), at: Some(1_762_880_000), answered: false, queued: false, media: Vec::new() },
            Turn::Tool { verb: "ran".into(), title: "cargo build".into() },
            Turn::Agent { text: "## Done\n- built\n\n```sh\ncargo test\n```".into(), complete: true, media: Vec::new() },
            Turn::Note { text: "Background Process Finished: cargo test".into() },
            Turn::Compacted { at: Some(1_762_880_100) },
            Turn::You { text: "then deploy".into(), at: None, answered: false, queued: true, media: Vec::new() },
            Turn::You { text: "this screen".into(), at: Some(1_762_880_200), answered: false, queued: false, media: vec![
                Media { id: "ab".repeat(32), kind: MediaKind::Photo, file: None },
                Media { id: "cd".repeat(32), kind: MediaKind::Video, file: None },
                Media { id: "ef".repeat(32), kind: MediaKind::File, file: Some(FileInfo { name: "crash-2026-11-17.log".into(), bytes: 49_152 }) },
            ] },
        ] },
        ServerMsg::Refused { reason: "question already answered".into() },
        ServerMsg::Received { name: format!("{}.jpg", "ab".repeat(32)), bytes: 196_608 },
        ServerMsg::UploadFailed { name: format!("{}.jpg", "ab".repeat(32)), reason: "arrived damaged".into() },
        ServerMsg::SendFailed { pane: PaneId("w1:p1".into()), request: 5, reason: "the message stayed in the composer".into() },
        ServerMsg::Started { request: 1, pane: PaneId("w1:p4".into()) },
        ServerMsg::StartFailed { request: 2, reason: "hermes did not start".into() },
        ServerMsg::Terminated { request: 3, pane: PaneId("w1:p4".into()) },
        ServerMsg::TerminateFailed { request: 4, reason: "w1:p2 is a shell, not an agent".into() },
        ServerMsg::WorkspaceCreated { request: 5, workspace: WorkspaceId("w9".into()) },
        ServerMsg::WorkspaceClosed { request: 8, workspace: WorkspaceId("w9".into()) },
        ServerMsg::CloseWorkspaceFailed { request: 9, reason: "workspace not found".into() },
        ServerMsg::CreateWorkspaceFailed { request: 6, reason: "no folder ~/workspace/nope on devbox".into() },
        ServerMsg::WorktreeCreated { request: 10, workspace: WorkspaceId("w12".into()), pane: Some(PaneId("w12:p1".into())), start_failed: None },
        ServerMsg::WorktreeCreated { request: 11, workspace: WorkspaceId("w13".into()), pane: None, start_failed: Some("hermes did not start".into()) },
        ServerMsg::WorktreeCreated { request: 12, workspace: WorkspaceId("w14".into()), pane: None, start_failed: None },
        ServerMsg::CreateWorktreeFailed { request: 13, reason: "fatal: invalid reference: nope".into() },
        ServerMsg::Working { pane: PaneId("w1:p1".into()), busy: Some(Busy { verb: Some("contemplating…".into()), elapsed: Some(601), extras: vec!["opus 5.5".into(), "22% context".into()] }) },
        ServerMsg::Working { pane: PaneId("w1:p1".into()), busy: Some(Busy { verb: None, elapsed: None, extras: Vec::new() }) },
        ServerMsg::Working { pane: PaneId("w1:p1".into()), busy: None },
        ServerMsg::Subagents { pane: PaneId("w1:p1".into()), subagents: Subagents { live: 2, shown: vec![
            Subagent { goal: "Run the shell command 'sleep 45' and report its output.".into(), elapsed: Some(27), activity: Some("terminal".into()) },
            Subagent { goal: "Lint the repo".into(), elapsed: None, activity: None },
        ] }, processes: Processes::default() },
        ServerMsg::Subagents { pane: PaneId("w1:p1".into()), subagents: Subagents::default(), processes: Processes { live: 2, shown: vec![
            Process { command: "npm run dev -- --port 5173".into(), elapsed: Some(312), activity: Some("ready in 412 ms".into()) },
            Process { command: "sleep 240".into(), elapsed: None, activity: None },
        ] } },
        ServerMsg::Subagents { pane: PaneId("w1:p1".into()), subagents: Subagents::default(), processes: Processes::default() },
        ServerMsg::Commands { harness: Harness::Hermes, commands: vec![
            SlashCommand { name: "compress".into(), description: "Compress conversation context".into(), kind: SlashKind::Command },
            SlashCommand { name: "how".into(), description: "Explain how code works".into(), kind: SlashKind::Skill },
        ] },
        ServerMsg::Sessions { sessions: vec![
            SessionSummary { name: "pi".into(), workspaces: 6, agents: 7, blocked: 1 },
            SessionSummary { name: "at-voice-lab".into(), workspaces: 2, agents: 0, blocked: 0 },
        ] },
        ServerMsg::Fleet(Fleet {
            revision: Revision(6),
            workspaces: vec![Workspace {
                id: WorkspaceId("/home/u/src/nails".into()),
                label: "nails".into(),
                repo: Some("nails".into()),
                linked_worktree: false,
                path: Some("/home/u/src/nails".into()),
                channel: Some(ChannelSummary {
                    id: ChannelId("nails".into()),
                    on_hold: 1,
                    in_play: 4,
                    goals: vec![
                        GoalSummary {
                            id: TaskId("23".into()),
                            title: "Send booking reminder emails the day before".into(),
                            state: TaskState::Blocked,
                            lead: Some(Author::Agent { pane: Some(PaneId("t2".into())), profile: "hermes".into() }),
                            done: 1,
                            tasks: 4,
                            questions: vec![
                                GoalQuestion { task: TaskId("6".into()), by: Author::Agent { pane: Some(PaneId("t4".into())), profile: "codex".into() }, text: "Can I apply the pending migrations on staging?".into(), at: Some(1_795_340_050) },
                                GoalQuestion { task: TaskId("23".into()), by: Author::Agent { pane: None, profile: "hermes".into() }, text: "May I send one test email?".into(), at: None },
                            ],
                        },
                        GoalSummary { id: TaskId("24".into()), title: "Cut the gallery's first load".into(), state: TaskState::Ready, lead: None, done: 0, tasks: 0, questions: Vec::new() },
                    ],
                }),
                panes: vec![
                    Pane { member: Some(Member { lead: true, worker_of: None, hold: None, goal: Some(TaskId("23".into())), tells: None }), ..pane("t2", agent(AgentStatus::Working)) },
                    Pane {
                        member: Some(Member { lead: false, worker_of: Some(PaneId("t2".into())), hold: Some(TaskId("6".into())), goal: Some(TaskId("23".into())), tells: Some(PaneId("t2".into())) }),
                        ..pane("t4", PaneKind::Agent { harness: Harness::Codex, status: AgentStatus::Idle, completion_seq: 1, state_change_seq: 3 })
                    },
                    Pane {
                        member: Some(Member { lead: false, worker_of: Some(PaneId("t2".into())), hold: None, goal: None, tells: None }),
                        ..pane("t5", PaneKind::Agent { harness: Harness::Claude, status: AgentStatus::Working, completion_seq: 0, state_change_seq: 2 })
                    },
                ],
            }],
        }),
        ServerMsg::Channel {
            channel: ChannelId("nails".into()),
            from: 0,
            entries: {
                let lead = || Author::Agent { pane: Some(PaneId("t2".into())), profile: "hermes".into() };
                let codex = || Author::Agent { pane: Some(PaneId("t4".into())), profile: "codex".into() };
                let claude = || Author::Agent { pane: Some(PaneId("t5".into())), profile: "claude".into() };
                vec![
                    ChannelEntry::Message { id: "2".into(), by: Author::You, at: 1_795_340_000, text: "@[t2] add a reminder email 24 h before each booking.".into(), thread: None, media: Vec::new() },
                    ChannelEntry::Message { id: "3".into(), by: lead(), at: 1_795_340_040, text: "Planned four tasks.".into(), thread: None, media: Vec::new() },
                    ChannelEntry::Task { id: TaskId("6".into()), by: lead(), at: 1_795_340_050, title: "Add reminder_at to bookings".into(), detail: String::new(), state: TaskState::Blocked, holder: Some(codex()), needs: Vec::new(), hold: Some(Hold { by: codex(), text: "Can you commit migrations/0042_reminder_at.sql and tell me the sha?".into(), answered: false, at: Some(1_795_340_200) }), result: None, finished_at: None, goal: None },
                    ChannelEntry::Task { id: TaskId("8".into()), by: lead(), at: 1_795_340_051, title: "Send the reminder 24 h before".into(), detail: "Queues the mail from the existing job runner.".into(), state: TaskState::Working, holder: Some(claude()), needs: Vec::new(), hold: None, result: None, finished_at: None, goal: None },
                    ChannelEntry::Task { id: TaskId("10".into()), by: lead(), at: 1_795_340_052, title: "Tests for the reminder job".into(), detail: String::new(), state: TaskState::Waiting, holder: None, needs: vec![TaskId("8".into())], hold: None, result: None, finished_at: None, goal: None },
                    ChannelEntry::Host { at: 1_795_340_060, did: HostDid::Started { lead: PaneId("t2".into()), workers: vec![PaneId("t4".into()), PaneId("t5".into())] } },
                    ChannelEntry::Message { id: "14".into(), by: claude(), at: 1_795_340_300, text: "Job scheduled; writing the template now.".into(), thread: Some("8".into()), media: Vec::new() },
                    ChannelEntry::Task { id: TaskId("12".into()), by: lead(), at: 1_795_340_053, title: "Review".into(), detail: String::new(), state: TaskState::Done, holder: Some(lead()), needs: vec![TaskId("8".into()), TaskId("10".into())], hold: Some(Hold { by: lead(), text: "ok?".into(), answered: true, at: None }), result: Some("reviewed · a1c9e3".into()), finished_at: Some(1_795_341_000), goal: None },
                    ChannelEntry::Message { id: "16".into(), by: Author::Someone { handle: "ada".into() }, at: 1_795_341_100, text: "nice".into(), thread: None, media: vec![Media { id: "ab".repeat(32), kind: MediaKind::Photo, file: None }] },
                    ChannelEntry::Host { at: 1_795_341_200, did: HostDid::Ended { lead: PaneId("t2".into()), worker: PaneId("t4".into()), name: "codex 01".into() } },
                ]
            },
            start: true,
        },
        ServerMsg::Channel { channel: ChannelId("nails".into()), from: 2, entries: Vec::new(), start: false },
        ServerMsg::ChannelOlder {
            channel: ChannelId("nails".into()),
            before: "2".into(),
            entries: vec![ChannelEntry::Message { id: "1".into(), by: Author::You, at: 1_795_339_000, text: "set up the board".into(), thread: None, media: Vec::new() }],
            start: true,
        },
        ServerMsg::ChannelOlder { channel: ChannelId("nails".into()), before: "1".into(), entries: Vec::new(), start: false },
        ServerMsg::ChannelOlderFailed { channel: ChannelId("nails".into()), before: "2".into(), reason: "the board did not answer".into() },
        ServerMsg::ChannelFailed { channel: ChannelId("nails".into()), reason: "the board is not answering".into() },
        ServerMsg::Posted { request: 20, id: "18".into() },
        ServerMsg::PostFailed { request: 21, reason: "the board is not answering".into() },
        ServerMsg::Resumed { request: 22 },
        ServerMsg::ResumeFailed { request: 23, reason: "task #6 is not on hold".into() },
        ServerMsg::Channel {
            channel: ChannelId("nails".into()),
            from: 0,
            entries: {
                let lead = || Author::Agent { pane: Some(PaneId("t2".into())), profile: "hermes-2".into() };
                let goal = |id: &str, at: i64, text: &str, state: TaskState| ChannelGoal {
                    id: TaskId(id.into()),
                    by: Author::You,
                    at,
                    text: text.into(),
                    media: Vec::new(),
                    state,
                    lead: None,
                    tasks: 0,
                    waiting: None,
                    hold: None,
                    result: None,
                    closed: None,
                    finished_at: None,
                    terms: None,
                    readback: None,
                    stalled: false,
                    hardline: None,
                    receipt: None,
                };
                let g = ChannelEntry::Goal;
                vec![
                    g(ChannelGoal { closed: Some(GoalCloser::Lead { name: "hermes 03".into() }), tasks: 1, result: Some("notes reviewed".into()), finished_at: Some(1_795_340_500), ..goal("19", 1_795_340_000, "Review the deploy notes before Friday.", TaskState::Done) }),
                    g(ChannelGoal { closed: Some(GoalCloser::You), tasks: 2, finished_at: Some(1_795_340_600), ..goal("20", 1_795_340_010, "Try the reminder at 09:00 instead of 24 h.", TaskState::Canceled) }),
                    g(ChannelGoal { closed: Some(GoalCloser::Itself { commit: "0d41b2e".into() }), tasks: 2, finished_at: Some(1_795_340_700), ..goal("21", 1_795_340_020, "Drop the old cron job once the new one is live.", TaskState::Done) }),
                    g(ChannelGoal { lead: Some(lead()), tasks: 4, media: vec![Media { id: "ab".repeat(32), kind: MediaKind::Photo, file: None }], ..goal("23", 1_795_340_030, "Add a reminder email 24 h before each booking.", TaskState::Working) }),
                    g(ChannelGoal { lead: Some(lead()), tasks: 1, hold: Some(Hold { by: lead(), text: "48 h for every booking, or only late ones?".into(), answered: false, at: Some(1_795_340_045) }), ..goal("22", 1_795_340_035, "Widen the window to 48 h for bookings made late.", TaskState::Blocked) }),
                    ChannelEntry::Task { id: TaskId("25".into()), by: lead(), at: 1_795_340_040, title: "Add reminder_at to bookings".into(), detail: String::new(), state: TaskState::Working, holder: None, needs: Vec::new(), hold: None, result: None, finished_at: None, goal: Some(TaskId("23".into())) },
                    g(ChannelGoal {
                        lead: Some(lead()),
                        tasks: 2,
                        terms: Some(GoalTerms { done: DoneMeans::Pr, access: Access::Branch, back: Some(1_795_344_720), ask: AskWhen::AtBack }),
                        readback: Some(ReadBack { id: "31".into(), agreed: Some(1_795_340_080) }),
                        stalled: true,
                        ..goal("30", 1_795_340_060, "Let customers cancel a booking from the reminder email.", TaskState::Working)
                    }),
                    g(ChannelGoal {
                        closed: Some(GoalCloser::Lead { name: "hermes 02".into() }),
                        tasks: 3,
                        result: Some("customers can cancel from the reminder email".into()),
                        finished_at: Some(1_795_344_000),
                        terms: Some(GoalTerms { done: DoneMeans::Merge, access: Access::Full, back: None, ask: AskWhen::RightAway }),
                        readback: Some(ReadBack { id: "33".into(), agreed: None }),
                        receipt: Some(Receipt {
                            pr: Some(PullRequest { number: 212, url: "https://forge.example/acme/nails/pulls/212".into(), state: PullState::Merged }),
                            tests: Some(Checks::Passed),
                            diff: Some(DiffSize { files: 6, added: 184, removed: 21 }),
                            commit: Some("9f2c1aa".into()),
                            past: vec!["force-push".into()],
                        }),
                        ..goal("32", 1_795_340_070, "Ask for a review when a booking is done.", TaskState::Done)
                    }),
                    g(ChannelGoal {
                        lead: Some(lead()),
                        tasks: 2,
                        hardline: Some(Box::new(HardLineAsk { task: TaskId("36".into()), kind: "force-push".into(), words: "May I force-push goal-34?".into(), parked: true, until: Some(1_795_344_720), at: 1_795_340_400 })),
                        ..goal("34", 1_795_340_080, "Rebase the reminder branch onto main.", TaskState::Working)
                    }),
                    g(ChannelGoal {
                        lead: Some(lead()),
                        tasks: 2,
                        hardline: Some(Box::new(HardLineAsk { task: TaskId("38".into()), kind: "delete-data".into(), words: "May I remove the old export folder?".into(), parked: false, until: None, at: 1_795_340_900 })),
                        ..goal("35", 1_795_340_090, "Clean up the old exports.", TaskState::Blocked)
                    }),
                    g(ChannelGoal { waiting: Some(3), ..goal("29", 1_795_340_050, "Send a digest of the week's bookings every Monday.", TaskState::Waiting) }),
                    ChannelEntry::Host { at: 1_795_340_950, did: HostDid::Wrote { goal: TaskId("23".into()), task: TaskId("25".into()), worker: PaneId("t4".into()), name: "codex 01".into(), words: "Send it at 09:00,\nnot 24 h before.".into() } },
                ]
            },
            start: false,
        },
        ServerMsg::GoalClosed { request: 24 },
        ServerMsg::CloseGoalFailed { request: 25, reason: "goal #19 is already done".into() },
        ServerMsg::ChannelSettings {
            channel: ChannelId("nails".into()),
            lead: RoleSetting {
                choice: RoleChoice {
                    harness: "hermes".into(),
                    model: Some(Model { provider: Some("anthropic".into()), id: "claude-opus-5-5".into() }),
                    effort: Some("high".into()),
                },
                own: true,
            },
            workers: RoleSetting { choice: RoleChoice { harness: "codex".into(), model: None, effort: None }, own: false },
        },
        ServerMsg::ChannelSettingsSet { request: 26 },
        ServerMsg::SetChannelSettingsFailed { request: 27, reason: "`vim` is not a harness this host starts".into() },
        ServerMsg::Models {
            harness: "hermes".into(),
            models: vec![
                Model { provider: Some("anthropic".into()), id: "claude-opus-5-5".into() },
                Model { provider: Some("copilot".into()), id: "gpt-6.2-sol".into() },
            ],
            efforts: Some(Efforts {
                levels: ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"].into_iter().map(str::to_owned).collect(),
                by_model: Vec::new(),
            }),
            failed: None,
        },
        ServerMsg::Models {
            harness: "hermes".into(),
            models: vec![Model { provider: Some("anthropic".into()), id: "claude-opus-5-5".into() }],
            efforts: Some(Efforts {
                levels: ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"].into_iter().map(str::to_owned).collect(),
                by_model: Vec::new(),
            }),
            failed: Some("provider_models_cache.json: no such file".into()),
        },
        ServerMsg::Models {
            harness: "codex".into(),
            models: vec![Model { provider: None, id: "gpt-6.2-sol".into() }, Model { provider: None, id: "gpt-6-luna".into() }],
            efforts: Some(Efforts {
                levels: ["low", "medium", "high", "xhigh", "max", "ultra"].into_iter().map(str::to_owned).collect(),
                by_model: vec![
                    ModelEfforts {
                        model: Model { provider: None, id: "gpt-6.2-sol".into() },
                        levels: ["low", "medium", "high", "xhigh", "max", "ultra"].into_iter().map(str::to_owned).collect(),
                    },
                    ModelEfforts {
                        model: Model { provider: None, id: "gpt-6-luna".into() },
                        levels: ["low", "medium", "high", "xhigh", "max"].into_iter().map(str::to_owned).collect(),
                    },
                ],
            }),
            failed: None,
        },
        ServerMsg::Models {
            harness: "agy".into(),
            models: vec![Model { provider: None, id: "claude-opus-5-5-high".into() }],
            efforts: None,
            failed: None,
        },
        ServerMsg::Canvas { channel: ChannelId("nails".into()), canvas: canvas() },
        ServerMsg::CanvasActed { request: 41, id: Some("61".into()) },
        ServerMsg::CanvasActed { request: 42, id: None },
        ServerMsg::CanvasActFailed { request: 43, reason: "goal #21 has no lead to nudge".into() },
    ];
    for m in &server { print!("{}", encode_line(m)?); }
    for state in [NoticeState::Telling, NoticeState::Told, NoticeState::Failed { reason: "goal #23 has no lead: it did not start".into() }] {
        let lead = (state != NoticeState::Telling).then(|| PaneId("t2".into()));
        let notice = LeadNotice { id: "18c2-0".into(), pane: PaneId("t4".into()), at: 1_795_340_950, text: "Send it at 09:00,\nnot 24 h before.".into(), goal: TaskId("23".into()), task: TaskId("25".into()), lead, lead_name: Some("hermes 01".into()), state };
        print!("{}", encode_line(&ServerMsg::LeadNotice(notice))?);
    }
    for m in [ServerMsg::PushRegistered { request: 14 }, ServerMsg::PushFailed { request: 15, reason: "not a 32-byte X25519 key".into() }, ServerMsg::Push { envelope: PushEnvelope { v: PUSH_VERSION, epk: "AAAA".into(), nonce: "AAAA".into(), ct: "AAAA".into() } }] {
        print!("{}", encode_line(&m)?);
    }
    let p = || PaneId("w1:p1".into());
    let client = vec![
        ClientMsg::Hello { proto: PROTO_VERSION, client: "phone".into(), session: None },
        ClientMsg::Hello { proto: PROTO_VERSION, client: "phone".into(), session: Some("at-voice-lab".into()) },
        ClientMsg::ListSessions,
        ClientMsg::TellLead { notice: "18c2-0".into() },
        ClientMsg::Watch { pane: p() },
        ClientMsg::Unwatch { pane: p() },
        ClientMsg::Answer { pane: p(), episode: 40, answer: Answer::Allow },
        ClientMsg::Answer { pane: p(), episode: 40, answer: Answer::Deny },
        ClientMsg::Answer { pane: p(), episode: 40, answer: Answer::Pick(1) },
        ClientMsg::Answer { pane: p(), episode: 40, answer: Answer::Reply("yes".into()) },
        ClientMsg::Send { pane: p(), text: "hello".into(), media: Vec::new(), files: Vec::new(), request: None },
        ClientMsg::Upload { name: format!("{}.jpg", "ab".repeat(32)), offset: 0, data: "/9j/4A==".into(), last: true },
        ClientMsg::Send { pane: p(), text: "this screen".into(), media: vec![format!("{}.jpg", "ab".repeat(32))], files: Vec::new(), request: Some(5) },
        ClientMsg::Send {
            pane: p(),
            text: "the crash log".into(),
            media: vec![format!("{}.log", "ef".repeat(32))],
            files: vec![SentFile { upload: format!("{}.log", "ef".repeat(32)), name: "crash-2026-11-17.log".into() }],
            request: Some(6),
        },
        ClientMsg::Opened { pane: p(), completion_seq: 12 },
        ClientMsg::Start { request: 1, workspace: WorkspaceId("w1".into()), kind: "hermes".into() },
        ClientMsg::StartLead { request: 2, workspace: WorkspaceId("w1".into()) },
        ClientMsg::Stop { pane: p() },
        ClientMsg::CloseWorkspace { request: 8, workspace: WorkspaceId("w9".into()) },
        ClientMsg::Terminate { request: 3, pane: PaneId("w1:p4".into()) },
        ClientMsg::CreateWorkspace { request: 5, cwd: "~/workspace/agent-lab".into(), label: Some("lab".into()) },
        ClientMsg::CreateWorktree { request: 10, workspace: WorkspaceId("w1".into()), branch: "feat/sms".into(), base: Some("main".into()), start: Some("hermes".into()) },
        ClientMsg::CreateWorktree { request: 12, workspace: WorkspaceId("w1".into()), branch: "fix".into(), base: None, start: None },
        ClientMsg::WatchChannel { channel: ChannelId("nails".into()) },
        ClientMsg::ReadOlder { channel: ChannelId("nails".into()), before: "2".into() },
        ClientMsg::UnwatchChannel { channel: ChannelId("nails".into()) },
        ClientMsg::Post { request: 20, channel: ChannelId("nails".into()), text: "@[t2] plan it".into(), thread: None, mentions: vec![PaneId("t2".into())], media: Vec::new(), files: Vec::new(), resume: false, terms: None, agrees: None, hardline: None, notes: Vec::new() },
        ClientMsg::Post { request: 48, channel: ChannelId("nails".into()), text: "Tidy the public site".into(), thread: None, mentions: Vec::new(), media: Vec::new(), files: Vec::new(), resume: false, terms: Some(GoalTerms { done: DoneMeans::Pr, access: Access::Branch, back: None, ask: AskWhen::AtBack }), agrees: None, hardline: None, notes: vec!["61".into(), "62".into()] },
        ClientMsg::Post {
            request: 27,
            channel: ChannelId("nails".into()),
            text: "Let customers cancel a booking from the reminder email.".into(),
            thread: None,
            mentions: Vec::new(),
            media: Vec::new(),
            files: Vec::new(),
            resume: false,
            terms: Some(GoalTerms { done: DoneMeans::Pr, access: Access::Branch, back: Some(1_795_344_720), ask: AskWhen::AtBack }),
            agrees: None,
            hardline: None,
            notes: Vec::new(),
        },
        ClientMsg::Post {
            request: 29,
            channel: ChannelId("nails".into()),
            text: String::new(),
            thread: Some("36".into()),
            mentions: Vec::new(),
            media: Vec::new(),
            files: Vec::new(),
            resume: false,
            terms: None,
            agrees: None,
            hardline: Some(HardLineAnswer::AllowOnce),
            notes: Vec::new(),
        },
        ClientMsg::Post {
            request: 28,
            channel: ChannelId("nails".into()),
            text: "Looks right".into(),
            thread: Some("30".into()),
            mentions: Vec::new(),
            media: Vec::new(),
            files: Vec::new(),
            resume: false,
            terms: None,
            agrees: Some("31".into()),
            hardline: None,
            notes: Vec::new(),
        },
        ClientMsg::Post {
            request: 21,
            channel: ChannelId("nails".into()),
            text: "Committed as a1c9e3.".into(),
            thread: Some("6".into()),
            mentions: Vec::new(),
            media: vec![format!("{}.jpg", "ab".repeat(32))],
            files: Vec::new(),
            resume: true,
            terms: None,
            agrees: None,
            hardline: None,
            notes: Vec::new(),
        },
        ClientMsg::Resume { request: 22, channel: ChannelId("nails".into()), task: TaskId("6".into()) },
        ClientMsg::CloseGoal { request: 24, channel: ChannelId("nails".into()), goal: TaskId("20".into()) },
        ClientMsg::ReadChannelSettings { channel: ChannelId("nails".into()) },
        ClientMsg::SetChannelSettings {
            request: 26,
            channel: ChannelId("nails".into()),
            role: AgentRole::Lead,
            choice: Some(RoleChoice {
                harness: "hermes".into(),
                model: Some(Model { provider: Some("anthropic".into()), id: "claude-opus-5-5".into() }),
                effort: Some("high".into()),
            }),
        },
        ClientMsg::SetChannelSettings {
            request: 30,
            channel: ChannelId("nails".into()),
            role: AgentRole::Workers,
            choice: Some(RoleChoice { harness: "codex".into(), model: None, effort: None }),
        },
        ClientMsg::SetChannelSettings { request: 28, channel: ChannelId("nails".into()), role: AgentRole::Workers, choice: None },
        ClientMsg::ReadModels { harness: "hermes".into() },
        ClientMsg::RegisterPush { request: 14, push: PushRegistration { platform: PushPlatform::Android, token: "fcm-token".into(), key: "AAAA".into(), device: "BBBB".into(), kinds: vec![NotifyKind::Approvals, NotifyKind::Questions, NotifyKind::Secrets, NotifyKind::Failed, NotifyKind::Holds, NotifyKind::Done] } },
        ClientMsg::UnregisterPush { request: 15, key: "AAAA".into() },
        ClientMsg::RegisterPush { request: 16, push: PushRegistration { platform: PushPlatform::Desktop, token: "link".into(), key: "AAAA".into(), device: "BBBB".into(), kinds: vec![NotifyKind::Approvals] } },
        ClientMsg::GoalAct { request: 41, channel: ChannelId("nails".into()), goal: TaskId("21".into()), act: GoalAct::Nudge },
        ClientMsg::GoalAct { request: 42, channel: ChannelId("nails".into()), goal: TaskId("48".into()), act: GoalAct::PutAway },
        ClientMsg::LinkGoals { request: 50, channel: ChannelId("nails".into()), a: TaskId("21".into()), b: TaskId("45".into()), unlink: false },
        ClientMsg::LinkGoals { request: 51, channel: ChannelId("nails".into()), a: TaskId("21".into()), b: TaskId("45".into()), unlink: true },
        ClientMsg::AddNote { request: 43, channel: ChannelId("nails".into()), text: "Dark mode for the staff view".into(), media: Vec::new(), files: Vec::new(), brought: None },
        ClientMsg::AddNote { request: 44, channel: ChannelId("nails".into()), text: "FAIL reminders.test.ts".into(), media: Vec::new(), files: Vec::new(), brought: Some(BroughtIn { kind: BroughtKind::Text, from: Some("Termux".into()) }) },
        ClientMsg::EditNote { request: 48, channel: ChannelId("nails".into()), note: "61".into(), text: "Price list as a PDF?".into(), keep: vec!["a".repeat(64)], media: vec![format!("{}.pdf", "b".repeat(64))], files: vec![SentFile { upload: format!("{}.pdf", "b".repeat(64)), name: "prices.pdf".into() }] },
        ClientMsg::EditNote { request: 49, channel: ChannelId("nails".into()), note: "62".into(), text: "Staff photos".into(), keep: Vec::new(), media: Vec::new(), files: Vec::new() },
        ClientMsg::NoteAct { request: 45, channel: ChannelId("nails".into()), notes: vec!["61".into(), "62".into()], act: NoteAct::File { goal: TaskId("21".into()) } },
        ClientMsg::NoteAct { request: 46, channel: ChannelId("nails".into()), notes: vec!["61".into()], act: NoteAct::Discard },
        ClientMsg::Think { request: 47, channel: ChannelId("nails".into()), kind: ThinkKind::Sort, notes: vec!["61".into(), "62".into()] },
    ];
    for m in &client { print!("{}", encode_line(m)?); }
    let code = PairCode { v: 1, host: "devbox".into(), addr: "100.64.0.1:7322".into(), server_key: "k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=".into(), session: "pi".into(), token: "t0k3n".into(), expires: 1_762_880_120, pair_url: "https://host.example:8455/pair".into(), gateway_port: GATEWAY_PORT, transport: None, ssh_user: None, ssh_host_key_type: None };
    print!("{}", encode_line(&code)?);
    print!("{}", encode_line(&PairRequest { token: "t0k3n".into(), device_name: "Pixel".into(), key: "AAAA".into(), ssh_public_key: None })?);
    for r in [PairResponse::Paired { server_key: "k4q...".into(), port: 7322 }, PairResponse::Expired, PairResponse::Refused { reason: "used".into() }] {
        print!("{}", encode_line(&r)?);
    }
    let asked = |kind| PushNote::Asked { host: "devbox".into(), session: "pi".into(), at: 1_795_340_000, harness: Harness::Claude, agent: "claude 01".into(), place: "screens › tab 1".into(), question: q(kind) };
    for n in [
        asked(QuestionKind::Approve { command: Some("git push origin feat/zen-notify".into()), more: Vec::new() }),
        asked(QuestionKind::Secret { need: "your sudo password".into(), lines: vec!["[sudo] password for u".into()] }),
        PushNote::Resolved { host: "devbox".into(), session: "pi".into(), at: 1_795_340_001, pane: p(), episode: 40 },
        PushNote::Failed { host: "devbox".into(), session: "pi".into(), at: 1_795_340_002, harness: Harness::Hermes, agent: "hermes 03".into(), place: "nails › tab 2".into(), pane: PaneId("w2:p2".into()), text: Some("No API key for provider zai.".into()) },
        PushNote::Held { host: "devbox".into(), session: "pi".into(), at: 1_795_340_003, channel: ChannelId("nails".into()), task: TaskId("6".into()), goal: false, harness: Harness::Hermes, agent: "hermes-8".into(), place: "nails › #6".into(), text: "commit it?".into() },
        PushNote::Held { host: "devbox".into(), session: "pi".into(), at: 1_795_340_004, channel: ChannelId("nails".into()), task: TaskId("23".into()), goal: true, harness: Harness::Claude, agent: "claude-2".into(), place: "nails › #23".into(), text: "ship it?".into() },
        PushNote::HoldLifted { host: "devbox".into(), session: "pi".into(), at: 1_795_340_005, channel: ChannelId("nails".into()), task: TaskId("6".into()) },
        PushNote::GoalFailed { host: "devbox".into(), session: "pi".into(), at: 1_795_340_006, channel: ChannelId("nails".into()), goal: TaskId("30".into()), agent: Some("hermes-3".into()), place: "nails › #30".into(), reason: Some("tests failed: 3 of 41".into()) },
        PushNote::GoalDone { host: "devbox".into(), session: "pi".into(), at: 1_795_340_007, channel: ChannelId("nails".into()), goal: TaskId("31".into()), agent: Some("claude-4".into()), place: "nails › #31".into(), result: Some("merged: a note when a goal is done, with its own switch.".into()) },
    ] {
        print!("{}", encode_line(&n)?);
    }
    print!("{}", encode_line(&PushEnvelope { v: PUSH_VERSION, epk: "AAAA".into(), nonce: "AAAA".into(), ct: "AAAA".into() })?);
    Ok(())
}
