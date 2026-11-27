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
}
