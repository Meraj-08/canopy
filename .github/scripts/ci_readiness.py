"""Report build evidence from the current workflow's job results."""
import argparse
import json
import os

from ci_scope import safe_macos_filter

# Workflow job IDs, including the scope job. Missing jobs stay in the report.
JOBS = ("changes", "python-brain", "rust-ubuntu", "rust-windows", "macos-swift6")


def report(needs):
    rows = []
    for name in JOBS:
        job = needs.get(name, {})
        result = job.get("result", "missing")
        coverage = "none"
        if result == "success":
            if name == "macos-swift6":
                outputs = needs.get("changes", {}).get("outputs", {})
                if safe_macos_filter(outputs.get("macos_filter", "")):
                    coverage = "bridge-only"
                else:
                    protocol = outputs.get("macos_protocol") != "false"
                    installer = outputs.get("macos_installer") != "false"
                    if protocol and installer:
                        coverage = "full"
                    else:
                        stages = ["swift-tests", "product-build"]
                        if protocol:
                            stages.append("protocol")
                        if installer:
                            stages.append("installer")
                        coverage = "+".join(stages)
            else:
                coverage = "full"
        rows.append(dict(job=name, result=result, coverage=coverage))
    return dict(ready=all(row["coverage"] == "full" for row in rows), jobs=rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--markdown", action="store_true")
    args = parser.parse_args()
    # Do not print job outputs. Only the Swift filter's presence is consulted.
    result = report(json.loads(os.environ.get("CANOPY_CI_NEEDS", "{}")))
    if args.markdown:
        print("## Build readiness\n")
        print("| Job | Result | Coverage |\n| --- | --- | --- |")
        for row in result["jobs"]:
            print(f"| {row['job']} | {row['result']} | {row['coverage']} |")
        print("\nFull build coverage confirmed." if result["ready"]
              else "\nFull build coverage is unverified.")
    else:
        print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
