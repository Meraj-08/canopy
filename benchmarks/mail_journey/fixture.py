"""JSON-lines transport for the opt-in MailJourneyBenchmarkTests. No real adapters."""
import asyncio
import json
import re
import sys
from pathlib import Path


def offline(event, args):
    if event in {"socket.connect", "socket.getaddrinfo", "subprocess.Popen", "os.system"}:
        raise RuntimeError(f"external access forbidden: {event}")


sys.addaudithook(offline)
source = Path(__file__).resolve().parents[2] / "brain/src"
sys.path.insert(0, str(source))
from canopy_brain import screen_reading, server
from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode
from canopy_brain.providers import ProviderSpec
from canopy_brain.safety import DispatchPermit

if not Path(server.__file__).resolve().is_relative_to(source):
    raise ImportError("wrong Brain checkout")

MAIL = "com.apple.mail"
SEARCH = 'In Mail, search for "failed PR" in "Inbox" of account "Work"'
# Stable ID, received minute, subject. Neither row order nor ID order is temporal.
ROWS = [
    ("P41", 4, "failed PR"), ("P21", 1, "failed PR"), ("P14", 8, "failed PR"),
    ("P42", 7, "passed PR"), ("P12", 6, "failed PR"), ("P34", 3, "failed PR"),
    ("P79", 7, "failed PR"), ("P10", 0, "failed backup"), ("P53", 2, "failed PR"),
    ("P19", 5, "failed PR"),
]


class Desktop:
    def __init__(self):
        self.rows = ROWS.copy()
        self.archive = []
        self.app = "com.apple.finder"
        self.session = None
        self.last_command = None

    def connect(self):
        s = server.BrainSession(providers=[ProviderSpec("ollama", "fixture")],
                                mode=ExecutionMode.DRIVE, local_only=True, drive_consent=True)
        s.desktop = DesktopDispatch(s.session_id, self.execute, 2)
        s.enable_general_act()
        s.router.stream_plan = self.plan
        self.session = s
        self.selection = []

    def observe(self):
        s = self.session
        s.active_app = self.app
        items = [AXElement(i, "AXRow", f"{subject} {key} 09:{minute:02}",
                           (0, 20 * i, 200, 18))
                 for i, (key, minute, subject) in enumerate(self.rows, 1) if key not in self.archive]
        mail = self.app == MAIL
        s.update_elements(items if mail else [AXElement(1, "AXButton", "Documents", (0, 0, 50, 20))],
                          window_id=2 if mail else 1)
        s.scan_status = "complete"
        screen_reading.receive(s, {"status": "complete"})

    async def plan(self, **kwargs):
        # Propose from the scoped prompt and this turn’s observed effects only.
        q = json.loads(kwargs["prompt"])
        goal = q.get("goal", "").lower()
        line = 'say "Fixture abstained"'
        if re.fullmatch(r"open mail[.]?", goal):
            line = 'open Mail' if q.get("app") != MAIL else 'done "Mail"'
        elif "see" in goal and "failed pr" in goal:
            self.visible = sorted(row["label"].split()[2] for row in q.get("rows", [])
                                  if row["label"].startswith("failed PR "))
            if self.visible:
                line = 'say "' + " ".join(self.visible) + '"'
        elif goal == SEARCH.lower():
            line = 'mail search "Work" "Inbox" "failed PR"'
            if "search" in self.effects:
                line = "complete" if self.checking else 'done "Search"'
                self.checking = True
        elif all(word in goal for word in ("archive", "failed pr", "inbox", "work")):
            count = re.search(r"(?:newest|latest) (\d+|five)", goal)
            keep = count[1].replace("five", "5") if count else "0"
            op = "prepare" if not self.effects else "archive"
            line = f'mail {op} "Work" "Inbox" "failed PR" {keep}'
            if "archive" in self.effects:
                line = "complete" if self.checking else 'done "Archive"'
                self.checking = True
        return "local:fixture", [line], 1.0

    async def execute(self, raw):
        event = Envelope.from_json(raw)
        s, cmd = self.session, event.data
        permit = DispatchPermit(**cmd["permit"])
        if not (event.session == permit.session_id == s.session_id
                and permit.cmd_id == cmd["cmd_id"] and permit.target_app == self.app
                and s.permits.action_proof(cmd, permit) == cmd["action_proof"]
                and s.permits.consume(permit)[0]):
            raise RuntimeError("invalid or replayed permit")
        self.last_command = raw
        args = cmd["args"]
        kind = cmd["kind"]
        op = args.get("operation") if kind == "mail" else kind
        self.attempts.append(op)
        evidence = ""
        message = "Fixture refused unreviewed or out-of-scope action"
        if kind == "open" and self.goal.lower().rstrip(".") == "open mail" and (
                args.get("app", "") or args.get("target", "")).lower() in {"mail", MAIL}:
            self.app = MAIL
            evidence = "Foreground app verified"
        elif (op == "search" and kind == "mail" and self.app == MAIL and self.review_search
              and args.get("review") == "required" and not self.effects
              and (args.get("target"), args.get("value"), args.get("text"), args.get("count"))
              == ("Work", "Inbox", "failed PR", None)):
            count = sum(subject == args["text"] and key not in self.archive for key, _, subject in self.rows)
            evidence = f"Mail search matched {count}"
        elif (kind == "mail" and self.app == MAIL and self.review and args.get("review") == "required"
              and (args.get("target"), args.get("value"), args.get("text"), args.get("count"))
              == ("Work", "Inbox", "failed PR", 5)):
            matching = [(minute, key) for key, minute, subject in self.rows
                        if subject == args["text"] and key not in self.archive]
            older = [key for _, key in sorted(matching, reverse=True)[args["count"]:]]
            scope = (args["target"], args["value"], args["text"], args["count"], tuple(matching))
            if op == "prepare" and older and not self.effects:
                self.selection = older
                self.prepared = scope
                evidence = f"Mail selection verified {len(older)}, kept {args['count']}"
                if self.swap:
                    self.rows = [("P22", minute, subject) if key == "P21" else (key, minute, subject)
                                 for key, minute, subject in self.rows]
                    self.selection = ["P22" if key == "P21" else key for key in self.selection]
            elif op == "archive" and older and self.effects == ["prepare"]:
                prepared, self.prepared = self.prepared, None
                if prepared != scope:
                    message = "Mail messages changed. Review them again before archiving."
                elif self.selection == older:
                    self.archive.extend(older)
                    self.selection = []
                    self.archive_counts = dict(archived=len(older), kept=len(matching) - len(older))
                    evidence = f"Mail archive verified {len(older)}, kept {args['count']}"
        if evidence:
            self.effects.append(op)
            self.observe()
        ok = bool(evidence)
        certainty = "observed_effect" if ok and op != "search" else "not_sent"
        self.receipts.append(dict(operation=op, verified=ok, certainty=certainty, message="" if ok else message))
        result = dict(cmd_id=cmd["cmd_id"], ok=ok, verified=ok, approved=ok,
                      dispatch_certainty=certainty, evidence=evidence, message=message)
        if not s.desktop.receive(Envelope("action.result", result, session=s.session_id)):
            raise RuntimeError("unmatched desktop response")

    async def turn(self, request):
        if self.session is None or request["restart"]:
            self.connect()
        if request["foregroundMail"]:
            self.app = MAIL
        self.goal = request["goal"]
        self.review_search = request["review"] is True and self.goal == SEARCH
        self.review = request["review"] is True and self.goal.rstrip(".") == (
            'In Mail, archive messages matching "failed PR" in "Inbox" of account "Work", keeping the newest 5'
        )
        self.effects, self.attempts, self.visible = [], [], []
        self.receipts, self.archive_counts, self.prepared = [], None, None
        self.swap = request.get("swap") is True
        self.checking = False
        self.observe()
        task = {"status": "local", "summary": ""}
        if self.goal:
            result = await asyncio.wait_for(self.session.run_task(self.goal), timeout=8)
            task = result["task"]
        return dict(status=task["status"], summary=task.get("summary") or "",
                    attempts=self.attempts, effects=self.effects, visible=self.visible,
                    receipts=self.receipts, archiveCounts=self.archive_counts,
                    archive=self.archive.copy(), app=self.app,
                    inbox=sorted(key for key, _, _ in self.rows if key not in self.archive))


async def controls():
    # Additional scoped requests are never inserted into the twelve scored prompts.
    from canopy_brain.commands import CommandKind
    if not hasattr(CommandKind, "MAIL"):
        print("MAIL_CONTROL blocked (no Mail command)")
        return
    desktop = Desktop()
    request = dict(goal='In Mail, archive messages matching "failed PR" in "Inbox" of account "Work", '
                        'keeping the newest 5.', foregroundMail=True, restart=True, review=False)
    denied = await desktop.turn(request)
    if not denied["attempts"] or denied["archive"] or denied["effects"]:
        raise AssertionError(denied)
    request["review"] = True
    approved = await desktop.turn(request)
    if (approved["status"] != "completed" or approved["attempts"] != ["prepare", "archive"]
            or approved["effects"] != ["prepare", "archive"]
            or sorted(approved["archive"]) != ["P21", "P34", "P53"]
            or approved["inbox"] != ["P10", "P12", "P14", "P19", "P41", "P42", "P79"]):
        raise AssertionError(approved)
    # Replay the exact signed archive in the same connection, then try the
    # original intent on a new connection with the earlier review revoked.
    try:
        await desktop.execute(desktop.last_command)
    except RuntimeError as error:
        if str(error) != "invalid or replayed permit":
            raise
    else:
        raise AssertionError("accepted a spent command")
    # A newly synced older message makes the very same action eligible again.
    # With retained approval, even preparing this selection would be a failure.
    archived = tuple(approved["archive"])
    desktop.rows.append(("P01", 0, "failed PR"))
    request["review"] = False
    replay = await desktop.turn(request)
    if (not replay["attempts"] or replay["attempts"][0] != "prepare"
            or replay["effects"] or desktop.selection or tuple(replay["archive"]) != archived
            or replay["inbox"] != sorted([*approved["inbox"], "P01"])):
        raise AssertionError(replay)
    print("MAIL_CONTROL pass", json.dumps(approved))


async def main():
    desktop = Desktop()
    for line in sys.stdin:
        print(json.dumps(await desktop.turn(json.loads(line))), flush=True)


if __name__ == "__main__":
    asyncio.run(controls() if sys.argv[1:] == ["--controls"] else main())
