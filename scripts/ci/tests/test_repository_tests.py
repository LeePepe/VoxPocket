#!/usr/bin/env python3
"""Unit tests for repository test discovery CLI."""
import argparse
import importlib.util
import io
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

CI = Path(__file__).resolve().parents[1]
CLI = CI / "run_repository_tests.py"

spec = importlib.util.spec_from_file_location("run_repository_tests", CLI)
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


class RepositoryTestsDiscoveryTests(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp_dir.cleanup)
        self.root = Path(self.temp_dir.name)

    def test_parse_positive_timeout_valid_values(self):
        self.assertEqual(runner.parse_positive_timeout("120"), 120.0)
        self.assertEqual(runner.parse_positive_timeout("0.5"), 0.5)
        self.assertEqual(runner.parse_positive_timeout("1e2"), 100.0)

    def test_parse_positive_timeout_invalid_boundary_values(self):
        invalid_inputs = ["0", "0.0", "-1", "-0.01", "nan", "NaN", "inf", "-inf", "Infinity", "-Infinity", "abc", ""]
        for val in invalid_inputs:
            with self.subTest(val=val):
                with self.assertRaises(argparse.ArgumentTypeError):
                    runner.parse_positive_timeout(val)

    def test_cli_timeout_argument_boundary_rejection(self):
        invalid_values = ["0", "-5", "nan", "NaN", "inf", "-inf", "Infinity", "-Infinity", "invalid"]
        for val in invalid_values:
            with self.subTest(val=val):
                proc = subprocess.run(
                    [sys.executable, str(CLI), "app-python", "--timeout", val],
                    capture_output=True,
                    text=True
                )
                self.assertNotEqual(proc.returncode, 0)
                self.assertIn("error: argument --timeout:", proc.stderr)

    def test_discover_paths_returns_sorted_files(self):
        scripts_tests = self.root / "scripts" / "tests"
        scripts_tests.mkdir(parents=True)
        (scripts_tests / "test_z.py").write_text("# z")
        (scripts_tests / "test_a.py").write_text("# a")
        (scripts_tests / "test_m.py").write_text("# m")
        (scripts_tests / "not_a_test.py").write_text("# ignore")

        paths = runner.discover_paths("test_*.py", scripts_tests)
        names = [p.name for p in paths]
        self.assertEqual(names, ["test_a.py", "test_m.py", "test_z.py"])

    def test_discover_paths_nonexistent_dir_returns_empty(self):
        paths = runner.discover_paths("test_*.py", self.root / "nonexistent")
        self.assertEqual(paths, [])

    def test_app_python_sorted_logging_and_direct_execution(self):
        scripts_tests = self.root / "scripts" / "tests"
        scripts_tests.mkdir(parents=True)
        trace_file = self.root / "app_python_trace.log"

        for name in ("test_z_last.py", "test_a_first.py", "test_m_middle.py"):
            (scripts_tests / name).write_text(
                f"import sys\n"
                f"with open(r'{trace_file}', 'a') as f:\n"
                f"    f.write('{name}\\n')\n"
                f"sys.exit(0)\n"
            )

        stdout_buf = io.StringIO()
        real_executor = runner.ThreadPoolExecutor
        with (
            patch.object(runner, "APP_PYTHON_FAST", frozenset({"test_a_first.py", "test_m_middle.py", "test_z_last.py"})),
            patch.object(runner, "APP_PYTHON_HEAVY", frozenset()),
            patch.object(runner, "ThreadPoolExecutor", side_effect=lambda max_workers=None: real_executor(max_workers=1)),
            patch("sys.stdout", stdout_buf),
        ):
            code = runner.run_app_python(self.root)

        self.assertEqual(code, 0)
        output = stdout_buf.getvalue()

        # Assert sorted discovery logging
        lines = output.splitlines()
        discovered_indices = [
            i for i, line in enumerate(lines) if "scripts/tests/test_" in line and "-" in line
        ]
        self.assertEqual(len(discovered_indices), 3)
        self.assertIn("test_a_first.py", lines[discovered_indices[0]])
        self.assertIn("test_m_middle.py", lines[discovered_indices[1]])
        self.assertIn("test_z_last.py", lines[discovered_indices[2]])

        # Assert direct execution in sorted order
        executed = trace_file.read_text().splitlines()
        self.assertEqual(executed, ["test_a_first.py", "test_m_middle.py", "test_z_last.py"])

    def test_app_python_fast_and_heavy_tiers_partition_real_repo_without_gaps(self):
        real_scripts = runner.discover_paths("test_*.py", runner.REPO_ROOT / "scripts" / "tests")
        fast, heavy, unclassified = runner.partition_app_python_paths(real_scripts)
        self.assertEqual(unclassified, [])
        self.assertEqual(len(fast) + len(heavy), len(real_scripts))
        self.assertEqual(set(p.name for p in fast), set(runner.APP_PYTHON_FAST))
        self.assertEqual(set(p.name for p in heavy), set(runner.APP_PYTHON_HEAVY))
        self.assertEqual(runner.APP_PYTHON_FAST & runner.APP_PYTHON_HEAVY, frozenset())

    def test_app_python_fast_runs_only_fast_tier_and_heavy_runs_only_heavy_tier(self):
        scripts_tests = self.root / "scripts" / "tests"
        scripts_tests.mkdir(parents=True)
        fast_trace = self.root / "fast.log"
        heavy_trace = self.root / "heavy.log"

        for name in ("test_app_startup.py", "test_export_compliance.py"):
            (scripts_tests / name).write_text(
                f"with open(r'{fast_trace}', 'a') as f:\n"
                f"    f.write('{name}\\n')\n"
            )
        for name in ("test_menu_bar_launch.py", "test_golden_routing.py"):
            (scripts_tests / name).write_text(
                f"with open(r'{heavy_trace}', 'a') as f:\n"
                f"    f.write('{name}\\n')\n"
            )

        with patch("sys.stdout", io.StringIO()):
            self.assertEqual(runner.run_app_python_fast(self.root), 0)
        self.assertEqual(sorted(fast_trace.read_text().splitlines()), ["test_app_startup.py", "test_export_compliance.py"])
        self.assertFalse(heavy_trace.exists())

        with patch("sys.stdout", io.StringIO()):
            self.assertEqual(runner.run_app_python_heavy(self.root), 0)
        self.assertEqual(sorted(heavy_trace.read_text().splitlines()), ["test_golden_routing.py", "test_menu_bar_launch.py"])

    def test_app_python_unclassified_file_fails_closed_for_all_tiers(self):
        scripts_tests = self.root / "scripts" / "tests"
        scripts_tests.mkdir(parents=True)
        (scripts_tests / "test_app_startup.py").write_text("import sys\nsys.exit(0)\n")
        (scripts_tests / "test_menu_bar_launch.py").write_text("import sys\nsys.exit(0)\n")
        (scripts_tests / "test_unclassified_canary.py").write_text("import sys\nsys.exit(0)\n")

        for fn in (runner.run_app_python, runner.run_app_python_fast, runner.run_app_python_heavy):
            with self.subTest(fn=fn.__name__):
                stderr_buf = io.StringIO()
                with patch("sys.stderr", stderr_buf):
                    code = fn(self.root)
                self.assertEqual(code, 1)
                self.assertIn("unclassified python test(s)", stderr_buf.getvalue())
                self.assertIn("test_unclassified_canary.py", stderr_buf.getvalue())

    def test_app_python_empty_fails_closed(self):
        scripts_tests = self.root / "scripts" / "tests"
        scripts_tests.mkdir(parents=True)
        stderr_buf = io.StringIO()
        with patch("sys.stderr", stderr_buf):
            code = runner.run_app_python(self.root)
        self.assertEqual(code, 1)
        self.assertIn("no matching python tests found", stderr_buf.getvalue())

    def test_app_python_child_failure_propagates(self):
        scripts_tests = self.root / "scripts" / "tests"
        scripts_tests.mkdir(parents=True)
        (scripts_tests / "test_app_startup.py").write_text("import sys\nsys.exit(0)\n")
        (scripts_tests / "test_export_compliance.py").write_text("import sys\nsys.exit(42)\n")

        stderr_buf = io.StringIO()
        with patch("sys.stderr", stderr_buf):
            code = runner.run_app_python(self.root)
        self.assertEqual(code, 42)
        self.assertIn("Test failed with exit code 42", stderr_buf.getvalue())

    def test_app_python_timeout_fails_closed(self):
        scripts_tests = self.root / "scripts" / "tests"
        scripts_tests.mkdir(parents=True)
        (scripts_tests / "test_app_startup.py").write_text("import time\ntime.sleep(5)\n")

        stderr_buf = io.StringIO()
        with patch("sys.stderr", stderr_buf):
            code = runner.run_app_python(self.root, timeout=0.1)
        self.assertEqual(code, 124)
        self.assertIn("Test timed out after 0.1s", stderr_buf.getvalue())

    def test_packaging_ruby_sorted_logging_and_environment_handoff(self):
        scripts_tests = self.root / "scripts" / "tests"
        scripts_tests.mkdir(parents=True)
        trace_file = self.root / "ruby_trace.log"

        (scripts_tests / "test_z_pkg.rb").write_text("# ruby z")
        (scripts_tests / "test_a_pkg.rb").write_text("# ruby a")

        mock_ruby = self.root / "mock_ruby.py"
        mock_ruby.write_text(
            "import os, sys\n"
            "gem_path = os.environ.get('GEM_PATH')\n"
            "sentinel = os.environ.get('FASTLANE_SENTINEL')\n"
            "if gem_path != 'test_gem_path' or sentinel != 'sentinel_123':\n"
            "    sys.stderr.write('Missing or invalid GEM_PATH / FASTLANE_SENTINEL\\n')\n"
            "    sys.exit(99)\n"
            "arg = sys.argv[1] if len(sys.argv) > 1 else ''\n"
            f"with open(r'{trace_file}', 'a') as f:\n"
            "    f.write(f'{arg}|{gem_path}|{sentinel}\\n')\n"
            "sys.exit(0)\n"
        )

        wrapper = self.root / "ruby_wrapper.sh"
        wrapper.write_text(f"#!/bin/sh\n{sys.executable} {mock_ruby} \"$@\"\n")
        wrapper.chmod(0o755)

        old_env = dict(os.environ)
        os.environ["RUBY"] = str(wrapper)
        os.environ["GEM_PATH"] = "test_gem_path"
        os.environ["FASTLANE_SENTINEL"] = "sentinel_123"

        try:
            stdout_buf = io.StringIO()
            with patch("sys.stdout", stdout_buf):
                code = runner.run_packaging_ruby(self.root)
            self.assertEqual(code, 0)
        finally:
            os.environ.clear()
            os.environ.update(old_env)

        output = stdout_buf.getvalue()
        lines = output.splitlines()
        discovered_indices = [
            i for i, line in enumerate(lines) if "scripts/tests/test_" in line and "-" in line
        ]
        self.assertEqual(len(discovered_indices), 2)
        self.assertIn("test_a_pkg.rb", lines[discovered_indices[0]])
        self.assertIn("test_z_pkg.rb", lines[discovered_indices[1]])

        executed = trace_file.read_text().splitlines()
        self.assertEqual(len(executed), 2)
        self.assertTrue(executed[0].startswith(str(scripts_tests / "test_a_pkg.rb")))
        self.assertTrue(executed[1].startswith(str(scripts_tests / "test_z_pkg.rb")))
        self.assertIn("test_gem_path|sentinel_123", executed[0])
        self.assertIn("test_gem_path|sentinel_123", executed[1])

    def test_packaging_ruby_empty_fails_closed(self):
        scripts_tests = self.root / "scripts" / "tests"
        scripts_tests.mkdir(parents=True)
        stderr_buf = io.StringIO()
        with patch("sys.stderr", stderr_buf):
            code = runner.run_packaging_ruby(self.root)
        self.assertEqual(code, 1)
        self.assertIn("no matching ruby tests found", stderr_buf.getvalue())

    def test_packaging_ruby_child_failure_propagates(self):
        scripts_tests = self.root / "scripts" / "tests"
        scripts_tests.mkdir(parents=True)
        (scripts_tests / "test_pkg.rb").write_text("# ruby")

        mock_ruby = self.root / "mock_ruby_fail.py"
        mock_ruby.write_text("import sys\nsys.exit(37)\n")

        wrapper = self.root / "ruby_wrapper_fail.sh"
        wrapper.write_text(f"#!/bin/sh\n{sys.executable} {mock_ruby} \"$@\"\n")
        wrapper.chmod(0o755)

        old_ruby = os.environ.get("RUBY")
        os.environ["RUBY"] = str(wrapper)
        try:
            stderr_buf = io.StringIO()
            with patch("sys.stderr", stderr_buf):
                code = runner.run_packaging_ruby(self.root)
            self.assertEqual(code, 37)
            self.assertIn("Test failed with exit code 37", stderr_buf.getvalue())
        finally:
            if old_ruby is not None:
                os.environ["RUBY"] = old_ruby
            else:
                os.environ.pop("RUBY", None)

    def test_packaging_ruby_timeout_fails_closed(self):
        scripts_tests = self.root / "scripts" / "tests"
        scripts_tests.mkdir(parents=True)
        (scripts_tests / "test_pkg.rb").write_text("# ruby")

        mock_ruby = self.root / "mock_ruby_hang.py"
        mock_ruby.write_text("import time\ntime.sleep(5)\n")

        wrapper = self.root / "ruby_wrapper_hang.sh"
        wrapper.write_text(f"#!/bin/sh\n{sys.executable} {mock_ruby} \"$@\"\n")
        wrapper.chmod(0o755)

        old_ruby = os.environ.get("RUBY")
        os.environ["RUBY"] = str(wrapper)
        try:
            stderr_buf = io.StringIO()
            with patch("sys.stderr", stderr_buf):
                code = runner.run_packaging_ruby(self.root, timeout=0.1)
            self.assertEqual(code, 124)
            self.assertIn("Test timed out after 0.1s", stderr_buf.getvalue())
        finally:
            if old_ruby is not None:
                os.environ["RUBY"] = old_ruby
            else:
                os.environ.pop("RUBY", None)

    def test_icons_python_discovery_dispatch_observable(self):
        scripts_icons = self.root / "scripts" / "icons"
        scripts_icons.mkdir(parents=True)
        marker_file = self.root / "icon_executed.marker"

        (scripts_icons / "test_icon_feature.py").write_text(
            f"import unittest\n"
            f"class IconTest(unittest.TestCase):\n"
            f"    def test_observable_execution(self):\n"
            f"        with open(r'{marker_file}', 'w') as f:\n"
            f"            f.write('ICON_EXECUTED_OK')\n"
            f"        self.assertTrue(True)\n"
        )

        stdout_buf = io.StringIO()
        with patch("sys.stdout", stdout_buf):
            code = runner.run_icons_python(self.root)

        self.assertEqual(code, 0)
        self.assertIn("scripts/icons/test_icon_feature.py", stdout_buf.getvalue())
        self.assertTrue(marker_file.is_file())
        self.assertEqual(marker_file.read_text(), "ICON_EXECUTED_OK")

    def test_icons_python_empty_fails_closed(self):
        scripts_icons = self.root / "scripts" / "icons"
        scripts_icons.mkdir(parents=True)
        stderr_buf = io.StringIO()
        with patch("sys.stderr", stderr_buf):
            code = runner.run_icons_python(self.root)
        self.assertEqual(code, 1)
        self.assertIn("no matching python tests found", stderr_buf.getvalue())

    def test_icons_python_child_failure_propagates(self):
        scripts_icons = self.root / "scripts" / "icons"
        scripts_icons.mkdir(parents=True)
        (scripts_icons / "test_icon_fail.py").write_text(
            "import unittest\n"
            "class IconFailTest(unittest.TestCase):\n"
            "    def test_fails(self):\n"
            "        self.fail('intended failure')\n"
        )

        stderr_buf = io.StringIO()
        with patch("sys.stderr", stderr_buf):
            code = runner.run_icons_python(self.root)
        self.assertNotEqual(code, 0)
        self.assertIn("Icon tests failed with exit code", stderr_buf.getvalue())

    def test_icons_python_timeout_fails_closed(self):
        scripts_icons = self.root / "scripts" / "icons"
        scripts_icons.mkdir(parents=True)
        (scripts_icons / "test_icon_hang.py").write_text(
            "import time, unittest\n"
            "class IconHangTest(unittest.TestCase):\n"
            "    def test_hangs(self):\n"
            "        time.sleep(5)\n"
        )

        stderr_buf = io.StringIO()
        with patch("sys.stderr", stderr_buf):
            code = runner.run_icons_python(self.root, timeout=0.1)
        self.assertEqual(code, 124)
        self.assertIn("Icon tests timed out after 0.1s", stderr_buf.getvalue())

    def test_cli_invocation_invalid_group_fails(self):
        proc = subprocess.run(
            [sys.executable, str(CLI), "invalid-group"],
            capture_output=True,
            text=True
        )
        self.assertNotEqual(proc.returncode, 0)

    def test_cli_invocation_help_works(self):
        proc = subprocess.run(
            [sys.executable, str(CLI), "--help"],
            capture_output=True,
            text=True
        )
        self.assertEqual(proc.returncode, 0)
        self.assertIn("app-python", proc.stdout)
        self.assertIn("app-python-fast", proc.stdout)
        self.assertIn("app-python-heavy", proc.stdout)
        self.assertIn("packaging-ruby", proc.stdout)
        self.assertIn("icons-python", proc.stdout)


if __name__ == "__main__":
    unittest.main()
