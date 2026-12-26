"""Interactive, isolated SVG editor. Run python -m canopy_brain.vector_editor.

JSON lines: {"mode":"guide"}, {"points":[[10,10],[50,50]],"document":"1",
"revision":"..."} for preview. In drive/background use the same stroke with
"confirm":true. Send {"undo":true,"confirm":true} to reverse the latest
verified stroke. Change mode to interrupt. Wait for the next snapshot before
the next edit. Copy the SVG from the snapshot before exiting with {"stop":true}.
No file or desktop access. Confirmation applies only to these volatile canvases.
"""
import asyncio
import json
import sys
from contextlib import closing
from pathlib import Path

from .collaboration import Studio, Stroke, VectorDocument
from .desktop_manipulation import CanvasSurfaceSpec, Rect
from .memory_graph import MemoryGraph
from .storage import ActionJournal, JournalStatus


async def edit(read, emit, count=2):
    bounds = Rect(0, 0, 1024, 768)
    docs = {str(i): VectorDocument(CanvasSurfaceSpec("canopy.vector", i, bounds, bounds))
            for i in range(1, count + 1)}
    confirmed = False

    async def approval(*args):
        return confirmed

    with closing(ActionJournal(Path(":memory:"))) as journal, closing(MemoryGraph()) as memory:
        studio = Studio(docs, journal, approval, memory=memory)
        mode = "observe"
        active = None

        def snapshot(**extra):
            emit(dict(mode=mode, documents={k: dict(revision=d.revision(), svg=d.svg()) for k, d in docs.items()},
                      capabilities=[node.key for node in memory.recall("canopy.vector")],
                      delay=studio.delay, **extra))

        async def perform(request):
            before = [doc.revision() for doc in docs.values()]
            try:
                if request.get("undo") is True:
                    await studio.undo()
                else:
                    stroke = Stroke(request["document"], request["revision"],
                                    tuple(tuple(pair) for pair in request["points"]))
                    if mode == "guide":
                        snapshot(preview=studio.preview(stroke))
                        return

                    async def strokes():
                        yield stroke

                    await studio.draw(strokes())
                snapshot()
            except (RuntimeError, PermissionError, ValueError, TypeError, KeyError, OverflowError) as error:
                # These isolated canvases publish atomically and have no other writer.
                # Never infer zero dispatch this way for a native adapter.
                if before == [doc.revision() for doc in docs.values()]:
                    for entry in journal.unresolved():
                        journal.reconcile(entry.action_id, JournalStatus.NOT_SENT)
                snapshot(error=type(error).__name__)

        snapshot()
        try:
            while raw := await read():
                if len(raw) > 16384:
                    raise ValueError("Oversize request")
                request = json.loads(raw)
                if request == {"stop": True}:
                    break
                if not isinstance(request, dict):
                    raise ValueError("Expected object")
                if "mode" in request:
                    studio.transition(request["mode"], correction=bool(active and not active.done()))
                    mode = request["mode"]
                    if active:
                        await active
                    snapshot()
                elif active and not active.done():
                    emit({"error": "busy"})
                else:
                    if active:
                        await active
                    confirmed = request.get("confirm") is True
                    active = asyncio.create_task(perform(request))
                    await asyncio.sleep(0)
            else:
                if active:
                    await active
        finally:
            studio.transition("observe")
            if active:
                await active


if __name__ == "__main__":
    async def read_line():
        return await asyncio.to_thread(sys.stdin.buffer.readline, 16385)

    asyncio.run(edit(read_line, lambda event: print(json.dumps(event), flush=True)))
