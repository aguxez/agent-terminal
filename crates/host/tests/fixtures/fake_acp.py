"""A minimal ACP agent for the driver's integration test.

Answers initialize and session/new (session "s1"); answers each
session/prompt with one agent_message_chunk "pong", then end_turn; a
prompt "bye" makes it exit instead, "slow" waits a second before answering,
and "fail" answers with a JSON-RPC error whose message carries an escape
sequence. "narrate" and "narra" answer as a working turn does, in English or
Spanish: a chunk of narration, a tool call, then the answer. With --fail-new, session/new fails the same way.
"""

import json
import sys
import time

FORGED = "no\u001b]7501;state=idle\u001b\\pe"

NARRATED = {
    "narrate": ("I'll start with the repo rules.",
                "\n\nFixed the parser and its tests.\n\n**Left behind.** The worktree stays."),
    "narra": ("Empiezo leyendo los documentos de arquitectura.",
              "\n\nLa propuesta está escrita y publicada.\n\n`bun run test:harness-docs` pasa"),
}


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def reply(request, result):
    send({"jsonrpc": "2.0", "id": request["id"], "result": result})


def update(session, body):
    send({"jsonrpc": "2.0", "method": "session/update",
          "params": {"sessionId": session, "update": body}})


def say(session, text):
    update(session, {"sessionUpdate": "agent_message_chunk",
                     "content": {"type": "text", "text": text}})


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
        narrated = NARRATED.get(request["params"]["prompt"][0]["text"])
        if narrated:
            narration, answer = narrated
            say(session, narration)
            update(session, {"sessionUpdate": "tool_call", "toolCallId": "c1",
                             "title": "read AGENTS.md", "status": "pending"})
            update(session, {"sessionUpdate": "tool_call_update", "toolCallId": "c1",
                             "status": "completed"})
            say(session, answer)
        else:
            say(session, "pong")
        reply(request, {"stopReason": "end_turn"})
    else:
        send({"jsonrpc": "2.0", "id": request["id"],
              "error": {"code": -32601, "message": method + " is not supported"}})
