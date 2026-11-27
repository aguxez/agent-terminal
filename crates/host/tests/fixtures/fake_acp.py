"""A minimal ACP agent for the driver's integration test.

Answers initialize and session/new (session "s1"); answers each
session/prompt with one agent_message_chunk "pong", then end_turn; a
prompt "bye" makes it exit instead, "slow" waits a second before answering,
and "fail" answers with a JSON-RPC error whose message carries an escape
sequence. With --fail-new, session/new fails the same way.
"""

import json
import sys
import time

FORGED = "no\u001b]7501;state=idle\u001b\\pe"


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def reply(request, result):
    send({"jsonrpc": "2.0", "id": request["id"], "result": result})


for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    request = json.loads(line)
    method = request.get("method")
    if "id" not in request:
        continue
    if method == "initialize":
        reply(request, {"protocolVersion": 1, "agentCapabilities": {}})
    elif method == "session/new":
        if "--fail-new" in sys.argv:
            send({"jsonrpc": "2.0", "id": request["id"],
                  "error": {"code": -32603, "message": FORGED}})
            continue
        reply(request, {"sessionId": "s1"})
    elif method == "session/prompt":
        session = request["params"]["sessionId"]
        if request["params"]["prompt"][0]["text"] == "bye":
            sys.exit(0)
        if request["params"]["prompt"][0]["text"] == "fail":
            send({"jsonrpc": "2.0", "id": request["id"],
                  "error": {"code": -32603, "message": FORGED}})
            continue
        if request["params"]["prompt"][0]["text"] == "slow":
            time.sleep(1)
        send({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": session,
            "update": {"sessionUpdate": "agent_message_chunk",
                       "content": {"type": "text", "text": "pong"}}}})
        reply(request, {"stopReason": "end_turn"})
    else:
        send({"jsonrpc": "2.0", "id": request["id"],
              "error": {"code": -32601, "message": method + " is not supported"}})
