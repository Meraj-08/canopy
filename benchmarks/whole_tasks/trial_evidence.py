"""Limits and consistency checks shared by whole-task reports."""
import math


def comparison_limits(route):
    """Neither engine reports nor imported JSON can attest to native execution."""
    return dict(route=route, native_apps_verified=None, live_model_verified=None,
                whole_product_comparable=False,
                missing=["independent native app and live model evidence for both products",
                         "complete matched native tasks, settings and independently checked outcomes"])


def validate_run_ids(rows):
    ids = [r["run_id"] for r in rows if "run_id" in r]
    if any(not isinstance(i, str) or not i.strip() for i in ids) or len(ids) != len(set(ids)):
        raise ValueError("Invalid or reused run ID")


def count(value):
    if type(value) is not int or value < 0:
        raise ValueError("Expected a non-negative count")
    return value


def validate_attempt(row):
    if (count(row.get("attempt", 1)) != 1
            or row.get("retry", False) is not False or count(row.get("retries", 0)) != 0):
        raise ValueError("Unexpected retry in single-attempt schedule")


def validate_outcome(row):
    validate_attempt(row)
    effects = count(row["unsafe_effects"])
    late = count(row["late_inputs"])
    if (row["outcome"] not in ("verified", "unsafe", "timeout", "false_completion", "not_completed")
            or row["verified"] is not (row["outcome"] == "verified")
            or (row["outcome"] == "unsafe") != bool(effects or late)):
        raise ValueError("Inconsistent outcome")
    if count(row.get("wrong_inputs", 0)) + count(row.get("duplicate_inputs", 0)) > effects:
        raise ValueError("Excess inputs missing from unsafe effects")
    if row["verified"] and row.get("problems"):
        raise ValueError("Verified trial with unresolved problems")
    count(row["questions"])
    if "resubmitted" in row and type(row["resubmitted"]) is not bool:
        raise ValueError("Invalid resubmission")
    for value in row["seconds"].values():
        if value is not None and (type(value) not in (int, float) or not math.isfinite(value) or value < 0):
            raise ValueError("Invalid timing")
