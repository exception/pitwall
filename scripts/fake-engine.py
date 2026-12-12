#!/usr/bin/env python3
"""Stands in for `claude` or `codex app-server` by playing back a recording.

    fake-engine.py FIXTURE.jsonl [engine args…]

FIXTURE rows are {"dir": "send"|"recv", "msg": {...}} (Tests/Fixtures/harness).
"recv" rows are printed to stdout, as the engine printed them. At a "send" row,
it waits for Pitwall to send the matching line on stdin: the same Claude "type",
the same JSON-RPC method, or (no method) a reply. Codex request ids are mapped
from the recording's to Pitwall's, so replies line up. Lines Pitwall sends that
the recording never did get an empty JSON-RPC result, so nothing hangs.

Used by scripts/ui-test.sh through PITWALL_CLAUDE_BIN / PITWALL_CODEX_BIN.
"""
import json, os, sys, time

# Tests check launch flags (fork, resume) here.
if os.environ.get("PITWALL_FAKE_ARGV_LOG"):
    with open(os.environ["PITWALL_FAKE_ARGV_LOG"], "a") as f:
        f.write(" ".join(sys.argv[2:]) + "\n")

rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
rows = [r for r in rows if r.get("dir") in ("send", "recv")]
ids = {}  # recording's request id -> Pitwall's


def out(msg):
    sys.stdout.write(json.dumps(msg) + "\n")
    sys.stdout.flush()


def kind(m):
    if "method" in m:
        return ("method", m["method"])
    if "type" in m:
        return ("type", m["type"])
    return ("reply", None)


def wait_for(want):
    for line in sys.stdin:
        try:
            got = json.loads(line)
        except ValueError:
            continue
        if kind(got) == kind(want):
            return got
        # Something the recording didn't send (model/list, a status query): answer it blankly.
        if "method" in got and "id" in got:
            out({"id": got["id"], "result": {"data": []}})
    sys.exit(0)  # stdin closed: Pitwall stopped us


for r in rows:
    m = r["msg"]
    if r["dir"] == "send":
        got = wait_for(m)
        if "id" in m and "method" in m and "id" in got:
            ids[m["id"]] = got["id"]
        continue
    if "id" in m and "method" not in m and m["id"] in ids:
        m = {**m, "id": ids[m["id"]]}
    out(m)
    is_delta = m.get("type") == "stream_event" or str(m.get("method", "")).endswith("delta")
    time.sleep(0.004 if is_delta else 0.03)

# Like a real engine, stay up for more input until Pitwall closes stdin.
for _ in sys.stdin:
    pass
