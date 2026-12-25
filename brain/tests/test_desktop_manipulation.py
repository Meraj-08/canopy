"""Deterministic offline tests for P0.2 general desktop manipulation across all 5 areas."""
from __future__ import annotations

from dataclasses import replace
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.commands import (
    CommandKind,
    CommandParseError,
    CommandStreamGuard,
    parse_command,
)
from canopy_brain.desktop_manipulation import (
    CanvasSurfaceSpec,
    DisplaySpec,
    MultiDisplayLayout,
    Rect,
    VisualCoordinateSpec,
    VisualVerificationSnapshot,
    WindowIdentitySpec,
    parse_modifiers,
    validate_canvas_operation,
    validate_cross_drag,
    validate_open_folder,
    validate_open_url,
    validate_visual_coordinate,
)
from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.protocol import (
    AXElement,
    Envelope,
    ExecutionMode,
    MediaRequirement,
)
from canopy_brain.providers import ProviderSpec
from canopy_brain.safety import PermitIssuer, SafetyDecision, SafetyGate
from canopy_brain.server import BrainSession


def _make_three_displays() -> tuple[DisplaySpec, DisplaySpec, DisplaySpec, MultiDisplayLayout]:
    primary_top = 982.0
    left = DisplaySpec(
        id=101,
        cocoa_bounds=Rect(-1920, -98, 1920, 1080),
        cocoa_visible=Rect(-1920, -98, 1920, 1055),
        primary_top=primary_top,
        scale=1.0,
        rotation_degrees=0,
        is_primary=False,
        active_space_id=1,
    )
    middle = DisplaySpec(
        id=102,
        cocoa_bounds=Rect(0, 0, 1512, 982),
        cocoa_visible=Rect(0, 64, 1512, 894),
        primary_top=primary_top,
        scale=2.0,
        rotation_degrees=0,
        is_primary=True,
        notch_top_inset=38.0,
        aux_top_left_cocoa=Rect(0, 944, 650, 38),
        aux_top_right_cocoa=Rect(862, 944, 650, 38),
        active_space_id=2,
    )
    right = DisplaySpec(
        id=103,
        cocoa_bounds=Rect(1512, 0, 2560, 1440),
        cocoa_visible=Rect(1512, 0, 2490, 1415),
        primary_top=primary_top,
        scale=1.5,
        rotation_degrees=0,
        is_primary=False,
        active_space_id=3,
    )
    return left, middle, right, MultiDisplayLayout([left, middle, right])


class TestArea1CrossWindowAndCrossAppDrag(unittest.TestCase):
    def test_cross_window_and_cross_app_validation_and_safety_gates(self) -> None:
        src = WindowIdentitySpec("com.apple.finder", 101, 501, Rect(50, 80, 500, 420), "/Users/u/Documents/Inbox", 102)
        dst_same_app = WindowIdentitySpec("com.apple.finder", 101, 502, Rect(600, 80, 500, 420), "/Users/u/Documents/Archive", 102)
        dst_other_app = WindowIdentitySpec("com.apple.Notes", 202, 601, Rect(620, 90, 520, 450), None, 102)
        dst_protected = WindowIdentitySpec("com.1password.1password", 999, 901, Rect(620, 90, 500, 400), None, 102)
        process_only = WindowIdentitySpec("com.apple.finder", 101, 0, Rect(600, 80, 500, 420))

        # Cross-window same-app with different documents requires confirmation
        cw = validate_cross_drag(src, dst_same_app, (150, 200), (750, 240))
        self.assertTrue(cw.ok and cw.is_cross_window and not cw.is_cross_app and cw.requires_confirmation)

        # Cross-application blocked without allow_cross_app, allowed with confirmation when enabled
        ca_blocked = validate_cross_drag(src, dst_other_app, (150, 200), (750, 240), allow_cross_app=False)
        self.assertFalse(ca_blocked.ok)
        ca_ok = validate_cross_drag(src, dst_other_app, (150, 200), (750, 240), allow_cross_app=True, modifiers=("alt",))
        self.assertTrue(ca_ok.ok and ca_ok.is_cross_app and ca_ok.requires_confirmation)

        # Protected app and process-only identity are always refused
        self.assertFalse(validate_cross_drag(src, dst_protected, (150, 200), (750, 240), allow_cross_app=True).ok)
        self.assertFalse(validate_cross_drag(src, process_only, (150, 200), (750, 240)).ok)
        # Start/end outside bounds refused
        self.assertFalse(validate_cross_drag(src, dst_same_app, (10, 10), (750, 240)).ok)
        self.assertFalse(validate_cross_drag(src, dst_same_app, (150, 200), (2000, 240)).ok)

    def test_cross_drag_grammar_and_safety_gate(self) -> None:
        cmd = parse_command('cross_drag 150 200 750 240 "Finder" "Notes" mod=alt display="left monitor" dest_display="right monitor"')
        self.assertEqual(cmd.kind, CommandKind.CROSS_DRAG)
        self.assertEqual(cmd.args["app"], "Finder")
        self.assertEqual(cmd.args["dest_app"], "Notes")
        self.assertEqual(cmd.args["modifiers"], "alt")
        self.assertEqual(cmd.args["display"], "left monitor")
        self.assertEqual(cmd.args["dest_display"], "right monitor")

        gate = SafetyGate(drive_consent=True, general=True, confirmations_enabled=True)
        # Cross-app always asks confirmation in Drive mode
        res = gate.evaluate(cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.finder")
        self.assertEqual(res.decision, SafetyDecision.CONFIRM)
        # Denied in Background and Guide modes
        self.assertEqual(gate.evaluate(cmd, mode=ExecutionMode.BACKGROUND, active_app="com.apple.finder").decision, SafetyDecision.DENY)
        self.assertEqual(gate.evaluate(cmd, mode=ExecutionMode.GUIDE, active_app="com.apple.finder").decision, SafetyDecision.DENY)
        # Denied when confirmations are disabled
        no_confirm = SafetyGate(drive_consent=True, general=True, confirmations_enabled=False)
        self.assertEqual(no_confirm.evaluate(cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.finder").decision, SafetyDecision.DENY)
        # Denied if destination is a protected app
        bad_cmd = parse_command('cross_drag 150 200 750 240 "Finder" "1Password"')
        self.assertEqual(gate.evaluate(bad_cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.finder").decision, SafetyDecision.DENY)


class TestArea2VisualCoordinateControl(unittest.TestCase):
    def test_visual_coordinate_validation_bounds_freshness_ax_first_and_notch(self) -> None:
        _, middle, _, layout = _make_three_displays()
        win = Rect(100, 80, 800, 600)
        spec = VisualCoordinateSpec(
            bundle_id="com.figma.Desktop",
            window_id=700,
            window_bounds=win,
            display_id=middle.id,
            image_size_px=(1600, 1200),
            frame_seq=12,
            capture_generation=4,
            layout_revision=2,
            frame_ts=100.0,
            pixel_point=(400, 300),
            operation="right",
            description="Custom swatch",
            modifiers=("shift",),
        )
        snap = VisualVerificationSnapshot(
            bundle_id="com.figma.Desktop",
            window_id=700,
            window_bounds=win,
            display_id=middle.id,
            display_scale=2.0,
            capture_generation=4,
            layout_revision=2,
            now_ts=100.5,
        )
        ok, reason, start_ax, end_ax = validate_visual_coordinate(spec, snap, layout)
        self.assertTrue(ok, reason)
        self.assertEqual(start_ax, (300.0, 230.0))
        self.assertIsNone(end_ax)

        # AX-first: named interactive control at coordinate is refused
        ax_snap = replace(snap, hit_is_named_interactive_ax=True)
        self.assertEqual(validate_visual_coordinate(spec, ax_snap, layout)[:2], (False, "ax_control_available_use_semantic"))

        # Stale frame, secure field, obscured window, and CAPTCHA refused
        stale_snap = replace(snap, now_ts=103.0)
        self.assertEqual(validate_visual_coordinate(spec, stale_snap, layout)[:2], (False, "frame_expired"))
        sec_snap = replace(snap, has_secure_control=True)
        self.assertEqual(validate_visual_coordinate(spec, sec_snap, layout)[:2], (False, "secure_control_blocked"))
        obs_snap = replace(snap, is_unobscured=False)
        self.assertEqual(validate_visual_coordinate(spec, obs_snap, layout)[:2], (False, "target_obscured"))
        cap_spec = replace(spec, description="Verify you are human captcha")
        self.assertEqual(validate_visual_coordinate(cap_spec, snap, layout)[:2], (False, "human_verification_blocked"))

    def test_visual_act_grammar_and_safety_gate(self) -> None:
        cmd = parse_command('visual_act right 400 300 "Custom swatch" mod=shift')
        self.assertEqual(cmd.kind, CommandKind.VISUAL_ACT)
        self.assertEqual(cmd.args["operation"], "right")
        self.assertEqual(cmd.args["button"], "right")
        self.assertEqual(cmd.args["modifiers"], "shift")

        drag_cmd = parse_command('visual_act drag 100 120 400 360 "Vector handle" mod=alt')
        self.assertEqual(drag_cmd.args["dx"], 400)
        self.assertEqual(drag_cmd.args["dy"], 360)

        gate = SafetyGate(drive_consent=True, general=True, confirmations_enabled=True)
        self.assertEqual(gate.evaluate(cmd, mode=ExecutionMode.DRIVE, active_app="com.figma.Desktop").decision, SafetyDecision.CONFIRM)
        self.assertEqual(gate.evaluate(cmd, mode=ExecutionMode.BACKGROUND, active_app="com.figma.Desktop").decision, SafetyDecision.DENY)
        secure_el = {1: AXElement(1, "AXTextField", "Password", (0, 0, 10, 10), secure=True)}
        self.assertEqual(gate.evaluate(cmd, mode=ExecutionMode.DRIVE, active_app="com.figma.Desktop", elements=secure_el).decision, SafetyDecision.DENY)
        cap_cmd = parse_command('visual_act click 50 50 "reCAPTCHA checkbox"')
        self.assertEqual(gate.evaluate(cap_cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.Safari").decision, SafetyDecision.DENY)


class TestArea3ComplexCombosAndOpenTargets(unittest.TestCase):
    def test_modifiers_and_complex_mouse_scroll_grammar(self) -> None:
        self.assertEqual(parse_modifiers("cmd+shift+opt"), ("alt", "shift", "cmd"))
        with self.assertRaises(ValueError):
            parse_modifiers("cmd+cmd")
        with self.assertRaises(ValueError):
            parse_modifiers("bogus")

        c1 = parse_command("click #4 right mod=cmd")
        self.assertEqual((c1.element_ref, c1.args["button"], c1.args["modifiers"]), (4, "right", "cmd"))

        c2 = parse_command("click #4 left x3 mod=shift+alt")
        self.assertEqual((c2.args["count"], c2.args["modifiers"]), (3, "alt+shift"))

        s1 = parse_command("scroll 300 400 0 -120 mod=cmd")
        self.assertEqual((s1.kind, s1.args["modifiers"], s1.args["dy"]), (CommandKind.SCROLL, "cmd", -120))

        d1 = parse_command("drag 100 100 300 300 mod=alt")
        self.assertEqual((d1.kind, d1.args["modifiers"]), (CommandKind.DRAG, "alt"))

        with self.assertRaises(CommandParseError):
            parse_command("click #4 left x4")

    def test_url_and_folder_validation_and_safety_gate(self) -> None:
        for ok_url in ("https://example.com/docs", "http://example.org", "mailto:support@example.com"):
            ok, _ = validate_open_url(ok_url)
            self.assertTrue(ok, ok_url)

        for bad_url in (
            "",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "data:text/html,x",
            "https://user:pass@example.com",
            "http://127.0.0.1:8000",
            "http://127.1/",
            "http://2130706433/",
            "http://0x7f000001/",
            "http://0177.0.0.1/",
            "http://2852039166/",
            "http://localhost/admin",
            "http://localhost./",
            "http://metadata.google.internal./",
            "http://printer.local./",
            "http://sub.localhost./",
            "http://169.254.169.254/latest/meta-data",
            "http://[::1]:8080/admin",
            "http://[0:0:0:0:0:0:0:1]/admin",
            "http://[::]/",
            "http://[fe80::1]/",
            "http://[fe80::1%25en0]/",
            "http://[fc00::1]/",
            "http://[fd12:3456::1]/",
            "http://[::ffff:127.0.0.1]/",
            "http://[::ffff:7f00:1]/",
            "http://[::ffff:10.0.0.1]/",
            "https://example.com/a b",
            "mailto:invalid",
        ):
            ok, _ = validate_open_url(bad_url)
            self.assertFalse(ok, bad_url)

        home = "/Users/tester"
        dirs = {
            home, f"{home}/Documents", f"{home}/Documents/Reports",
            f"{home}/Library", f"{home}/library", f"{home}/public", f"{home}/applications",
            f"{home}/.ssh", "/etc",
        }
        syms = {f"{home}/Documents/Escape": "/etc"}
        pkgs = {f"{home}/Desktop/Sample.app"}

        ok, path = validate_open_folder("~/Documents/Reports", home_dir=home, existing_dirs=dirs, symlinks=syms, packages=pkgs)
        self.assertTrue(ok and path == f"{home}/Documents/Reports")

        for bad_folder in (
            "",
            "/etc",
            "~/Documents/../../etc",
            "~/Library",
            "~/library",
            "~/LIBRARY",
            "~/public",
            "~/applications",
            "~/Applications",
            "~/.ssh",
            "~/Documents/Escape",
            "~/Desktop/Sample.app",
            "~/Documents/Missing",
        ):
            ok, _ = validate_open_folder(bad_folder, home_dir=home, existing_dirs=dirs, symlinks=syms, packages=pkgs)
            self.assertFalse(ok, bad_folder)

        gate = SafetyGate(drive_consent=True, general=True, confirmations_enabled=True)
        url_cmd = parse_command('open_url "https://example.com/guide"')
        self.assertEqual(gate.evaluate(url_cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.Safari").decision, SafetyDecision.CONFIRM)
        self.assertEqual(gate.evaluate(url_cmd, mode=ExecutionMode.BACKGROUND, active_app="com.apple.Safari").decision, SafetyDecision.DENY)
        bad_url_cmd = parse_command('open_url "javascript:alert(1)"')
        self.assertEqual(gate.evaluate(bad_url_cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.Safari").decision, SafetyDecision.DENY)
        zone_url_cmd = parse_command('open_url "http://[fe80::1%25en0]/"')
        self.assertEqual(gate.evaluate(zone_url_cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.Safari").decision, SafetyDecision.DENY)
        for fqdn_url in (
            "http://localhost./",
            "http://metadata.google.internal./",
            "http://printer.local./",
            "http://127.1/",
            "http://2130706433/",
            "http://0x7f000001/",
            "http://0177.0.0.1/",
            "http://2852039166/",
        ):
            fqdn_cmd = parse_command(f'open_url "{fqdn_url}"')
            self.assertEqual(
                gate.evaluate(fqdn_cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.Safari").decision,
                SafetyDecision.DENY,
                fqdn_url,
            )

        folder_cmd = parse_command('open_folder "~/Documents/Reports"')
        self.assertEqual(gate.evaluate(folder_cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.finder").decision, SafetyDecision.CONFIRM)
        bad_folder_cmd = parse_command('open_folder "~/.ssh"')
        self.assertEqual(gate.evaluate(bad_folder_cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.finder").decision, SafetyDecision.DENY)
        etc_folder_cmd = parse_command('open_folder "/etc"')
        self.assertEqual(gate.evaluate(etc_folder_cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.finder").decision, SafetyDecision.DENY)
        for case_variant in ("~/library", "~/public", "~/applications"):
            cmd_var = parse_command(f'open_folder "{case_variant}"')
            self.assertEqual(
                gate.evaluate(cmd_var, mode=ExecutionMode.DRIVE, active_app="com.apple.finder").decision,
                SafetyDecision.DENY,
                case_variant,
            )

        # Real filesystem symlink escape & protected-dir symlink MUST be denied by SafetyGate.evaluate
        with tempfile.TemporaryDirectory() as raw_tmp:
            real_home = os.path.realpath(raw_tmp)
            docs_dir = os.path.join(real_home, "Documents")
            reports_dir = os.path.join(docs_dir, "Reports")
            lib_dir = os.path.join(real_home, "Library")
            os.makedirs(reports_dir)
            os.makedirs(lib_dir)
            outside_link = os.path.join(docs_dir, "EscapeEtc")
            protected_link = os.path.join(docs_dir, "SneakyLib")
            os.symlink("/etc", outside_link)
            os.symlink(lib_dir, protected_link)
            with patch.dict(os.environ, {"HOME": real_home}):
                ok_cmd = parse_command('open_folder "~/Documents/Reports"')
                self.assertEqual(
                    gate.evaluate(ok_cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.finder").decision,
                    SafetyDecision.CONFIRM,
                )
                for sym_target in ("~/Documents/EscapeEtc", "~/Documents/SneakyLib", "~/Documents/EscapeEtc/sub"):
                    sym_cmd = parse_command(f'open_folder "{sym_target}"')
                    res = gate.evaluate(sym_cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.finder")
                    self.assertEqual(res.decision, SafetyDecision.DENY, f"Expected DENY for symlink {sym_target}: {res}")
                    self.assertIn("folder_symlink_forbidden", res.reason)


class TestArea4CanvasManipulation(unittest.TestCase):
    def test_canvas_primitives_bounds_validation_and_safety_gate(self) -> None:
        _, _, _, layout = _make_three_displays()
        surface = CanvasSurfaceSpec(
            bundle_id="com.figma.Desktop",
            window_id=601,
            window_bounds=Rect(100, 80, 1000, 700),
            canvas_bounds=Rect(200, 140, 700, 500),
            safe_inset=4.0,
        )

        # Draw, pan, zoom, resize, marquee inside safe canvas bounds
        self.assertEqual(validate_canvas_operation(surface, "draw", points=[(250, 200), (400, 300), (500, 350)], modifiers=("shift",), layout=layout), (True, "ok", True))
        self.assertEqual(validate_canvas_operation(surface, "pan", start=(300, 300), end=(500, 360), pan_mode="space", layout=layout), (True, "ok", False))
        self.assertEqual(validate_canvas_operation(surface, "zoom", anchor=(450, 350), delta=150, steps=5, modifiers=("cmd",), layout=layout), (True, "ok", False))
        self.assertEqual(validate_canvas_operation(surface, "resize", start=(300, 240), end=(460, 400), modifiers=("shift",), layout=layout), (True, "ok", True))
        self.assertEqual(validate_canvas_operation(surface, "marquee", start=(240, 200), end=(600, 460), modifiers=("shift",), layout=layout), (True, "ok", False))

        # Out-of-canvas / invalid modifier / protected app refusals
        self.assertFalse(validate_canvas_operation(surface, "draw", points=[(150, 200), (400, 300)], layout=layout)[0])
        self.assertFalse(validate_canvas_operation(surface, "zoom", anchor=(450, 350), delta=150, modifiers=("shift",), layout=layout)[0])
        self.assertFalse(validate_canvas_operation(surface, "zoom", anchor=(450, 350), delta=5000, modifiers=("cmd",), layout=layout)[0])
        self.assertFalse(validate_canvas_operation(surface, "marquee", start=(300, 300), end=(301, 301), layout=layout)[0])

        # Grammar + SafetyGate
        gate = SafetyGate(drive_consent=True, general=True, confirmations_enabled=True)
        for line, expected in (
            ("canvas draw 250 200 400 300 500 350 mod=shift", SafetyDecision.CONFIRM),
            ("canvas resize 300 240 460 400 mod=shift", SafetyDecision.CONFIRM),
            ("canvas pan 300 300 500 360 space", SafetyDecision.ALLOW),
            ("canvas zoom 450 350 150 mod=cmd", SafetyDecision.ALLOW),
            ("canvas marquee 240 200 600 460 mod=shift", SafetyDecision.ALLOW),
        ):
            cmd = parse_command(line)
            self.assertEqual(cmd.kind, CommandKind.CANVAS)
            self.assertEqual(gate.evaluate(cmd, mode=ExecutionMode.DRIVE, active_app="com.figma.Desktop").decision, expected, line)
            self.assertEqual(gate.evaluate(cmd, mode=ExecutionMode.BACKGROUND, active_app="com.figma.Desktop").decision, SafetyDecision.DENY, line)


class TestArea5MultiMonitorInteraction(unittest.TestCase):
    def test_mixed_dpi_rotations_notch_and_strict_display_selectors(self) -> None:
        left, middle, right, layout = _make_three_displays()
        rev1 = layout.topology_revision()
        self.assertEqual(rev1, layout.topology_revision())

        # Negative AX X on left, notched workArea on middle, negative AX Y on right
        self.assertEqual(left.bounds, Rect(-1920, 0, 1920, 1080))
        self.assertEqual(middle.work_area, Rect(0, 38, 1512, 880))
        self.assertEqual(right.bounds, Rect(1512, -458, 2560, 1440))

        # Notch cutout safety
        self.assertFalse(middle.contains_point_safely(756, 18))
        self.assertTrue(middle.contains_point_safely(200, 18))
        self.assertTrue(middle.contains_point_safely(756, 60))

        # Rotation & backing pixel round-trip across 0, 90, 180, 270
        for rot in (0, 90, 180, 270):
            d = DisplaySpec(505, Rect(-1440, 0, 1440, 900), Rect(-1440, 0, 1440, 875), 982.0, scale=1.5, rotation_degrees=rot)
            px = d.ax_point_to_backing_pixel(-900.0, 420.0, crop_origin_px=(30.0, 45.0))
            back = d.backing_pixel_to_ax_point(*px, crop_origin_px=(30.0, 45.0))
            self.assertAlmostEqual(back[0], -900.0, places=6)
            self.assertAlmostEqual(back[1], 420.0, places=6)

        # Strict selector resolution & zero fallback to primary
        self.assertEqual(layout.resolve_selector("left monitor").display.id, 101)
        self.assertEqual(layout.resolve_selector("middle monitor").display.id, 102)
        self.assertEqual(layout.resolve_selector("right monitor").display.id, 103)
        self.assertEqual(layout.resolve_selector("display 3").display.id, 103)
        self.assertEqual(layout.resolve_selector("secondary").status, "ambiguous")
        self.assertEqual(layout.resolve_selector("display 9").status, "unavailable")
        self.assertEqual(layout.resolve_selector("left monitor", required_space_id=99).status, "unavailable")

        # Fullscreen Space blocks resolution without fallback
        fs_right = replace(right, is_fullscreen_space=True)
        fs_layout = MultiDisplayLayout([left, middle, fs_right])
        self.assertNotEqual(fs_layout.topology_revision(), rev1)
        self.assertEqual(fs_layout.resolve_selector("right monitor").status, "unavailable")

        # display_focus command & safety gate
        cmd = parse_command('display_focus "right monitor" "Safari"')
        self.assertEqual((cmd.kind, cmd.args["display"], cmd.args["app"]), (CommandKind.DISPLAY_FOCUS, "right monitor", "Safari"))
        gate = SafetyGate(drive_consent=True, general=True)
        self.assertEqual(gate.evaluate(cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.finder").decision, SafetyDecision.ALLOW)
        self.assertEqual(gate.evaluate(cmd, mode=ExecutionMode.BACKGROUND, active_app="com.apple.finder").decision, SafetyDecision.DENY)
        bad_focus = parse_command('display_focus "left monitor" "1Password"')
        self.assertEqual(gate.evaluate(bad_focus, mode=ExecutionMode.DRIVE, active_app="com.apple.finder").decision, SafetyDecision.DENY)

        # Scoped Drive session MUST deny display_focus targeting an out-of-scope app
        scoped_gate = SafetyGate(drive_consent=True, general=True, target_app="com.apple.finder")
        self.assertEqual(
            scoped_gate.evaluate(cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.finder").decision,
            SafetyDecision.DENY,
        )
        in_scope_focus = parse_command('display_focus "right monitor" "Finder"')
        self.assertEqual(
            scoped_gate.evaluate(in_scope_focus, mode=ExecutionMode.DRIVE, active_app="com.apple.finder").decision,
            SafetyDecision.ALLOW,
        )


class TestSessionDispatchAndPermitParity(unittest.IsolatedAsyncioTestCase):
    async def test_visual_act_requires_matched_window_image_and_stop_blocks_all_new_commands(self) -> None:
        session = BrainSession(providers=[ProviderSpec("ollama", "fixture")], mode=ExecutionMode.DRIVE, drive_consent=True)
        session.active_app = "com.figma.Desktop"
        session.enable_general_act()
        sent_cmds = []

        async def fake_send(raw: str) -> None:
            env = Envelope.from_json(raw)
            sent_cmds.append(env.data)
            session.desktop.receive(Envelope(
                "action.result",
                {
                    "cmd_id": env.data["cmd_id"],
                    "ok": True,
                    "verified": True,
                    "evidence": "Verified desktop manipulation",
                    "dispatch_certainty": "observed_effect",
                },
                session=session.session_id,
            ))

        session.desktop = DesktopDispatch(session.session_id, fake_send, 5.0)
        session.desktop.general = True

        # visual_act without bound window image is blocked before sending anything
        blocked = await session.process_command(parse_command('visual_act right 100 120 "Layer swatch" mod=shift'))
        self.assertEqual((blocked["ok"], blocked["status"], blocked["reason"]), (False, "blocked", "Matched window image required"))
        self.assertEqual(sent_cmds, [])

        # Bind matched window image and verify visual_act executes with signed review="required" and extended proof
        session.media_requirement = MediaRequirement.IMAGE_REQUIRED
        session.screen_authorized = True
        session.bound_window_id = 700
        session.bound_display_id = 102
        session.bound_display_scale = 2.0
        session.capture_generation = 4
        session.latest_frame_seq = 12
        session.latest_frame_jpeg = b"\xff\xd8\xff\xd9"
        session.frame_observation = session.observation_id

        ok_res = await session.process_command(parse_command('visual_act right 100 120 "Layer swatch" mod=shift'))
        self.assertTrue(ok_res["ok"], ok_res)
        self.assertEqual(len(sent_cmds), 1)
        wire = sent_cmds[0]
        self.assertEqual(wire["args"]["review"], "required")
        self.assertEqual(wire["args"]["modifiers"], "shift")
        self.assertEqual(wire["args"]["operation"], "right")

        # Tampering with extended manipulation fields invalidates PermitIssuer.action_proof
        issuer = PermitIssuer(secret=b"k" * 32)
        permit = issuer.issue(session_id="s", cmd_id="c1", target_app="com.apple.finder", frame_seq=0)
        cross_wire = parse_command('cross_drag 100 200 900 400 "Finder" "Notes" mod=alt').to_wire("c1")
        proof1 = issuer.action_proof(cross_wire, permit)
        tampered = {**cross_wire, "args": {**cross_wire["args"], "dest_app": "Terminal"}}
        self.assertNotEqual(proof1, issuer.action_proof(tampered, permit))

        # StreamGuard deduplicates repeated cross_drag / canvas / visual_act / open_url
        guard = CommandStreamGuard()
        for line in (
            'cross_drag 10 20 300 400 "Finder" "Notes"',
            'visual_act right 50 60 "Swatch"',
            "canvas draw 10 20 100 120",
            'open_url "https://example.com"',
        ):
            c = parse_command(line)
            self.assertTrue(guard.check(c, 1.0)[0])
            self.assertFalse(guard.check(c, 1.2)[0])

        # Stop immediately blocks subsequent commands with zero dispatches
        session.stop_all()
        after_stop = await session.process_command(parse_command("canvas pan 250 250 400 300 space"))
        self.assertEqual((after_stop["ok"], after_stop["status"]), (False, "stopped"))
        self.assertEqual(len(sent_cmds), 1)


if __name__ == "__main__":
    unittest.main()
