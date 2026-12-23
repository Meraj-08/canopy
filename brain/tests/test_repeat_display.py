import json
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock

if __package__:
    from .test_recovery_direct import GeneralActFixture, page, sent
else:
    from test_recovery_direct import GeneralActFixture, page, sent

from canopy_brain.protocol import make_owner_proof
from canopy_brain.safety import PermitIssuer
from canopy_brain.server import CanopyBrainServer


class RepeatDisplay(GeneralActFixture):
    def test_shared_vectors(self):
        path = Path(__file__).resolve().parents[2] / "protocol" / "repeat-proof-v1.json"
        data = json.loads(path.read_text())
        issuer = PermitIssuer(secret=data["secret"].encode())
        permit = SimpleNamespace(signature=data["permit_signature"])
        for case in data["cases"]:
            self.assertEqual(issuer.action_proof(case["command"], permit), case["proof"])

    def test_bad_counts_cannot_be_signed(self):
        for index, total in [(None, 3), (1, None), (False, 3), (1, 2.0), (2, 1), (1, 21), (0, 5), (4, 3)]:
            args = {k: v for k, v in (("repeat_index", index), ("repeat_total", total)) if v is not None}
            with self.assertRaises(ValueError):
                self.s.permits.action_proof(dict(kind="ax_press", args=args), SimpleNamespace(signature="test"))

    def test_requires_general_and_repeat(self):
        for general, repeat in ((True, True), (True, False), (False, True)):
            server = CanopyBrainServer(providers=[], owner_token="test")
            caps = ["task.started", "capture.invalidation"]
            if general:
                caps.append("act.general.v1")
            if repeat:
                caps.append("act.repeat.v1")
            session, reply = server._create(dict(mode="drive", drive_consent=True, confirmations=True,
                owner_nonce="nonce", owner_proof=make_owner_proof("test", "nonce"), capabilities=caps), AsyncMock())
            self.assertEqual("act.repeat.v1" in reply["capabilities"], general and repeat)
            self.assertEqual(session.repeat_display, general and repeat)

    async def test_position_only_on_negotiated_counted_presses(self):
        for enabled, count in ((True, 3), (False, 3), (True, 1)):
            self.setUp()
            self.s.repeat_display = enabled
            self.s.scan_status = "complete"
            self.s.update_elements(page(0))
            goal = "Press Load more 3 times" if count == 3 else 'Press "Load more"'
            await self.run_goal([], [(sent(), page(i)) for i in range(1, count + 1)], goal)
            self.assertEqual(len(self.commands), count)
            self.assertEqual(len({p["permit_id"] for p in self.permits}), count)
            for index, cmd in enumerate(self.commands, 1):
                expected = {"review": "required"} if index > 1 else {}
                if enabled and count > 1:
                    expected.update(repeat_index=index, repeat_total=count)
                self.assertEqual(cmd["args"], expected)
                permit = SimpleNamespace(signature=cmd["permit"]["signature"])
                self.assertEqual(cmd["action_proof"], self.s.permits.action_proof(cmd, permit))
