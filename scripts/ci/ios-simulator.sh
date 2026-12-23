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
mkdir -p "$logs" || exit 1

if ! udid="$(select_iphone_udid)" || [ -z "$udid" ]; then
    echo "::error::no available iPhone simulator on the newest iOS runtime" >&2
    exit 1
fi
destination="platform=iOS Simulator,id=$udid"
echo "[ios] destination: $destination"

failures=()
run() {
    local name="$1"; shift
    echo "::group::$name"
    if "$@" >"$logs/$name.log" 2>&1; then echo "[ios] PASS $name"
    else echo "[ios] FAIL $name"; tail -40 "$logs/$name.log"; failures+=("$name"); fi
    echo "::endgroup::"
}

command -v xcodegen >/dev/null || brew install xcodegen >/dev/null
(cd VoxPocket && xcodegen generate --spec project.yml >/dev/null)
run app-build xcodebuild -project VoxPocket/VoxPocket.xcodeproj -scheme VoxPocket \
    -derivedDataPath "$derived_data" -destination "$destination" CODE_SIGNING_ALLOWED=NO build
run app-unit-tests-ios xcodebuild -project VoxPocket/VoxPocket.xcodeproj -scheme VoxPocket \
    -derivedDataPath "$derived_data" -destination "$destination" -only-testing:VoxPocketTests/GoldenRoutingTests \
    CODE_SIGNING_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO test

test_package() (
    cd "Packages/$1" || exit 1
    xcodebuild -scheme "$2" -derivedDataPath "$derived_data" -destination "$destination" \
        -skipMacroValidation CODE_SIGNING_ALLOWED=NO test
)

# SwiftPM uses an aggregate scheme for multi-product packages. Listing schemes
# with xcodebuild requires omitting the isolated DerivedData path.
for scheme in VoxDomain-Package VoxInfrastructure-Package VoxApplication VoxPresentation-Package VoxUITesting-Package; do
    package="${scheme%-Package}"
    run "test-$package" test_package "$package" "$scheme"
done

if [ -n "${failures[*]:-}" ]; then
    echo "::error::iOS simulator lane failed: ${failures[*]}"
    printf '%s\n' "${failures[@]}" >"$logs/failures.txt"
    exit 1
fi
echo "[ios] all iOS simulator steps passed"
