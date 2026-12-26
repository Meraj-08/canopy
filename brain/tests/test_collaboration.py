import asyncio
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import AsyncMock

from canopy_brain.collaboration import Studio, VectorDocument, Stroke
from canopy_brain.desktop_manipulation import Rect, CanvasSurfaceSpec
from canopy_brain.memory_graph import MemoryGraph
from canopy_brain.storage import ActionJournal


class StudioTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        tmp = self.enterContext(TemporaryDirectory())
        self.journal = ActionJournal(Path(tmp) / "actions.db")
        self.addCleanup(self.journal.close)
        self.graph = MemoryGraph()
        self.addCleanup(self.graph.close)
        bounds = Rect(0, 0, 200, 200)
        self.docs = {k: VectorDocument(CanvasSurfaceSpec("org.fixture."+k, i, bounds, bounds))
                     for i, k in enumerate("ab", 1)}
        self.allow = AsyncMock(return_value=True)
        self.host = Studio(self.docs, self.journal, self.allow, memory=self.graph)

    def stroke(self, name):
        return Stroke(name, self.docs[name].revision(), ((10, 10), (80, 100)))

    async def steps(self, names):
        for name in names:
            yield self.stroke(name)

    async def test_background_and_reverse_transaction(self):
        self.host.transition("background")
        await self.host.draw(self.steps("aba"))
        self.assertEqual(self.docs["a"].svg().count("polyline"), 2)
        self.assertEqual(self.graph.recall("org.fixture.a")[0].key, "edit_content")
        self.assertLess(self.host.delay, 0.016)
        for _ in range(3):
            await self.host.undo()
        self.assertEqual(self.allow.await_count, 6)
        self.assertFalse(any("polyline" in d.svg() for d in self.docs.values()))

    async def test_change_during_stroke(self):
        self.host.transition("drive")
        task = asyncio.create_task(self.host.draw(self.steps("ab")))
        await asyncio.sleep(0)
        self.host.transition("guide", correction=True)
        with self.assertRaises(RuntimeError):
            await task
        self.assertEqual(self.journal.unresolved_count(), 1)
        self.assertGreater(self.host.delay, 0.016)
        self.assertNotIn("polyline", self.docs["a"].svg())
        self.assertEqual(self.host.preview(self.stroke("a")), self.stroke("a").points)
        self.host.transition("observe")
        with self.assertRaises(PermissionError):
            await self.host.draw(self.steps("a"))
        self.host.transition("drive")
        with self.assertRaises(RuntimeError):
            await self.host.draw(self.steps("a"))

    async def test_user_edit_blocks_undo(self):
        self.host.transition("drive")
        await self.host.draw(self.steps("a"))
        await self.docs["a"].apply(self.stroke("a"), undo=False, delay=0)
        with self.assertRaises(ValueError):
            await self.host.undo()
        self.assertEqual(self.allow.await_count, 1)

    async def test_review_race(self):
        async def revoke(*args):
            self.host.transition("observe")
            return True

        self.allow.side_effect = revoke
        self.host.transition("drive")
        with self.assertRaises(RuntimeError):
            await self.host.draw(self.steps("a"))
        self.assertFalse(self.journal.recent())

    async def test_bad_readback_leaves_warning_and_no_learning(self):
        self.docs["a"].verify = AsyncMock(return_value=False)
        self.host.transition("drive")
        with self.assertRaises(RuntimeError):
            await self.host.draw(self.steps("ab"))
        self.assertEqual(self.journal.unresolved_count(), 1)
        self.assertFalse(self.graph.inspect())
        self.assertNotIn("polyline", self.docs["b"].svg())

    async def test_identical_user_stroke_breaks_only_that_documents_chain(self):
        self.host.transition("drive")
        await self.host.draw(self.steps("ab"))
        await self.docs["a"].apply(self.stroke("a"), undo=False, delay=0)
        preserved = self.docs["a"].svg()
        await self.host.draw(self.steps("a"))
        await self.host.undo()
        await self.host.undo()
        self.assertNotIn("polyline", self.docs["b"].svg())
        with self.assertRaises(ValueError):
            await self.host.undo()
        self.assertEqual(self.docs["a"].svg(), preserved)

    async def test_interrupt_even_when_uncertain_update_fails(self):
        from unittest.mock import Mock
        import sqlite3
        doc = self.docs["a"]
        doc.apply = AsyncMock(side_effect=RuntimeError("interrupted"))
        doc.interrupt = Mock()
        self.journal.mark = Mock(side_effect=[True, sqlite3.OperationalError("disk")])
        self.host.transition("drive")
        with self.assertRaises(sqlite3.OperationalError):
            await self.host.draw(self.steps("a"))
        doc.interrupt.assert_called_once()


class EditorTests(unittest.IsolatedAsyncioTestCase):
    async def test_interrupt_revise_preview_commit_and_undo(self):
        import json
        from canopy_brain.vector_editor import edit
        inputs, outputs = asyncio.Queue(), asyncio.Queue()
        task = asyncio.create_task(edit(inputs.get, outputs.put_nowait))

        async def send(**event):
            inputs.put_nowait(json.dumps(event))
            return await asyncio.wait_for(outputs.get(), 2)

        try:
            initial = await asyncio.wait_for(outputs.get(), 2)
            stroke = dict(document="1", revision=initial["documents"]["1"]["revision"],
                          points=[[10, 10], [100, 100]])
            await send(mode="drive")
            inputs.put_nowait(json.dumps(dict(**stroke, confirm=True)))
            interrupted = await send(mode="guide")
            self.assertIn("error", interrupted)
            await asyncio.wait_for(outputs.get(), 2)
            preview = await send(**stroke)
            self.assertEqual(preview["documents"], initial["documents"])
            self.assertTrue(preview["preview"])
            await send(mode="background")
            result = await send(**stroke, confirm=True)
            self.assertIn("polyline", result["documents"]["1"]["svg"])
            self.assertEqual(result["capabilities"], ["edit_content"])
            undone = await send(undo=True, confirm=True)
            self.assertNotIn("polyline", undone["documents"]["1"]["svg"])
        finally:
            inputs.put_nowait('{"stop":true}')
            await task
