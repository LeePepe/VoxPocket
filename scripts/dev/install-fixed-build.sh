#!/usr/bin/env bash
# Build a Release macOS VoxPocket.app from main and install it to /Applications/VoxPocket.app,
# then relaunch the app so merges to main are immediately live on the local Mac.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

promote_staged_bundle() {
  local stage="$1"
  local app_dst="$2"
  local failure_mode="${3:-none}"
  local parent name backup attempt

  parent="$(dirname "$app_dst")"
  name="$(basename "$app_dst")"
  [ -d "$parent" ] || { echo "Missing destination parent: $parent" >&2; return 1; }
  [ -e "$stage" ] || { echo "Missing staged bundle: $stage" >&2; return 1; }
  [ -d "$stage" ] || { echo "Staged bundle is not a directory: $stage" >&2; return 1; }
  [ ! -L "$stage" ] || { echo "Staged bundle must not be a symlink: $stage" >&2; return 1; }
  [ "$(dirname "$stage")" = "$parent" ] || { echo "Staging and destination must share a parent directory" >&2; return 1; }
  case "$stage" in
    "$parent/.$name.staging."*) ;;
    *) echo "Unexpected staging path: $stage" >&2; return 1 ;;
  esac

  backup=""
  if [ -e "$app_dst" ] || [ -L "$app_dst" ]; then
    for attempt in 0 1 2 3 4 5 6 7 8 9; do
      backup="${TMPDIR:-/tmp}/VoxPocket-replaced-$$-${attempt}.app"
      [ ! -e "$backup" ] && [ ! -L "$backup" ] && break
      backup=""
    done
    [ -n "$backup" ] || { echo "No collision-free backup path" >&2; return 1; }
    if ! mv -n "$app_dst" "$backup"; then
      echo "Could not move existing destination out of $parent" >&2
      return 1
    fi
    if [ -e "$app_dst" ] || [ -L "$app_dst" ] || [ ! -e "$backup" ]; then
      echo "Could not safely move existing destination to backup" >&2
      return 1
    fi
  fi

  if [ "$failure_mode" = "promote" ]; then
    :
  else
    mv -n "$stage" "$app_dst" || true
  fi
  if [ -e "$stage" ] || [ ! -e "$app_dst" ]; then
    if [ -n "$backup" ]; then
      if [ -e "$app_dst" ] || [ -L "$app_dst" ]; then
        echo "Rollback refused to overwrite unexpected destination; original remains at $backup" >&2
        return 1
      fi
      mv -n "$backup" "$app_dst" || true
      if [ -e "$backup" ] || [ ! -e "$app_dst" ]; then
        echo "Rollback failed; original remains at $backup" >&2
        return 1
      fi
    fi
    echo "Could not promote staged bundle: $stage" >&2
    return 1
  fi
  printf '%s\n' "$backup"
}

if [ "${1:-}" = "--self-test" ]; then
  SELF_TEST_ROOT="$REPO_ROOT/.install-fixed-self-test.$$"
  [ ! -e "$SELF_TEST_ROOT" ] && [ ! -L "$SELF_TEST_ROOT" ] || { echo "Self-test path already exists: $SELF_TEST_ROOT" >&2; exit 1; }
  mkdir "$SELF_TEST_ROOT"
  trap 'rm -rf "$SELF_TEST_ROOT"' EXIT

  fixture="$SELF_TEST_ROOT/fixture.app"
  destination="$SELF_TEST_ROOT/Applications/VoxPocket.app"
  mkdir -p "$fixture" "$(dirname "$destination")"
  printf 'new bundle' > "$fixture/marker"
  mkdir -p "$destination"
  printf 'old writable bundle' > "$destination/marker"
  stage="$(dirname "$destination")/.VoxPocket.app.staging.$$"
  cp -R "$fixture" "$stage"
  backup="$(promote_staged_bundle "$stage" "$destination")"
  [ -d "$backup" ] && [ "$(cat "$backup/marker")" = 'old writable bundle' ] || { echo 'Existing destination backup failed' >&2; exit 1; }
  [ "$(cat "$destination/marker")" = 'new bundle' ] || { echo 'Promotion failed' >&2; exit 1; }
  rm -rf "$backup"

  collision="${TMPDIR:-/tmp}/VoxPocket-replaced-$$-0.app"
  mkdir "$collision"
  printf 'collision fixture' > "$collision/marker"
  rm -rf "$destination"
  mkdir -p "$destination"
  printf 'old collision-safe bundle' > "$destination/marker"
  stage="$(dirname "$destination")/.VoxPocket.app.staging.$$"
  cp -R "$fixture" "$stage"
  backup="$(promote_staged_bundle "$stage" "$destination")"
  [ "$(cat "$collision/marker")" = 'collision fixture' ] || { echo 'Existing backup collision was overwritten' >&2; exit 1; }
  [ "$backup" = "${TMPDIR:-/tmp}/VoxPocket-replaced-$$-1.app" ] || { echo 'Backup chooser did not advance to the next collision-safe candidate' >&2; exit 1; }
  [ -d "$backup" ] && [ "$(cat "$backup/marker")" = 'old collision-safe bundle' ] || { echo 'Collision-safe backup failed' >&2; exit 1; }

  rm -rf "$destination"
  mkdir -p "$destination"
  printf 'old rollback bundle' > "$destination/marker"
  stage="$(dirname "$destination")/.VoxPocket.app.staging.$$"
  cp -R "$fixture" "$stage"
  if promote_staged_bundle "$stage" "$destination" promote >/dev/null 2>&1; then
    echo 'Injected promotion failure unexpectedly succeeded' >&2
    exit 1
  fi
  [ "$(cat "$destination/marker")" = 'old rollback bundle' ] || { echo 'Rollback failed to restore original bundle' >&2; exit 1; }

  echo '[install-fixed] synthetic installer self-test passed'
  exit 0
fi

APP_DST="${VOXPOCKET_INSTALL_PATH:-/Applications/VoxPocket.app}"
BUNDLE_ID="com.leepepe.voxpocket"
TMP_DD="$(mktemp -d "${TMPDIR:-/tmp}/voxpocket-fixed-build.XXXXXX")"
ENTITLEMENTS_TMP="$(mktemp "${TMPDIR:-/tmp}/voxpocket-fixed-entitlements.XXXXXX.plist")"
PRODUCTS="$TMP_DD/Build/Products/Release"

PBXPROJ_PATH="$REPO_ROOT/VoxPocket/VoxPocket.xcodeproj/project.pbxproj"
PBXPROJ_BACKUP="$(mktemp "${TMPDIR:-/tmp}/voxpocket-pbxproj-backup.XXXXXX")"
HAD_PBXPROJ=0
if [ -f "$PBXPROJ_PATH" ]; then
  HAD_PBXPROJ=1
  cp -p "$PBXPROJ_PATH" "$PBXPROJ_BACKUP"
fi

cleanup() {
  if [ "$HAD_PBXPROJ" -eq 1 ] && [ -f "$PBXPROJ_BACKUP" ]; then
    cp -p "$PBXPROJ_BACKUP" "$PBXPROJ_PATH" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_DD" "$ENTITLEMENTS_TMP" "$PBXPROJ_BACKUP"
}
trap cleanup EXIT

if [ -x "$REPO_ROOT/scripts/ci/fetch-external-deps.sh" ]; then
  "$REPO_ROOT/scripts/ci/fetch-external-deps.sh"
fi

echo "[install-fixed] generating VoxPocket.xcodeproj via XcodeGen"
(cd "$REPO_ROOT/VoxPocket" && xcodegen generate --spec project.yml)

echo "[install-fixed] building Release macOS VoxPocket.app → $TMP_DD"
xcodebuild \
  -project "$REPO_ROOT/VoxPocket/VoxPocket.xcodeproj" \
  -scheme VoxPocket \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath "$TMP_DD" \
  OBJROOT="$TMP_DD/Build/Intermediates.noindex" \
  SYMROOT="$TMP_DD/Build/Products" \
  CONFIGURATION_BUILD_DIR="$PRODUCTS" \
  CODE_SIGN_IDENTITY=- \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  build

APP_SRC="$PRODUCTS/VoxPocket.app"
if [ ! -d "$APP_SRC" ]; then
  echo "[install-fixed] ERROR: built app bundle not found at $APP_SRC" >&2
  exit 1
fi

python3 "$REPO_ROOT/scripts/gates/check_private_config.py" --bundle "$APP_SRC"

cat > "$ENTITLEMENTS_TMP" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.app-sandbox</key>
	<true/>
	<key>com.apple.security.device.audio-input</key>
	<true/>
	<key>com.apple.security.network.client</key>
	<true/>
	<key>com.apple.security.automation.apple-events</key>
	<true/>
	<key>com.apple.security.files.user-selected.read-only</key>
	<true/>
</dict>
</plist>
PLIST

echo "[install-fixed] signing VoxPocket.app (inside-out ad-hoc with sandbox + audio entitlements)"
p1_list="$(mktemp)"
find "$APP_SRC/Contents" -type f \( -perm +111 -o -name "*.dylib" \) \
  ! -path "$APP_SRC/Contents/MacOS/VoxPocket" \
  -print0 > "$p1_list"

while IFS= read -r -d '' leaf; do
  filetype="$(/usr/bin/file -b "$leaf")"
  case "$filetype" in
    *Mach-O*)
      codesign --force --sign - --entitlements "$ENTITLEMENTS_TMP" "$leaf"
      ;;
  esac
done < "$p1_list"
rm -f "$p1_list"

p2_list="$(mktemp)"
find "$APP_SRC/Contents" -depth -type d \
  \( -name "*.xpc" -o -name "*.appex" -o -name "*.app" -o -name "*.framework" \) \
  -print0 > "$p2_list"

while IFS= read -r -d '' bundle; do
  codesign --force --sign - --entitlements "$ENTITLEMENTS_TMP" "$bundle"
done < "$p2_list"
rm -f "$p2_list"

codesign --force --sign - --entitlements "$ENTITLEMENTS_TMP" "$APP_SRC"
codesign --verify --deep --strict "$APP_SRC"

if [ "${VOXPOCKET_BUILD_ONLY:-0}" = "1" ]; then
  echo "[install-fixed] VOXPOCKET_BUILD_ONLY=1 set; verified bundle at $APP_SRC"
  exit 0
fi

echo "[install-fixed] stopping existing $BUNDLE_ID instance (if running)"
osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
for _ in 1 2 3 4 5; do
  pids="$(pgrep -x VoxPocket || true)"
  [ -z "$pids" ] && break
  sleep 0.4
done
for pid in $(pgrep -x VoxPocket || true); do
  kill "$pid" >/dev/null 2>&1 || true
done

echo "[install-fixed] installing to $APP_DST"
APP_PARENT="$(dirname "$APP_DST")"
STAGE_DST="$APP_PARENT/.$(basename "$APP_DST").staging.$$"
if [ -e "$STAGE_DST" ] || [ -L "$STAGE_DST" ]; then
  echo "[install-fixed] ERROR: refusing to overwrite unexpected staging path $STAGE_DST" >&2
  exit 1
fi
ditto "$APP_SRC" "$STAGE_DST"
if ! promote_staged_bundle "$STAGE_DST" "$APP_DST"; then
  echo "[install-fixed] ERROR: install promotion failed; staged bundle retained at $STAGE_DST" >&2
  exit 1
fi

if [ "${VOXPOCKET_NO_RELAUNCH:-0}" != "1" ]; then
  echo "[install-fixed] launching $APP_DST"
  open -a "$APP_DST" || true
fi

echo "[install-fixed] ✅ installed $APP_DST"
