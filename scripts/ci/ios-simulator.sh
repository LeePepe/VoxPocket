#!/usr/bin/env bash
# iOS simulator lane (CI, non-required; plan Q13). Builds the multiplatform app for
# the iOS simulator and runs each SPM package's tests on an iOS simulator.
# Every step runs; the script fails if any step failed and prints a summary.
select_iphone_udid() {
    xcrun simctl list devices available -j | python3 -c '
import json, re, sys
devices = json.load(sys.stdin)["devices"]
runtimes = []
for runtime in devices:
    match = re.fullmatch(r"com\.apple\.CoreSimulator\.SimRuntime\.iOS-(\d+(?:-\d+)*)", runtime)
    if match:
        runtimes.append((tuple(map(int, match[1].split("-"))), runtime))
if runtimes:
    phones = [device for device in devices[max(runtimes)[1]]
              if device.get("isAvailable", True) and device.get("udid")
              and device["name"].startswith("iPhone")]
    if phones:
        print(next((device for device in phones if device["name"] == "iPhone 17"), phones[0])["udid"])
'
}

if [ "${BASH_SOURCE[0]}" != "$0" ]; then return; fi
set -uo pipefail

root="$(git rev-parse --show-toplevel)" || exit 1
cd "$root" || exit 1
logs="${IOS_LOG_DIR:-${RUNNER_TEMP:-/tmp}/ios-simulator}"
derived_data="${DERIVED_DATA_PATH:-${RUNNER_TEMP:-$logs}/DerivedData}"
case "$derived_data" in /*) ;; *) derived_data="$root/$derived_data" ;; esac
cloned_packages="${IOS_CLONED_SOURCE_PACKAGES_DIR:-$derived_data/SourcePackages}"
case "$cloned_packages" in /*) ;; *) cloned_packages="$root/$cloned_packages" ;; esac
step_timeout="${IOS_STEP_TIMEOUT_SECONDS:-600}"
mkdir -p "$logs" || exit 1

if ! udid="$(select_iphone_udid)" || [ -z "$udid" ]; then
    echo "::error::no available iPhone simulator on the newest iOS runtime" >&2
    exit 1
fi
destination="platform=iOS Simulator,id=$udid"
echo "[ios] destination: $destination"

run_with_timeout() {
    python3 - "$step_timeout" "$@" <<'PY'
import os, signal, subprocess, sys

timeout = float(sys.argv[1])
cmd = sys.argv[2:]
proc = subprocess.Popen(cmd, start_new_session=True)
try:
    raise SystemExit(proc.wait(timeout=timeout))
except subprocess.TimeoutExpired:
    print(f"[ios] TIMEOUT after {int(timeout)}s: {' '.join(cmd)}", file=sys.stderr, flush=True)
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()
    raise SystemExit(124)
PY
}

failures=()
run() {
    local name="$1"; shift
    echo "::group::$name"
    if run_with_timeout "$@" >"$logs/$name.log" 2>&1; then echo "[ios] PASS $name"
    else echo "[ios] FAIL $name"; tail -40 "$logs/$name.log"; failures+=("$name"); fi
    echo "::endgroup::"
}

command -v xcodegen >/dev/null || brew install xcodegen >/dev/null
(cd VoxPocket && xcodegen generate --spec project.yml >/dev/null)
run app-build xcodebuild -project VoxPocket/VoxPocket.xcodeproj -scheme VoxPocket \
    -derivedDataPath "$derived_data" -clonedSourcePackagesDirPath "$cloned_packages" \
    -destination "$destination" CODE_SIGNING_ALLOWED=NO build
run app-unit-tests-ios xcodebuild -project VoxPocket/VoxPocket.xcodeproj -scheme VoxPocket \
    -derivedDataPath "$derived_data" -clonedSourcePackagesDirPath "$cloned_packages" \
    -destination "$destination" -only-testing:VoxPocketTests/GoldenRoutingTests \
    CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO test

# SwiftPM uses an aggregate scheme for multi-product packages. Listing schemes
# with xcodebuild requires omitting the isolated DerivedData path.
for scheme in VoxDomain-Package VoxInfrastructure-Package VoxApplication VoxPresentation-Package VoxUITesting-Package; do
    package="${scheme%-Package}"
    run "test-$package" bash -c '
        cd "$1" && shift
        if [ ! -f Package.resolved ] && grep -q "https://" Package.swift 2>/dev/null; then
            swift package resolve >/dev/null 2>&1 || true
        fi
        extra_args=()
        if [ -f Package.resolved ]; then
            extra_args+=(-onlyUsePackageVersionsFromResolvedFile)
        fi
        exec xcodebuild "$@" "${extra_args[@]}"
    ' _ "Packages/$package" \
        -scheme "$scheme" -derivedDataPath "$derived_data" \
        -clonedSourcePackagesDirPath "$cloned_packages" \
        -destination "$destination" \
        -skipMacroValidation CODE_SIGNING_ALLOWED=NO test
done

if [ -n "${failures[*]:-}" ]; then
    echo "::error::iOS simulator lane failed: ${failures[*]}"
    printf '%s\n' "${failures[@]}" >"$logs/failures.txt"
    exit 1
fi
echo "[ios] all iOS simulator steps passed"
