"""Focused safe-path tests for the standalone #96 drag-space CLI (no host events posted)."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
WRAPPER = ROOT / "scripts" / "drag-space.sh"


@unittest.skipUnless(sys.platform == "darwin", "requires macOS CoreGraphics")
class DragSpaceSafePathTests(unittest.TestCase):
    def test_native_unit_logic(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "drag-space-unit-test"
            compiled = subprocess.run([
                "xcrun", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
                str(Path(__file__).with_name("drag_space_test.m")),
                "-framework", "ApplicationServices",
                "-framework", "CoreGraphics",
                "-framework", "Foundation",
                "-o", str(executable),
            ], capture_output=True, text=True)
            self.assertEqual(compiled.returncode, 0, compiled.stdout + compiled.stderr)
            result = subprocess.run([str(executable)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_cli_help_exits_zero(self):
        result = subprocess.run([str(WRAPPER), "--help"], capture_output=True, text=True, cwd=ROOT)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Usage: drag-space <left|right>", result.stdout)
        self.assertIn("--countdown", result.stdout)
        self.assertIn("--dry-run", result.stdout)

    def test_cli_invalid_arguments_exit_two_without_side_effects(self):
        cases = [
            ([], "missing direction"),
            (["up"], "invalid direction"),
            (["left", "right"], "direction specified more than once"),
            (["right", "--unknown"], "unknown option"),
            (["right", "--countdown", "-1"], "invalid --countdown"),
            (["right", "--countdown", "99"], "invalid --countdown"),
            (["right", "--titlebar-height", "10"], "invalid --titlebar-height"),
        ]
        for args, expected in cases:
            with self.subTest(args=args):
                result = subprocess.run([str(WRAPPER), *args], capture_output=True, text=True, cwd=ROOT)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn(expected, result.stderr)

    @unittest.skipUnless(shutil.which("just"), "requires just")
    def test_just_recipe_quotes_arguments(self):
        marker = "pwn_should_not_execute"
        bad_arg = f"invalid; echo {marker}"
        result = subprocess.run(
            ["just", "drag-space", bad_arg],
            capture_output=True,
            text=True,
            cwd=ROOT,
        )
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn(f"invalid direction (expected 'left' or 'right'): {bad_arg}", result.stderr)
        self.assertNotIn(f"\n{marker}\n", result.stdout)
