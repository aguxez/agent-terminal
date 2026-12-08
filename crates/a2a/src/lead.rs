use serde::{Deserialize, Serialize};

use crate::task::{TaskId, TaskState};

/// What `redil a2a` asks of the host's `a2a.sock`. `to` is a worker profile or `"new"`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum LeadRequest {
    Send {
        from: String,
        to: String,
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        wait_s: Option<u64>,
    },
    Get {
        task: TaskId,
    },
    Wait {
        task: TaskId,
        timeout_s: u64,
    },
    Cancel {
        from: String,
        task: TaskId,
    },
    /// List open goals in the lead's channel so it can find related work.
    Goals {
        from: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        query: Option<String>,
    },
    /// Link the lead's own goal with another open goal in the same channel.
    Link {
        from: String,
        goal: TaskId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
    /// Remove the link between the lead's own goal and `goal`.
    Unlink {
        from: String,
        goal: TaskId,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GoalInfo {
    pub id: TaskId,
    pub title: String,
    pub state: TaskState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lead: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub folder: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub linked: Vec<TaskId>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub mine: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskView {
    pub task: TaskId,
    pub state: TaskState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worker: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum LeadReply {
    /// A send's task exists: written before the send's final answer, so a
    /// lead whose host stops before that answer still has the task's id.
    Created { task: TaskId },
    Task(TaskView),
    Goals { goals: Vec<GoalInfo> },
    Linked { goal: TaskId, linked: Vec<TaskId> },
    Error { reason: String },
}

#[cfg(test)]
mod tests {
    use crate::{decode, encode, LeadReply, LeadRequest, TaskId, TaskState, TaskView};

    #[test]
    fn send_request_round_trips() {
        let msg = LeadRequest::Send {
            from: "lead".into(),
            to: "new".into(),
            text: "hi".into(),
            wait_s: None,
        };
        let line = encode(&msg).unwrap();
        assert!(line.ends_with('\n'));
        assert!(line.contains("\"op\":\"send\""));
        assert!(!line.contains("wait_s"));
        assert_eq!(decode::<LeadRequest>(&line).unwrap(), msg);
        let waiting = LeadRequest::Send {
            from: "lead".into(),
            to: "hermes-2".into(),
            text: "hi".into(),
            wait_s: Some(30),
        };
        let line = encode(&waiting).unwrap();
        assert!(line.contains("\"wait_s\":30"));
        assert_eq!(decode::<LeadRequest>(&line).unwrap(), waiting);
    }

    #[test]
    fn task_reply_reads_from_fixture() {
        let line = r#"{"type":"task","task":"812","state":"completed","worker":"hermes-2","reply":"done"}"#;
        let want = LeadReply::Task(TaskView {
            task: TaskId("812".into()),
            state: TaskState::Completed,
            worker: Some("hermes-2".into()),
            reply: Some("done".into()),
        });
        assert_eq!(decode::<LeadReply>(line).unwrap(), want);
        assert_eq!(encode(&want).unwrap(), format!("{line}\n"),);
    }

    #[test]
    fn created_reply_reads_from_fixture() {
        let line = r#"{"type":"created","task":"812"}"#;
        let want = LeadReply::Created { task: TaskId("812".into()) };
        assert_eq!(decode::<LeadReply>(line).unwrap(), want);
        assert_eq!(encode(&want).unwrap(), format!("{line}\n"));
    }

    #[test]
    fn error_reply_round_trips() {
        let msg = LeadReply::Error {
            reason: "no such task".into(),
        };
        let line = encode(&msg).unwrap();
        assert!(line.contains("\"type\":\"error\""));
        assert_eq!(decode::<LeadReply>(&line).unwrap(), msg);
    }

    #[test]
    fn goals_and_link_requests_round_trip() {
        let goals = LeadRequest::Goals {
            from: "lead-1".into(),
            query: Some("canvas".into()),
        };
        let line = encode(&goals).unwrap();
        assert!(line.contains("\"op\":\"goals\""));
        assert!(line.contains("\"query\":\"canvas\""));
        assert_eq!(decode::<LeadRequest>(&line).unwrap(), goals);

        let link = LeadRequest::Link {
            from: "lead-1".into(),
            goal: TaskId("42".into()),
            reason: Some("both edit canvas".into()),
        };
        let line = encode(&link).unwrap();
        assert!(line.contains("\"op\":\"link\""));
        assert_eq!(decode::<LeadRequest>(&line).unwrap(), link);

        let unlink = LeadRequest::Unlink {
            from: "lead-1".into(),
            goal: TaskId("42".into()),
        };
        let line = encode(&unlink).unwrap();
        assert!(line.contains("\"op\":\"unlink\""));
        assert_eq!(decode::<LeadRequest>(&line).unwrap(), unlink);

        let reply = LeadReply::Goals {
            goals: vec![crate::GoalInfo {
                id: TaskId("42".into()),
                title: "Link goals".into(),
                state: TaskState::Working,
                lead: Some("lead-2".into()),
                folder: Some("/src/repo-goal-42".into()),
                linked: vec![TaskId("10".into())],
                mine: false,
            }],
        };
        let line = encode(&reply).unwrap();
        assert!(line.contains("\"type\":\"goals\""));
        assert!(!line.contains("\"mine\""));
        assert_eq!(decode::<LeadReply>(&line).unwrap(), reply);

        let linked = LeadReply::Linked {
            goal: TaskId("10".into()),
            linked: vec![TaskId("42".into())],
        };
        let line = encode(&linked).unwrap();
        assert!(line.contains("\"type\":\"linked\""));
        assert_eq!(decode::<LeadReply>(&line).unwrap(), linked);
    }
}
