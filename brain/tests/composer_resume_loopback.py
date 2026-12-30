"""Exchange a real in-memory CanopyBrainServer checkpoint with the Swift composer."""
import json
import signal
import sys
import unittest

from test_long_tasks import ResumeConnection
from test_voice_movement_interruption import TestVoiceMovementInterruption
from test_voice_route import request


class SpokenContinue(TestVoiceMovementInterruption):
    async def runTest(self):
        recording = request()
        self.submit("live.start", **recording, controls_only=True, takeover_controls=True)
        ready = await self.read("live.state")
        self.assertTrue(ready.data["takeover_controls"])
        self.stt.canned_text = "Continue"
        self.feed(1)
        event = await self.read("live.takeover")
        self.assertFalse(self.session.tasks)
        self.control = dict(control=event.to_json(), voice_session=self.sid,
                            recording=recording["voice_route"]["recording_id"])



class ComposerResume(ResumeConnection):
    async def runTest(self):
        def receive(token, session):
            print(json.dumps({"checkpoint": token, "session": session, **self.control}), flush=True)
            wire = sys.stdin.readline()
            message = json.loads(wire)
            self.assertEqual(message["type"], "task.resume")
            self.assertEqual(message["session"], session)
            self.assertEqual(message["data"]["resume_id"], token)
            self.assertIs(message["data"]["confirmed"], False)
            self.assertIs(message["data"].get("spoken_takeover", False), bool(self.control))
            return wire

        await self.exercise_one_use_resume(receive)


if __name__ == "__main__":
    signal.alarm(15)
    task = ComposerResume("runTest")
    task.control = {}
    if "--spoken" in sys.argv:
        voice = SpokenContinue("runTest")
        if not unittest.TextTestRunner().run(voice).wasSuccessful():
            sys.exit(1)
        task.control = voice.control
    result = unittest.TextTestRunner().run(task)
    sys.exit(not result.wasSuccessful())
