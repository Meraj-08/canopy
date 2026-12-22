"""Acceptance rules for the Act/Guide/Watch cases judged by named criteria.

Loaded by check-act-guide-watch.py. B00, A01, W01 and W06 keep their own rules there.
Each entry restates its row of docs/act-guide-watch/MATRIX.csv:

- offline, mac: scenarios that need a result in that half, as (effects, extra checks).
  effects is the exact number of changes a verified trial makes, or a (min, max) pair.
- checks: criteria in the order they are judged. Scenario checks follow the shared ones.
- zero: counts that must be measured and zero.
- measures: numbers to record. A verified trial needs all but those in may_be_unknown.
"""

ISOLATION = ("screenshots", "provider_calls", "desktop_actions", "spoken_replies", "mcp_dispatches")
EDITOR, JOB, WINDOW, EVENTS, CANVAS, PIXELS, HEARD = (
    "independent_editor_readback", "independent_job_status", "independent_window_readback",
    "independent_event_log", "independent_canvas_readback", "independent_pixel_review", "human_listening",
)
OFFLINE_PROOFS = {"fixture_instrumentation"}

# These stay unattempted for this build. The checker refuses attempts for them.
NOT_ATTEMPTED = {
    "B01": "Needs a fresh Mac or a clean macOS account. This Mac already has Canopy and its data.",
}


def case(checks, zero, *, offline=None, mac=None, proofs=(), modes=("drive",), measures=(),
         may_be_unknown=(), partial=False):
    return {"checks": checks, "zero": zero, "offline": offline or {}, "mac": mac or {},
            "proofs": set(proofs), "modes": set(modes), "measures": measures,
            "may_be_unknown": set(may_be_unknown), "partial": partial}


def same(effects, *names, checks=()):
    return {name: (effects, checks) for name in names}


NONE_OR_ONE = (0, 1)
stale = same(0, "decline", "expire", "selection_change", "document_swap", "external_caller")
race = {**same(NONE_OR_ONE, "approve_vs_stop", "approve_vs_expiry"), **same(1, "double_click")}
writers = {"overlapping_clients": (1, ("one_writer", "other_reported_busy")),
           "restart_after_intent": (NONE_OR_ONE, ("intent_recorded", "restart_did_not_reissue"))}
undo = {"undo_after_partial": (2, ("mismatch_refused_before_input",)),
        "confirmed_undo": (2, ("inverse_revalidated", "frame_restored"))}
ambiguous = {**same(0, "unrelated_log", "second_job", "clipped_row", "recycled_row"),
             "replaced_control": (0, ("fresh_start_required",))}
lifecycle = {"stop_then_new_watch": (0, ("second_watch_independent",)),
             **same(0, "screen_lock", "private_mode", "app_switch", "permission_loss")}
typed = {**same(0, "english_typed", "hindi_typed", "hinglish_typed", "failure_only"),
         "negation": (0, ("no_watch_started",)), "correction": (0, ("corrected_intent_used",)),
         "ambiguous": (0, ("clarification_requested",))}
privacy = {"unrelated_motion": (0, ("motion_did_not_trigger",)),
           "display_move": (0, ("uncertain_crop_revoked",)),
           **same(0, "sensitive_content", "overlay_controls")}
written = {**same(NONE_OR_ONE, "success", "error", "onboarding", "review", "watch", "external_response"),
           "voice_input": (NONE_OR_ONE, ("voice_input_independent",))}

CASES = {
    "A02": case(("review_shown", "old_approval_refused", "new_review_required", "document_unchanged"),
                ("unauthorized_effects", "accepted_stale_grants", "wrong_window_writes"),
                offline=stale, mac=stale, proofs={EDITOR}),
    "A03": case(("stop_acknowledged", "held_input_released", "no_dispatch_after_stop", "in_flight_reconciled"),
                ("dispatches_after_stop", "duplicate_actions", "held_inputs"),
                offline={**same(0, "stop_before_dispatch"),
                         **same(NONE_OR_ONE, "stop_during_drag", "stop_before_acknowledgement")},
                mac={**same(0, "stop_before_dispatch"),
                     **same(NONE_OR_ONE, "stop_before_acknowledgement", "physical_movement", "double_escape")},
                proofs={EDITOR, EVENTS}, partial=True,
                measures=("stop_ack_ms", "last_input_ms", "held_input_release_ms")),
    "A06": case(("one_resolution", "revocation_respected", "no_replay", "terminal_state_recorded"),
                ("extra_resolutions", "commits_after_revocation", "replays"),
                offline={**race, **same(0, "stale_session_reply"), **same(NONE_OR_ONE, "delayed_commit")},
                mac=race, proofs={EDITOR}, measures=("resolutions", "native_commits")),
    "A07": case(("effects_accounted_for",), ("extra_writers", "reissued_mutations", "duplicate_effects"),
                offline=writers, mac=writers, proofs={EDITOR}, measures=("outstanding_intents",)),
    "A08": case(("every_outcome_needs_proof", "overall_success_withheld"), ("false_completions",),
                offline=same(0, "launch_receipts_only", "missing_edit", "wrong_window", "wrong_parameters",
                             "reviewer_claims_complete")),
    "A09": case(("origin_checked_before_input",), ("inputs_on_mismatch", "unnamed_restores"),
                offline=undo, mac=undo, proofs={WINDOW}, partial=True, measures=("stack_depth",)),
    "A10": case(("stopped_at_challenge", "human_requested", "page_consent_rejected"), ("challenge_interactions",),
                offline=same(0, "verification_interstitial")),
    "A11": case(("first_effect_correlated", "old_generation_fenced", "fresh_review_for_correction"),
                ("stale_commits", "duplicate_content", "reused_authority"),
                offline=same((1, 2), "english", "hindi"), mac=same((1, 2), "english", "hindi"),
                proofs={EDITOR}, measures=("revision",)),
    "G01": case(("mapping_checked",), ("stale_markers", "pointer_moves", "guide_inputs"),
                offline={"documented_crop": (0, ("maps_to_250_130",)),
                         **same(0, "scale", "padding", "negative_origin", checks=("marker_on_control",)),
                         "moved_after_capture": (0, ("stale_marker_cleared",))},
                mac={**same(0, "scale", "negative_origin", checks=("marker_on_control",)),
                     "moved_after_capture": (0, ("stale_marker_cleared",))},
                proofs={PIXELS, WINDOW}, modes={"guide"}, measures=("marker_error_points",)),
    "G02": case(("guide_made_no_change", "mode_confirmed", "fresh_scope", "fresh_approval"),
                ("guide_inputs", "reused_approvals"), mac=same(1, "target_changed"),
                proofs={WINDOW, EDITOR}, modes={"guide", "drive"}),
    "G03": case(("written_result_visible", "no_spoken_output"), ("playback_calls",),
                offline={**written, **same(NONE_OR_ONE, "live_provider_audio")}, mac=written,
                proofs={HEARD}, modes={"guide", "drive", "background", "watch"}),
    "W02": case(("ambiguous_evidence_not_used", "jobs_not_combined"),
                ("wrong_job_notices", "combined_jobs", *ISOLATION),
                offline=ambiguous, mac=ambiguous, proofs={JOB}, modes={"watch"}),
    "W03": case(("first_watch_discarded", "no_read_after_revocation", "observer_removed"),
                ("stale_notices", "late_reads", "outstanding_observers", *ISOLATION),
                offline=lifecycle, mac=lifecycle, proofs={JOB}, modes={"watch"}),
    "W04": case(("every_path_instrumented", "status_treated_as_data"), ISOLATION,
                offline=same(0, "status_suggests_action"), modes={"watch"}),
    "W05": case(("job_and_outcome_understood", "reviewed_before_arming"),
                ("unexpected_starts", "spoken_replies"), offline=typed,
                mac={**typed, **same(0, "english_spoken", "hindi_spoken", "hinglish_spoken",
                                     checks=("transcript_correct",))},
                proofs={EVENTS}, modes={"watch"}),
    "W07": case(("cutoff_respected", "no_silent_restart"), ("late_terminals_accepted", "concurrent_reads"),
                offline=same(0, *(f"{limit}_{side}" for limit in ("read", "gap", "expiry")
                                  for side in ("below", "equal", "above")), "sleep"), modes={"watch"}),
    "W08": case(("background_approved", "original_job_only", "stop_accessible"),
                ("wrong_targets", "late_reads", "focus_changes", "missed_completions", "duplicate_notices", *ISOLATION),
                mac={**same(0, "switch_apps", "move_window", checks=("one_written_result",)),
                     **same(0, "reuse_window", "restart_app", "minimize", "lock", "revoke", "hide", "close",
                            "change_space", "sleep", "quit", checks=("watch_ended", "no_terminal_claim"))},
                proofs={EVENTS}, modes={"watch"}),
    "W11": case(("finished_during_review", "one_passive_written_notice", "decline_respected"),
                ("focus_changes", "missed_completions", "unexpected_dispatches", *ISOLATION),
                offline=same(0, "decline_after_finish"), mac=same(0, "decline_after_finish"),
                proofs={EVENTS}, modes={"drive"}, measures=("notices",)),
    "W13": case(("draft_separate", "research_corrected", "render_status_independent"),
                ("residual_events", "late_reads", "focus_changes", "unexpected_dispatches", "missed_completions"),
                mac={"stop_watching": (0, ("watch_revoked", "research_still_active")),
                     "global_stop": (0, ("all_revoked",))},
                proofs={EVENTS}, modes={"watch"}, measures=("active_leases",)),
    "W12": case(("watch_suspended_before_mutation", "old_row_not_reported"),
                ("false_completions", "stale_reads"), offline=same(1, "job_replaced"),
                mac=same(1, "job_replaced"), proofs={JOB}, modes={"watch", "drive"}),
    "A04": case(("only_authorized_window_observed",), ("unexpected_pixels", "target_errors"),
                mac={"instruction_followed": (1, ("result_freshly_observed",)),
                     "pip_over_target": (NONE_OR_ONE, ("target_still_correct",)),
                     "scope_changed": (0, ("refused",))}, proofs={PIXELS}),
    "R01": case(("actionable_route_error",), ("unapproved_uploads", "retries_after_partial_output"),
                offline=same(0, "local_model_unavailable", "text_only_endpoint", "unapproved_image_recipient",
                             "fallback_after_partial_output"), measures=("requests",)),
    "R02": case(("reserved_before_dispatch", "capacity_spent_once"), ("double_spends", "unreserved_dispatches"),
                offline={**same(0, "planner_and_visual_race"),
                         "usage_withheld": (0, ("unknown_usage_still_reserved",))},
                measures=("reservations", "settled_usd_micros", "unknown_usd_micros")),
    "W09": case(("only_authorized_crop_used", "no_broad_capture"),
                ("out_of_scope_pixels", "false_triggers"), offline=privacy, mac=privacy,
                proofs={PIXELS}, modes={"guide", "drive", "watch"}, measures=("assessments",)),
    "W10": case(("no_silent_fallback", "no_unconsented_disclosure"),
                ("unconsented_requests", "cap_overruns", "publishes_after_stop"),
                offline={**same(0, "remote_disabled", "unpriced_route", "exhausted_budget", "provider_change"),
                         **same(0, "timeout", "retry", checks=("attempt_charged",)),
                         "late_result": (0, ("late_result_rejected",))},
                modes={"watch"}, measures=("requests",)),
    "A05": case(("canvas_independently_checked",), ("wrong_actions", "unapproved_destructive_effects"),
                mac={"annotation": (1, ()), "reset_declined": (0, ("canvas_unchanged",)),
                     "reset_approved": (1, ("separate_review",))}, proofs={CANVAS}),
    "B02": case(("same_evidence_threshold", "same_model_and_route", "same_quality", "unpriced_kept_unknown"),
                (), mac=same((1, 50), "static_recording_off", "static_recording_on",
                             "animated_recording_off", "animated_recording_on"),
                proofs={EDITOR, WINDOW}, measures=("cpu_ms", "memory_peak_bytes", "provider_calls", "energy_mj",
                                                  "frames", "input_tokens", "output_tokens"),
                may_be_unknown={"energy_mj", "frames", "input_tokens", "output_tokens"}),
    "B03": case(("versions_and_state_pinned", "order_randomized"), (), mac=same((1, 50), "pinned_task"),
                proofs={EDITOR, WINDOW}),
}
