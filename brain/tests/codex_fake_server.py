"""Offline stand-in for the Codex executable. Uses no network and no account."""
import json
import os
import sys
import time
from pathlib import Path

FIXTURE = Path(__file__).resolve().parent
LOG = FIXTURE / "log.jsonl"
CONFIG = json.loads((FIXTURE / "config.json").read_text())
HOME = Path(os.environ["CODEX_HOME"])
AUTH = HOME / "auth.json"


def log(event, **data):
    with LOG.open("a") as file:
        file.write(json.dumps({"event": event, "pid": os.getpid(), **data}) + "\n")


def send(**frame):
    print(json.dumps(frame), flush=True)


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


seen = [json.loads(line) for line in LOG.read_text().splitlines()] if LOG.exists() else []
others = {row["pid"] for row in seen if row["event"] == "start"}
log("start", args=sys.argv[1:], env=dict(os.environ), overlap=[pid for pid in others if alive(pid)])

if sys.argv[1] == "logout":
    AUTH.unlink(missing_ok=True)
    sys.exit(CONFIG.get("logout_code", 0))

for line in sys.stdin:
    frame = json.loads(line)
    method, params = frame.get("method"), frame.get("params") or {}
    log("rpc", method=method)
    if "id" not in frame:
        continue
    time.sleep(CONFIG.get("delay", 0))
    after = []
    if method == "initialize":
        result = {"userAgent": "canopy/0.164.0 (fixture)"}
    elif method == "config/read":
        result = {"config": CONFIG["settings"]}
    elif method == "account/read":
        kind = CONFIG.get("account_type", "chatgpt")
        result = {"account": {"type": kind} if AUTH.exists() else None}
    elif method == "account/login/start":
        AUTH.touch(mode=0o600)
        result = {"type": "chatgptDeviceCode", "loginId": "fixture", "userCode": "DEMO-ONLY",
                  "verificationUrl": "https://auth.openai.com/codex/device"}
        after = [{"method": "account/login/completed", "params": {"loginId": "fixture", "success": True}}]
    elif method == "account/logout":
        AUTH.unlink(missing_ok=True)
        result = {}
    elif method == "model/list":
        result = {"data": [{"id": "gpt-5.5", "model": "gpt-5.5", "displayName": "Fixture", "hidden": False,
                            "inputModalities": ["text", "image"]}], "nextCursor": None}
    elif method == "account/rateLimits/read":
        result = {"rateLimits": {"limitId": "codex", "planType": "plus",
                                 "primary": {"usedPercent": 1, "windowDurationMins": 300},
                                 "secondary": {"usedPercent": 1, "windowDurationMins": 10080},
                                 "credits": {"hasCredits": False, "unlimited": False, "balance": None}}}
    elif method == "thread/start":
        result = {"thread": {"id": "thread"}, "model": params.get("model", "")}
    elif method == "mcpServerStatus/list":
        result = {"data": [], "nextCursor": None}
    elif method == "turn/start":
        result = {"turn": {"id": "turn", "status": "inProgress"}}
        where = {"threadId": "thread", "turnId": "turn"}
        after = [{"method": "item/agentMessage/delta", "params": {**where, "delta": 'answer "ready"'}},
                 {"method": "turn/completed", "params": {"threadId": "thread",
                  "turn": {"id": "turn", "status": "completed", "items": []}}}]
    else:
        result = {}
    send(id=frame["id"], result=result)
    for event in after:
        send(**event)
