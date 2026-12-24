"""Offline subscription and voice boundaries for the Mac sharing tests."""

import asyncio
from pathlib import Path
from unittest.mock import AsyncMock, Mock

from canopy_brain import server, subscription
from canopy_brain.audio.stt import LocalWhisperSTT
from canopy_brain.protocol import Envelope
from canopy_brain.providers import parse_provider_spec
from test_subscription_runtime import adapter


def recorded_voice_brain(token):
    routes = ["codex-acp", "antigravity-acp"]
    brain = server.CanopyBrainServer(owner_token=token, subscription_allow_cloud=True,
                                     subscription_allow_fallback=True,
                                     providers=[parse_provider_spec(name + ":model") for name in routes])

    def recorded_adapter(name):
        mock = adapter(name)

        async def complete(**kwargs):
            with open("requests", "a") as out:
                print(name, kwargs["user"], file=out)
            return 'answer "ready"'

        mock.complete.side_effect = complete
        return mock

    subscription.make_adapter = recorded_adapter
    server.route.prepare = AsyncMock(return_value=Mock(spec=LocalWhisperSTT))

    def start(voice, *args, **kwargs):
        asyncio.create_task(voice.on_command("Find the weather widget"))
        return True

    server.VoiceInput.start = start
    parse = Envelope.from_json

    def receive(raw):
        event = parse(raw)
        if event.type in ("ax.text.pending", "ax.text.confirm"):
            Path(event.type).touch()
        return event

    Envelope.from_json = staticmethod(receive)
    return brain
