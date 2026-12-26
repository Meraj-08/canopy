"""Persistent local Realtime sessions for servers implementing the v1 event dialect.

Use one instance per authorized scope. Stop on scope loss, close on interruption.
No hosted credentials, tool dispatch, audio playback or automatic replay.
"""
import asyncio
import inspect
import json
import re
from uuid import uuid4

from ..egress.policy import EgressPolicy
from ..safety import PrivacyShield
from .base import RealtimeStreamBridge, RealtimeSessionPolicy
from .openai_realtime import OpenAIRealtimeClient


class LoopbackSession:
    def __init__(self, port: int, model: str, *, allow_frames=False, allow_pcm=False):
        if type(port) is not int or not 1 <= port <= 65535 or not re.fullmatch(r"[\w./:-]{1,128}", model):
            raise ValueError("Invalid local route")
        self._url = f"ws://127.0.0.1:{port}/v1/realtime?model={model}"
        self._frames = allow_frames is True
        self._pcm = allow_pcm is True
        self._bridge = RealtimeStreamBridge(OpenAIRealtimeClient(model, dialect="v1"), RealtimeSessionPolicy(
            vendor="vllm", egress_policy=EgressPolicy(local_only_mode=True)))
        self._socket = None
        self._busy = False
        self._closed = False

    async def __aenter__(self):
        # Older websockets clients lack the explicit proxy opt-out.
        from websockets.asyncio.client import connect
        if "proxy" not in inspect.signature(connect).parameters:
            raise RuntimeError("Local Realtime requires websockets >= 15")

        class Direct(connect):
            def process_redirect(self, exc):
                return exc

        if self._closed or self._busy or self._socket:
            raise RuntimeError("Session already used")
        self._busy = True
        setup = self._bridge.prepare_setup("Answer in writing. No tools.", url=self._url)
        setup["session"].update(tools=[], turn_detection=None)
        try:
            async with asyncio.timeout(10):
                self._socket = await Direct(self._url, proxy=None, compression=None, close_timeout=1)
                if self._closed:
                    await self._socket.close()
                    raise RuntimeError("Stopped during connection")
                await self._send(setup)
                for _ in range(4):
                    event = await self._receive()
                    if self._bridge.handle_server_event(event)["kind"] == "ready":
                        return self
                    if event.get("type") != "session.created":
                        break
                raise ValueError("Realtime setup failed")
        except BaseException:
            await self.stop()
            raise
        finally:
            self._busy = False

    async def __aexit__(self, *args):
        await self.stop()

    async def stop(self):
        if self._closed:
            return
        self._closed = True
        self._bridge.stop()
        if self._socket:
            await self._socket.close()

    async def _send(self, event):
        if self._closed:
            raise RuntimeError("Session closed")
        await self._socket.send(json.dumps(event))

    async def _receive(self):
        event = json.loads(await self._socket.recv())
        if self._closed or not isinstance(event, dict):
            raise RuntimeError("Invalid session event")
        return event

    async def turn(self, text, emit, *, jpeg=b"", pcm=b""):
        """Submit one reviewed input. emit receives untrusted written deltas only."""
        if self._closed or self._busy or self._socket is None:
            raise RuntimeError("Session unavailable")
        if (not isinstance(text, str) or not text.strip() or len(text.encode()) > 4096
                or PrivacyShield().scrub_request(text)[1] or (jpeg and not self._frames)
                or (pcm and not self._pcm)):
            raise PermissionError("Input unavailable")
        self._busy = True
        generation = self._bridge.begin_turn()
        tag = uuid4().hex
        try:
            async with asyncio.timeout(60):
                if jpeg:
                    self._bridge.enqueue_frame(jpeg)
                    for frame in self._bridge.drain_pending_frames():
                        await self._send(frame.payload)
                if pcm:
                    self._bridge.enqueue_audio(pcm)
                    for chunk in self._bridge.drain_pending_audio():
                        await self._send(chunk)
                    await self._send({"type": "input_audio_buffer.commit"})
                await self._send({"type": "conversation.item.create", "item": {
                    "type": "message", "role": "user", "content": [{"type": "input_text", "text": text}]}})
                await self._send({"type": "response.create", "response": {"metadata": {"turn": tag}}})
                current = None
                size = 0
                for _ in range(2048):
                    event = await self._receive()
                    kind = event.get("type")
                    if kind == "input_audio_buffer.speech_started":
                        self._bridge.handle_server_event(event, event_generation=generation)
                        raise InterruptedError("Local turn interrupted")
                    if kind == "response.created":
                        response = event["response"]
                        if response.get("metadata", {}).get("turn") == tag:
                            current = response["id"]
                            if not isinstance(current, str) or not current:
                                raise ValueError("Invalid response identity")
                    elif kind == "response.done":
                        response = event["response"]
                        if current and response.get("id") == current:
                            if response.get("status") != "completed" or not size:
                                raise ValueError("Incomplete response")
                            return
                    elif kind == "error":
                        raise RuntimeError("Local model error")
                    elif current and event.get("response_id") == current:
                        parsed = self._bridge.handle_server_event(event, event_generation=generation)
                        if parsed["kind"] == "cancelled":
                            raise InterruptedError("Local response cancelled")
                        if parsed["kind"] == "text" and parsed["source"] == "text":
                            size += len(parsed["text"])
                            if size > 32768:
                                raise ValueError("Oversize reply")
                            await emit(parsed["text"])
                        elif parsed["kind"] in ("tool_proposals", "error", "barge_in"):
                            raise ValueError("Unexpected model request")
                raise ValueError("Too many events")
        except BaseException:
            await self.stop()
            raise
        finally:
            self._busy = False


async def conversation(args):
    """Read one authorized turn per JSON line. Ctrl-C cancels an in-flight request."""
    import base64
    import sys

    async def emit(delta):
        print(json.dumps({"text": delta, "executable": False}), flush=True)

    async with LoopbackSession(args.port, args.model, allow_frames=args.frames, allow_pcm=args.pcm) as session:
        limit = 6_000_000
        while raw := await asyncio.to_thread(sys.stdin.buffer.readline, limit + 1):
            if len(raw) > limit:
                raise ValueError("Oversize turn")
            request = json.loads(raw)
            if not isinstance(request, dict) or not request.keys() <= {"text", "jpeg", "pcm"}:
                raise ValueError("Invalid turn")
            await session.turn(request.get("text"), emit,
                               jpeg=base64.b64decode(request.get("jpeg", ""), validate=True),
                               pcm=base64.b64decode(request.get("pcm", ""), validate=True))
            del raw, request
            print(json.dumps({"done": True}), flush=True)


def main():
    import argparse

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("port", type=int)
    parser.add_argument("model")
    parser.add_argument("--frames", action="store_true", help="Allow base64 JPEG input in jpeg")
    parser.add_argument("--pcm", action="store_true", help="Allow base64 mono PCM16 at 24 kHz in pcm")
    args = parser.parse_args()
    try:
        asyncio.run(conversation(args))
    except Exception as error:
        parser.exit(1, f"Realtime session closed ({type(error).__name__}).\n")


if __name__ == "__main__":
    main()
