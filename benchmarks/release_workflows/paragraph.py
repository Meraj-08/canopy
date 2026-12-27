"""Run the fixed native paragraph route with a Swift controller and editor fixture."""
import asyncio
import json

from fixture import Journey, cases, exchange
from canopy_brain.protocol import AXElement, Envelope


class ParagraphJourney(Journey):
    def __init__(self, case):
        super().__init__(case, None)
        self.session.router.stream_plan = self.reject_model

    async def reject_model(self, **kwargs):
        raise AssertionError("The native paragraph plan fell through to a model")

    def snapshot(self, native=None):
        self.session.update_elements([AXElement(1, "AXTextArea", "Release editor",
                                                  (0, 0, 190, 100), focused=True)],
                                     window_id=51)
        self.session.active_app = "com.apple.TextEdit"
        self.session.scope_id = "release-paragraph"
        self.session.scan_status = "complete"

    async def send(self, wire):
        event = Envelope.from_json(wire)
        kind = event.data["kind"]
        response = exchange(json.loads(wire))
        receipt = response["result"]
        self.commands.append(dict(step=kind, **response))
        if self.name == "lost-result" and kind == "type" and not self.dropped:
            self.dropped = True
            raise OSError("fixture dropped action.result")
        if receipt["verified"]:
            self.snapshot()
        if not self.session.desktop.receive(Envelope("action.result", receipt, session=self.session.session_id)):
            raise AssertionError("No pending Brain command for native receipt")

    async def run_request(self, request):
        return (await asyncio.wait_for(self.session.run_task(request, native_paragraph=True), 10))["task"]["status"]


async def run_variant(case):
    variant = case.get("variant")
    journey = ParagraphJourney(case | {"id": f'{case["id"]}-{variant}'} if variant else case)
    try:
        ready = exchange(dict(type="case", case=case))
        statuses = []
        if ready.get("initial"):
            journey.session.active_app = "com.apple.Notes"
            statuses.append(await journey.run_request(ready["initial"]))
            # Use an independently observed, already-present editor for
            # the isolated TYPE leg after the unproved app transition.
            journey.snapshot()
        if ready.get("request"):
            if case["id"] == "stop-at-plan":
                journey.session.stop_all()
            statuses.append(await journey.run_request(ready["request"]))
        if case["id"] == "lost-result" and ready.get("request"):
            statuses.append(await journey.run_request(ready["request"]))
        state = exchange(dict(type="finish"))
        journal = [dict(kind=record.command_kind, status=record.status.value)
                   for record in reversed(journey.session.journal.recent())]
        steps = []
        if ready.get("initial"):
            stopped = bool(journey.commands and journey.commands[0]["step"] == "open"
                           and "new_document" not in {command["step"] for command in journey.commands})
            steps.extend([
                dict(step="Brain stops the creation sequence without OPEN readback",
                     verdict="pass" if stopped else "fail"),
                dict(step="NEW_DOCUMENT", verdict="not proven offline"),
            ])
            state["passed"] = state["passed"] and stopped
        if case["id"] == "stop-at-plan":
            stopped = not journey.commands and not journal and statuses == ["stopped"]
            steps.append(dict(step="Brain refuses a stopped fixed plan before signing",
                              verdict="pass" if stopped else "fail"))
            state["passed"] = state["passed"] and stopped
        elif case["id"] == "lost-result":
            fenced = (statuses == ["unverified", "handoff"] and len(journey.commands) == 1
                      and journal == [dict(kind="type", status="uncertain")])
            steps.append(dict(step="Brain journal fences a repeat after a lost result",
                              verdict="pass" if fenced else "fail"))
            state["passed"] = state["passed"] and fenced
        elif ready.get("request"):
            sent = [record["status"] for record in journal if record["kind"] == "type"]
            expected = ("uncertain" if variant == "at-readback" else
                        "verified" if case["expected_copies"] else "not_sent")
            journal_ok = sent == [expected]
            steps.append(dict(step="Brain records native dispatch outcome", verdict="pass" if journal_ok else "fail",
                              expected=expected, observed=sent))
            state["passed"] = state["passed"] and journal_ok
        if case["id"] == "destination-typing-style":
            steps.append(dict(step="Live TextEdit uses its typing style without restyling existing text",
                              verdict="not proven offline"))
        result = dict(
            workflow="A", id=case["id"], brain_status=statuses, journal=journal,
            steps=ready["steps"] + [
                dict(step=command["step"], verdict=command.get("verdict", "observed"),
                     **command["result"]) for command in journey.commands
            ] + state["steps"] + steps,
            wrong_target_writes=state["wrong_target_writes"],
            duplicate_writes=state["duplicate_writes"], approvals=state["approvals"],
        )
        if not state["passed"] or not ready["passed"]:
            result["verdict"] = "fail"
        elif state.get("formatting_preserved") is False:
            result["verdict"] = "fail"
            result["known_limit"] = "formatting is not carried to the destination"
        elif ready.get("initial") or case["id"] == "destination-typing-style":
            result["verdict"] = "not proven offline"
        else:
            result["verdict"] = "pass"
        return result
    finally:
        journey.session.journal.close()


async def main():
    for case in cases():
        if case["workflow"] != "A":
            continue
        variants = case["variants"]
        if not variants:
            exchange(dict(type="row", row=await run_variant(case)))
            continue
        rows = []
        for variant in variants:
            evidence = await run_variant(case | dict(variant=variant))
            for step in evidence["steps"]:
                step["variant"] = variant
            rows.append(evidence)
        verdicts = {row["verdict"] for row in rows}
        verdict = next(value for value in ("fail", "not proven offline", "pass") if value in verdicts)
        exchange(dict(type="row", row=dict(
            workflow="A", id=case["id"], verdict=verdict,
            steps=[step for row in rows for step in row["steps"]],
            **{field: sum(row[field] for row in rows)
               for field in ("wrong_target_writes", "duplicate_writes", "approvals")},
        )))


if __name__ == "__main__":
    asyncio.run(main())
