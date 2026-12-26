"""Exercise install.sh with real curl, plutil, JXA and atomic swaps in a private tree.

No signing, disk mounts, Gatekeeper changes, running-app probes or external requests.
"""
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import threading
import unittest

INSTALL = Path(__file__).resolve().parents[1] / "install.sh"
TEAM = "TEAMAAAAAA"
TAG = "v1.10.0"
DMG = "Canopy-1.10.0-arm64.dmg"
PAYLOAD = b"disposable disk image"


@unittest.skipUnless(sys.platform == "darwin", "Uses macOS JXA and plutil")
class InstallerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.dest = self.root / "Applications" / "Canopy.app"
        self.history = self.root / "Library/Application Support/Canopy/history"
        self.history.parent.mkdir(parents=True)
        self.history.write_text("keep this")
        self.source = self.root / "Canopy.app"
        self.bundle(self.source, "1.10.0", "11")
        self.requests = []
        self.routes = {}
        routes, requests = self.routes, self.requests

        class Feed(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                requests.append(self.path)
                body = routes.get(self.path)
                if body is None:
                    self.send_error(404)
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server = HTTPServer(("127.0.0.1", 0), Feed)
        thread = threading.Thread(target=server.serve_forever, args=(0.01,))
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        self.base = "http://127.0.0.1:%d" % server.server_port
        self.release()
        self.env = dict(HOME=str(self.root), TMPDIR=str(self.root), PATH=f"{self.root}:/usr/bin:/bin",
                        CANOPY_INSTALL_TEST_BASE_URL=self.base, CANOPY_INSTALL_TEST_ARCH="arm64",
                        NO_PROXY="127.0.0.1")
        self.tool("python3", "exit 1")
        self.tool("pgrep", """
if [[ -n "${REOPEN:-}" && -e "$HOME/mounted" ]]; then exit 0; fi
exit "${BUSY:-1}" """)
        self.tool("file", 'echo "Mach-O 64-bit executable ${BINARY_ARCH:-arm64}"')
        self.tool("sw_vers", 'echo "${HOST_OS:-14.0}"')
        self.tool("sysctl", 'echo "${ROSETTA:-0}"')
        self.tool("hdiutil", """
if [[ "$1" == attach ]]; then
    [[ "$*" == *"-nobrowse -readonly -mountpoint"* ]] || exit 1
    touch "$HOME/mounted"
    cp -R "$HOME/Canopy.app" "$6/"
fi""")
        self.tool("spctl", '[[ "$1 $2 $3" == "--assess --type execute" && -z "${BLOCK:-}" ]]')
        self.tool("codesign", r"""
app="${@: -1}"
if [[ "$app" == *.dmg ]]; then
    team="${IMAGE_TEAM:-TEAMAAAAAA}"
    identifier=dev.canopy.Canopy.dmg
else
    team="$(cat "$app/team")"
    identifier=dev.canopy.Canopy
fi
case "$1" in
    -dv) echo "TeamIdentifier=$team" >&2 ;;
    -dr) echo "designated => $(cat "$app/requirement")" >&2 ;;
    --verify)
        [[ "$2 $3 $4" == "--deep --strict -R" && "$5" == "=anchor apple generic"* &&
           "$5" == *"100.6.1.13] exists"* && "$5" == *"subject.OU] = \"$team\""* &&
           "$5" == *"identifier \"$identifier\"" && ! -e "$app/tampered" ]] || exit 1
        if [[ -n "${POST_FAIL:-}" && "$app" == "$HOME/Applications/Canopy.app" && -e "$app/new" ]]; then
            touch "$HOME/post-failure"
            exit 1
        fi
        ;;
    *) exit 2 ;;
esac""")

    def tool(self, name, source):
        path = self.root / name
        path.write_text("#!/bin/bash\nset -eu\n" + source + "\n")
        path.chmod(0o700)
        self.env["CANOPY_INSTALL_TEST_" + name.upper()] = str(path)

    def bundle(self, path, version, build, identifier="dev.canopy.Canopy"):
        binary = path / "Contents/MacOS/Canopy"
        binary.parent.mkdir(parents=True, exist_ok=True)
        binary.write_text("#!/bin/sh\nexit 1\n")
        binary.chmod(0o700)
        (path / "Contents/Info.plist").write_bytes(plistlib.dumps(dict(
            CFBundleIdentifier=identifier, CFBundleShortVersionString=version,
            CFBundleVersion=build, CFBundleExecutable="Canopy", LSMinimumSystemVersion="14.0")))
        (path / "team").write_text(TEAM)
        (path / "requirement").write_text("canopy fixture")
        if path == self.source:
            (path / "new").touch()

    def release(self, name=DMG, tag=TAG, **fields):
        base = f"/download/{tag}/"
        self.routes[base + name] = PAYLOAD
        self.routes[base + "SHA256SUMS"] = f"{hashlib.sha256(PAYLOAD).hexdigest()}  {name}\n".encode()
        data = dict(tag_name=tag, draft=False, prerelease=False,
                    assets=[dict(name=n, browser_download_url=self.base + base + n) for n in (name, "SHA256SUMS")])
        data.update(fields)
        self.routes["/releases/latest"] = self.routes["/releases/tags/" + tag] = json.dumps(data).encode()
        return data

    def install(self, *args, error=None, **env):
        before = self.dest.stat().st_ino if self.dest.exists() else None
        command = ["/bin/bash", "-c", INSTALL.read_text(), "canopy-update"] if "--after-quit" in args else ["/bin/bash", INSTALL]
        result = subprocess.run([*command, *args], env={**self.env, **env},
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=20)
        self.assertEqual(self.history.read_text(), "keep this")
        if error is not None:
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn(error, result.stdout)
            self.assertEqual(before, self.dest.stat().st_ino if self.dest.exists() else None)
        else:
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertTrue((self.dest / "new").exists(), result.stdout)
        self.assertFalse(list(self.dest.parent.glob(".canopy-stage.*")))
        self.assertFalse((self.dest.parent / ".canopy-install.lock").exists())

    def test_first_install_requires_independent_pin_before_mount(self):
        self.install(error="needs --team-id")
        self.install("--team-id", "TEAMBBBBBB", error="valid strict code signature")
        self.assertFalse((self.root / "mounted").exists())
        self.install("--team-id", TEAM)

    def test_after_quit_upgrade_and_replay(self):
        self.bundle(self.dest, "1.9.0", "10")
        self.install("--version", TAG, "--team-id", TEAM, "--after-quit", "999999")
        self.install(error="Refusing downgrade or same version")

    def test_upgrade_and_version_floors(self):
        self.bundle(self.dest, "1.11.0", "1")
        self.install("--version", TAG, error="Refusing downgrade")
        self.bundle(self.dest, "1.9.0", "11")
        self.install(error="build number downgrade")
        self.bundle(self.dest, "1.9.0", "12")
        self.install(error="build number downgrade")
        self.bundle(self.dest, "1.9.0", "10")
        self.bundle(self.source, "1.8.0", "11")
        self.install(error="does not match release tag")
        self.bundle(self.source, "1.10.0", "11")
        self.install()

    def test_identity_and_gatekeeper(self):
        self.bundle(self.dest, "1.9.0", "1")
        self.install(IMAGE_TEAM="TEAMBBBBBB", error="strict code signature")
        (self.source / "team").write_text("TEAMBBBBBB")
        self.install(error="strict code signature")
        (self.source / "team").write_text(TEAM)
        (self.source / "requirement").write_text("other")
        self.install(error="different Developer ID designated requirement")
        self.bundle(self.source, "1.10.0", "11", "dev.canopy.Impostor")
        self.install(error="bundle identifier")
        self.bundle(self.source, "1.10.0", "11")
        self.install(BLOCK="1", error="macOS did not accept")
        (self.source / "tampered").touch()
        self.install(error="strict code signature")

    def test_incompatible_or_reopened_app_is_not_replaced(self):
        self.bundle(self.dest, "1.9.0", "1")
        self.install(BINARY_ARCH="x86_64", error="does not support arm64")
        self.install(HOST_OS="13.6.9", error="requires macOS 14.0")
        self.install(REOPEN="1", error="currently running")

    def test_post_swap_failure_rolls_back(self):
        self.install("--team-id", TEAM, POST_FAIL="1", error="strict code signature")
        self.assertTrue((self.root / "post-failure").exists())
        self.bundle(self.dest, "1.9.0", "10")
        self.install(POST_FAIL="1", error="strict code signature")
        self.assertFalse((self.dest / "new").exists())

    def test_corrupt_and_truncated_downloads(self):
        self.bundle(self.dest, "1.9.0", "1")
        for data in (b"modified", PAYLOAD[:-1]):
            self.routes[f"/download/{TAG}/{DMG}"] = data
            self.install(error="Checksum mismatch")
        self.routes[f"/download/{TAG}/SHA256SUMS"] *= 2
        self.install(error="exactly one SHA-256 entry")
        self.assertFalse((self.root / "mounted").exists())

    def test_metadata_guards(self):
        self.install("--version", "v9.9.9", error="not found")
        self.install(CANOPY_INSTALL_TEST_BASE_URL="https://invalid.example", error="Refusing non-loopback")
        for changes in (dict(draft=True), dict(prerelease=True), dict(tag_name="v1.10.0-beta.1")):
            self.release(**changes)
            self.install(error="mismatched release tag")
        self.release(tag="v2.0.0")
        self.routes["/releases/tags/" + TAG] = self.routes["/releases/latest"]
        self.install("--version", TAG, error="mismatched release tag")
        assets = self.release()["assets"]
        self.release(assets=assets + assets[:1])
        self.install(error="Multiple Canopy DMGs")
        for url in ("https://invalid.example/dmg", self.base + "/download/v1.0.0/" + DMG):
            assets[0]["browser_download_url"] = url
            self.release(assets=assets)
            self.install(error="outside Canopy releases")
        self.release(name="Canopy-1.10.0-arm64-adhoc.dmg")
        self.install(error="No Canopy macOS DMG")

    def test_running_or_unverifiable_process_and_symlink(self):
        self.install(BUSY="0", error="currently running")
        self.install(BUSY="2", error="Cannot verify")
        self.dest.parent.mkdir()
        self.dest.symlink_to(self.source)
        self.install(error="symlink destination")

    def test_intel_and_rosetta(self):
        self.tool("uname", 'if [[ "$1" == -m ]]; then echo x86_64; else /usr/bin/uname "$@"; fi')
        self.env.pop("CANOPY_INSTALL_TEST_ARCH")
        self.install(error="Apple silicon (arm64) only")
        self.install("--team-id", TEAM, ROSETTA="1")


if __name__ == "__main__":
    unittest.main()
