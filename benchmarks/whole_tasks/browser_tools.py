"""Optional tool transports. No model, navigation, or caller-supplied CDP endpoint."""
import asyncio
import json
import re
import shutil
import tempfile
from contextlib import asynccontextmanager
from importlib.metadata import distributions
from pathlib import Path

BU = "Browser Use"
PW = "Playwright MCP"
SUPPORTED = {"compose-with-controls", "wait-for-change-short", "wait-for-change-long",
             "correct-midway", "stop-then-redirect", "stop-midway"}


class Bridge:
    def __init__(self, process):
        self.process = process

    async def read(self):
        line = await self.process.stdout.readline()
        if not line:
            raise RuntimeError("Tool process exited before responding")
        return line.decode().strip()

    async def send(self, message):
        self.process.stdin.write((json.dumps(message) + "\n").encode())
        await self.process.stdin.drain()


class BrowserUse(Bridge):
    async def start(self):
        if await self.read() != "ready":
            raise RuntimeError("Browser Use failed to attach")

    async def snapshot(self):
        await self.send("snapshot")
        return json.loads(await self.read())

    async def press(self, name):
        await self.send({"press": name})
        if json.loads(await self.read()) is not True:
            raise RuntimeError("Browser Use click failed")


class Playwright(Bridge):
    seq = 0

    async def rpc(self, method, **params):
        self.seq += 1
        await self.send(dict(jsonrpc="2.0", id=self.seq, method=method, params=params))
        while True:
            msg = json.loads(await self.read())
            if "method" in msg:  # server notification
                continue
            if msg.get("id") != self.seq or "error" in msg:
                raise RuntimeError(str(msg)[:300])
            return msg["result"]

    async def call(self, name, **args):
        result = await self.rpc("tools/call", name=name, arguments=args)
        text = "\n".join(item["text"] for item in result["content"] if item["type"] == "text")
        if result.get("isError"):
            raise RuntimeError(text[:300])
        return text

    async def start(self):
        await self.rpc("initialize", protocolVersion="2025-06-18", capabilities={},
                       clientInfo=dict(name="paired-bench", version="1"))
        await self.send(dict(jsonrpc="2.0", method="notifications/initialized"))
        tabs = await self.call("browser_tabs", action="list")
        indices = re.findall(r"^- (\d+): .*\[(?:Studio|Signal)\]\(about:blank\)", tabs, re.M)
        if len(indices) != 1:
            raise RuntimeError("Expected exactly one fixture tab")
        await self.call("browser_tabs", action="select", index=int(indices[0]))

    async def snapshot(self):
        text = await self.call("browser_snapshot")
        self.refs = dict(re.findall(r'button "([^"]+)" \[ref=([\w-]+)\]', text))
        return list(self.refs)

    async def press(self, name):
        await self.call("browser_click", target=self.refs[name], element=name)


@asynccontextmanager
async def connect(product, executable, browser, target, sandbox):
    endpoint = f"http://127.0.0.1:{browser.port}"
    host = Path(__file__).with_name("browser_use_host.py")
    if product == BU:
        environment = executable.parent.parent
        folders = (executable.resolve().parent.parent, environment)
        command = [executable, "-I", "-B", host, endpoint, target]
    else:
        node = Path(shutil.which("node")).resolve()
        folders = (node, executable.parent.parent.parent)
        command = [node, executable, "--cdp-endpoint", endpoint, "--codegen", "none"]
    with tempfile.TemporaryDirectory(dir="/tmp") as scratch, tempfile.TemporaryFile() as errors:
        env = dict(PATH="/usr/bin:/bin", HOME=scratch, TMPDIR=scratch, LANG="en_US.UTF-8",
                   ANONYMIZED_TELEMETRY="false", BROWSER_USE_SETUP_LOGGING="false")
        profile = sandbox(scratch, folders, host)
        if product == BU:
            folder = json.dumps(str(Path(scratch).resolve()))
            profile += f"(allow network* (local unix-socket (subpath {folder})) (remote unix-socket (subpath {folder})))"
        process = await asyncio.create_subprocess_exec(
            "/usr/bin/sandbox-exec", "-p", profile, *command,
            stdin=-1, stdout=-1, stderr=errors, cwd=scratch, env=env, limit=8 << 20)
        tool = (BrowserUse if product == BU else Playwright)(process)
        try:
            async with asyncio.timeout(30):
                await tool.start()
            yield tool
        except RuntimeError as error:
            errors.seek(0)
            raise RuntimeError(f"{error}: {errors.read().decode(errors='replace')[-300:]}") from error
        finally:
            process.stdin.close()
            try:
                await asyncio.wait_for(process.wait(), 5)
            except TimeoutError:
                process.kill()
                await process.wait()


def version(product, path):
    if not path.is_file():
        raise ValueError(f"Missing {product} executable: {path}")
    if product == BU:
        environment = path.parent.parent
        if not (environment / "pyvenv.cfg").is_file():
            raise ValueError("Supply an isolated Browser Use virtual environment")
        packages = list(environment.glob("lib/python*/site-packages"))
        for dist in distributions(path=packages):
            if dist.name.lower().replace("_", "-") == "browser-use":
                return dist.version
        raise ValueError("browser-use is missing from the virtual environment")
    if not shutil.which("node"):
        raise ValueError("Node is required for Playwright MCP")
    package = json.loads(path.with_name("package.json").read_text())
    if package["name"] != "@playwright/mcp" or path.name != "cli.js":
        raise ValueError("Expected @playwright/mcp/cli.js")
    return package["version"]
