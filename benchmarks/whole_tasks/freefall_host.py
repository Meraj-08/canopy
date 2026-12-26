"""Start the pinned Freefall brain on loopback. Runs in Freefall's own Python, never in Canopy's.

Usage: freefall_host.py CHECKOUT SCRATCH_FOLDER PLANNER_URL MODEL
Prints the port once it listens. Stops when its standard input closes.
"""
import asyncio
import os
import sys

checkout, scratch, planner, model = sys.argv[1:5]
sys.path.insert(0, os.path.join(checkout, "src"))

from freefall.config import Config  # noqa: E402
from freefall.server import Hub  # noqa: E402
from websockets.asyncio.server import serve  # noqa: E402


async def main():
    cfg = Config(provider=f"openai-compatible:{model}", decider="local", dry_run=False, coordinate_space="pixels",
                 runs_dir=os.path.join(scratch, "runs"), data_dir=os.path.join(scratch, "data"),
                 stt="whisper-local", live_provider="", grounder="", app_notes=False)
    cfg.base_urls["openai-compatible"] = planner
    async with serve(Hub(cfg).websocket, "127.0.0.1", 0, max_size=8 << 20, origins=[None]) as server:
        print(server.sockets[0].getsockname()[1], flush=True)
        await asyncio.get_running_loop().run_in_executor(None, sys.stdin.read)


asyncio.run(main())
