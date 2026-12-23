"""Offline regressions for verification on persistent self-hosted runners."""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[3]
RUNTIME = "com.apple.CoreSimulator.SimRuntime."


class RunnerFixture(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="voxpocket runner ")
        self.addCleanup(temporary.cleanup)
        self.scratch = Path(temporary.name).resolve()
        self.repo = self.scratch / "work"
        self.repo.mkdir()
        self.tools = self.scratch / "bin"
        self.tools.mkdir()
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith("GIT_") and key not in
                    {"CI", "RUNNER_TEMP", "DERIVED_DATA_PATH", "IOS_LOG_DIR", "VOXKIT_IOS_DESTINATION"}}
        self.env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                        GIT_AUTHOR_NAME="Runner Test", GIT_AUTHOR_EMAIL="runner@example.invalid",
                        GIT_COMMITTER_NAME="Runner Test", GIT_COMMITTER_EMAIL="runner@example.invalid",
                        PATH=f"{self.tools}:{os.environ['PATH']}")
        self.git(self.repo, "init", "-q")

    def git(self, directory, *args):
        return subprocess.run(["git", "-C", str(directory), *args], env=self.env, check=True,
                              text=True, capture_output=True).stdout.strip()

    def copy(self, relative):
        target = self.repo / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(REPO / relative, target)
        return target

    def run_script(self, relative, *args, success=True):
        result = subprocess.run(["/bin/bash", relative, *args], cwd=self.repo, env=self.env,
                                text=True, capture_output=True)
        if success:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result


class DependencyCheckoutTests(RunnerFixture):
    def setUp(self):
        super().setUp()
        self.source = self.scratch / "dependency fixture"
        self.source.mkdir()
        self.checkout = self.repo / "AppleUITesting"
        self.git(self.source, "init", "-q")
        (self.source / ".gitignore").write_text("cache/\n")
        (self.source / "sample.txt").write_text("old\n")
        self.git(self.source, "add", ".")
        self.git(self.source, "commit", "-qm", "old")
        self.stale = self.git(self.source, "rev-parse", "HEAD")
        (self.source / "sample.txt").write_text("pinned\n")
        self.git(self.source, "commit", "-qam", "pinned")
        self.pinned = self.git(self.source, "rev-parse", "HEAD")
        self.git(self.source, "tag", "-am", "fixture tag", "v0.2.0")
        self.git(self.source, "tag", "-am", "fixture tag", "0.2.3")
        script = self.copy("scripts/ci/fetch-external-deps.sh")
        pins = {"APPLE_UI_TESTING_SHA": self.pinned, "LOKIKIT_SHA": self.pinned,
                "VOXKIT_SHA": self.pinned,
                "LOKIKIT_TAG_OBJECT": self.git(self.source, "rev-parse", "v0.2.0"),
                "VOXKIT_TAG_OBJECT": self.git(self.source, "rev-parse", "0.2.3")}
        content = script.read_text()
        for name, value in pins.items():
            content, count = re.subn(rf'^{name}="[0-9a-f]{{40}}"$', f'{name}="{value}"',
                                     content, flags=re.MULTILINE)
            self.assertEqual(count, 1)
        script.write_text(content)
        self.env.update(CI="true", GIT_ALLOW_PROTOCOL="file", GIT_CONFIG_COUNT="3")
        for index, repo in enumerate(("AppleUITesting", "shared-telemetry", "VoxKit")):
            self.env[f"GIT_CONFIG_KEY_{index}"] = f"url.{self.source.as_uri()}.insteadOf"
            self.env[f"GIT_CONFIG_VALUE_{index}"] = f"https://github.com/LeePepe/{repo}.git"

    def fetch(self):
        return self.run_script("scripts/ci/fetch-external-deps.sh", str(self.repo))

    def assert_clean_pin(self):
        self.assertEqual(self.git(self.checkout, "rev-parse", "HEAD"), self.pinned)
        self.assertEqual(self.git(self.checkout, "status", "--porcelain", "--ignored"), "")
        self.assertEqual((self.checkout / "sample.txt").read_text(), "pinned\n")

    def clone(self, sha):
        self.git(self.repo, "clone", "-q", self.source.as_uri(), str(self.checkout))
        self.git(self.checkout, "checkout", "-q", "--detach", sha)

    def test_ci_replaces_stale_checkout(self):
        self.clone(self.stale)
        self.fetch()
        self.assert_clean_pin()

    def test_ci_replaces_non_git_directory_inside_checkout(self):
        self.checkout.mkdir()
        stale = self.checkout / "unrelated.txt"
        stale.write_text("old runner data\n")
        self.fetch()
        self.assertFalse(stale.exists())
        self.assert_clean_pin()

    def test_ci_replaces_dirty_checkout_at_pin(self):
        self.clone(self.pinned)
        (self.checkout / "sample.txt").write_text("tracked edit\n")
        (self.checkout / "cache").mkdir()
        (self.checkout / "cache" / "artifact").write_text("ignored artifact\n")
        self.fetch()
        self.assert_clean_pin()

    def test_ci_does_not_follow_dependency_symlink(self):
        self.checkout.symlink_to(self.source, target_is_directory=True)
        self.fetch()
        self.assertFalse(self.checkout.is_symlink())
        self.assert_clean_pin()
        self.assertEqual(self.git(self.source, "rev-parse", "HEAD"), self.pinned)

    def test_local_keeps_stale_checkout(self):
        self.clone(self.stale)
        self.env.pop("CI")
        self.assertIn("keeping existing local AppleUITesting", self.fetch().stdout)
        self.assertEqual(self.git(self.checkout, "rev-parse", "HEAD"), self.stale)


class SimulatorVerificationTests(RunnerFixture):
    def setUp(self):
        super().setUp()
        self.copy("scripts/verify")
        self.copy("scripts/ci/ios-simulator.sh")
        (self.repo / "VoxPocket").mkdir()
        self.calls = self.scratch / "calls.jsonl"
        self.devices = self.scratch / "devices.json"
        self.runner_temp = self.scratch / "runner temp"
        self.env.update(TEST_CALLS=str(self.calls), TEST_DEVICES=str(self.devices),
                        RUNNER_TEMP=str(self.runner_temp))
        self.tool("xcodegen", "#!/bin/bash\nexit 0\n")
        self.tool("xcrun", '#!/bin/bash\n[ "$*" = "simctl list devices available -j" ] || exit 1\n'
                  'echo \'["xcrun"]\' >> "$TEST_CALLS"\ncat "$TEST_DEVICES"\n')
        self.tool("xcodebuild", '#!/usr/bin/env python3\nimport json, os, sys\n'
                  'with open(os.environ["TEST_CALLS"], "a") as log:\n'
                  '    print(json.dumps(["xcodebuild", *sys.argv[1:]]), file=log)\n')

    def tool(self, name, body):
        path = self.tools / name
        path.write_text(body)
        path.chmod(0o755)

    def mock_devices(self, newest):
        devices = {f"{RUNTIME}iOS-27-9": [{"name": "iPhone 17", "udid": "older"}],
                   f"{RUNTIME}iOS-27-10": newest,
                   f"{RUNTIME}watchOS-28-0": [{"name": "iPhone 17", "udid": "not-ios"}]}
        self.devices.write_text(json.dumps({"devices": devices}))

    def read_calls(self):
        return [json.loads(line) for line in self.calls.read_text().splitlines()]

    def assert_option(self, command, flag, value):
        self.assertEqual(command.count(flag), 1, command)
        self.assertEqual(command[command.index(flag) + 1], str(value), command)

    def test_macos_app_unit_tests_isolate_derived_data_without_querying_simulators(self):
        self.run_script("scripts/verify", "--app-unit-tests")
        build, = self.read_calls()
        self.assertEqual(build[0], "xcodebuild")
        self.assert_option(build, "-destination", "platform=macOS")
        self.assert_option(build, "-derivedDataPath", self.runner_temp / "DerivedData")

    def test_ios_app_unit_tests_prefer_exact_name_on_newest_numeric_runtime(self):
        self.mock_devices([{"name": "iPhone 17 Pro", "udid": "first"},
                           {"name": "iPhone 17", "udid": "preferred"}])
        self.run_script("scripts/verify", "--app-unit-tests-ios")
        query, build = self.read_calls()
        self.assertEqual(query, ["xcrun"])
        self.assert_option(build, "-destination", "platform=iOS Simulator,id=preferred")
        self.assert_option(build, "-derivedDataPath", self.runner_temp / "DerivedData")

    def test_ios_app_unit_tests_fall_back_to_available_iphone_on_newest_runtime(self):
        self.mock_devices([{"name": "iPad Pro", "udid": "tablet"},
                           {"name": "iPhone 17", "udid": "unavailable", "isAvailable": False},
                           {"name": "iPhone 17 Pro", "udid": "fallback"}])
        self.env["VOXKIT_IOS_DESTINATION"] = ""
        self.run_script("scripts/verify", "--app-unit-tests-ios")
        self.assert_option(self.read_calls()[1], "-destination", "platform=iOS Simulator,id=fallback")

    def test_ios_app_unit_tests_honor_override_without_query(self):
        self.env.update(VOXKIT_IOS_DESTINATION="platform=iOS Simulator,id=explicit",
                        DERIVED_DATA_PATH=str(self.scratch / "custom derived data"))
        self.run_script("scripts/verify", "--app-unit-tests-ios")
        build, = self.read_calls()
        self.assert_option(build, "-destination", self.env["VOXKIT_IOS_DESTINATION"])
        self.assert_option(build, "-derivedDataPath", self.env["DERIVED_DATA_PATH"])

    def test_ios_app_unit_tests_fail_fast_if_newest_runtime_has_no_iphone(self):
        self.mock_devices([{"name": "iPad Pro", "udid": "tablet"}])
        result = self.run_script("scripts/verify", "--app-unit-tests-ios", success=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no available iPhone simulator on the newest iOS runtime", result.stderr)
        self.assertEqual(self.read_calls(), [["xcrun"]])

    def test_macos_app_unit_tests_isolate_derived_data_in_ci_without_runner_temp(self):
        self.env.pop("RUNNER_TEMP")
        self.env["CI"] = "true"
        self.run_script("scripts/verify", "--app-unit-tests")
        build, = self.read_calls()
        self.assert_option(build, "-derivedDataPath", "/tmp/DerivedData")

    def test_macos_app_unit_tests_wrap_xcodebuild_with_ci_heavy_lock_when_available(self):
        self.tool("ci-heavy-lock", '#!/usr/bin/env python3\nimport json, os, subprocess, sys\n'
                  'with open(os.environ["TEST_CALLS"], "a") as log:\n'
                  '    print(json.dumps(["ci-heavy-lock", *sys.argv[1:]]), file=log)\n'
                  'sep = sys.argv.index("--")\n'
                  'raise SystemExit(subprocess.call(sys.argv[sep + 1:]))\n')
        self.run_script("scripts/verify", "--app-unit-tests")
        lock, build = self.read_calls()
        self.assertEqual(lock[:6], ["ci-heavy-lock", "--pool", "xcode", "--slots", "2", "--"])
        self.assertEqual(lock[6], "xcodebuild")
        self.assertEqual(build[0], "xcodebuild")
        self.assert_option(build, "-destination", "platform=macOS")

    def test_ios_app_unit_tests_wrap_xcodebuild_with_sim_lock_when_available(self):
        self.mock_devices([{"name": "iPhone 17", "udid": "preferred"}])
        self.tool("ci-heavy-lock", '#!/usr/bin/env python3\nimport json, os, subprocess, sys\n'
                  'with open(os.environ["TEST_CALLS"], "a") as log:\n'
                  '    print(json.dumps(["ci-heavy-lock", *sys.argv[1:]]), file=log)\n'
                  'sep = sys.argv.index("--")\n'
                  'raise SystemExit(subprocess.call(sys.argv[sep + 1:]))\n')
        self.run_script("scripts/verify", "--app-unit-tests-ios")
        lock, query, build = self.read_calls()
        self.assertEqual(lock[:6], ["ci-heavy-lock", "--pool", "sim", "--slots", "1", "--"])
        self.assertEqual(lock[-1], "--app-unit-tests-ios")
        self.assertEqual(query, ["xcrun"])
        self.assertEqual(build[0], "xcodebuild")
        self.assert_option(build, "-destination", "platform=iOS Simulator,id=preferred")

    def test_simulator_lane_uses_isolated_derived_data_and_logs(self):
        self.mock_devices([{"name": "iPhone 17 Pro", "udid": "first"},
                           {"name": "iPhone 17", "udid": "preferred"}])
        for package in ("VoxDomain", "VoxInfrastructure", "VoxApplication", "VoxPresentation", "VoxUITesting"):
            (self.repo / "Packages" / package).mkdir(parents=True)
        self.run_script("scripts/ci/ios-simulator.sh")
        query, *builds = self.read_calls()
        self.assertEqual(query, ["xcrun"])
        self.assertEqual(len(builds), 7)
        for build in builds:
            self.assert_option(build, "-destination", "platform=iOS Simulator,id=preferred")
            self.assert_option(build, "-derivedDataPath", self.runner_temp / "DerivedData")
            self.assert_option(build, "-clonedSourcePackagesDirPath",
                               self.runner_temp / "DerivedData" / "SourcePackages")
        self.assert_option(builds[4], "-scheme", "VoxApplication")
        self.assertTrue((self.runner_temp / "ios-simulator" / "app-build.log").is_file())

    def test_simulator_lane_enforces_per_step_timeout(self):
        self.mock_devices([{"name": "iPhone 17", "udid": "preferred"}])
        for package in ("VoxDomain", "VoxInfrastructure", "VoxApplication", "VoxPresentation", "VoxUITesting"):
            (self.repo / "Packages" / package).mkdir(parents=True)
        self.tool("xcodebuild", "#!/bin/bash\nsleep 5\n")
        self.env["IOS_STEP_TIMEOUT_SECONDS"] = "0.2"
        result = self.run_script("scripts/ci/ios-simulator.sh", success=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("TIMEOUT", result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
