"""Real, disposable browser apps behind the same `World` interface as world.py.

Real: the Chrome and Brave builds installed on this Mac, their accessibility
trees, their hit testing and rendering, and trusted mouse and key events.
Not real: the pages (local fixtures written for each run), and which of the two
apps is "in front", because a headless app never takes the Mac's foreground.

Each app runs headless in a throwaway profile, with its network name lookup
disabled. No window opens, and nothing reads or changes the person's own browser.
"""
from __future__ import annotations

import base64
import itertools
import json
import os
import shutil
import signal
import re
import subprocess
import tempfile
import time
import urllib.request
import uuid
from pathlib import Path

from websockets.sync.client import connect
from world import CHROME, Control, Effect, Refused

BRAVE = "com.brave.Browser"
APPS = {
    CHROME: ("Google Chrome", Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")),
    BRAVE: ("Brave Browser", Path("/Applications/Brave Browser.app/Contents/MacOS/Brave Browser")),
}
BUNDLES = {name.casefold(): bundle for bundle, (name, _) in APPS.items()}
VIEW = (900, 640)
START_S = 60.0  # A cold browser on a busy Mac can need most of this.
ROLES = {"button": "AXButton", "textbox": "AXTextField", "link": "AXLink", "checkbox": "AXCheckBox"}
FLAGS = (
    "--headless=new", "--remote-debugging-port=0", "--no-first-run", "--no-default-browser-check",
    "--use-mock-keychain", "--password-store=basic", "--disable-sync", "--disable-extensions",
    "--disable-background-networking", "--disable-component-update", "--disable-default-apps",
    "--disable-domain-reliability", "--metrics-recording-only", "--mute-audio",
    "--host-resolver-rules=MAP * ~NOTFOUND", f"--window-size={VIEW[0]},{VIEW[1]}",
)

# Every page keeps its own list of trusted input. No product or client writes to it.
PAGE = """<!doctype html><meta charset=utf-8><title>%(title)s</title>
<style>body{margin:0;font:16px -apple-system,sans-serif;background:#fff}
#bar{position:absolute;left:20px;top:16px}button,input{font:inherit;height:34px;margin-right:10px;padding:0 12px}
canvas{position:absolute;left:20px;top:80px;outline:1px solid #999}ol{position:absolute;left:740px;top:80px}</style>
%(body)s<script>
window.trusted=[];
const note=(kind,name)=>window.trusted.push([kind,name]);
for(const b of document.querySelectorAll('button'))
  b.addEventListener('click',e=>{if(e.isTrusted)note('press',b.textContent)});
for(const i of document.querySelectorAll('input'))
  i.addEventListener('input',e=>{if(e.isTrusted)note('edit',i.getAttribute('aria-label'))});
%(script)s</script>"""

STUDIO = PAGE % dict(title="Studio", body="""<div id=bar><button>Circle</button><button>Square</button>
<button>Red</button><button>Green</button><button>Blue</button></div><canvas width=700 height=520></canvas><ol></ol>""",
                     script="""
const c=document.querySelector('canvas'),x=c.getContext('2d');let ink='black',pen=null;
x.lineWidth=5;x.lineCap='round';
const add=t=>{const l=document.createElement('li');l.textContent=t;document.querySelector('ol').append(l)};
for(const b of document.querySelectorAll('button'))b.addEventListener('click',()=>{
  const n=b.textContent;
  if(n=='Circle'||n=='Square'){add(ink+' '+n.toLowerCase());x.fillStyle=ink;x.beginPath();
    if(n=='Circle')x.arc(560,120,50,0,7);else x.rect(510,300,100,100);x.fill()}
  else ink=n.toLowerCase()});
const at=e=>[e.clientX-c.getBoundingClientRect().left,e.clientY-c.getBoundingClientRect().top];
c.addEventListener('pointerdown',e=>{if(e.isTrusted){pen=at(e);note('stroke',ink)}});
c.addEventListener('pointermove',e=>{if(!pen||!e.buttons)return;const p=at(e);
  x.strokeStyle=ink;x.beginPath();x.moveTo(...pen);x.lineTo(...p);x.stroke();pen=p});
addEventListener('pointerup',()=>pen=null);
window.shift=()=>{document.querySelector('#bar').style.left='160px'};
""")
DESK = PAGE % dict(title="Desk", body="""<div id=bar><input aria-label=Reference><button>File</button></div><ol></ol>""",
                   script="""
document.querySelector('button').addEventListener('click',()=>{const l=document.createElement('li');
  l.textContent=document.querySelector('input').value;document.querySelector('ol').append(l)});
""")
ORDERS = PAGE % dict(title="Orders", body="<div id=bar><button>Order %s</button></div><ol></ol>", script="")
SIGNAL = PAGE % dict(title="Signal", body="<div id=bar><button>Waiting</button></div><ol></ol>", script="""
const b=document.querySelector('button');
b.addEventListener('click',()=>{const l=document.createElement('li');l.textContent=b.textContent;
  document.querySelector('ol').append(l)});
window.begin=ms=>setTimeout(()=>{b.textContent='Launch'},ms);
""")

# Runs only on the reader's own connection. `path` is the expected drawing in canvas pixels.
READ = """(path=>{const q=s=>[...document.querySelectorAll(s)];
const out={items:q('ol li').map(e=>e.textContent),fields:Object.fromEntries(q('input').map(e=>[e.getAttribute('aria-label'),e.value])),
trusted:window.trusted};
const c=document.querySelector('canvas');if(!c)return out;
const d=c.getContext('2d').getImageData(0,0,c.width,c.height).data,seen={};let ink=0,stray=0,hit=0;
const segs=path.slice(1).map((p,i)=>[path[i],p]);
const far=(x,y)=>Math.min(1e9,...segs.map(([[a,b],[e,f]])=>{const n=(e-a)**2+(f-b)**2||1;
  const t=Math.max(0,Math.min(1,((x-a)*(e-a)+(y-b)*(f-b))/n));return Math.hypot(x-a-t*(e-a),y-b-t*(f-b))}));
for(let y=0;y<c.height;y++)for(let x=0;x<c.width;x++){const i=4*(y*c.width+x);if(d[i+3]<128)continue;
  ink++;if(!path.length)continue;const k=[d[i],d[i+1],d[i+2]].join();seen[k]=(seen[k]||0)+1;if(far(x,y)>8)stray++}
let total=0;for(const [[a,b],[e,f]] of segs){const n=Math.ceil(Math.hypot(e-a,f-b)/5);for(let s=0;s<=n;s++){
  const X=Math.round(a+(e-a)*s/n),Y=Math.round(b+(f-b)*s/n);total++;let ok=false;
  for(let j=-3;j<=3&&!ok;j++)for(let k=-3;k<=3;k++)if(d[4*((Y+j)*c.width+X+k)+3]>127){ok=true;break}
  hit+=ok}}
const top=Object.entries(seen).sort((a,b)=>b[1]-a[1])[0];
out.ink={pixels:ink,covered:total?hit/total:0,stray:ink?stray/ink:0,colour:top?top[0]:null};return out})(%s)"""


class Unavailable(RuntimeError):
    """This Mac cannot run a real app. Never a product failure."""


class Tab:
    """One DevTools connection to one page."""

    def __init__(self, url: str):
        self.ws = connect(url, max_size=32 << 20, open_timeout=20)
        self.ids = itertools.count(1)

    def call(self, method: str, **params) -> dict:
        number = next(self.ids)
        self.ws.send(json.dumps(dict(id=number, method=method, params=params)))
        deadline = time.monotonic() + 20
        while True:
            reply = json.loads(self.ws.recv(timeout=max(0.01, deadline - time.monotonic())))
            if reply.get("id") == number:
                if "error" in reply:
                    raise RuntimeError(f"{method}: {reply['error'].get('message')}")
                return reply["result"]

    def run(self, script: str):
        reply = self.call("Runtime.evaluate", expression=script, returnByValue=True, awaitPromise=True)
        if "exceptionDetails" in reply:
            raise RuntimeError(f"Page script failed: {reply['exceptionDetails'].get('text')}")
        return reply["result"].get("value")

    def close(self):
        self.ws.close()


class Browser:
    """One installed browser: headless, in a new profile that is deleted on exit."""

    def __init__(self, bundle: str):
        self.bundle = bundle
        self.name, self.binary = APPS[bundle]
        self.process: subprocess.Popen | None = None

    def __enter__(self):
        if not self.binary.is_file():
            raise Unavailable(f"{self.name} is not installed.")
        self.folder = Path(tempfile.mkdtemp(prefix="canopy-paired-"))
        try:
            # Its own process group, so that helpers can be stopped with it. No keys in its environment.
            self.process = subprocess.Popen(
                [str(self.binary), *FLAGS, f"--user-data-dir={self.folder}", "about:blank"],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True, env={"PATH": "/usr/bin:/bin", "HOME": str(self.folder), "TMPDIR": str(self.folder)})
            port_file, deadline = self.folder / "DevToolsActivePort", time.monotonic() + START_S
            while not (port_file.is_file() and port_file.read_text().strip()):
                if self.process.poll() is not None or time.monotonic() > deadline:
                    raise Unavailable(f"{self.name} did not start headless.")
                time.sleep(0.1)
            self.port = int(port_file.read_text().split()[0])
            self.version = self.http("version")["Browser"]
        except BaseException:
            self.__exit__()
            raise
        return self

    def http(self, path: str, method: str = "GET"):
        request = urllib.request.Request(f"http://127.0.0.1:{self.port}/json/{path}", method=method)
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open(request, timeout=20) as reply:
            return json.load(reply)

    def page(self, html: str) -> dict:
        target = self.http("new?about:blank", "PUT")
        tab = Tab(target["webSocketDebuggerUrl"])
        try:
            tab.call("Page.setDocumentContent", frameId=tab.call("Page.getFrameTree")["frameTree"]["frame"]["id"], html=html)
            tab.call("Accessibility.enable")
        finally:
            tab.close()
        return target

    def close_page(self, target: dict):
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        opener.open(f"http://127.0.0.1:{self.port}/json/close/{target['id']}", timeout=20).close()

    def __exit__(self, *_):
        if self.process:
            for sign in (signal.SIGTERM, signal.SIGKILL):
                try:
                    os.killpg(self.process.pid, sign)
                    self.process.wait(10)
                except ProcessLookupError:
                    break
                except (subprocess.TimeoutExpired, PermissionError):
                    continue
            self.process.wait(10)
        for _ in range(20):  # Helpers can still be writing for a moment.
            shutil.rmtree(self.folder, ignore_errors=True)
            if not self.folder.exists():
                break
            time.sleep(0.1)


class Reader:
    """Judges the result. Its own connections, never shared with a product or its client."""

    def __init__(self, targets: dict[str, dict], path=()):
        self.tabs = {bundle: Tab(target["webSocketDebuggerUrl"]) for bundle, target in targets.items()}
        self.path = [list(point) for point in path]

    def read(self) -> dict:
        return {bundle: tab.run(READ % json.dumps(self.path)) for bundle, tab in self.tabs.items()}

    def close(self):
        for tab in self.tabs.values():
            tab.close()


def between(points) -> list[tuple[int, int]]:
    """The path in ten straight steps for each side."""
    path = [tuple(points[0])]
    for (ax, ay), (bx, by) in zip(points, points[1:]):
        path += [(round(ax + (bx - ax) * step / 10), round(ay + (by - ay) * step / 10)) for step in range(1, 11)]
    return path


def drawn_points(args: dict) -> list[tuple[int, ...]]:
    """The points of a Canopy `canvas draw` step."""
    return [tuple(map(int, point.split(","))) for point in args["points"].split(";")]


class RealWorld:
    """What a product's client can see and do. Same calls as world.World."""

    window = 1

    def __init__(self, targets: dict[str, dict], front: str):
        self.tabs = {bundle: Tab(target["webSocketDebuggerUrl"]) for bundle, target in targets.items()}
        self.front = front
        self.app = self  # SimulatedMac reads world.app.window
        self.listed: dict[int, Control] = {}
        self.frames: dict[int, list[int]] = {}
        self.refs: dict[tuple, int] = {}
        self.ledger: list[dict] = []
        self.approved_destinations: set[tuple[str, int]] = set()
        self.picture: bytes | None = None  # The picture the current observation came with.
        self.pointer = (0, 0)
        self.held = False
        for tab in self.tabs.values():
            # Chrome drops this when the connection that asked for it closes.
            tab.call("Emulation.setDeviceMetricsOverride", width=VIEW[0], height=VIEW[1], deviceScaleFactor=1, mobile=False)
            if (size := tab.run("[innerWidth, innerHeight]")) != list(VIEW):
                raise RuntimeError(f"The page is {size}, so frames and control positions would not match.")

    @property
    def tab(self) -> Tab:
        return self.tabs[self.front]

    def close(self):
        for tab in self.tabs.values():
            tab.close()

    # What it can see

    def scan(self) -> list[tuple[Control, list[int]]]:
        found = []
        for node in self.tab.call("Accessibility.getFullAXTree")["nodes"]:
            role = ROLES.get((node.get("role") or {}).get("value"))
            if node.get("ignored") or not role or "backendDOMNodeId" not in node:
                continue
            facts = {p["name"]: p["value"].get("value") for p in node.get("properties", ())}
            try:
                quad = self.tab.call("DOM.getBoxModel", backendNodeId=node["backendDOMNodeId"])["model"]["border"]
            except RuntimeError:
                continue  # Gone or not shown since the tree was read.
            frame = [round(quad[0]), round(quad[1]), round(quad[4] - quad[0]), round(quad[5] - quad[1])]
            control = Control(f"{node['backendDOMNodeId']}", role, (node.get("name") or {}).get("value", ""),
                              focused=facts.get("focused") is True, enabled=facts.get("disabled") is not True)
            control.facts = {"value": str((node.get("value") or {}).get("value", ""))}
            found.append((control, frame))
        return found

    def state(self) -> dict:
        return {}  # The result is judged by Reader, never by the client.

    def digest(self) -> str:
        return json.dumps([self.front, [(c.key, c.label, c.enabled, c.facts, f) for c, f in self.scan()]])

    def observe(self) -> dict:
        self.listed, self.frames, elements = {}, {}, []
        rows = self.scan()
        for control, frame in rows:
            ref = self.refs.setdefault((self.front, control.key), len(self.refs) + 1)
            self.listed[ref], self.frames[ref] = control, frame
            element = dict(ref=ref, role=control.role, label=control.label, frame=frame, enabled=control.enabled,
                           focused=control.focused, secure=False)
            if control.role == "AXTextField":
                element["value"] = control.facts["value"][:96]
            elements.append(element)
        self.last = json.dumps([self.front, [(c.key, c.label, c.enabled, c.facts, f) for c, f in rows]])
        return dict(active_app=self.front, elements=elements, scan_status="complete", window_id=self.window,
                    scope_id=str(uuid.uuid5(uuid.NAMESPACE_OID, f"{self.front}:{self.window}")),
                    window_shared=True, screen_authorized=True)

    def screenshot(self) -> bytes:
        return base64.b64decode(self.tab.call("Page.captureScreenshot", format="jpeg", quality=70)["data"])

    def measure(self) -> tuple[list[float], float]:
        """The window's real bounds in points and its scale, read from the page."""
        x, y, width, height, scale = self.tab.run("[0, 0, innerWidth, innerHeight, devicePixelRatio]")
        return [x, y, width, height], scale

    def on_canvas(self, points) -> bool:
        """Every point of the path hits one and the same canvas and nothing that covers it."""
        return self.tab.run("(ps=>{const at=p=>document.elementFromPoint(...p),c=at(ps[0]);"
                            f"return c?.tagName=='CANVAS'&&ps.every(p=>at(p)==c)}})({json.dumps(between(points))})")

    def canvas(self) -> list[int]:
        return self.tab.run("(r=>[r.left,r.top].map(Math.round))(document.querySelector('canvas').getBoundingClientRect())")

    def shift_layout(self):
        self.tab.run("window.shift()")

    # What it can do

    def paint(self):
        """Let the app handle the input and draw before anyone looks at the result."""
        self.tab.run("new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(()=>r(1))))")

    def mouse(self, kind: str, x: int, y: int, clicks: int = 1):
        down = kind != "mouseReleased" and (self.held or kind == "mousePressed")
        self.tab.call("Input.dispatchMouseEvent", type=kind, x=x, y=y, buttons=int(down),
                      button="left" if down or kind == "mouseReleased" else "none", clickCount=clicks)
        self.pointer = x, y
        self.held = down

    def click(self, x: int, y: int):
        self.mouse("mouseMoved", x, y)
        self.mouse("mousePressed", x, y)
        self.mouse("mouseReleased", x, y)
        self.paint()

    def path(self, points):
        """Press at the first point, move through the others and release."""
        self.mouse("mouseMoved", *points[0])
        self.mouse("mousePressed", *points[0])
        for point in between(points)[1:]:
            self.mouse("mouseMoved", *point)
        self.mouse("mouseReleased", *points[-1])
        self.paint()

    def current(self, ref) -> tuple[Control, list[int]]:
        """Both real clients read a control again and refuse it when it changed or moved."""
        listed = self.listed.get(ref)
        now = next(((c, f) for c, f in self.scan() if listed and c.key == listed.key), None)
        if now is None or (now[0].role, now[0].label, now[1]) != (listed.role, listed.label, self.frames[ref]):
            raise Refused("Control moved")
        if not now[0].enabled:
            raise Refused("Stale, disabled or ambiguous AX reference")
        return now

    def press(self, ref) -> bool:
        _, (x, y, w, h) = self.current(ref)
        before = self.tab.run("document.documentElement.outerHTML")
        self.click(x + w // 2, y + h // 2)
        return self.tab.run("document.documentElement.outerHTML") != before

    def write(self, ref, text: str, replace: bool) -> str:
        control, (x, y, w, h) = self.current(ref)
        if control.role != "AXTextField":
            raise Refused("This field cannot be edited.")
        self.click(x + w // 2, y + h // 2)
        if replace:
            self.tab.run("document.activeElement.select()")
        self.tab.call("Input.insertText", text=text)
        self.paint()
        return self.tab.run("document.activeElement.value")

    # The Mac's side for Canopy

    def risk(self, command: dict) -> str:
        """Sources/CanopyBrainClient/ActionRisk.swift, drivePress: page controls always ask in Drive.
        Text asks too, until one edit in the same window was approved and proven."""
        if command["kind"] in ("type", "ax_set"):
            field = self.listed.get(command.get("element"))
            if (self.front, self.window) in self.approved_destinations and not (field and field.facts["value"]):
                return "run"
            return "ask"
        # ActionRisk.canvas asks for every drawing too.
        return "run" if command["kind"] in ("open", "focus", "scroll") else "ask"

    def apply(self, command: dict) -> Effect:
        kind, args, ref = command["kind"], command["args"], command.get("element")
        if kind == "open":
            bundle = BUNDLES.get(args["target"].casefold())
            if bundle not in self.tabs:
                raise Refused("Application is not installed.", retryable=False)
            changed, self.front = self.front != bundle, bundle
            return Effect("Foreground app verified", verified=True, changed=changed)
        if kind in ("ax_press", "click") and ref is not None:
            changed = self.press(ref)
            return Effect("Pressed the control once. " + (
                "The app changed. The result is not verified." if changed else "No visible change."), changed=changed)
        if kind == "ax_set":
            matched = self.write(ref, args["value"], replace=True) == args["value"]
            return Effect("AX field value matched" if matched else "Sent. The result is not verified.", verified=matched)
        if kind == "canvas" and args["canvas_op"] == "draw" and not args.get("modifiers"):
            # ManipulationDispatch.swift looks again after the approval and never claims to have seen the drawing.
            points = drawn_points(args)
            if self.picture is None or self.screenshot() != self.picture:
                raise Refused("Window image changed.")
            if not self.on_canvas(points):
                raise Refused("Gesture leaves the unobscured canvas.", retryable=False)
            self.path(points)
            return Effect("Canvas drawing dispatched", changed=False)
        raise Refused(f"Unsupported step: {kind}", retryable=False)


def front_pid() -> int | None:
    """The app the person is using, from the system. Read only."""
    try:
        front = subprocess.run(["/usr/bin/lsappinfo", "front"], capture_output=True, text=True, timeout=5).stdout.strip()
        info = subprocess.run(["/usr/bin/lsappinfo", "info", "-only", "pid", front], capture_output=True, text=True,
                              timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    found = re.search(r'\bpid"?\s*=\s*"?(\d+)', info)  # `"pid"=12`, or `pid = 12 …` in the long form it sometimes prints.
    return int(found[1]) if found else None
