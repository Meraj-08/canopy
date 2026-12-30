"""Exchange a real in-memory CanopyBrainServer checkpoint with the Swift composer."""
import json
import signal
import sys
import unittest

from test_long_tasks import ResumeConnection


class ComposerResume(ResumeConnection):
    async def runTest(self):
        def receive(token, session):
            print(json.dumps({"checkpoint": token, "session": session}), flush=True)
            wire = sys.stdin.readline()
            message = json.loads(wire)
            self.assertEqual(message["type"], "task.resume")
            self.assertEqual(message["session"], session)
            self.assertEqual(message["data"]["resume_id"], token)
            self.assertIs(message["data"]["confirmed"], False)
            return wire

        await self.exercise_one_use_resume(receive)


if __name__ == "__main__":
    signal.alarm(15)
    result = unittest.TextTestRunner().run(ComposerResume("runTest"))
    sys.exit(not result.wasSuccessful())
