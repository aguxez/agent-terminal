use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};

use crate::task::{Message, Question, StopReason, TaskId, TaskState};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ToDriver {
    Send { task: TaskId, message: Message },
    Answer { question: String, choice: String },
    Cancel { task: TaskId },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Open {
    pub task: TaskId,
    pub state: TaskState,
    /// The question waiting on an answer, so a host that reconnects can answer it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub question: Option<Question>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum FromDriver {
    Ready {
        harness: String,
        session: String,
        open: Option<Open>,
    },
    Status {
        task: TaskId,
        state: TaskState,
    },
    Asked {
        task: TaskId,
        question: Question,
    },
    TurnEnded {
        task: TaskId,
        stop: StopReason,
        reply: Message,
    },
    Refused {
        task: TaskId,
        reason: String,
    },
    AnswerRefused {
        task: TaskId,
        question: String,
        reason: String,
    },
    Exited {
        reason: String,
    },
}

pub fn encode(msg: &impl Serialize) -> Result<String, serde_json::Error> {
    let mut line = serde_json::to_string(msg)?;
    line.push('\n');
    Ok(line)
}

pub fn decode<T: DeserializeOwned>(line: &str) -> Result<T, serde_json::Error> {
    serde_json::from_str(line.trim_end())
}

#[cfg(test)]
mod tests {
    use crate::{
        decode, encode, Choice, FromDriver, Message, Open, Part, Question, Role, StopReason,
        TaskId, TaskState, ToDriver,
    };

    #[test]
    fn ready_carries_the_pending_question() {
        let msg = FromDriver::Ready {
            harness: "hermes".into(),
            session: "s1".into(),
            open: Some(Open {
                task: TaskId("42".into()),
                state: TaskState::InputRequired,
                question: Some(Question {
                    id: "q1".into(),
                    title: "Run ls?".into(),
                    options: vec![Choice {
                        id: "yes".into(),
                        label: "Yes".into(),
                        allow: true,
                    }],
                }),
            }),
        };
        let line = encode(&msg).unwrap();
        assert!(line.contains("\"question\":{\"id\":\"q1\""));
        assert_eq!(decode::<FromDriver>(&line).unwrap(), msg);
    }

    #[test]
    fn ready_without_a_question_omits_it_and_still_reads() {
        let open = Open {
            task: TaskId("42".into()),
            state: TaskState::Working,
            question: None,
        };
        let line = encode(&open).unwrap();
        assert!(!line.contains("question"));
        let old = r#"{"task":"42","state":"working"}"#;
        assert_eq!(decode::<Open>(old).unwrap(), open);
        let null = r#"{"task":"42","state":"working","question":null}"#;
        assert_eq!(decode::<Open>(null).unwrap(), open);
    }

    #[test]
    fn answer_refused_round_trips() {
        let msg = FromDriver::AnswerRefused {
            task: TaskId("42".into()),
            question: "q1".into(),
            reason: "q1 has no choice always".into(),
        };
        let line = encode(&msg).unwrap();
        assert!(line.contains("\"type\":\"answer_refused\""));
        assert_eq!(decode::<FromDriver>(&line).unwrap(), msg);
    }

    #[test]
    fn send_round_trips() {
        let msg = ToDriver::Send {
            task: TaskId("42".into()),
            message: Message {
                message_id: "m1".into(),
                task: TaskId("42".into()),
                role: Role::User,
                parts: vec![Part::Text { text: "hi".into() }],
            },
        };
        let line = encode(&msg).unwrap();
        assert!(line.ends_with('\n'));
        assert!(line.contains("\"type\":\"send\""));
        assert_eq!(decode::<ToDriver>(&line).unwrap(), msg);
    }

    #[test]
    fn turn_ended_reads_from_fixture() {
        let line = r#"{"type":"turn_ended","task":"42","stop":"end_turn","reply":{"message_id":"m1","task":"42","role":"agent","parts":[{"kind":"text","text":"ok"}]}}"#;
        match decode::<FromDriver>(line).unwrap() {
            FromDriver::TurnEnded { stop, .. } => assert_eq!(stop, StopReason::EndTurn),
            other => panic!("unexpected {other:?}"),
        }
    }

    #[test]
    fn input_required_is_kebab() {
        assert_eq!(
            serde_json::to_string(&TaskState::InputRequired).unwrap(),
            "\"input-required\""
        );
    }
}
