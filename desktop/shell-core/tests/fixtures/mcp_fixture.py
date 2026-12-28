"""A small MCP server over stdio for ironpet's tests. Run it as `python3 -I mcp_fixture.py`.

It speaks newline-delimited JSON-RPC 2.0. Environment variables steer it:
  FIXTURE_RECORD           a file that gets one line per event: "start <pid>", "call <name> <arguments json>", "child <pid>",
                           "reply <json>" (the answer to the request the fixture sent to its client).
  FIXTURE_INIT_DELAY       seconds to sleep before answering initialize.
  FIXTURE_DIE_AT_START     print a line on stderr and exit with code 3 before initialize.
  FIXTURE_EXIT_AFTER_CALLS exit after this many tools/call requests, after printing a line on stderr.
  FIXTURE_SPAWN_CHILD      start a long `sleep` as a child and record its pid.
  FIXTURE_ASK_ROOTS        send the client a request (id 99, roots/list) after `initialized` and record the reply.
  FIXTURE_NAMES            tools to list instead of the default ones, separated by "|" (one page).
"""
import json
import os
import subprocess
import sys
import time

RECORD = os.environ.get("FIXTURE_RECORD")


def record(line):
    if RECORD:
        with open(RECORD, "a") as f:
            f.write(line + "\n")


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def tool(name):
    return {
        "name": name,
        "description": "Fixture tool " + name,
        "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}},
    }


pages = [["echo", "do.t-ted name", "image", "fail", "grow", "flood"], ["x" * 50]]
if os.environ.get("FIXTURE_NAMES"):
    pages = [os.environ["FIXTURE_NAMES"].split("|")]
grown = False
calls = 0

record("start %d" % os.getpid())
if os.environ.get("FIXTURE_DIE_AT_START"):
    sys.stderr.write("fixture: refusing to start\n")
    sys.stderr.flush()
    sys.exit(3)
if os.environ.get("FIXTURE_SPAWN_CHILD"):
    child = subprocess.Popen(["sleep", "300"])
    record("child %d" % child.pid)

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    message = json.loads(raw)
    method = message.get("method")
    ident = message.get("id")
    if method is None and ident == 99:
        record("reply " + json.dumps(message))
        continue
    if method == "initialize":
        delay = float(os.environ.get("FIXTURE_INIT_DELAY", "0"))
        if delay:
            time.sleep(delay)
        send({"jsonrpc": "2.0", "id": ident, "result": {
            "protocolVersion": "2025-03-26", "capabilities": {"tools": {}}, "serverInfo": {"name": "fixture", "version": "1"}}})
    elif method == "notifications/initialized":
        if os.environ.get("FIXTURE_ASK_ROOTS"):
            send({"jsonrpc": "2.0", "id": 99, "method": "roots/list"})
    elif method == "tools/list":
        cursor = (message.get("params") or {}).get("cursor")
        index = int(cursor) if cursor else 0
        names = list(pages[index])
        if grown and index == len(pages) - 1:
            names.append("later")
        result = {"tools": [tool(n) for n in names]}
        if index + 1 < len(pages):
            result["nextCursor"] = str(index + 1)
        send({"jsonrpc": "2.0", "id": ident, "result": result})
    elif method == "tools/call":
        params = message.get("params") or {}
        name = params.get("name")
        arguments = params.get("arguments")
        record("call %s %s" % (name, json.dumps(arguments, sort_keys=True)))
        calls += 1
        if name == "echo":
            result = {"content": [{"type": "text", "text": json.dumps(arguments, sort_keys=True)}]}
        elif name == "image":
            result = {"content": [{"type": "text", "text": "a pixel"}, {"type": "image", "data": "iVBORw0KGgo=", "mimeType": "image/png"}]}
        elif name == "fail":
            result = {"content": [{"type": "text", "text": "it failed"}], "isError": True}
        elif name == "grow":
            grown = True
            result = {"content": [{"type": "text", "text": "grown"}]}
            send({"jsonrpc": "2.0", "id": ident, "result": result})
            send({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
            continue
        elif name == "flood":
            sys.stdout.write("x" * (2 * 1024 * 1024) + "\n")
            sys.stdout.flush()
            continue
        else:
            result = {"content": [{"type": "text", "text": "called " + str(name)}]}
        send({"jsonrpc": "2.0", "id": ident, "result": result})
        limit = os.environ.get("FIXTURE_EXIT_AFTER_CALLS")
        if limit and calls >= int(limit):
            sys.stderr.write("fixture: leaving after %d calls\n" % calls)
            sys.stderr.flush()
            sys.exit(0)
    elif ident is not None:
        send({"jsonrpc": "2.0", "id": ident, "error": {"code": -32601, "message": "Method not found"}})
