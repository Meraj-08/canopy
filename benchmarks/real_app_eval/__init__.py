"""Extensible opt-in real-application evaluation infrastructure (Wave 13 W13.8).

Starts with TextEdit via ExactDraftRunner / DocumentSession and supports registering
additional macOS applications without altering preflight, fixture scoping, readback,
cleanup verification, metrics, or strict simulated/blocked/live outcome separation.
"""
from .fixtures import MARKER_FILENAME, DECOY_FILENAME, ScopedWorkspace, WorkspaceError
from .metrics import (
    OUTCOME_BUCKETS,
    POOLING_POLICY,
    SCHEMA,
    nearest_rank_percentile,
    score_trial,
    summarize_report,
)
from .preflight import (
    LIVE_ENV_VAR,
    REQUIRED_PERMISSIONS_ALL,
    PermissionSnapshot,
    PreflightResult,
    run_preflight,
)
from .registry import (
    AdapterRegistry,
    AppAdapter,
    ScenarioSpec,
    TextEditAdapter,
    default_registry,
)
from .runner import plan_scenarios, run_evaluation, score_directory

__all__ = [
    "AdapterRegistry",
    "AppAdapter",
    "DECOY_FILENAME",
    "LIVE_ENV_VAR",
    "MARKER_FILENAME",
    "OUTCOME_BUCKETS",
    "POOLING_POLICY",
    "PermissionSnapshot",
    "PreflightResult",
    "REQUIRED_PERMISSIONS_ALL",
    "SCHEMA",
    "ScenarioSpec",
    "ScopedWorkspace",
    "TextEditAdapter",
    "WorkspaceError",
    "default_registry",
    "nearest_rank_percentile",
    "plan_scenarios",
    "run_evaluation",
    "run_preflight",
    "score_directory",
    "score_trial",
    "summarize_report",
]
