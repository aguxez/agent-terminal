"""A minimal Claude stream-json process for the driver's integration tests.

Answers initialize with success. On a user message:
- "die": exits immediately.
- "ask": emits system/init, a Bash tool_use, a can_use_tool control_request,
  waits for the control_response, then emits tool_result, text "allowed" (or
  "denied"), and result success.
- anything else: emits system/init, text "done", and result success.
"""

import json
import sys


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


pending_ask = False

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    kind = msg.get("type")
    if kind == "control_request":
        req_id = msg["request_id"]
        subtype = msg.get("request", {}).get("subtype")
        if subtype == "initialize":
            send({"type": "control_response", "response": {
                "subtype": "success", "request_id": req_id, "response": {}}})
        elif subtype == "interrupt":
            send({"type": "control_response", "response": {
                "subtype": "success", "request_id": req_id, "response": {}}})
            send({"type": "result", "subtype": "success", "is_error": False,
                  "stop_reason": "end_turn", "result": "", "session_id": "cs-1"})
        else:
            send({"type": "control_response", "response": {
                "subtype": "error", "request_id": req_id, "error": "unsupported"}})
    elif kind == "user":
        text = msg.get("message", {}).get("content", "")
        if text == "die":
            sys.exit(0)
        send({"type": "system", "subtype": "init", "cwd": "/work", "session_id": "cs-1"})
        if text == "ask":
            pending_ask = True
            send({"type": "assistant", "message": {"id": "m1", "role": "assistant", "content": [
                {"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "touch probe.txt"}}]},
                "session_id": "cs-1"})
            send({"type": "control_request", "request_id": "ask-1", "request": {
                "subtype": "can_use_tool", "tool_name": "Bash",
                "description": "Create probe.txt",
                "input": {"command": "touch probe.txt"}}})
        else:
            send({"type": "assistant", "message": {"id": "m1", "role": "assistant", "content": [
                {"type": "text", "text": "done"}]}, "session_id": "cs-1"})
            send({"type": "result", "subtype": "success", "is_error": False,
                  "stop_reason": "end_turn", "result": "done", "session_id": "cs-1"})
    elif kind == "control_response" and pending_ask:
        pending_ask = False
        behavior = msg.get("response", {}).get("response", {}).get("behavior", "deny")
        send({"type": "user", "message": {"role": "user", "content": [
            {"tool_use_id": "t1", "type": "tool_result", "content": "", "is_error": behavior != "allow"}]},
            "session_id": "cs-1"})
        reply = "allowed" if behavior == "allow" else "denied"
        send({"type": "assistant", "message": {"id": "m2", "role": "assistant", "content": [
            {"type": "text", "text": reply}]}, "session_id": "cs-1"})
        send({"type": "result", "subtype": "success", "is_error": False,
              "stop_reason": "end_turn", "result": reply, "session_id": "cs-1"})
