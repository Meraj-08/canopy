import math
import struct
import unittest

from canopy_brain.capture.passive import Crop, Monitor, Plane, locate
from canopy_brain.capture.displays import DisplayLayout
from canopy_brain.protocol import DisplayInfo


class PassiveTests(unittest.TestCase):
    def test_long_run_and_scope_loss(self):
        watch = Monitor("window", "label", dwell=60)
        frame = Plane(2, 2, bytes(4))
        hits = [t for t in range(3600) if watch.feed("window", t, frame, label_present=t != 900).fired]
        self.assertEqual(hits, [60, 961])
        self.assertEqual(len(watch.history), 720)
        with self.assertRaises(PermissionError):
            watch.feed("other", 3601, frame)
        self.assertFalse(watch.history)
        with self.assertRaises(PermissionError):
            watch.feed("window", 3602, frame)

    def test_audio_motion_and_gap(self):
        pcm = struct.pack("<960h", *(int(9000*math.sin(i/10)) for i in range(960)))
        watch = Monitor("tile", "speaking_motion", dwell=1)
        events = [watch.feed("tile", t, Plane(4, 4, bytes([t%2*255])*16), pcm=pcm)
                  for t in (0, 1, 2, 5, 6)]
        self.assertEqual([e.at for e in events if e.fired], [2])
        self.assertFalse(events[3].motion)
        with self.assertRaises(ValueError):
            watch.feed("tile", 6, Plane(1, 1, b"a"))

    def test_unique_rotated_secondary_and_ambiguity(self):
        layout = DisplayLayout([DisplayInfo(1, 200, 200, 1, (0, 0)),
                                DisplayInfo(2, 200, 200, 2, (-200, 0))])
        template = Plane(3, 3, b"abcDEF123")
        plane = Plane(4, 3, b".abc.DEF.123")
        crop = Crop(2, plane, (10, 20), 90)
        self.assertEqual(locate(layout, [crop], template), (2, (-194.5, 11)))
        self.assertIsNone(locate(layout, [crop, Crop(1, plane)], template))
        self.assertIsNone(locate(layout, [Crop(1, Plane(4, 3, bytes(12)))], template))
        with self.assertRaises(ValueError):
            locate(layout, [Crop(2, plane, (399, 0))], template)


class StreamTests(unittest.IsolatedAsyncioTestCase):
    async def test_disconnect(self):
        from canopy_brain.capture.passive import observe

        async def samples():
            for t in range(10):
                yield dict(scope="tile", at=t, frame=Plane(3, 3, bytes(9)))

        alerts = []

        async def notify(event):
            alerts.append(event.at)

        monitor = Monitor("tile", "still")
        await observe(samples(), monitor, notify)
        self.assertEqual(alerts, [4])
        self.assertFalse(monitor.history)
        self.assertIsNone(monitor.scope)

    def test_sparse_silence_does_not_extend_speech(self):
        voiced = struct.pack("<960h", *(int(9000*math.sin(i/10)) for i in range(960)))
        monitor = Monitor("tile", "speaking_motion")
        events = [monitor.feed("tile", t, Plane(3, 3, bytes([255*(t%2)])*9),
                               pcm=bytes(1920) if t else voiced) for t in range(5)]
        self.assertTrue(events[0].speech)
        self.assertFalse(any(event.speech or event.fired for event in events[1:]))

    async def test_revocation_releases_sample_while_waiting(self):
        import asyncio
        import weakref
        from canopy_brain.capture.passive import observe

        for during_notify in (False, True):
            monitor = Monitor("tile", "label", dwell=1)
            waiting = asyncio.Event()
            refs = []

            async def suspend(*args):
                waiting.set()
                await asyncio.Event().wait()

            # Keep the producer from retaining its own frame while suspended.
            class Source:
                def __aiter__(self):
                    return self

                async def __anext__(self):
                    if len(refs) == 2:
                        await suspend()
                    frame = Plane(3, 3, bytes(9))
                    refs.append(weakref.ref(frame))
                    return dict(scope="tile", at=len(refs), frame=frame, label_present=during_notify)

            task = asyncio.create_task(observe(Source(), monitor, suspend))
            try:
                await asyncio.wait_for(waiting.wait(), 1)
                monitor.stop()
                self.assertIsNone(refs[-1]())
            finally:
                task.cancel()
                await asyncio.gather(task, return_exceptions=True)


class WatchCommandTests(unittest.TestCase):
    def test_stdin_to_secondary_display_alert(self):
        import base64
        import json
        import subprocess
        import sys

        frame = dict(width=3, height=3, pixels=base64.b64encode(b"abcDEF123").decode())
        sample = dict(scope="fixture", frame=frame, template=frame,
                      displays=[dict(id=2, origin=[-200, 0], width_pt=200, height_pt=200, scale=2)],
                      crops=[dict(display=2, plane=frame, offset=[10, 20])])
        lines = [json.dumps(dict(sample, at=t)) for t in range(6)]
        args = [sys.executable, "-m", "canopy_brain.capture.watch", "fixture", "label"]
        result = subprocess.run(args, input="\n".join(lines), capture_output=True, text=True, check=True)
        alert = json.loads(result.stdout)
        self.assertEqual(alert["suggestion"], [2, [-194.5, 10.5]])
        self.assertFalse(alert["executable"])
        self.assertEqual(alert["at"], 3)
        result = subprocess.run(args, input=json.dumps(dict(sample, scope="changed", at=0)),
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(result.stdout)
