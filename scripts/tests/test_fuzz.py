"""Synthetic debug-state snapshots only; never contact dinky or post events."""
import copy
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import fuzz


def snapshot():
    area = [0, 25, 1000, 700]
    return {
        "enabled": True, "virtual-mode": True, "focused": 11, "raw-focused": 11,
        "displays": [{"uuid": "vm", "current-space": 99, "visible-area": area, "workspaces": [1, 2]}],
        "virtual-workspaces": {"active": {"vm": 1}, "visible": [1], "homes": {"1": "vm", "2": "vm"}},
        "minimum-sizes": {},
        "windows": [{"id": i, "pid": 7, "normal": True, "minimized": False, "hidden": False,
                     "bundle-id": "com.apple.TextEdit", "virtual-workspace": k, "live-space": 99,
                     "frame": area, "live-frame": area if k == 1 else [998, 690, 1000, 700],
                     "parking-plan": None if k == 1 else [998, 723, 1000, 700]} for i, k in [(11, 1), (12, 2)]],
        "placements": [{"id": i, "space": k, "floating": False} for i, k in [(11, 1), (12, 2)]],
        "trees": [{"space": k, "windows": [i], "expected": {str(i): area}, "mode": "tiles", "fullscreen": 0,
                   "focused": i, "layout-modes": {str(i): "tiles"}, "focus-targets": {}}
                  for i, k in [(11, 1), (12, 2)]],
    }


def pair():
    s = snapshot()
    s["windows"][1].update({"virtual-workspace": 1, "parking-plan": None, "live-frame": [500, 25, 500, 700]})
    s["windows"][0]["live-frame"] = [0, 25, 500, 700]
    s["placements"][1]["space"] = 1
    s["trees"].pop()
    s["trees"][0].update({"windows": [11, 12], "expected": {str(w["id"]): w["live-frame"] for w in s["windows"]},
                          "layout-modes": {"11": "tiles", "12": "tiles"}, "focus-targets": {"right": 12}})
    return s


def on(s, key, focused=None):
    """`s` with workspace `key` shown: its windows restored, every other one parked, `focused` focused."""
    s = copy.deepcopy(s)
    area = s["displays"][0]["visible-area"]
    s["virtual-workspaces"].update(active={"vm": key}, visible=[key])
    s["virtual-workspaces"]["homes"].setdefault(str(key), "vm")
    for w in s["windows"]:
        shown = w["virtual-workspace"] == key
        w["live-frame"] = area if shown else [998, 690, 1000, 700]
        w["parking-plan"] = None if shown else [998, 723, 1000, 700]
    s["focused"] = s["raw-focused"] = focused or 0
    return s


class VirtualProperties(unittest.TestCase):
    def setUp(self):
        # Never compile or run the event helper here: it reads and drives the real desktop.
        for name, value in [("tool", Mock(side_effect=lambda path, source: path)), ("front", Mock(return_value=fuzz.TEXTEDIT))]:
            patcher = patch.object(fuzz.VirtualFuzzer, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        sleep = patch.object(fuzz.time, "sleep")  # the direct switches' pauses
        sleep.start()
        self.addCleanup(sleep.stop)

    def test_mode_guard_precedes_setup_side_effects(self):
        for cls, mode in [(fuzz.VirtualFuzzer, False), (fuzz.Fuzzer, True)]:
            runner = cls(1, "unused")
            runner.ask = Mock(return_value=Mock(returncode=0, stdout=json.dumps({"virtual-mode": mode})))
            with patch.object(fuzz.subprocess, "run") as run, self.assertRaises(ValueError):
                runner.setup()
            run.assert_not_called()

    def test_clamped_corners_only(self):
        s = snapshot()
        self.assertEqual({}, fuzz.check_virtual(s))
        self.assertEqual([1], fuzz.summary(s)["current"])
        w = s["windows"][1]
        w["parking-plan"] = [-998, 723, 1000, 700]
        w["live-frame"] = [-998, 25, 1000, 700]
        self.assertEqual({}, fuzz.check_virtual(s))
        for frame in ([], [0, 25, 1000, 700], [-997, 723, 1000, 700], [-998, 724, 1000, 700],
                      [-998, 24, 1000, 700], [-998, 723, 1001, 700], [-998, 723, 999, 700]):
            w["live-frame"] = frame
            self.assertIn(("leak", 12), fuzz.check_virtual(s))
        # Another height still shows exactly the corner.
        w["live-frame"] = [-998, 723, 1000, 690]
        self.assertEqual({}, fuzz.check_virtual(s))

    def test_parked_frames_survive_a_dock_resize(self):
        # MBP VM seed 42 step 19: minimizing into the Dock grew the work area by 1pt after parking.
        s = snapshot()
        s["displays"][0]["visible-area"] = area = [0, 30, 1024, 681]
        w = s["windows"][1]
        w["parking-plan"], w["live-frame"] = [1022, 708, 1000, 600], [1022, 678, 1000, 600]
        self.assertTrue(fuzz.parked(w["live-frame"], w["parking-plan"], area))
        self.assertNotIn(("leak", 12), fuzz.check_virtual(s))
        for frame in ([1022, 708, 1000, 600], [1022, 30, 1000, 600]):
            self.assertTrue(fuzz.parked(frame, w["parking-plan"], area), frame)
        # Shrinking the area instead can leave the planned corner below it: not accepted.
        self.assertFalse(fuzz.parked([1022, 708, 1000, 600], [1022, 708, 1000, 600], [0, 30, 1024, 679]))

    def test_parked_frames_still_catch_real_leaks(self):
        area, plan = [0, 30, 1024, 681], [1022, 708, 1000, 600]
        for frame in ([1022, 709, 1000, 600],      # below the plan, though 2pt still shows
                      [1022, 29, 1000, 600],       # above the area
                      [1021, 678, 1000, 600],      # wrong x: 3pt of width visible
                      [1023, 678, 1000, 600],      # wrong x: 1pt of width visible
                      [1022, 678, 1, 600],         # too narrow: 1pt of width visible
                      [], None):
            self.assertFalse(fuzz.parked(frame or [], plan, area), frame)
        self.assertFalse(fuzz.parked([1022, 678, 1000, 600], None, area))
        # Parking only moves a window: at any size, exactly the corner showing is parked (MBP VM rapid switches).
        for frame in ([1022, 678, 944, 600], [1022, 678, 456, 600], [1022, 678, 1000, 602]):
            self.assertTrue(fuzz.parked(frame, plan, area), frame)
        # Parked left of the area, a width change shows more or less than the corner.
        left = [-998, 708, 1000, 600]
        self.assertTrue(fuzz.parked(left, left, area))
        for frame in ([-998, 708, 1001, 600], [-998, 708, 999, 600]):
            self.assertFalse(fuzz.parked(frame, left, area), frame)
        # A plan that itself shows more than the corner is not accepted just because the readback matches it.
        self.assertFalse(fuzz.parked([1000, 678, 1000, 600], [1000, 708, 1000, 600], area))
        # Exactly at the bottom edge: zero height visible.
        self.assertFalse(fuzz.parked([1022, 711, 1000, 600], [1022, 711, 1000, 600], area))
        # The parked body must not reach another display.
        self.assertFalse(fuzz.parked([1022, 678, 1000, 600], plan, area, [[1024, 0, 1920, 1080]]))
        self.assertTrue(fuzz.parked([1022, 678, 1000, 600], plan, area, [[-1920, 0, 1920, 1080]]))
        s = snapshot()
        s["displays"].append({"uuid": "right", "current-space": 98, "visible-area": [1000, 25, 1920, 1080],
                              "workspaces": []})
        self.assertIn(("leak", 12), fuzz.check_virtual(s))

    def test_masked_focus_and_wrong_live_geometry(self):
        s = snapshot()
        s["raw-focused"] = 12
        s["windows"][0]["live-frame"] = [998, 700, 1000, 700]
        errors = fuzz.check_virtual(s)
        self.assertTrue({("focus", 12), ("layout", 11), ("offscreen", 11)} <= errors.keys())

    def test_consistent_but_wrong_transition(self):
        s = snapshot()
        errors = fuzz.Intent(here=2, move=(11, 2), focus=12).check(s, s)
        self.assertTrue({("switch", 0), ("assignment", 11), ("follow", 12)} <= errors.keys())
        self.assertIn(("activation", 8), fuzz.Intent(activate=8).check(s, s))

    def test_loss_even_when_removed_from_every_collection(self):
        s = snapshot()
        after = copy.deepcopy(s)
        for collection in ("windows", "placements", "trees"): after[collection].pop()
        self.assertIn(("lost", 12), fuzz.Intent().check(s, after))
        self.assertEqual({}, fuzz.Intent(closed=12).check(s, after))
        s["trees"][0]["windows"].append(12)
        self.assertIn(("duplicate", 12), fuzz.check_virtual(s))

    def test_disabled_restores_even_floating_windows(self):
        s = snapshot()
        s["trees"].pop()
        s["placements"][1].update(floating=True, space=0)
        self.assertEqual({}, fuzz.check_virtual(s))
        s["enabled"] = False
        self.assertIn(("offscreen", 12), fuzz.check_virtual(s))
        s["windows"][1].update({"live-frame": [50, 50, 600, 400], "parking-plan": None})
        self.assertEqual({}, fuzz.check_virtual(s))

    def test_minimum_grows_only_constrained_dimensions_and_still_checks_frames(self):
        s = snapshot()
        s["minimum-sizes"]["11"] = [999, 699]
        s["windows"][0]["live-frame"] = [0, 25, 100, 100]
        self.assertIn(("layout", 11), fuzz.check_virtual(s))
        s["minimum-sizes"]["11"] = [1020, 300]
        s["windows"][0]["live-frame"] = [0, 25, 1020, 700]
        coverage = fuzz.Counter()
        self.assertEqual({}, fuzz.check_virtual(s, coverage))
        self.assertEqual({"frames": 1, "minimum": 1}, coverage)
        s["windows"][0]["live-frame"][0] = 50
        self.assertIn(("layout", 11), fuzz.check_virtual(s))

    def test_classification_and_orphan_placements(self):
        s = snapshot()
        s["placements"][0].update(floating=True, space=0)
        s["trees"].pop(0)
        self.assertEqual({}, fuzz.check_virtual(s))
        self.assertIn(("classification", 11), fuzz.Intent().check(snapshot(), s))
        s["windows"].pop(0)
        self.assertIn(("placement", 11), fuzz.check_virtual(s))
        s["placements"][0].update(floating=False, space=1)
        self.assertIn(("placement", 11), fuzz.check_virtual(s))

    def test_successful_no_op_commands_fail_their_postconditions(self):
        runner = fuzz.VirtualFuzzer(1, "unused")
        runner.cli = Mock(return_value=True)
        s = pair()
        focus, ok = runner.action(s, 12)
        self.assertTrue(ok)
        runner.cli.assert_called_with("focus", "right", "--wrap-around")
        self.assertIn(("follow", 12), focus.check(s, s))
        after = copy.deepcopy(s)
        after["focused"] = after["raw-focused"] = after["trees"][0]["focused"] = 12
        self.assertEqual({}, focus.check(s, after))
        layout, ok = runner.action(s, 13)
        self.assertTrue(ok)
        i, mode = layout.layout
        runner.cli.assert_called_with("layout", "accordion", "--window-id", i)
        self.assertIn(("mode", i), layout.check(s, s))
        after["trees"][0]["layout-modes"][str(i)] = mode
        self.assertEqual({}, layout.check(s, after))  # root can remain tiles

    def test_no_follow_requires_successor_only_when_one_remains(self):
        runner = fuzz.VirtualFuzzer(1, "unused")
        runner.cli = Mock(return_value=True)
        before = pair()
        before["focused"] = before["raw-focused"] = before["trees"][0]["focused"] = 12
        move, _ = runner.action(before, 9)
        runner.cli.assert_called_with("move-window-to-workspace", 2, "--window-id", 12)
        after = snapshot()
        self.assertEqual({}, move.check(before, after))
        after["focused"] = after["raw-focused"] = 0
        self.assertIn(("successor", 12), move.check(before, after))
        before["windows"][0]["minimized"] = after["windows"][0]["minimized"] = True
        self.assertEqual({}, move.check(before, after))

    def test_resume_requires_focus_only_when_parking_displaces_it(self):
        before, after = snapshot(), snapshot()
        before.update(enabled=False, focused=12)
        before["raw-focused"] = 12
        before["windows"][1].update({"live-frame": [50, 50, 600, 400], "parking-plan": None})
        self.assertEqual({}, fuzz.check_virtual(before))
        resume = fuzz.Intent(here=1)
        self.assertEqual({}, resume.check(before, after))
        after["focused"] = after["raw-focused"] = 0
        coverage = fuzz.Counter()
        self.assertIn(("resume-focus", 12), resume.check(before, after, coverage))
        self.assertEqual(1, coverage["resume-successor"])
        self.assertEqual(0, coverage["focus"])
        for prior in (0, 999, 11):
            before["focused"] = before["raw-focused"] = prior
            self.assertEqual({}, resume.check(before, after))
        before["focused"] = before["raw-focused"] = 12
        before["windows"][0]["minimized"] = after["windows"][0]["minimized"] = True
        self.assertEqual({}, resume.check(before, after))

    def test_missing_command_coverage_distinguishes_short_replays(self):
        runner = fuzz.VirtualFuzzer(1, "unused")
        with patch("builtins.print") as output:
            self.assertEqual(0, runner.finish(5, fuzz.Counter()))
            self.assertIn("missing coverage: focus, layout", output.call_args[0][0])
            for missing in ("focus", "layout"):
                coverage = fuzz.Counter(focus=1, layout=1, successor=1, frames=10)
                coverage[missing] = 0
                self.assertEqual(2, runner.finish(50, coverage))
                self.assertIn("missing coverage: " + missing, output.call_args[0][0])
            self.assertEqual(0, runner.finish(150, fuzz.Counter(focus=1, layout=1)))

    def test_switch_to_occupied_workspace_needs_visible_focus(self):
        before, after = snapshot(), snapshot()
        before["virtual-workspaces"]["active"]["vm"] = 2
        after["focused"] = after["raw-focused"] = 0
        self.assertIn(("switch-focus", 1), fuzz.Intent(here=1).check(before, after))

    def test_focus_boundaries_are_not_test_targets(self):
        runner = fuzz.VirtualFuzzer(1, "unused")
        runner.cli = runner.run = runner.mouse = runner.open_doc = Mock(return_value=True)
        runner.state = Mock(return_value=snapshot())
        for step in range(6, 100):
            intent, _ = runner.action(snapshot(), step)
            self.assertFalse(intent.focus and not intent.move)

    def test_seeded_prefix_and_random_commands_are_virtual_only(self):
        def trace():
            runner = fuzz.VirtualFuzzer(123, "dinky")
            runner.run = Mock(return_value=True)
            runner.mouse = runner.open_doc = Mock(return_value=True)
            runner.state = Mock(return_value=pair())
            with patch.object(fuzz.time, "sleep"):
                for step in range(1, 151): runner.action(pair(), step)
            return [call[0] for call in runner.run.call_args_list]
        commands = trace()
        self.assertEqual(commands, trace())
        away, to = (fuzz.SWITCH, "cmdtab", "com.apple.finder"), lambda how: (fuzz.SWITCH, how, fuzz.TEXTEDIT)
        self.assertEqual([c[:2] if c[0] != fuzz.SWITCH else c for c in commands[:15]], [
            ("dinky", "workspace"), ("open", "-a"), ("dinky", "workspace"), away, to("cmdtab"),
            ("dinky", "workspace"), away, to("dock"), away, to("cmdtab"), away, to("dock"),
            ("dinky", "move-window-to-workspace"), ("dinky", "enable"), ("dinky", "enable")])
        self.assertEqual({c[1] for c in commands if c[0] == "dinky"},
                         {"workspace", "move-window-to-workspace", "focus", "layout", "enable", "debug"})
        self.assertEqual({c[1] for c in commands[15:] if c[0] == fuzz.SWITCH}, {"cmdtab", "dock"})
        self.assertTrue(all(c[0] in ("dinky", "open", fuzz.SWITCH) for c in commands))

    def test_short_runs_never_end_disabled(self):
        runner = fuzz.VirtualFuzzer(1, "dinky")
        runner.cli = Mock(return_value=True)
        intent, _ = runner.action(pair(), fuzz.VirtualFuzzer.PREFIX.index("recover") + 1, last=True)
        self.assertTrue(intent.enabled)
        runner.cli.assert_called_with("workspace", 2)

    def test_activation_expectation(self):
        s = snapshot()  # 11 shown on 1, 12 parked on 2
        expect = fuzz.activation_expectation
        self.assertEqual((frozenset({1}), 11), expect(s, 7, {7: 11}))
        # The most recent window is parked but a sibling is shown here: stay, on any shown window.
        self.assertEqual((frozenset({1}), None), expect(s, 7, {7: 12}))
        self.assertEqual((frozenset({1}), None), expect(s, 7, {}))
        empty = on(s, 3)
        self.assertEqual((frozenset({2}), 12), expect(empty, 7, {7: 12}))
        self.assertEqual((frozenset({1}), 11), expect(empty, 7, {7: 11}))
        self.assertEqual((frozenset({1, 2}), None), expect(empty, 7, {7: 99}))  # gone: any of its workspaces
        empty["windows"][1]["minimized"] = True
        self.assertEqual((frozenset({1}), None), expect(empty, 7, {7: 12}))
        self.assertIsNone(expect(empty, 8, {}))

    def test_direct_switch_postconditions(self):
        before = on(snapshot(), 3)
        self.assertEqual({}, fuzz.check_virtual(before))
        intent = fuzz.Intent(activate=7, among=frozenset({2}), target=12, direct="cmdtab", start=before)
        good = on(before, 2, focused=12)
        coverage = fuzz.Counter()
        self.assertEqual({}, intent.check(before, good, coverage))
        self.assertEqual(1, coverage["cmdtab-parked"])
        self.assertIn(("switch", 0), intent.check(before, on(before, 1, focused=11)))
        self.assertIn(("activation-target", 12), intent.check(before, on(before, 1, focused=11)))
        self.assertIn(("activation", 7), intent.check(before, before))  # stayed on the empty workspace
        parked = copy.deepcopy(good)
        parked["focused"] = parked["raw-focused"] = 11  # keyboard focus on the parked document
        self.assertTrue({("focus", 11), ("activation", 7)} <= intent.check(before, parked).keys())
        lost = copy.deepcopy(good)
        for collection in ("windows", "placements", "trees"): lost[collection].pop(0)
        self.assertIn(("lost", 11), intent.check(before, lost))
        # Shown here: stay and focus it.
        shown = fuzz.Intent(activate=7, among=frozenset({1}), target=11, direct="dock")
        here = on(snapshot(), 1, focused=11)
        coverage = fuzz.Counter()
        self.assertEqual({}, shown.check(here, here, coverage))
        self.assertEqual(1, coverage["dock-shown"])
        self.assertIn(("switch", 0), shown.check(here, on(here, 2, focused=12)))

    def test_direct_switch_lands_once(self):
        intent = fuzz.Intent(direct="dock")
        for spaces in ([1], [2], [1, 2]):
            self.assertEqual({}, intent.check_trace(1, spaces), spaces)
        for spaces in ([2, 1], [1, 2, 1], [2, 1, 2], [1, 2, 3]):
            self.assertIn(("bounce", "dock"), intent.check_trace(1, spaces), spaces)
        self.assertEqual({}, fuzz.Intent().check_trace(1, [2, 1]))  # only direct switches are held to it

    def test_direct_switch_steps_away_from_a_frontmost_textedit(self):
        before, away = pair(), on(pair(), 2)
        for front, at_front, how, calls in [
                (fuzz.TEXTEDIT, False, "cmdtab", [("cmdtab", "com.apple.finder"), ("cmdtab", fuzz.TEXTEDIT)]),
                ("com.apple.finder", False, "cmdtab", [("cmdtab", fuzz.TEXTEDIT)]),
                (fuzz.TEXTEDIT, True, "dock", [("dock", fuzz.TEXTEDIT)]),
                (fuzz.TEXTEDIT, True, "cmdtab", [("cmdtab", "com.apple.finder"), ("cmdtab", fuzz.TEXTEDIT)])]:
            runner = fuzz.VirtualFuzzer(1, "dinky")
            runner.run, runner.front, runner.state = Mock(return_value=True), Mock(return_value=front), Mock(return_value=away)
            runner.recent = {7: 12}
            with patch.object(fuzz.time, "sleep"):
                intent, ok = runner.direct(away, how, 7, at_front)
            self.assertTrue(ok)
            self.assertEqual([(fuzz.SWITCH, *c) for c in calls], [c[0] for c in runner.run.call_args_list])
            self.assertEqual((frozenset({1}), 12, how), (intent.among, intent.target, intent.direct))
            self.assertIs(away, intent.start)
        # Cmd-Tab to windowless Finder must not change workspace.
        runner = fuzz.VirtualFuzzer(1, "dinky")
        runner.run, runner.state = Mock(return_value=True), Mock(return_value=on(pair(), 2))
        with patch.object(fuzz.time, "sleep"):
            self.assertFalse(runner.direct(before, "cmdtab", 7, False)[1])
        runner.run.assert_called_once_with(fuzz.SWITCH, "cmdtab", "com.apple.finder")
        self.assertIn("moved workspace 1 -> 2", runner.history[-1])

    def test_prefix_direct_switches_from_an_empty_workspace_expect_the_most_recent_window(self):
        runner = fuzz.VirtualFuzzer(1, "dinky")
        runner.run, runner.front = Mock(return_value=True), Mock(return_value="com.apple.finder")
        s = pair()
        runner.note_focus(s)
        empty = on(s, 2)
        for step, how in [(4, "cmdtab"), (6, "dock")]:
            intent, ok = runner.action(empty, step)
            self.assertTrue(ok)
            self.assertEqual((how, frozenset({1}), 11), (intent.direct, intent.among, intent.target))
        for step, how in [(7, "cmdtab"), (8, "dock")]:
            intent, _ = runner.action(on(s, 1, focused=12), step)
            self.assertEqual((how, frozenset({1}), 11), (intent.direct, intent.among, intent.target))
        runner.note_focus(on(s, 1, focused=12))
        self.assertEqual({7: 12}, runner.recent)

    def test_post_command_trace_includes_animation_polls_and_idle(self):
        def trace(*keys):
            runner = fuzz.VirtualFuzzer(1, "unused")
            states = []
            for key in keys:
                s = snapshot()
                s["virtual-workspaces"]["active"]["vm"] = key
                s["animating"] = []
                states.append(s)
            runner.state = Mock(side_effect=states + [s] * 6)
            # Three animation polls, then the baseline and idle polls.
            with patch.object(fuzz.time, "time", side_effect=[0, 0, 0, .05, .05, .8, .8]), patch.object(fuzz.time, "sleep"):
                return runner.settle()[-1]

        self.assertEqual([1, 2, 1], trace(1, 2, 1, 1))
        self.assertEqual([1, 2, 1], trace(1, 1, 1, 2, 1))
        self.assertEqual([1, 2], trace(1, 2, 2, 2))
        self.assertEqual([2], trace(2, 2, 2, 2))

    def test_quick_launch_checks_return_and_counts_command_time(self):
        before = pair()
        empty = copy.deepcopy(before)
        empty["virtual-workspaces"].update(active={"vm": 2}, visible=[2])
        empty["focused"] = empty["raw-focused"] = 0
        for elapsed, expected in [(300_000_000, True), (301_000_000, False)]:
            runner = fuzz.VirtualFuzzer(1, "dinky")
            runner.run = Mock(return_value=True)
            runner.state = Mock(return_value=empty)
            with patch.object(fuzz.time, "monotonic_ns", side_effect=[100, 100 + elapsed]):
                intent, ok = runner.quick_launch(before)
            self.assertEqual(expected, ok)
            self.assertEqual(not expected, "missed" in runner.history[-1])
            self.assertEqual([("dinky", "workspace", 2), ("open", "-a", "TextEdit")],
                             [call[0] for call in runner.run.call_args_list])
            self.assertEqual({}, intent.check(before, before))
            self.assertIn(("activation", 7), intent.check(before, empty))
            self.assertIn(("switch", 0), intent.check(before, empty))

    def test_quick_launch_requires_an_observed_empty_switch(self):
        runner = fuzz.VirtualFuzzer(1, "dinky")
        runner.run = Mock(return_value=True)
        runner.state = Mock(return_value=pair())
        self.assertFalse(runner.quick_launch(snapshot())[1])
        runner.run.assert_not_called()
        self.assertFalse(runner.quick_launch(pair())[1])
        runner.run.assert_called_once_with("dinky", "workspace", 2)

    def test_rapid_switch_and_restore_invalidate_stale_recent_window(self):
        # Rapid switch through workspace 1 (which holds window 11 of pid 7) to empty workspace 3:
        # macOS may have focused 11 on the way through, so recent[7] must not stay pinned to 12.
        s = on(snapshot(), 2, focused=12)
        runner = fuzz.VirtualFuzzer(1, "dinky")
        runner.cli = Mock(return_value=True)
        runner.recent = {7: 12}
        runner.rng.choice = Mock(side_effect=["rapid", 1, 3, 2])  # intermediate ws 1 has window 11
        _, ok = runner.action(s, len(fuzz.VirtualFuzzer.PREFIX) + 5)
        self.assertTrue(ok)
        self.assertNotIn(7, runner.recent)

        # Rapid switch whose intermediate workspaces hold no windows of pid 7 keeps recent[7].
        s_empty_mid = on(snapshot(), 2, focused=12)
        s_empty_mid["displays"][0]["workspaces"] = [1, 2, 3, 4]
        s_empty_mid["virtual-workspaces"]["homes"]["4"] = "vm"
        runner2 = fuzz.VirtualFuzzer(1, "dinky")
        runner2.cli = Mock(return_value=True)
        runner2.recent = {7: 12}
        runner2.rng.choice = Mock(side_effect=["rapid", 3, 4, 3])  # 3 and 4 are empty
        _, ok = runner2.action(s_empty_mid, len(fuzz.VirtualFuzzer.PREFIX) + 5)
        self.assertTrue(ok)
        self.assertEqual(12, runner2.recent[7])

        # Unminimizing a window of pid 7 can promote it to main window even while Finder stays frontmost.
        s_min = on(snapshot(), 3)
        s_min["windows"][0]["minimized"] = True
        runner3 = fuzz.VirtualFuzzer(1, "dinky")
        runner3.cli = Mock(return_value=True)
        runner3.recent = {7: 12}
        runner3.rng.choice = Mock(side_effect=["restore", s_min["windows"][0]])
        _, ok = runner3.action(s_min, len(fuzz.VirtualFuzzer.PREFIX) + 5)
        self.assertTrue(ok)
        self.assertNotIn(7, runner3.recent)

    def test_host_safe_setup_never_kills_or_closes_foreign_windows(self):
        base = snapshot()
        # Add a Safari window (id 20) and keep pre-existing TextEdit windows (11, 12) as foreign user docs.
        safari = copy.deepcopy(base["windows"][0])
        safari.update(id=20, pid=99, **{"bundle-id": "com.apple.Safari", "virtual-workspace": 1})
        base["windows"].append(safari)

        def with_new_docs(count):
            s = copy.deepcopy(base)
            for k in range(count):
                doc = copy.deepcopy(base["windows"][0])
                doc.update(id=100 + k, pid=7, **{"virtual-workspace": 1})
                s["windows"].append(doc)
            return s

        states = [base, base, with_new_docs(1), with_new_docs(1), with_new_docs(2), with_new_docs(2), with_new_docs(3)]
        runner = fuzz.VirtualFuzzer(1, "dinky", host_safe=True)
        runner.state = Mock(side_effect=states)
        runner.cli = Mock(return_value=True)
        runner.open_doc = Mock(return_value=True)
        with patch.object(fuzz.subprocess, "run") as sub_run, patch.object(fuzz.os, "makedirs"):
            self.assertTrue(runner.setup())
        for call in sub_run.call_args_list:
            cmd = call[0][0]
            self.assertNotIn("pkill", cmd)
            self.assertNotIn("defaults", cmd)
        for call in runner.cli.call_args_list:
            self.assertNotIn("ax-close", call[0])
        self.assertEqual({100, 101, 102}, runner.owned)
        final = with_new_docs(3)
        self.assertEqual([100, 101, 102], [w["id"] for w in runner.windows(final)])

    def test_host_safe_cleanup_closes_only_owned_windows(self):
        s = snapshot()
        safari = copy.deepcopy(s["windows"][0])
        safari.update(id=20, pid=99, **{"bundle-id": "com.apple.Safari", "virtual-workspace": 1})
        owned1 = copy.deepcopy(s["windows"][0])
        owned1.update(id=100, pid=7, **{"virtual-workspace": 1})
        owned2 = copy.deepcopy(s["windows"][0])
        owned2.update(id=101, pid=7, **{"virtual-workspace": 2})
        s["windows"].extend([safari, owned1, owned2])

        runner = fuzz.VirtualFuzzer(1, "dinky", host_safe=True)
        runner.owned = {100, 101}
        runner.state = Mock(return_value=s)
        runner.cli = Mock(return_value=True)
        with patch.object(fuzz, "run_helper_app", return_value=(0, "")) as run_h, \
             patch.object(fuzz.subprocess, "run") as sub_run:
            runner.cleanup_owned()
        closed = [call[0][0] for call in run_h.call_args_list]
        self.assertEqual([("ax-close", 7, 100), ("ax-close", 7, 101)], closed)
        self.assertEqual(("workspace", 1), runner.cli.call_args_list[-1][0])
        self.assertEqual(set(), runner.owned)
        sub_run.assert_called_once_with(["rm", "-rf", fuzz.DOCS], check=False)

    def test_host_safe_mode_guard_precedes_setup_side_effects(self):
        runner = fuzz.VirtualFuzzer(1, "unused", host_safe=True)
        runner.ask = Mock(return_value=Mock(returncode=0, stdout=json.dumps({"virtual-mode": False})))
        with patch.object(fuzz.subprocess, "run") as run, self.assertRaises(ValueError):
            runner.setup()
        run.assert_not_called()

    def test_host_safe_uses_helper_app_for_direct_switches_and_mouse(self):
        away = on(pair(), 2)
        runner = fuzz.VirtualFuzzer(1, "dinky", host_safe=True)
        runner.owned = {11, 12}
        runner.state = Mock(return_value=away)
        runner.recent = {7: 12}
        with patch.object(fuzz, "run_helper_app", side_effect=[(0, "Cmd-Tab x1 to Finder"), (0, "Cmd-Tab x1 to TextEdit")]) as run_h:
            intent, ok = runner.direct(away, "cmdtab", 7, False)
        self.assertTrue(ok)
        self.assertEqual([("cmdtab", "com.apple.finder"), ("cmdtab", fuzz.TEXTEDIT)], [c[0][0] for c in run_h.call_args_list])
        self.assertEqual((frozenset({1}), 12, "cmdtab"), (intent.among, intent.target, intent.direct))

        with patch.object(fuzz, "run_helper_app", return_value=(0, "500 400")) as run_h:
            self.assertTrue(runner.mouse(away))
        self.assertEqual("mouse", run_h.call_args_list[-1][0][0][0])

        s_pair = pair()
        runner.owned = {11, 12}
        with patch.object(fuzz, "run_helper_app", return_value=(0, "")) as run_h:
            self.assertTrue(runner.ax_window("ax-minimize", s_pair["windows"][0]))
            self.assertTrue(runner.ax_window("ax-unminimize", s_pair["windows"][0]))
            self.assertTrue(runner.ax_window("ax-close", s_pair["windows"][1]))
        self.assertEqual([("ax-minimize", 7, 11), ("ax-unminimize", 7, 11), ("ax-close", 7, 12)],
                         [c[0][0] for c in run_h.call_args_list])

    def test_run_helper_app_invokes_open_and_reads_status_and_output(self):
        def fake_open(cmd, **kwargs):
            out_path = cmd[cmd.index("--out") + 1]
            status_path = cmd[cmd.index("--status") + 1]
            with open(out_path, "w") as f: f.write("AX=true Post=true\n")
            with open(status_path, "w") as f: f.write("0\n")
            return Mock(returncode=0, stdout="", stderr="")

        with patch.object(fuzz, "build_helper_app", return_value="/tmp/Fake.app"), \
             patch.object(fuzz.subprocess, "run", side_effect=fake_open) as sub_run:
            code, out = fuzz.run_helper_app(["probe", "--prompt"], app_path="/tmp/Fake.app")
        self.assertEqual((0, "AX=true Post=true"), (code, out))
        cmd = sub_run.call_args[0][0]
        self.assertEqual(["open", "-W", "-n", "-a", "/tmp/Fake.app", "--args"], cmd[:6])
        self.assertEqual(["probe", "--prompt"], cmd[-2:])
