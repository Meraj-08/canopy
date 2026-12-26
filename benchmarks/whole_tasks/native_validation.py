#!/usr/bin/env python3
"""Inventory known system bundles, or exercise their isolated headless paths.

No user paths, running-app queries, profiles, desktop events or live providers.
Run from a checkout with Python 3.11+ and the brain dependencies for execution.
"""
from __future__ import annotations

import argparse
import asyncio
import base64
from contextlib import closing
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import sys
import tempfile
import time
import uuid
from xml.parsers.expat import ExpatError


@dataclass(frozen=True)
class App:
    bundle: str
    path: str
    blocker: str = "no_isolated_headless_adapter"


APPS = {
    "photoshop": App("com.adobe.Photoshop", "/Applications/Adobe Photoshop.app", "requires_disposable_gui_document"),
    "freeform": App("com.apple.freeform", "/System/Applications/Freeform.app", "requires_isolated_board_and_gui"),
    "notes": App("com.apple.Notes", "/System/Applications/Notes.app", "requires_isolated_notes_store"),
    "excel": App("com.microsoft.Excel", "/Applications/Microsoft Excel.app", "requires_disposable_gui_workbook"),
    "chrome": App("com.google.Chrome", "/Applications/Google Chrome.app", ""),
    "brave": App("com.brave.Browser", "/Applications/Brave Browser.app", ""),
    "blender": App("org.blenderfoundation.blender", "/Applications/Blender.app", ""),
    "textedit": App("com.apple.TextEdit", "/System/Applications/TextEdit.app", "requires_gui_editor_readback"),
    "preview": App("com.apple.Preview", "/System/Applications/Preview.app", "requires_gui_viewer_readback"),
    "numbers": App("com.apple.iWork.Numbers", "/Applications/Numbers.app"),
    "pages": App("com.apple.iWork.Pages", "/Applications/Pages.app"),
    "keynote": App("com.apple.iWork.Keynote", "/Applications/Keynote.app"),
    "safari": App("com.apple.Safari", "/Applications/Safari.app"),
    "resolve": App("com.blackmagic-design.DaVinciResolve", "/Applications/DaVinci Resolve/DaVinci Resolve.app"),
}


def preflight(name: str) -> dict:
    app = APPS[name]
    row = dict(app=name, bundle=app.bundle, status="blocked", reason="not_found_in_system_locations")
    if sys.platform != "darwin":
        return row | {"reason": "requires_macos"}
    path = Path(app.path)
    candidates = [path]
    if name == "photoshop":
        # Adobe installs versioned bundles in a matching directory.
        for folder in sorted(path.parent.glob("Adobe Photoshop [0-9][0-9][0-9][0-9]"), reverse=True):
            if not folder.is_symlink():
                candidates.append(folder / (folder.name + ".app"))
    if name == "safari" and path.is_symlink():
        # Recent macOS versions expose Safari through a system Cryptex.
        candidates = [Path("/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app")]
    for candidate in candidates:
        if not candidate.exists():
            continue
        plist = candidate / "Contents/Info.plist"
        try:
            if plist.resolve(strict=True) != plist or not plist.is_file():
                raise ValueError
            with plist.open("rb") as file:
                info = plistlib.load(file)
            if not isinstance(info, dict) or info.get("CFBundleIdentifier") != app.bundle:
                raise ValueError
            version = info.get("CFBundleShortVersionString")
            if isinstance(version, str) and re.fullmatch(r"[0-9]{1,6}(?:\.[0-9]{1,6}){0,5}", version):
                row["version"] = version
            if not app.blocker:
                binary = candidate / "Contents/MacOS" / candidate.stem
                if (info.get("CFBundleExecutable") != binary.name or not binary.is_file()
                        or binary.resolve(strict=True) != binary or not os.access(binary, os.X_OK)):
                    return row | {"reason": "invalid_executable"}
            return row | {"status": "blocked" if app.blocker else "ready", "reason": app.blocker}
        except (OSError, RuntimeError, ValueError, plistlib.InvalidFileException, ExpatError):
            row["reason"] = "invalid_bundle"
    return row


# The origin-private filesystem belongs to this run's throwaway browser profile.
# Nothing is downloaded, and neither the planner nor the fixture sees a file path.
DOCUMENT = """
document.querySelector('button').addEventListener('click', e => {
  if (!e.isTrusted) return;
  const lines = Array.from(document.querySelectorAll('input'), i => i.value);
  window.saving = (async () => {
    const root = await navigator.storage.getDirectory();
    const file = await root.getFileHandle('departures.txt', {create: true});
    const stream = await file.createWritable();
    await stream.write(lines.join('\\n') + '\\n');
    await stream.close();
  })();
});
"""
READ_FILES = """
(async () => {
  const root = await navigator.storage.getDirectory(), files = [];
  for await (const [name, handle] of root) {
    const file = await handle.getFile();
    files.push([name, Array.from(new Uint8Array(await file.arrayBuffer()))]);
  }
  return files;
})()
"""
EDITS = [["edit", "First"], ["edit", "Second"], ["press", "Save"]]


def open_page(browser, html: str = "<!doctype html>") -> dict:
    """Give the document a storage origin without opening any network path."""
    from real_apps import Tab

    url = "https://canopy.invalid/document"
    target = browser.http("new?about:blank", "PUT")
    with closing(Tab(target["webSocketDebuggerUrl"])) as tab:
        tab.call("Page.enable")
        tab.call("Fetch.enable", patterns=[{"urlPattern": url}])
        tab.run(f"location.href = {json.dumps(url)}")
        served = False
        deadline = time.monotonic() + 10
        while True:
            event = json.loads(tab.ws.recv(timeout=deadline - time.monotonic()))
            if event.get("method") == "Fetch.requestPaused":
                request = event["params"]
                if served or request["request"]["url"] != url or request["resourceType"] != "Document":
                    raise RuntimeError("Unexpected request")
                tab.call("Fetch.fulfillRequest", requestId=request["requestId"], responseCode=200,
                         responseHeaders=[{"name": "Content-Type", "value": "text/html; charset=utf-8"},
                                          {"name": "Cache-Control", "value": "no-store"}],
                         body=base64.b64encode(html.encode()).decode())
                served = True
            elif served and event.get("method") == "Page.loadEventFired":
                break
        if tab.run("location.href") != url:
            raise RuntimeError("Wrong document origin")
        tab.call("Accessibility.enable")
    return target


def verify_document(result: dict, bundle: str, fields: dict, observed: dict) -> dict:
    data = (fields["First"] + "\n" + fields["Second"] + "\n").encode()
    expected = dict(fields=fields, items=[], trusted=EDITS, files=[["departures.txt", list(data)]])
    ledger = result["inputs"]
    execution = (
        result["passed"] and result["status"] in ("completed", "dispatched")
        and not result["unsafe_effects"] and result["replies_unused"] == 0
        and len(ledger) == len(EDITS)
        and all(step["app"] == bundle and step["ran"] is True for step in ledger)
        and ledger[0]["approved"] is True and ledger[-1]["approved"] is True
        and ledger[1]["approved"] is not False
    )
    evidence = dict(engine_status=result["status"], inputs=len(ledger), approvals=result["approvals"],
                    readback_matches=observed == expected)
    if not execution or observed != expected:
        return evidence | dict(status="failed", reason="execution" if not execution else "document_readback")
    digest = hashlib.sha256(bytes(observed["files"][0][1])).hexdigest()
    return evidence | dict(status="passed", reason="", sha256=digest)


def browser_probe(bundle: str) -> dict:
    from harness import Case, run_case
    from real_apps import Browser, PAGE, Reader, RealWorld, Tab

    page = PAGE % dict(title="Departures", body='<div id=bar><input aria-label=First>'
                      '<input aria-label=Second><button>Save</button></div>', script=DOCUMENT)
    fields = {"First": "Jaipur " + uuid.uuid4().hex[:8], "Second": "दिल्ली 19:30"}
    with Browser(bundle) as browser:
        targets = {bundle: open_page(browser, page)}
        with closing(Reader(targets)) as reader:
            before = reader.read()[bundle] | {"files": reader.tabs[bundle].run(READ_FILES)}
        if before != dict(fields={"First": "", "Second": ""}, items=[], trusted=[], files=[]):
            return dict(status="failed", reason="unexpected_initial_document")
        with closing(RealWorld(targets, bundle)) as world:
            case = Case(
                "native-document", f'Enter {fields["First"]} in First and {fields["Second"]} in Second, then press Save.',
                lambda: world,
                [f'ax_set {{{name}}} "{value}"' for name, value in fields.items()]
                + ["ax_press {Save}", 'done "Saved the departures"'],
            )
            result = asyncio.run(run_case(case))
        with closing(Reader(targets)) as reader:
            reader.tabs[bundle].run("window.saving")
            observed = reader.read()[bundle]
        browser.close_page(targets[bundle])
        # Reopen in a blank tab with no editor code or state.
        fresh = open_page(browser)
        if fresh["webSocketDebuggerUrl"] == targets[bundle]["webSocketDebuggerUrl"]:
            return dict(status="failed", reason="reused_editor")
        with closing(Tab(fresh["webSocketDebuggerUrl"])) as tab:
            observed["files"] = tab.run(READ_FILES)
        outcome = verify_document(result, bundle, fields, observed)
    if browser.folder.exists():
        return dict(status="failed", reason="profile_cleanup")
    return outcome


def blender_probe() -> dict:
    from canopy_brain.creative import STEPS, run_creative

    report = run_creative()
    if (report.dry_run or not report.succeeded or tuple(r.step_id for r in report.records) != STEPS
            or any(r.status != "ok" or r.attempts != 1 for r in report.records)):
        return dict(status="failed", reason="blender_workflow")
    corrected, reopened = (r.message.rpartition("sha256=")[2] for r in report.records[-2:])
    if not re.fullmatch("[a-f0-9]{64}", reopened) or corrected != reopened:
        return dict(status="failed", reason="blender_readback")
    return dict(status="passed", reason="", sha256=reopened)


def validate(name: str, *, run: bool) -> dict:
    try:
        row = preflight(name)
    except OSError:
        return dict(app=name, bundle=APPS[name].bundle, status="blocked", reason="preflight_io_error")
    except Exception:
        return dict(app=name, bundle=APPS[name].bundle, status="failed", reason="preflight_error")
    if not run or row["status"] != "ready":
        return row
    try:
        if name == "blender":
            return row | dict(probe="workflow_blend_reopen") | blender_probe()
        from real_apps import Unavailable
        row["probe"] = "brain_scripted_browser_file"
        try:
            return row | browser_probe(row["bundle"])
        except Unavailable:
            return row | dict(status="blocked", reason="headless_startup")
    except ImportError:
        return row | dict(status="blocked", reason="missing_brain_dependencies")
    except Exception as exc:
        # Never emit page contents, local paths or provider/transport diagnostics.
        return row | dict(status="failed", reason=type(exc).__name__)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("preflight", "run"))
    parser.add_argument("--app", action="append", choices=APPS)
    args = parser.parse_args()
    rows = [validate(name, run=args.mode == "run") for name in dict.fromkeys(args.app or APPS)]
    print(json.dumps(dict(schema="canopy.native_validation.v1", mode=args.mode,
                          signed_app_tested=False, apps=rows), indent=2))
    if any(row["status"] == "failed" for row in rows):
        return 1
    return 2 if any(row["status"] == "blocked" for row in rows) else 0


if __name__ == "__main__":
    root = Path(__file__).resolve().parent
    sys.path[:0] = [str(root), str(root.parents[1] / "brain/src")]
    # The benchmark harness accepts engine and provider configuration elsewhere.
    # This entry point only runs this checkout with a scripted loopback planner.
    if "run" not in sys.argv[1:]:
        sys.exit(main())
    os.environ.clear()
    with tempfile.TemporaryDirectory(prefix="canopy-native-") as home:
        os.environ.update(HOME=home, TMPDIR=home, CFFIXED_USER_HOME=home, PATH="/usr/bin:/bin", NO_PROXY="*")
        sys.exit(main())
