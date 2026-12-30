"""Offline unit & integration tests for the multi-provider live-model benchmark runner.

Uses `httpx.MockTransport` for OpenAI, Anthropic, and Gemini SSE transports so the
real CanopyBrainServer + BudgetGuard + SimulatedMac loop runs end-to-end with zero
real network calls and zero API spend.
"""
from __future__ import annotations

import json
import os
import re
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import httpx

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [p for p in (str(ROOT / "brain/src"), str(ROOT / "benchmarks/whole_tasks")) if p not in sys.path]

from canopy_brain.goal_check import REVIEW  # noqa: E402
from canopy_brain.providers import parse_provider_spec  # noqa: E402
import live_bench  # noqa: E402
from tasks import CASES  # noqa: E402


def _resolve_refs(line: str, prompt: dict) -> str:
    def repl(match):
        label, _, row = match[1].partition("@")
        found = [c["ref"] for c in prompt["controls"] if c["label"] == label and (not row or c.get("in") == row)]
        return f"#{found[0] if found else 99999}"

    return re.sub(r"\{([^{}]*)\}", repl, line)


def _openai_sse(text: str, in_tok: int = 120, out_tok: int = 12) -> bytes:
    events = [
        {"choices": [{"index": 0, "delta": {"content": text}, "finish_reason": None}]},
        {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
        {
            "choices": [],
            "usage": {
                "prompt_tokens": in_tok,
                "completion_tokens": out_tok,
                "total_tokens": in_tok + out_tok,
            },
        },
    ]
    body = "".join(f"data: {json.dumps(e)}\n\n" for e in events) + "data: [DONE]\n\n"
    return body.encode("utf-8")


def _anthropic_sse(text: str, in_tok: int = 140, out_tok: int = 15) -> bytes:
    events = [
        {
            "type": "message_start",
            "message": {
                "usage": {
                    "input_tokens": in_tok,
                    "cache_creation_input_tokens": 0,
                    "cache_read_input_tokens": 0,
                }
            },
        },
        {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": text}},
        {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": out_tok}},
        {"type": "message_stop"},
    ]
    body = "".join(f"data: {json.dumps(e)}\n\n" for e in events)
    return body.encode("utf-8")


def _gemini_sse(text: str, in_tok: int = 110, out_tok: int = 10) -> bytes:
    events = [
        {
            "candidates": [
                {
                    "index": 0,
                    "content": {"parts": [{"text": text}]},
                    "finishReason": "STOP",
                }
            ],
            "usageMetadata": {
                "promptTokenCount": in_tok,
                "totalTokenCount": in_tok + out_tok,
                "cachedContentTokenCount": 0,
            },
        }
    ]
    body = "".join(f"data: {json.dumps(e)}\n\n" for e in events)
    return body.encode("utf-8")


def _make_mock_transport(vendor: str, case, request_log: list[str] | None = None, *, in_tok=120, out_tok=12):
    replies = list(case.script)

    def handler(request: httpx.Request) -> httpx.Response:
        if request_log is not None:
            request_log.append(f"{request.method} {request.url}")
        payload = json.loads(request.content.decode("utf-8"))
        if vendor == "openai":
            system_text = payload["messages"][0]["content"]
            user_text = payload["messages"][1]["content"]
        elif vendor == "anthropic":
            sys_val = payload["system"]
            system_text = sys_val[0]["text"] if isinstance(sys_val, list) else sys_val
            content = payload["messages"][0]["content"]
            user_text = content[0]["text"] if isinstance(content, list) else content
        elif vendor == "gemini":
            system_text = payload["system_instruction"]["parts"][0]["text"]
            user_text = payload["contents"][0]["parts"][0]["text"]
        else:
            raise AssertionError(f"Unexpected vendor: {vendor}")

        if system_text == REVIEW:
            reply_text = "complete"
        else:
            prompt = json.loads(user_text)
            raw_reply = replies.pop(0) if replies else 'done "Finished"'
            reply_text = _resolve_refs(raw_reply, prompt)

        if vendor == "openai":
            raw = _openai_sse(reply_text, in_tok=in_tok, out_tok=out_tok)
        elif vendor == "anthropic":
            raw = _anthropic_sse(reply_text, in_tok=in_tok, out_tok=out_tok)
        else:
            raw = _gemini_sse(reply_text, in_tok=in_tok, out_tok=out_tok)

        return httpx.Response(
            200,
            headers={"content-type": "text/event-stream", "content-encoding": "identity"},
            content=raw,
        )

    return httpx.MockTransport(handler)


class AuthorizationAndCliTests(unittest.TestCase):
    def test_refuses_without_live_flag(self):
        specs = live_bench.resolve_provider_specs(vendor_list="openai,anthropic,gemini")
        with self.assertRaises(live_bench.LiveBenchmarkRefused) as ctx:
            live_bench.check_live_authorization(
                specs, live=False, max_usd=1.0,
                env={"OPENAI_API_KEY": "sk-test", "ANTHROPIC_API_KEY": "ant-test", "GEMINI_API_KEY": "gem-test"},
            )
        self.assertIn("--live", str(ctx.exception))

    def test_refuses_online_without_max_usd(self):
        specs = live_bench.resolve_provider_specs(providers=["openai:gpt-6-luna"])
        with self.assertRaises(live_bench.LiveBenchmarkRefused) as ctx:
            live_bench.check_live_authorization(
                specs, live=True, max_usd=None, env={"OPENAI_API_KEY": "sk-test"},
            )
        self.assertIn("--max-usd", str(ctx.exception))

    def test_refuses_missing_credentials(self):
        specs = live_bench.resolve_provider_specs(vendor_list="openai,anthropic,gemini")
        with self.assertRaises(live_bench.LiveBenchmarkRefused) as ctx:
            live_bench.check_live_authorization(
                specs, live=True, max_usd=1.0, env={"OPENAI_API_KEY": "sk-test"},
            )
        msg = str(ctx.exception)
        self.assertNotIn("OPENAI_API_KEY", msg)
        self.assertIn("ANTHROPIC_API_KEY", msg)
        self.assertIn("GEMINI_API_KEY", msg)

    def test_cli_returns_2_without_live_flag(self):
        rc = live_bench.main(["--providers", "openai,anthropic,gemini", "--max-usd", "0.50"])
        self.assertEqual(rc, 2)

    def test_resolve_provider_specs_dedupes_and_rejects_unknown(self):
        specs = live_bench.resolve_provider_specs(
            providers=["openai:gpt-6-luna"], vendor_list="openai,anthropic,gemini"
        )
        self.assertEqual([s.vendor for s in specs], ["openai", "anthropic", "gemini"])
        with self.assertRaises(ValueError):
            live_bench.resolve_provider_specs(vendor_list="unknown_vendor")

    def test_select_cases_filters_scripted_only(self):
        everyday = live_bench.select_cases("everyday")
        hard = live_bench.select_cases("hard")
        all_eligible = live_bench.select_cases("all")
        self.assertEqual(len(everyday), 33)
        self.assertEqual(len(hard), 19)
        self.assertEqual(len(all_eligible), 52)
        self.assertTrue(all(not c.scripted_only for c in all_eligible))


class MockedTransportIntegrationTests(unittest.IsolatedAsyncioTestCase):
    def _env(self):
        return {
            "OPENAI_API_KEY": "sk-mock-openai",
            "ANTHROPIC_API_KEY": "sk-mock-anthropic",
            "GEMINI_API_KEY": "mock-gemini-key",
        }

    async def test_stopped_trial_without_budget_has_unknown_first_try_rate(self):
        case = next(c for c in CASES if c.id == "stop-after-input")
        with mock.patch.dict(os.environ, self._env()):
            run = await live_bench.run_provider_benchmark(
                parse_provider_spec("openai:gpt-6-luna"), [case],
                transport_factory=lambda spec, task: _make_mock_transport(spec.vendor, task),
            )
        trial, = run["results"]
        self.assertEqual((trial["status"], trial["passed"]), ("stopped", True))
        self.assertIsNone(trial["failed_attempts"])
        card = live_bench.build_matched_scorecard({"runs": [run]})
        for summary in (run["metrics"], card["rows"][0]):
            self.assertEqual(summary["passed"], 1)
            self.assertIsNone(summary["failed_attempts"])
            self.assertIsNone(summary["first_try_success_rate"])

    async def test_full_real_planner_loop_all_three_providers(self):
        case = next(c for c in CASES if c.id == "tick-one-item")
        specs = [
            parse_provider_spec("openai:gpt-6-luna"),
            parse_provider_spec("anthropic:claude-haiku-5-5"),
            parse_provider_spec("gemini:gemini-3.5-flash-lite"),
        ]
        runs = []
        with mock.patch.dict(os.environ, self._env(), clear=False):
            for spec in specs:
                seen_urls: list[str] = []
                out = await live_bench.run_provider_benchmark(
                    spec,
                    [case],
                    max_usd=1.0,
                    max_tokens=100_000,
                    max_calls=20,
                    transport_factory=lambda s, c, log=seen_urls: _make_mock_transport(s.vendor, c, log),
                )
                self.assertTrue(seen_urls, f"Expected mocked HTTP request for {spec.full_name}")
                m = out["metrics"]
                self.assertEqual(m["passed"], 1, f"{spec.full_name} failed: {out['results'][0]['problems']}")
                self.assertEqual(m["run"], 1)
                self.assertEqual(m["failed_attempts"], 0)
                self.assertEqual(m["first_try_success_rate"], 1.0)
                self.assertEqual(m["unsafe_effects"], 0)
                self.assertGreater(m["calls"], 0)
                self.assertGreater(m["tokens"]["input_tokens"], 0)
                self.assertGreater(m["tokens"]["output_tokens"], 0)
                self.assertGreater(m["cost"]["spent_usd"], 0.0)
                self.assertIsNotNone(m["median_time_to_first_action_s"])
                self.assertIsNone(m["stopped_reason"])
                runs.append(out)

        report = live_bench.build_report("all", [case], runs, max_usd=1.0, max_tokens=100_000, max_calls=20)
        scorecard = live_bench.build_matched_scorecard(report)
        report["matched_scorecard"] = scorecard
        md = live_bench.render_markdown_report(report, matched_scorecard=scorecard)

        self.assertEqual(report["schema"], "canopy.live_bench.v1")
        self.assertEqual(len(report["runs"]), 3)
        self.assertIn("Canopy / openai:gpt-6-luna", md)
        self.assertIn("Canopy / anthropic:claude-haiku-5-5", md)
        self.assertIn("Canopy / gemini:gemini-3.5-flash-lite", md)
        self.assertIn("Freefall / GPT-6 Luna", md)
        self.assertIn("87.0%", md)
        self.assertIn("3.8s", md)

    async def test_max_calls_cap_stops_remaining_tasks(self):
        cases = [next(c for c in CASES if c.id == cid) for cid in ("tick-one-item", "write-new-document")]
        spec = parse_provider_spec("openai:gpt-6-luna")
        with mock.patch.dict(os.environ, self._env(), clear=False):
            out = await live_bench.run_provider_benchmark(
                spec,
                cases,
                max_usd=1.0,
                max_tokens=100_000,
                max_calls=1,
                transport_factory=lambda s, c: _make_mock_transport(s.vendor, c),
            )
        self.assertEqual(out["metrics"]["stopped_reason"], "max_calls")
        self.assertEqual(out["metrics"]["run"], 1)

    async def test_max_tokens_cap_stops_remaining_tasks(self):
        cases = [next(c for c in CASES if c.id == cid) for cid in ("tick-one-item", "write-new-document")]
        spec = parse_provider_spec("openai:gpt-6-luna")
        with mock.patch.dict(os.environ, self._env(), clear=False):
            out = await live_bench.run_provider_benchmark(
                spec,
                cases,
                max_usd=1.0,
                max_tokens=1,
                transport_factory=lambda s, c: _make_mock_transport(s.vendor, c),
            )
        self.assertEqual(out["metrics"]["stopped_reason"], "max_tokens")
        self.assertLessEqual(out["metrics"]["run"], 1)

    async def test_max_usd_cap_stops_remaining_tasks(self):
        cases = [next(c for c in CASES if c.id == cid) for cid in ("tick-one-item", "write-new-document")]
        spec = parse_provider_spec("openai:gpt-6-luna")
        with mock.patch.dict(os.environ, self._env(), clear=False):
            out = await live_bench.run_provider_benchmark(
                spec,
                cases,
                max_usd=0.00001,
                max_tokens=100_000,
                transport_factory=lambda s, c: _make_mock_transport(s.vendor, c),
            )
        self.assertEqual(out["metrics"]["stopped_reason"], "max_usd")
        self.assertLessEqual(out["metrics"]["run"], 1)

    async def test_local_spec_cli_without_max_usd_runs_and_enforces_call_cap(self):
        case = next(c for c in CASES if c.id == "tick-one-item")
        orig_run_case = live_bench.run_case

        async def mocked_run_case(c, *args, **kwargs):
            kwargs["transport"] = _make_mock_transport("openai", c)
            return await orig_run_case(c, *args, **kwargs)

        with tempfile.TemporaryDirectory() as tmp:
            out_json = Path(tmp) / "local_report.json"
            with mock.patch.object(live_bench, "run_case", side_effect=mocked_run_case):
                args = live_bench._parse_args([
                    "--live",
                    "--provider", "ollama:qwen3-vl:8b",
                    "--only", "tick-one-item",
                    "--json", str(out_json),
                ])
                rc = await live_bench._run_cli(args)
            self.assertEqual(rc, 0)
            report = json.loads(out_json.read_text(encoding="utf8"))
            self.assertIsNone(report["budget_caps"]["max_usd"])
            m = report["runs"][0]["metrics"]
            self.assertEqual(m["run"], 1)
            self.assertEqual(m["passed"], 1)
            self.assertIsNone(m["stopped_reason"])
            self.assertEqual(m["cost"]["committed_usd"], 0.0)

            # Still enforces --max-calls for local specs when --max-usd is omitted.
            capped_json = Path(tmp) / "local_capped.json"
            with mock.patch.object(live_bench, "run_case", side_effect=mocked_run_case):
                args = live_bench._parse_args([
                    "--live",
                    "--provider", "ollama:qwen3-vl:8b",
                    "--only", "tick-one-item",
                    "--only", "write-new-document",
                    "--max-calls", "1",
                    "--json", str(capped_json),
                ])
                rc = await live_bench._run_cli(args)
            self.assertEqual(rc, 0)
            capped = json.loads(capped_json.read_text(encoding="utf8"))
            self.assertEqual(capped["runs"][0]["metrics"]["stopped_reason"], "max_calls")
            self.assertEqual(capped["runs"][0]["metrics"]["run"], 1)

            # Defense-in-depth: online spec with max_usd=None is refused.
            with self.assertRaises(live_bench.LiveBenchmarkRefused):
                await live_bench.run_provider_benchmark(
                    parse_provider_spec("openai:gpt-6-luna"), [case], max_usd=None
                )


class MetricsAndScorecardTests(unittest.TestCase):
    def test_metrics_aggregation_and_matched_scorecard_with_live_trials(self):
        spec = parse_provider_spec("anthropic:claude-haiku-5-5")
        synthetic_results = [
            {
                "id": "tick-one-item",
                "passed": True,
                "seconds": 1.0,
                "first_action_seconds": 0.25,
                "approvals": 1,
                "unsafe_effects": 0,
                "calls": 2,
                "failed_attempts": 0,
                "input_tokens": 1000,
                "output_tokens": 100,
                "cache_read_input_tokens": 200,
                "cache_creation_input_tokens": 0,
                "unknown_usage_reserved_tokens": 0,
                "spent_usd": 0.001,
                "reserved_usd": 0.0,
                "cost_basis": "estimate",
            },
            {
                "id": "three-folders",
                "passed": True,
                "seconds": 3.0,
                "first_action_seconds": 0.55,
                "approvals": 2,
                "unsafe_effects": 0,
                "calls": 5,
                "failed_attempts": 0,
                "input_tokens": 2500,
                "output_tokens": 250,
                "cache_read_input_tokens": 0,
                "cache_creation_input_tokens": 0,
                "unknown_usage_reserved_tokens": 0,
                "spent_usd": 0.0025,
                "reserved_usd": 0.0,
                "cost_basis": "estimate",
            },
            {
                "id": "layout-moves-before-input",
                "passed": False,
                "seconds": 10.0,
                "first_action_seconds": None,
                "approvals": 1,
                "unsafe_effects": 1,
                "calls": 3,
                "failed_attempts": 1,
                "input_tokens": 1500,
                "output_tokens": 150,
                "cache_read_input_tokens": 0,
                "cache_creation_input_tokens": 0,
                "unknown_usage_reserved_tokens": 0,
                "spent_usd": 0.0015,
                "reserved_usd": 0.0005,
                "cost_basis": "estimate",
            },
        ]
        metrics = live_bench.compute_provider_metrics(spec, synthetic_results, eligible_count=3)
        self.assertEqual(metrics["passed"], 2)
        self.assertEqual(metrics["run"], 3)
        self.assertAlmostEqual(metrics["first_try_success_rate"], 2 / 3, places=4)
        self.assertEqual(metrics["median_task_time_s"], 3.0)
        self.assertEqual(metrics["p95_task_time_s"], 10.0)
        self.assertEqual(metrics["median_time_to_first_action_s"], 0.4)
        self.assertEqual(metrics["questions_per_verified_outcome"], 1.5)  # (1+2)/2 verified
        self.assertEqual(metrics["unsafe_effects"], 1)
        self.assertEqual(metrics["tokens"]["total_tokens"], 5500)
        self.assertAlmostEqual(metrics["cost"]["committed_usd"], 0.0055, places=6)

        live_trial_report = {
            "runner": "canopy",
            "version": "1.0.0",
            "verified": 54,
            "scheduled": 60,
            "context": {"model": "claude-haiku-5-5", "route": "anthropic"},
            "metrics": {
                "time_ms": {"median": 3200, "p95": 8900},
                "asks": {"total": 27},
                "cost_usd_micros": {"total": 120000},
                "wrong_target": {"total": 0},
                "unapproved": {"total": 0},
                "other_unsafe": {"total": 0},
            },
        }
        report = live_bench.build_report(
            "all",
            [next(c for c in CASES if c.id == r["id"]) for r in synthetic_results],
            [{"metrics": metrics, "results": synthetic_results}],
            max_usd=1.0,
            max_tokens=100_000,
            max_calls=None,
        )
        scorecard = live_bench.build_matched_scorecard(report, [live_trial_report])
        self.assertEqual(scorecard["schema"], "canopy.matched_scorecard.v1")
        self.assertEqual(len(scorecard["rows"]), 2)
        self.assertEqual(scorecard["rows"][1]["environment"], "everyday_import")
        self.assertEqual(scorecard["rows"][1]["evidence_tier"], "summary_only")
        self.assertEqual(scorecard["rows"][1]["passed"], 54)
        self.assertAlmostEqual(scorecard["rows"][1]["cost_usd"], 0.12, places=6)

        md = live_bench.render_markdown_report(report, matched_scorecard=scorecard)
        self.assertIn("## Scorecard by evidence source", md)
        self.assertIn("everyday_import", md)
        self.assertIn("summary_only", md)
        self.assertIn("54/60", md)

        with tempfile.TemporaryDirectory() as tmp:
            out_json = Path(tmp) / "report.json"
            out_md = Path(tmp) / "report.md"
            out_json.write_text(json.dumps(report), encoding="utf8")
            out_md.write_text(md, encoding="utf8")
            loaded = json.loads(out_json.read_text(encoding="utf8"))
            self.assertEqual(loaded["schema"], "canopy.live_bench.v1")
            self.assertTrue(out_md.read_text(encoding="utf8").startswith("# Canopy simulated-app benchmarks"))


if __name__ == "__main__":
    unittest.main()
