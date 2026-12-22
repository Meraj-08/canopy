"""Scripted planner injected only into offline tests."""
from canopy_brain.providers import BaseAdapter, ProviderSpec


class FakeAdapter(BaseAdapter):
    async def stream_lines(self, **kwargs):
        yield 'say "Checking the screen and highlighting the target."'
        yield 'box 120 80 260 44 "Search field" color=cyan @search'
        yield 'step 1 120 80 "Click search" color=green @step1'
        yield 'done "Completed"'


class DirectorySpec(ProviderSpec):
    @property
    def full_name(self):
        # Preserve the historical telemetry key without registering a vendor.
        return "fake:directory"


class DirectoryAdapter(BaseAdapter):
    async def stream_lines(self, **kwargs):
        yield 'ax_set #1 "Jev"'
        yield "ax_press #2"
        yield 'verify "Results for Jev"'
        yield 'say "Found Jev in Directory."'
        yield 'done "Searched Directory for Jev"'
