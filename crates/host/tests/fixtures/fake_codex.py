"""A minimal Codex app-server for the driver's integration tests.

Answers initialize and thread/start (thread "thr-1"); for any turn/start
replays a commentary note, a commandExecution tool, a final_answer "done",
and turn/completed. A turn whose text is "die" exits immediately instead.
"""

import json
import sys


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def reply(request, result):
    send({"jsonrpc": "2.0", "id": request["id"], "result": result})


turns = 0
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    request = json.loads(line)
    method = request.get("method")
    if "id" not in request:
        continue
    if method == "initialize":
        reply(request, {"userAgent": "fake-codex/0.1"})
    elif method == "thread/start":
        reply(request, {"thread": {"id": "thr-1"}})
    elif method == "thread/resume":
        tid = request["params"].get("threadId", "thr-1")
        reply(request, {"thread": {"id": tid}})
    elif method == "turn/start":
        turns += 1
        turn_id = f"turn-{turns}"
        text = request["params"]["input"][0]["text"]
        reply(request, {"turn": {"id": turn_id, "status": "inProgress"}})
        if text == "die":
            sys.exit(0)
        send({"method": "item/completed", "params": {
            "threadId": "thr-1", "turnId": turn_id,
            "item": {"type": "agentMessage", "id": f"m-{turns}-c",
                     "text": "working on it", "phase": "commentary"}}})
        send({"method": "item/started", "params": {
            "threadId": "thr-1", "turnId": turn_id,
            "item": {"type": "commandExecution", "id": f"exec-{turns}",
                     "command": "touch probe.txt", "status": "inProgress"}}})
        send({"method": "item/completed", "params": {
            "threadId": "thr-1", "turnId": turn_id,
            "item": {"type": "commandExecution", "id": f"exec-{turns}",
                     "command": "touch probe.txt", "status": "completed"}}})
        send({"method": "item/completed", "params": {
            "threadId": "thr-1", "turnId": turn_id,
            "item": {"type": "agentMessage", "id": f"m-{turns}-f",
                     "text": "done", "phase": "final_answer"}}})
        send({"method": "turn/completed", "params": {
            "threadId": "thr-1",
            "turn": {"id": turn_id, "status": "completed", "error": None}}})
    elif method == "turn/interrupt":
        reply(request, {})
    else:
        send({"jsonrpc": "2.0", "id": request["id"],
              "error": {"code": -32601, "message": f"{method} is not supported"}})
