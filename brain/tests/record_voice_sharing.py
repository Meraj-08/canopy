"""Offline subscription and voice boundaries for the Mac sharing tests."""

import asyncio
from pathlib import Path
from unittest.mock import AsyncMock, Mock

from canopy_brain import server, subscription
from canopy_brain.audio.stt import LocalWhisperSTT, STTResult
from canopy_brain.protocol import Envelope, decode_media_frame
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
    async def transcribe(clip, **kwargs):
        text = Path("utterance").read_text()
        Path("heard").touch()
        if text == "Stop" and Path("delay-final").exists():
            try:
                while not Path("release-final").exists():
                    await asyncio.sleep(.005)
            except asyncio.CancelledError:
                Path("stop-cancelled").touch()
                raise
        return STTResult(text, "en", 0, "whisper.cpp", confidence=1)

    stt = Mock(spec=LocalWhisperSTT)
    stt.transcribe = AsyncMock(side_effect=transcribe)
    server.route.prepare = AsyncMock(return_value=stt)
    original_start = server.VoiceInput.start

    def start(voice, *args, **kwargs):
        if Path("ordered-stop").exists():
            return original_start(voice, *args, **kwargs)
        asyncio.create_task(voice.on_command("Find the weather widget"))
        return True

    handle = brain.handle_connection

    async def recorded_connection(socket):
        if not Path("ordered-stop").exists():
            return await handle(socket)

        class OrderedSocket:
            async def send(self, message):
                if isinstance(message, str):
                    event = parse(message)
                    if event.type == "live.takeover":
                        with open("recognized", "a") as out:
                            print(event.data["control"], file=out)
                await socket.send(message)

            async def __aiter__(self):
                recording = None
                role = "unconfirmed"
                async for raw in socket:
                    if isinstance(raw, bytes):
                        with open("packets", "a") as out:
                            print(role, decode_media_frame(raw).seq, file=out)
                        yield raw
                        continue
                    event = Envelope.from_json(raw)
                    if event.type == "live.controls.drain":
                        Path("draining").touch()
                    if event.type == "task.resume":
                        with open("resumes", "a") as out:
                            print(event.data["resume_id"], file=out)
                        await socket.send(Envelope("task.started", dict(mode="drive", target_app="test.editor"),
                                                   session=event.session).to_json())
                        if Path("blocked").exists():
                            data = dict(task=dict(status="blocked", summary="Changed target"))
                            await socket.send(Envelope("task.updated", data, session=event.session).to_json())
                        else:
                            step = dict(request="Check", condition="", state="verified", done=True)
                            data = dict(id=event.data["resume_id"], steps=[step])
                            for _ in range(2):
                                await socket.send(Envelope("task.progress", data, session=event.session).to_json())
                        continue
                    if event.type == "live.start":
                        if event.data.get("takeover_controls"):
                            role = "controls"
                            recording = event.data["voice_route"]["recording_id"]
                        else:
                            role = "replacement"
                            with open("restarts", "a") as out:
                                print(event.data["voice_route"]["recording_id"], file=out)
                            if Path("hold-start").exists():
                                if Path("early-action").exists():
                                    action = dict(cmd_id="held", kind="canvas", args={"canvas_op": "pan"})
                                    await socket.send(Envelope("action.execute", action, session=event.session).to_json())
                                while not Path("release-start").exists():
                                    await asyncio.sleep(.005)
                            if Path("fast").exists():
                                data = dict(task=dict(status="completed", summary="Finished"))
                                await socket.send(Envelope("task.updated", data, session=event.session).to_json())
                                if not Path("fast-ready").exists():
                                    continue
                    if event.type == "task.pause" and recording:
                        data = dict(recording_id=recording, control="resume", first_seq=1, last_seq=1)
                        await socket.send(Envelope("live.takeover", data, session=event.session).to_json())
                        recording = None
                        continue
                    if event.type == "task.pause" and Path("disconnect").exists():
                        await socket.close()
                        return
                    if event.type == "task.pause" and Path("unavailable").exists():
                        await socket.send(Envelope("error", dict(code="voice_unavailable"),
                                                   session=event.session).to_json())
                        continue
                    if event.type == "task.pause" and Path("stopped").exists():
                        await socket.send(Envelope("live.state", dict(state="stopped"),
                                                   session=event.session).to_json())
                        continue
                    if event.type == "task.pause" and Path("ordered-mic-off").exists():
                        data = dict(state="stopped", control="mic_off")
                        await socket.send(Envelope("live.state", data, session=event.session).to_json())
                        continue
                    if event.type == "task.pause":
                        # The client has a queued Resume. Simulate the first
                        # terminal frame sent for an interrupted voice task.
                        data = {"task": {"status": "stopped"}, "control": "stop_task"}
                        await socket.send(Envelope("task.updated", data, session=event.session).to_json())
                        continue
                    if event.type in ("task.resume", "input.text.append", "live.stop"):
                        Path(event.type).touch()
                    yield raw

        await handle(OrderedSocket())

    brain.handle_connection = recorded_connection

    server.VoiceInput.start = start
    parse = Envelope.from_json

    def receive(raw):
        event = parse(raw)
        if event.type in ("ax.text.pending", "ax.text.confirm"):
            Path(event.type).touch()
        return event

    Envelope.from_json = staticmethod(receive)
    return brain
