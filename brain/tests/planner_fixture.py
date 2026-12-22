"""Scripted planner injected only into offline tests."""
from canopy_brain.providers import BaseAdapter


class FakeAdapter(BaseAdapter):
    async def stream_lines(self, **kwargs):
        yield 'say "Checking the screen and highlighting the target."'
        yield 'box 120 80 260 44 "Search field" color=cyan @search'
        yield 'step 1 120 80 "Click search" color=green @step1'
        yield 'done "Completed"'
