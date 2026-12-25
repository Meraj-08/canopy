"""Run the existing macOS release probes and summarize their offline evidence."""
import argparse
import json
from pathlib import Path
import platform
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parent
CHECKS = {
    "installer": ("install-test.sh",),
    "clean_install_and_upgrade": ("bundle-install-upgrade-test.sh", "--with-swift-probe"),
    "bundle": ("bundle-test.sh",),
    "checksum_and_dmg": ("dmg-test.sh",),
    "signing_and_notary_sequence": ("release-signing-test.sh",),
}


def run_check(command):
    try:
        process = subprocess.run([str(ROOT / command[0]), *command[1:]], cwd=ROOT.parent,
                                 capture_output=True, text=True, check=False)
    except OSError as error:
        return dict(status="failed", reason=str(error))
    output = process.stdout + process.stderr
    skips = [line for line in output.splitlines() if re.match(r"^(\[SKIP\]|Skipping\b)", line)]
    if output:
        print(output, file=sys.stderr, end="")
    status = "failed" if process.returncode else "partial" if skips else "passed"
    return dict(status=status, exit_code=process.returncode, skipped=skips)


def report():
    on_macos = platform.system() == "Darwin"
    checks = {}
    for name, command in CHECKS.items():
        checks[name] = run_check(command) if on_macos else dict(status="skipped", reason="Requires macOS")
    ready = all(check["status"] == "passed" for check in checks.values())
    checks["developer_id_and_apple_notarization"] = dict(
        status="skipped", reason="Requires release signing credentials and Apple notarization service")
    return dict(offline_ready=ready, checks=checks)


def main():
    argparse.ArgumentParser(description=__doc__).parse_args()
    result = report()
    print(json.dumps(result, indent=2))
    return int(not result["offline_ready"])


if __name__ == "__main__":
    raise SystemExit(main())
