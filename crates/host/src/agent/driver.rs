//! The pure core of a headless worker: host messages and harness events in, effects out.
//! The run loop executes the effects; nothing here does I/O.

use std::collections::{HashMap, HashSet, VecDeque};

use at_a2a::{
    FromDriver, Message, Open, Part, Question, Role, StopReason, TaskId, TaskState, ToDriver,
};

use super::binding::Event;
use super::osc::OscState;
use super::transcript::Line;

#[derive(Debug, Clone, PartialEq)]
pub enum Effect {
    Prompt(String),
    Answer {
        request: serde_json::Value,
        choice: String,
    },
    /// Answers a permission request as cancelled: one asked while no turn is running.
    Decline(serde_json::Value),
    CancelTurn,
    ToHost(FromDriver),
    Osc(OscState, Option<&'static str>),
    Transcript(Line, String),
}

#[derive(Debug)]
struct Pending {
    request: serde_json::Value,
    /// Carries the driver's own id, not the harness's.
    question: Question,
}

/// A turn's text, and where its last message starts: the text after the last
/// tool call that any text followed. What came before is narration.
#[derive(Debug, Default)]
struct Reply {
    text: String,
    last_from: usize,
    called: bool,
    /// Tool calls seen: a later update to one starts no new message.
    calls: HashSet<String>,
}

impl Reply {
    fn push(&mut self, chunk: &str) {
        if self.called && !chunk.trim().is_empty() {
            self.last_from = self.text.len();
            self.called = false;
        }
        self.text.push_str(chunk);
    }

    fn call(&mut self, id: &str) {
        if self.calls.insert(id.to_owned()) {
            self.called = true;
        }
    }

    /// The narration, if there was any, then the last message.
    fn messages(&self) -> Vec<String> {
        let (narration, last) = self.text.split_at(self.last_from);
        let mut messages: Vec<String> = [narration, last]
            .into_iter()
            .map(str::trim)
            .filter(|message| !message.is_empty())
            .map(str::to_owned)
            .collect();
        if messages.is_empty() {
            messages.push(String::new());
        }
        messages
    }
}

#[derive(Debug)]
struct OpenTask {
    id: TaskId,
    turn_running: bool,
    /// Set by a cancel until the turn ends: the harness may still ask while it winds down.
    cancelling: bool,
    reply: Reply,
    /// Asked one at a time, head first; the host only ever sees the head.
    pending: VecDeque<Pending>,
}

#[derive(Debug)]
pub struct Driver {
    harness: String,
    session: String,
    open: Option<OpenTask>,
    questions: u64,
    replies: u64,
    tool_titles: HashMap<String, String>,
}

impl Driver {
    pub fn new(harness: &str, session: &str) -> Self {
        Self {
            harness: harness.to_string(),
            session: session.to_string(),
            open: None,
            questions: 0,
            replies: 0,
            tool_titles: HashMap::new(),
        }
    }

    pub fn ready(&self) -> FromDriver {
        let open = self.open.as_ref().map(|t| Open {
            task: t.id.clone(),
            question: t.pending.front().map(|p| p.question.clone()),
            state: if !t.pending.is_empty() {
                TaskState::InputRequired
            } else if t.turn_running {
                TaskState::Working
            } else {
                TaskState::Submitted
            },
        });
        FromDriver::Ready {
            harness: self.harness.clone(),
            session: self.session.clone(),
            open,
        }
    }

    /// What the driver reports before the first turn, so its terminal never reads as unknown.
    pub fn started(&self) -> Vec<Effect> {
        vec![Effect::Osc(OscState::Idle, None)]
    }

    pub fn on_host(&mut self, msg: ToDriver) -> Vec<Effect> {
        match msg {
            ToDriver::Send { task, message } => self.send(task, &message),
            ToDriver::Answer { question, choice } => self.answer(&question, choice),
            ToDriver::Cancel { task } => self.cancel(&task),
        }
    }

    pub fn on_event(&mut self, event: Event) -> Vec<Effect> {
        match event {
            Event::Text(chunk) => {
                if let Some(t) = self.open.as_mut().filter(|t| t.turn_running) {
                    t.reply.push(&chunk);
                }
                Vec::new()
            }
            Event::Note(text) => vec![Effect::Transcript(Line::Agent, text)],
            Event::Session(id) => {
                self.session = id;
                Vec::new()
            }
            Event::Tool { id, title, status } => self.tool(id, title, status),
            Event::Permission { request, question } => self.permission(request, question),
            Event::TurnEnded(stop) => self.end_turn(stop),
            Event::Exited(reason) => self.exited(reason),
        }
    }

    fn send(&mut self, task: TaskId, message: &Message) -> Vec<Effect> {
        if let Some(open) = self.open.as_ref().filter(|t| t.turn_running) {
            let reason = if open.id == task {
                "a turn is running".to_string()
            } else {
                format!("busy with task {}", open.id.0)
            };
            return vec![Effect::ToHost(FromDriver::Refused { task, reason })];
        }
        let text = message
            .parts
            .iter()
            .filter_map(|p| match p {
                Part::Text { text } => Some(text.as_str()),
                Part::Data { .. } => None,
            })
            .collect::<Vec<_>>()
            .join("\n");
        self.open = Some(OpenTask {
            id: task.clone(),
            turn_running: true,
            cancelling: false,
            reply: Reply::default(),
            pending: VecDeque::new(),
        });
        vec![
            Effect::Prompt(text.clone()),
            Effect::ToHost(FromDriver::Status {
                task,
                state: TaskState::Working,
            }),
            Effect::Osc(OscState::Working, None),
            Effect::Transcript(Line::You, text),
        ]
    }

    fn answer(&mut self, question: &str, choice: String) -> Vec<Effect> {
        let Some(open) = self.open.as_mut() else {
            return Vec::new();
        };
        let Some(head) = open.pending.front().filter(|p| p.question.id == question) else {
            return Vec::new();
        };
        if !head.question.options.iter().any(|o| o.id == choice) {
            return vec![Effect::ToHost(FromDriver::AnswerRefused {
                task: open.id.clone(),
                question: question.to_string(),
                reason: format!("{question} has no choice {choice}"),
            })];
        }
        let Some(answered) = open.pending.pop_front() else {
            return Vec::new();
        };
        let mut effects = vec![Effect::Answer {
            request: answered.request,
            choice,
        }];
        match open.pending.front() {
            Some(next) => effects.extend(asked(&open.id, &next.question)),
            None => effects.extend([
                Effect::ToHost(FromDriver::Status {
                    task: open.id.clone(),
                    state: TaskState::Working,
                }),
                Effect::Osc(OscState::Working, None),
            ]),
        }
        effects
    }

    fn cancel(&mut self, task: &TaskId) -> Vec<Effect> {
        match self.open.as_mut() {
            Some(open) if open.id == *task && open.turn_running => {
                open.pending.clear();
                open.cancelling = true;
                vec![Effect::CancelTurn]
            }
            _ => Vec::new(),
        }
    }

    fn tool(&mut self, id: String, title: String, status: Option<String>) -> Vec<Effect> {
        if let Some(open) = self.open.as_mut().filter(|t| t.turn_running) {
            open.reply.call(&id);
        }
        let title = if title.is_empty() {
            self.tool_titles.get(&id).cloned().unwrap_or(id)
        } else {
            self.tool_titles.insert(id, title.clone());
            title
        };
        let text = match status {
            Some(status) => format!("{title} {status}"),
            None => title,
        };
        vec![Effect::Transcript(Line::Tool, text)]
    }

    fn permission(&mut self, request: serde_json::Value, question: Question) -> Vec<Effect> {
        let Some(open) = self.open.as_mut().filter(|t| t.turn_running && !t.cancelling) else {
            return vec![Effect::Decline(request)];
        };
        self.questions += 1;
        let question = Question {
            id: format!("q{}", self.questions),
            ..question
        };
        let effects = if open.pending.is_empty() {
            asked(&open.id, &question)
        } else {
            Vec::new()
        };
        open.pending.push_back(Pending { request, question });
        effects
    }

    fn end_turn(&mut self, stop: StopReason) -> Vec<Effect> {
        let Some(open) = self.open.as_mut().filter(|t| t.turn_running) else {
            return Vec::new();
        };
        open.turn_running = false;
        open.cancelling = false;
        let mut effects: Vec<Effect> = open
            .pending
            .drain(..)
            .map(|p| Effect::Decline(p.request))
            .collect();
        self.tool_titles.clear();
        let messages = std::mem::take(&mut open.reply).messages();
        let text = messages.join("\n\n");
        let task = open.id.clone();
        self.replies += 1;
        let reply = Message {
            message_id: format!("{}-r{}", task.0, self.replies),
            task: task.clone(),
            role: Role::Agent,
            parts: messages.into_iter().map(|text| Part::Text { text }).collect(),
        };
        if !text.is_empty() {
            effects.push(Effect::Transcript(Line::Agent, text));
        }
        effects.push(Effect::ToHost(FromDriver::TurnEnded { task, stop, reply }));
        effects.push(Effect::Osc(OscState::Idle, None));
        effects
    }

    fn exited(&mut self, reason: String) -> Vec<Effect> {
        let mut effects = if self.open.as_ref().is_some_and(|t| t.turn_running) {
            self.end_turn(StopReason::Exited)
        } else {
            Vec::new()
        };
        effects.push(Effect::Transcript(
            Line::Note,
            format!("harness exited: {reason}"),
        ));
        effects.push(Effect::ToHost(FromDriver::Exited { reason }));
        effects.push(Effect::Osc(OscState::Error, None));
        effects
    }
}

/// What asking the host one question writes everywhere.
fn asked(task: &TaskId, question: &Question) -> Vec<Effect> {
    vec![
        Effect::ToHost(FromDriver::Asked {
            task: task.clone(),
            question: question.clone(),
        }),
        Effect::ToHost(FromDriver::Status {
            task: task.clone(),
            state: TaskState::InputRequired,
        }),
        Effect::Osc(OscState::Blocked, Some("permission")),
        Effect::Transcript(Line::Asked, question.title.clone()),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_a2a::Choice;
    use serde_json::json;

    fn tid(s: &str) -> TaskId {
        TaskId(s.to_string())
    }

    fn send(task: &str, text: &str) -> ToDriver {
        ToDriver::Send {
            task: tid(task),
            message: Message {
                message_id: "m".into(),
                task: tid(task),
                role: Role::User,
                parts: vec![Part::Text { text: text.into() }],
            },
        }
    }

    fn perm() -> Event {
        perm_n(1, "Run ls?")
    }

    fn perm_n(r: u64, title: &str) -> Event {
        Event::Permission {
            request: json!({ "r": r }),
            question: Question {
                id: "ignored".into(),
                title: title.into(),
                options: vec![Choice {
                    id: "yes".into(),
                    label: "Yes".into(),
                    allow: true,
                }],
            },
        }
    }

    fn state_of(d: &Driver) -> Option<TaskState> {
        match d.ready() {
            FromDriver::Ready { open, .. } => open.map(|o| o.state),
            _ => None,
        }
    }

    fn refused(effects: &[Effect], want: &str) -> bool {
        matches!(effects, [Effect::ToHost(FromDriver::Refused { reason, .. })] if reason == want)
    }

    #[test]
    fn send_opens_a_task_and_prompts() {
        let mut d = Driver::new("hermes", "s1");
        let fx = d.on_host(ToDriver::Send {
            task: tid("t1"),
            message: Message {
                message_id: "m".into(),
                task: tid("t1"),
                role: Role::User,
                parts: vec![
                    Part::Text { text: "a".into() },
                    Part::Data { data: json!(1) },
                    Part::Text { text: "b".into() },
                ],
            },
        });
        assert_eq!(
            fx,
            vec![
                Effect::Prompt("a\nb".into()),
                Effect::ToHost(FromDriver::Status {
                    task: tid("t1"),
                    state: TaskState::Working
                }),
                Effect::Osc(OscState::Working, None),
                Effect::Transcript(Line::You, "a\nb".into()),
            ]
        );
    }

    #[test]
    fn second_task_is_refused_and_not_prompted() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        let fx = d.on_host(send("t2", "yo"));
        assert!(refused(&fx, "busy with task t1"));
        assert!(!fx.iter().any(|e| matches!(e, Effect::Prompt(_))));
    }

    #[test]
    fn send_mid_turn_is_refused() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        assert!(refused(&d.on_host(send("t1", "more")), "a turn is running"));
    }

    #[test]
    fn follow_up_reuses_the_open_task() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(Event::TurnEnded(StopReason::EndTurn));
        let fx = d.on_host(send("t1", "again"));
        assert_eq!(fx[0], Effect::Prompt("again".into()));
        assert_eq!(state_of(&d), Some(TaskState::Working));
    }

    #[test]
    fn new_task_replaces_an_idle_one() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(Event::TurnEnded(StopReason::EndTurn));
        let fx = d.on_host(send("t2", "new"));
        assert_eq!(fx[0], Effect::Prompt("new".into()));
    }

    #[test]
    fn reply_joins_text_chunks() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        assert!(d.on_event(Event::Text("he".into())).is_empty());
        d.on_event(Event::Text("llo".into()));
        let fx = d.on_event(Event::TurnEnded(StopReason::EndTurn));
        assert_eq!(fx[0], Effect::Transcript(Line::Agent, "hello".into()));
        assert_eq!(
            fx[1],
            Effect::ToHost(FromDriver::TurnEnded {
                task: tid("t1"),
                stop: StopReason::EndTurn,
                reply: Message {
                    message_id: "t1-r1".into(),
                    task: tid("t1"),
                    role: Role::Agent,
                    parts: vec![Part::Text {
                        text: "hello".into()
                    }],
                },
            })
        );
        assert_eq!(fx[2], Effect::Osc(OscState::Idle, None));
    }

    fn tool_event(id: &str, status: &str) -> Event {
        Event::Tool {
            id: id.into(),
            title: String::new(),
            status: Some(status.into()),
        }
    }

    fn messages(events: Vec<Event>) -> Vec<String> {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        for event in events {
            d.on_event(event);
        }
        d.on_event(Event::TurnEnded(StopReason::EndTurn))
            .into_iter()
            .find_map(|effect| match effect {
                Effect::ToHost(FromDriver::TurnEnded { reply, .. }) => Some(reply.parts),
                _ => None,
            })
            .expect("a TurnEnded")
            .into_iter()
            .filter_map(|part| match part {
                Part::Text { text } => Some(text),
                Part::Data { .. } => None,
            })
            .collect()
    }

    fn text(chunk: &str) -> Event {
        Event::Text(chunk.into())
    }

    #[test]
    fn the_text_after_the_last_tool_call_is_the_last_message() {
        assert_eq!(
            messages(vec![
                text("Reading the rules."),
                tool_event("c1", "running"),
                text("Now the code."),
                tool_event("c2", "running"),
                text("\n\n"),
                text("Fixed it."),
                text("\n\nGates pass."),
            ]),
            ["Reading the rules.Now the code.", "Fixed it.\n\nGates pass."]
        );
    }

    #[test]
    fn a_late_update_to_a_call_does_not_split_the_last_message() {
        assert_eq!(
            messages(vec![
                tool_event("c1", "running"),
                text("Fixed "),
                tool_event("c1", "completed"),
                text("it."),
            ]),
            ["Fixed it."]
        );
    }

    #[test]
    fn a_turn_that_ends_on_a_tool_call_keeps_its_last_text() {
        assert_eq!(
            messages(vec![
                text("Reading."),
                tool_event("c1", "running"),
                text("Fixed it."),
                tool_event("c2", "running"),
                text("\n"),
            ]),
            ["Reading.", "Fixed it."]
        );
    }

    #[test]
    fn next_turn_starts_with_an_empty_reply() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(Event::Text("one".into()));
        d.on_event(Event::TurnEnded(StopReason::EndTurn));
        d.on_host(send("t1", "again"));
        d.on_event(Event::Text("two".into()));
        let fx = d.on_event(Event::TurnEnded(StopReason::EndTurn));
        assert_eq!(fx[0], Effect::Transcript(Line::Agent, "two".into()));
        assert!(
            matches!(&fx[1], Effect::ToHost(FromDriver::TurnEnded { reply, .. }) if reply.message_id == "t1-r2")
        );
    }

    #[test]
    fn tool_events_only_write_the_transcript() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        let fx = d.on_event(Event::Tool {
            id: "c1".into(),
            title: "ls".into(),
            status: None,
        });
        assert_eq!(fx, vec![Effect::Transcript(Line::Tool, "ls".into())]);
        let fx = d.on_event(Event::Tool {
            id: "c1".into(),
            title: String::new(),
            status: Some("completed".into()),
        });
        assert_eq!(
            fx,
            vec![Effect::Transcript(Line::Tool, "ls completed".into())]
        );
    }

    #[test]
    fn an_untitled_tool_the_driver_never_saw_is_named_by_its_id() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        let fx = d.on_event(Event::Tool {
            id: "c9".into(),
            title: String::new(),
            status: Some("completed".into()),
        });
        assert_eq!(
            fx,
            vec![Effect::Transcript(Line::Tool, "c9 completed".into())]
        );
    }

    #[test]
    fn the_reply_is_trimmed() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(Event::Text("\n\ndone \n".into()));
        let fx = d.on_event(Event::TurnEnded(StopReason::EndTurn));
        assert_eq!(fx[0], Effect::Transcript(Line::Agent, "done".into()));
        assert!(matches!(
            &fx[1],
            Effect::ToHost(FromDriver::TurnEnded { reply, .. })
                if reply.parts == vec![Part::Text { text: "done".into() }]
        ));
    }

    #[test]
    fn a_started_driver_reads_idle() {
        let d = Driver::new("h", "s");
        assert_eq!(d.started(), vec![Effect::Osc(OscState::Idle, None)]);
    }

    #[test]
    fn permission_mints_a_question_id() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        let fx = d.on_event(perm());
        let Effect::ToHost(FromDriver::Asked { question, .. }) = &fx[0] else {
            panic!("no Asked")
        };
        assert_eq!(question.id, "q1");
        assert_eq!(question.title, "Run ls?");
        assert_eq!(
            fx[1..],
            [
                Effect::ToHost(FromDriver::Status {
                    task: tid("t1"),
                    state: TaskState::InputRequired
                }),
                Effect::Osc(OscState::Blocked, Some("permission")),
                Effect::Transcript(Line::Asked, "Run ls?".into()),
            ]
        );
    }

    #[test]
    fn answer_resolves_the_pending_question() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(perm());
        let fx = d.on_host(ToDriver::Answer {
            question: "q1".into(),
            choice: "yes".into(),
        });
        assert_eq!(
            fx,
            vec![
                Effect::Answer {
                    request: json!({"r": 1}),
                    choice: "yes".into()
                },
                Effect::ToHost(FromDriver::Status {
                    task: tid("t1"),
                    state: TaskState::Working
                }),
                Effect::Osc(OscState::Working, None),
            ]
        );
        let again = d.on_host(ToDriver::Answer {
            question: "q1".into(),
            choice: "yes".into(),
        });
        assert!(again.is_empty());
    }

    #[test]
    fn stale_answer_does_nothing() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(perm());
        assert!(d
            .on_host(ToDriver::Answer {
                question: "q9".into(),
                choice: "yes".into()
            })
            .is_empty());
        assert_eq!(state_of(&d), Some(TaskState::InputRequired));
    }

    #[test]
    fn answer_after_cancel_does_nothing() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(perm());
        assert_eq!(
            d.on_host(ToDriver::Cancel { task: tid("t1") }),
            vec![Effect::CancelTurn]
        );
        assert!(d
            .on_host(ToDriver::Answer {
                question: "q1".into(),
                choice: "yes".into()
            })
            .is_empty());
    }

    #[test]
    fn cancel_without_a_running_turn_does_nothing() {
        let mut d = Driver::new("h", "s");
        assert!(d.on_host(ToDriver::Cancel { task: tid("t1") }).is_empty());
        d.on_host(send("t1", "hi"));
        assert!(d
            .on_host(ToDriver::Cancel { task: tid("other") })
            .is_empty());
        d.on_event(Event::TurnEnded(StopReason::EndTurn));
        assert!(d.on_host(ToDriver::Cancel { task: tid("t1") }).is_empty());
    }

    #[test]
    fn cancelled_turn_ends_with_the_binding_stop() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_host(ToDriver::Cancel { task: tid("t1") });
        let fx = d.on_event(Event::TurnEnded(StopReason::Cancelled));
        assert!(fx.iter().any(|e| matches!(
            e,
            Effect::ToHost(FromDriver::TurnEnded {
                stop: StopReason::Cancelled,
                ..
            })
        )));
    }

    #[test]
    fn exit_mid_turn_ends_the_turn_then_exits() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(Event::Text("par".into()));
        let fx = d.on_event(Event::Exited("boom".into()));
        assert!(matches!(
            &fx[1],
            Effect::ToHost(FromDriver::TurnEnded {
                stop: StopReason::Exited,
                ..
            })
        ));
        assert_eq!(
            fx[fx.len() - 3..],
            [
                Effect::Transcript(Line::Note, "harness exited: boom".into()),
                Effect::ToHost(FromDriver::Exited {
                    reason: "boom".into()
                }),
                Effect::Osc(OscState::Error, None),
            ]
        );
    }

    #[test]
    fn exit_while_idle_only_exits() {
        let mut d = Driver::new("h", "s");
        let fx = d.on_event(Event::Exited("gone".into()));
        assert_eq!(fx.len(), 3);
        assert!(!fx
            .iter()
            .any(|e| matches!(e, Effect::ToHost(FromDriver::TurnEnded { .. }))));
    }

    #[test]
    fn ready_without_a_task_has_no_open() {
        let d = Driver::new("hermes", "s1");
        assert_eq!(
            d.ready(),
            FromDriver::Ready {
                harness: "hermes".into(),
                session: "s1".into(),
                open: None
            }
        );
    }

    #[test]
    fn ready_reports_working_during_a_turn() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        assert_eq!(state_of(&d), Some(TaskState::Working));
    }

    #[test]
    fn ready_reports_input_required_while_a_question_is_pending() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(perm());
        assert_eq!(state_of(&d), Some(TaskState::InputRequired));
    }

    #[test]
    fn ready_reports_submitted_between_turns() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(Event::TurnEnded(StopReason::EndTurn));
        assert_eq!(state_of(&d), Some(TaskState::Submitted));
    }

    fn answer(question: &str, choice: &str) -> ToDriver {
        ToDriver::Answer {
            question: question.into(),
            choice: choice.into(),
        }
    }

    fn sent_to_harness(effects: &[Effect]) -> bool {
        effects.iter().any(|e| {
            matches!(
                e,
                Effect::Answer { .. } | Effect::Decline(_) | Effect::Prompt(_) | Effect::CancelTurn
            )
        })
    }

    #[test]
    fn a_second_permission_waits_for_the_first_answer() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(perm_n(1, "Run ls?"));
        assert!(d.on_event(perm_n(2, "Run rm?")).is_empty());
        let fx = d.on_host(answer("q1", "yes"));
        assert_eq!(
            fx[0],
            Effect::Answer {
                request: json!({"r": 1}),
                choice: "yes".into()
            }
        );
        let Effect::ToHost(FromDriver::Asked { task, question }) = &fx[1] else {
            panic!("the second question was not asked: {fx:?}")
        };
        assert_eq!(task, &tid("t1"));
        assert_eq!(question.id, "q2");
        assert_eq!(question.title, "Run rm?");
        assert_eq!(
            fx[2..],
            [
                Effect::ToHost(FromDriver::Status {
                    task: tid("t1"),
                    state: TaskState::InputRequired
                }),
                Effect::Osc(OscState::Blocked, Some("permission")),
                Effect::Transcript(Line::Asked, "Run rm?".into()),
            ]
        );
        assert_eq!(state_of(&d), Some(TaskState::InputRequired));
        let fx = d.on_host(answer("q2", "yes"));
        assert_eq!(
            fx,
            vec![
                Effect::Answer {
                    request: json!({"r": 2}),
                    choice: "yes".into()
                },
                Effect::ToHost(FromDriver::Status {
                    task: tid("t1"),
                    state: TaskState::Working
                }),
                Effect::Osc(OscState::Working, None),
            ]
        );
        assert_eq!(state_of(&d), Some(TaskState::Working));
    }

    #[test]
    fn only_the_asked_question_can_be_answered() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(perm_n(1, "a"));
        d.on_event(perm_n(2, "b"));
        assert!(d.on_host(answer("q2", "yes")).is_empty());
    }

    #[test]
    fn cancel_drops_every_pending_question() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(perm_n(1, "a"));
        d.on_event(perm_n(2, "b"));
        assert_eq!(
            d.on_host(ToDriver::Cancel { task: tid("t1") }),
            vec![Effect::CancelTurn]
        );
        assert_eq!(state_of(&d), Some(TaskState::Working));
        assert!(d.on_host(answer("q1", "yes")).is_empty());
        assert!(d.on_host(answer("q2", "yes")).is_empty());
    }

    #[test]
    fn a_permission_with_no_turn_running_is_declined() {
        let mut d = Driver::new("h", "s");
        assert_eq!(d.on_event(perm()), vec![Effect::Decline(json!({"r": 1}))]);
        d.on_host(send("t1", "hi"));
        d.on_event(Event::TurnEnded(StopReason::EndTurn));
        assert_eq!(
            d.on_event(perm_n(2, "late")),
            vec![Effect::Decline(json!({"r": 2}))]
        );
        assert_eq!(state_of(&d), Some(TaskState::Submitted));
    }

    #[test]
    fn an_answer_that_is_not_an_option_is_refused() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(perm());
        let fx = d.on_host(answer("q1", "always"));
        assert!(!sent_to_harness(&fx));
        assert!(matches!(
            fx.as_slice(),
            [Effect::ToHost(FromDriver::AnswerRefused { question, .. })] if question == "q1"
        ));
        assert_eq!(state_of(&d), Some(TaskState::InputRequired));
        assert!(matches!(
            d.on_host(answer("q1", "yes")).first(),
            Some(Effect::Answer { .. })
        ));
    }

    #[test]
    fn a_permission_during_a_cancel_is_declined() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_host(ToDriver::Cancel { task: tid("t1") });
        assert_eq!(d.on_event(perm()), vec![Effect::Decline(json!({"r": 1}))]);
    }

    #[test]
    fn questions_left_when_a_turn_ends_are_declined() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(perm_n(1, "a"));
        d.on_event(perm_n(2, "b"));
        let fx = d.on_event(Event::TurnEnded(StopReason::EndTurn));
        let declined: Vec<_> = fx
            .iter()
            .filter_map(|e| match e {
                Effect::Decline(r) => Some(r.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(declined, vec![json!({"r": 1}), json!({"r": 2})]);
        let ended = fx
            .iter()
            .position(|e| matches!(e, Effect::ToHost(FromDriver::TurnEnded { .. })))
            .expect("no TurnEnded");
        assert!(fx[..ended].iter().filter(|e| matches!(e, Effect::Decline(_))).count() == 2);
    }

    #[test]
    fn a_cancelled_turn_clears_the_cancelling_mark() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_host(ToDriver::Cancel { task: tid("t1") });
        d.on_event(Event::TurnEnded(StopReason::Cancelled));
        d.on_host(send("t1", "again"));
        assert!(matches!(
            d.on_event(perm()).first(),
            Some(Effect::ToHost(FromDriver::Asked { .. }))
        ));
    }

    #[test]
    fn ready_carries_the_question_being_asked() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(perm_n(1, "Run ls?"));
        d.on_event(perm_n(2, "Run rm?"));
        let FromDriver::Ready {
            open: Some(open), ..
        } = d.ready()
        else {
            panic!("no open task")
        };
        assert_eq!(open.state, TaskState::InputRequired);
        assert_eq!(
            open.question,
            Some(Question {
                id: "q1".into(),
                title: "Run ls?".into(),
                options: vec![Choice {
                    id: "yes".into(),
                    label: "Yes".into(),
                    allow: true,
                }],
            })
        );
        d.on_host(answer("q1", "yes"));
        let FromDriver::Ready {
            open: Some(open), ..
        } = d.ready()
        else {
            panic!("no open task")
        };
        assert_eq!(open.question.map(|q| q.id), Some("q2".into()));
    }

    #[test]
    fn ready_has_no_question_while_none_is_pending() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        let FromDriver::Ready {
            open: Some(open), ..
        } = d.ready()
        else {
            panic!("no open task")
        };
        assert_eq!(open.question, None);
    }

    #[test]
    fn tool_titles_do_not_outlive_the_turn() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        d.on_event(Event::Tool {
            id: "c1".into(),
            title: "ls".into(),
            status: None,
        });
        d.on_event(Event::TurnEnded(StopReason::EndTurn));
        d.on_host(send("t1", "again"));
        let fx = d.on_event(Event::Tool {
            id: "c1".into(),
            title: String::new(),
            status: Some("completed".into()),
        });
        assert_eq!(
            fx,
            vec![Effect::Transcript(Line::Tool, "c1 completed".into())]
        );
    }

    #[test]
    fn a_note_is_transcript_only() {
        let mut d = Driver::new("h", "s");
        d.on_host(send("t1", "hi"));
        assert_eq!(
            d.on_event(Event::Note("thinking".into())),
            vec![Effect::Transcript(Line::Agent, "thinking".into())]
        );
        let fx = d.on_event(Event::TurnEnded(StopReason::EndTurn));
        assert!(matches!(
            fx.as_slice(),
            [
                Effect::ToHost(FromDriver::TurnEnded { reply, .. }),
                Effect::Osc(OscState::Idle, None),
            ] if reply.parts == vec![Part::Text { text: String::new() }]
        ));
    }

    #[test]
    fn session_from_the_harness_reaches_the_next_ready() {
        let mut d = Driver::new("claude", "");
        assert!(d.on_event(Event::Session("cs-9".into())).is_empty());
        assert_eq!(
            d.ready(),
            FromDriver::Ready {
                harness: "claude".into(),
                session: "cs-9".into(),
                open: None,
            }
        );
    }
}
