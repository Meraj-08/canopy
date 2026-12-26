"""Offline, aggregate-only performance and model usage report."""
import argparse
import hashlib
import json
import math
import sys
from decimal import Decimal
from pathlib import Path

# Import the standalone module without initializing optional Brain network clients.
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "brain/src/canopy_brain"))
from telemetry import TelemetryRecorder, percentile

FIELDS = ("ordinary_input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens")


def require(condition):
    if not condition:
        raise ValueError("Invalid evidence")


def unique(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs))
    return result


def read(path):
    return json.loads(path.read_text(encoding="utf8"), object_pairs_hook=unique, parse_float=Decimal)


def usage_report(ids, source, usage, rates):
    require(isinstance(rates, dict))
    for prices in rates.values():
        require(isinstance(prices, dict) and prices.keys() <= set(FIELDS))
        for price in prices.values():
            require(type(price) in (int, Decimal) and 0 <= price and math.isfinite(price))

    attempts = {}
    if usage is not None:
        require(usage["source"] == source and usage["basis"] == "provider_reported")
        attempts = usage["attempts"]
        require(isinstance(attempts, dict) and attempts.keys() <= set(ids))
        require(len(set(ids)) == len(ids) and all(isinstance(i, str) and i for i in ids))

    totals = dict.fromkeys(FIELDS, 0)
    seen = set()
    cost = Decimal(0)
    known = priced = complete = no_calls = 0
    for calls in attempts.values():
        require(isinstance(calls, list))
        no_calls += not calls
        before = known
        for call in calls:
            key = call["call_id"]
            require(isinstance(key, str) and key and key not in seen)
            seen.add(key)
            counts = call["usage"]
            if counts is None:
                continue
            require(isinstance(counts, dict) and counts.keys() == set(FIELDS))
            require(all(type(n) is int and n >= 0 for n in counts.values()))
            known += 1
            for field in FIELDS:
                totals[field] += counts[field]
            prices = rates.get(call["model"], {})
            if all(field in prices for field in FIELDS if counts[field]):
                priced += 1
                cost += sum(counts[field] * Decimal(rate) for field, rate in prices.items())
        complete += known - before == len(calls)

    full = bool(ids) and complete == len(ids)
    usd = format(cost / 1_000_000, "f")
    return dict(complete_attempts=complete, missing_attempts=len(ids) - complete,
                explicit_no_call_attempts=no_calls, reported_calls=known,
                missing_usage_calls=len(seen) - known, priced_calls=priced,
                observed_tokens=totals if known or no_calls else None,
                total_tokens=sum(totals.values()) if full else None,
                priced_subtotal_usd=usd if priced or no_calls else None,
                estimated_total_usd=usd if full and priced == known else None)


def paired(data):
    tier = data["evidence_tier"]
    require(data["schema"] == "canopy.paired_real_apps.v1")
    require(tier in ("real_apps_scripted_planner", "real_apps_local_model"))
    canopy = [r for r in data["measured"]["runs"] if r["product"] == "Canopy"]
    rows = [r for r in canopy if r["outcome"] != "harness_error"]
    require(canopy and all(type(r["verified"]) is bool for r in rows))
    metrics = {}
    for name in ("first_input", "verified", "ended", "interrupt_to_end", "correction_to_input"):
        values = []
        for row in rows:
            value = row["seconds"].get(name)
            if value is not None:
                require(type(value) in (int, Decimal) and value >= 0 and math.isfinite(value))
                values.append(float(value * 1000))
        metrics[name] = dict(sample_count=len(values), missing_count=len(rows) - len(values),
                             p50_ms=percentile(values, 50), p95_ms=percentile(values, 95))
    ids = [f"{r['round']}:{r['task']}" for r in rows]
    require(len(ids) == len(set(ids)))
    return tier, ids, dict(harness_errors=len(canopy) - len(rows),
                           verified=sum(r["verified"] for r in rows), latency=metrics)


def report(args):
    if args.source == "paired":
        source, ids, result = paired(read(args.trace))
    else:
        source = args.source
        require(args.trace.is_file())
        recorder = TelemetryRecorder.load_path(args.trace, strict=True)
        require(recorder.samples and all(type(s.ok) is bool for s in recorder.samples))
        replay = recorder.replay_report(strict_clocks=True)
        ids = [s.attempt_id for s in recorder.samples]
        metrics = {name: {k: stats[k] for k in ("sample_count", "missing_count", "p50_ms", "p95_ms")}
                   for name, stats in replay["milestones"].items()}
        result = dict(passed_steps=sum(s.ok for s in recorder.samples), latency=metrics)
    usage = None
    if args.usage:
        usage = read(args.usage)
        require(usage["trace_sha256"] == hashlib.sha256(args.trace.read_bytes()).hexdigest())
    result.update(source=source, attempts=len(ids),
                  usage=usage_report(ids, source, usage,
                                     read(args.rates) if args.rates else {}))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace", type=Path)
    parser.add_argument("--source", required=True, choices=["fixture", "real", "paired"])
    parser.add_argument("--usage", type=Path)
    parser.add_argument("--rates", type=Path)
    args = parser.parse_args()
    try:
        print(json.dumps(report(args), indent=2, allow_nan=False))
    except (OSError, ValueError, TypeError, KeyError, AttributeError, ArithmeticError, IndexError, RecursionError):
        print("Invalid or unreadable evidence, usage or rates.", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
