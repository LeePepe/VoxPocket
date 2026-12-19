#!/usr/bin/env python3
"""Run repository test groups with fail-closed, sorted discovery and timeout enforcement."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import math
import os
from pathlib import Path
import subprocess
import sys


REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_TIMEOUT = 120.0


def parse_positive_timeout(value: str) -> float:
    """Validate and convert timeout argument to a finite positive float."""
    try:
        val = float(value)
    except (ValueError, TypeError) as exc:
        raise argparse.ArgumentTypeError(f"Timeout must be a positive finite number, got {value!r}") from exc

    if not math.isfinite(val) or val <= 0:
        raise argparse.ArgumentTypeError(f"Timeout must be a finite positive number (> 0), got {value!r}")

    return val


def discover_paths(pattern: str, base_dir: Path) -> list[Path]:
    """Find files matching pattern under base_dir, sorted deterministically."""
    if not base_dir.is_dir():
        return []
    matches = sorted(base_dir.glob(pattern))
    return [p for p in matches if p.is_file()]

# Progressive 6DQ tiering for scripts/tests/test_*.py.
# Every discovered test_*.py must belong to exactly one tier (fail-closed) so
# new tests can never be silently skipped while keeping local dev fast and
# zero-popup.
APP_PYTHON_FAST = frozenset({
    "test_app_startup.py",
    "test_blob_telemetry_release.py",
    "test_export_compliance.py",
    "test_quick_record_release.py",
    "test_testflight_freshness.py",
    "test_testflight_schedule.py",
    "test_watch_signing.py",
})

APP_PYTHON_HEAVY = frozenset({
    "test_app_logging.py",
    "test_golden_drift.py",
    "test_golden_routing.py",
    "test_menu_bar_launch.py",
    "test_realtime_config.py",
    "test_startup_interaction.py",
})


def partition_app_python_paths(paths: list[Path]) -> tuple[list[Path], list[Path], list[Path]]:
    """Split discovered scripts/tests/test_*.py into (fast, heavy, unclassified).

    Every discovered test must be explicitly assigned to APP_PYTHON_FAST or
    APP_PYTHON_HEAVY; unclassified tests cause callers to fail closed.
    """
    overlap = APP_PYTHON_FAST & APP_PYTHON_HEAVY
    if overlap:
        raise ValueError(f"Overlapping app-python tier assignment: {sorted(overlap)}")

    fast: list[Path] = []
    heavy: list[Path] = []
    unclassified: list[Path] = []
    for path in paths:
        if path.name in APP_PYTHON_FAST:
            fast.append(path)
        elif path.name in APP_PYTHON_HEAVY:
            heavy.append(path)
        else:
            unclassified.append(path)
    return fast, heavy, unclassified


def _run_python_paths(
    repo_root: Path,
    paths: list[Path],
    *,
    label: str,
    timeout: float = DEFAULT_TIMEOUT,
) -> int:
    """Execute a sorted list of Python test scripts directly with sys.executable."""
    print(f"[run_repository_tests] Discovered {len(paths)} {label} python test(s) under scripts/tests:")
    for path in paths:
        try:
            rel = path.relative_to(repo_root)
        except ValueError:
            rel = path
        print(f"  - {rel}")

    def _run_one(path: Path) -> tuple[Path, int, str, str]:
        try:
            rel = path.relative_to(repo_root)
        except ValueError:
            rel = path
        try:
            proc = subprocess.run(
                [sys.executable, str(path)],
                cwd=str(repo_root),
                timeout=timeout,
                capture_output=True,
                text=True,
            )
            return rel, proc.returncode, proc.stdout, proc.stderr
        except subprocess.TimeoutExpired:
            return rel, 124, "", f"[run_repository_tests] Test timed out after {timeout}s: {rel}\n"
        except OSError as exc:
            return rel, 1, "", f"[run_repository_tests] Failed to spawn {rel}: {exc}\n"

    max_workers = min(4, len(paths))
    with ThreadPoolExecutor(max_workers=max_workers) as pool:
        results = list(pool.map(_run_one, paths))

    first_failure = 0
    for rel, code, stdout, stderr in results:
        print(f"\n[run_repository_tests] Result {rel} (exit={code})")
        if stdout:
            print(stdout, end="" if stdout.endswith("\n") else "\n")
        if stderr:
            print(stderr, end="" if stderr.endswith("\n") else "\n", file=sys.stderr)
        if code != 0 and first_failure == 0:
            print(f"[run_repository_tests] Test failed with exit code {code}: {rel}", file=sys.stderr)
            first_failure = code

    return first_failure


def _discover_app_python_tier(repo_root: Path, tier: str) -> tuple[list[Path] | None, int]:
    """Discover scripts/tests/test_*.py and fail closed on empty or unclassified files."""
    tests_dir = repo_root / "scripts" / "tests"
    paths = discover_paths("test_*.py", tests_dir)
    if not paths:
        print("[run_repository_tests] Error: no matching python tests found in scripts/tests", file=sys.stderr)
        return None, 1

    try:
        fast, heavy, unclassified = partition_app_python_paths(paths)
    except ValueError as exc:
        print(f"[run_repository_tests] Error: {exc}", file=sys.stderr)
        return None, 1

    if unclassified:
        names = ", ".join(p.name for p in unclassified)
        print(
            "[run_repository_tests] Error: unclassified python test(s) in scripts/tests: "
            f"{names}. Assign each to APP_PYTHON_FAST or APP_PYTHON_HEAVY in "
            "scripts/ci/run_repository_tests.py.",
            file=sys.stderr,
        )
        return None, 1

    if tier == "all":
        return paths, 0
    if tier == "fast":
        if not fast:
            print("[run_repository_tests] Error: no matching fast python tests found in scripts/tests", file=sys.stderr)
            return None, 1
        return fast, 0
    if tier == "heavy":
        if not heavy:
            print("[run_repository_tests] Error: no matching heavy python tests found in scripts/tests", file=sys.stderr)
            return None, 1
        return heavy, 0
    print(f"[run_repository_tests] Error: unknown app-python tier: {tier}", file=sys.stderr)
    return None, 2


def run_app_python(repo_root: Path, timeout: float = DEFAULT_TIMEOUT, *, tier: str = "all") -> int:
    """Execute discovered scripts/tests/test_*.py for the requested tier (all, fast, or heavy)."""
    paths, status = _discover_app_python_tier(repo_root, tier)
    if status != 0 or paths is None:
        return status
    label = "app-python" if tier == "all" else f"app-python-{tier}"
    return _run_python_paths(repo_root, paths, label=label, timeout=timeout)


def run_app_python_fast(repo_root: Path, timeout: float = DEFAULT_TIMEOUT) -> int:
    """Execute lightweight, zero-popup, offline scripts/tests/test_*.py tests."""
    return run_app_python(repo_root, timeout=timeout, tier="fast")


def run_app_python_heavy(repo_root: Path, timeout: float = DEFAULT_TIMEOUT) -> int:
    """Execute heavy, GUI-popup, or remote-fetching scripts/tests/test_*.py tests."""
    return run_app_python(repo_root, timeout=timeout, tier="heavy")


def run_packaging_ruby(repo_root: Path, timeout: float = DEFAULT_TIMEOUT) -> int:
    """Execute every scripts/tests/test_*.rb with caller-provided Ruby environment."""
    tests_dir = repo_root / "scripts" / "tests"
    paths = discover_paths("test_*.rb", tests_dir)
    if not paths:
        print("[run_repository_tests] Error: no matching ruby tests found in scripts/tests", file=sys.stderr)
        return 1

    ruby_bin = os.environ.get("RUBY", "ruby")

    print(f"[run_repository_tests] Discovered {len(paths)} ruby test(s) under scripts/tests:")
    for path in paths:
        try:
            rel = path.relative_to(repo_root)
        except ValueError:
            rel = path
        print(f"  - {rel}")

    for path in paths:
        try:
            rel = path.relative_to(repo_root)
        except ValueError:
            rel = path
        print(f"\n[run_repository_tests] Running {rel} ...")
        try:
            proc = subprocess.run([ruby_bin, str(path)], cwd=str(repo_root), timeout=timeout)
            if proc.returncode != 0:
                print(f"[run_repository_tests] Test failed with exit code {proc.returncode}: {rel}", file=sys.stderr)
                return proc.returncode
        except subprocess.TimeoutExpired:
            print(f"[run_repository_tests] Test timed out after {timeout}s: {rel}", file=sys.stderr)
            return 124
        except OSError as exc:
            print(f"[run_repository_tests] Failed to spawn {rel}: {exc}", file=sys.stderr)
            return 1

    return 0


def run_icons_python(repo_root: Path, timeout: float = DEFAULT_TIMEOUT) -> int:
    """Execute icon unittest suite via python3 -m unittest discover."""
    icons_dir = repo_root / "scripts" / "icons"
    paths = discover_paths("test_*.py", icons_dir)
    if not paths:
        print("[run_repository_tests] Error: no matching python tests found in scripts/icons", file=sys.stderr)
        return 1

    print(f"[run_repository_tests] Discovered {len(paths)} icon test(s) under scripts/icons:")
    for path in paths:
        try:
            rel = path.relative_to(repo_root)
        except ValueError:
            rel = path
        print(f"  - {rel}")

    print("\n[run_repository_tests] Running unittest discovery for scripts/icons ...")
    try:
        proc = subprocess.run(
            [sys.executable, "-m", "unittest", "discover", "-s", str(icons_dir), "-p", "test_*.py"],
            cwd=str(icons_dir),
            timeout=timeout
        )
        if proc.returncode != 0:
            print(f"[run_repository_tests] Icon tests failed with exit code {proc.returncode}", file=sys.stderr)
            return proc.returncode
    except subprocess.TimeoutExpired:
        print(f"[run_repository_tests] Icon tests timed out after {timeout}s", file=sys.stderr)
        return 124
    except OSError as exc:
        print(f"[run_repository_tests] Failed to spawn unittest discovery: {exc}", file=sys.stderr)
        return 1

    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run repository test groups with fail-closed discovery.")
    parser.add_argument(
        "group",
        choices=["app-python", "app-python-fast", "app-python-heavy", "packaging-ruby", "icons-python"],
        help="Test group to run"
    )
    parser.add_argument(
        "--timeout",
        type=parse_positive_timeout,
        default=DEFAULT_TIMEOUT,
        help=f"Per-test timeout in seconds (default: {DEFAULT_TIMEOUT})"
    )

    args = parser.parse_args(argv)

    if args.group == "app-python":
        return run_app_python(REPO_ROOT, timeout=args.timeout)
    elif args.group == "app-python-fast":
        return run_app_python_fast(REPO_ROOT, timeout=args.timeout)
    elif args.group == "app-python-heavy":
        return run_app_python_heavy(REPO_ROOT, timeout=args.timeout)
    elif args.group == "packaging-ruby":
        return run_packaging_ruby(REPO_ROOT, timeout=args.timeout)
    elif args.group == "icons-python":
        return run_icons_python(REPO_ROOT, timeout=args.timeout)
    else:
        print(f"Unknown group: {args.group}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
