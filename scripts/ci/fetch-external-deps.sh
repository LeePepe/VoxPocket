#!/usr/bin/env bash
# Check out AppleUITesting at its pinned full SHA next to the repository root
# (project.yml references ../../AppleUITesting). Used by CI; locally it only fills
# missing directories. LokiKit is resolved by SwiftPM from shared-telemetry exact
# 0.2.0 after this guard verifies the immutable annotated tag and peeled commit.
#   scripts/ci/fetch-external-deps.sh [DEST]   (default: parent of the repository)
set -euo pipefail

LOKIKIT_REPO="LeePepe/shared-telemetry"
LOKIKIT_TAG="v0.2.0"
LOKIKIT_TAG_OBJECT="8d85333eb3c039378f116f082d0f59b0b08207a5"
LOKIKIT_SHA="903f4b9bc01cfcfeba3ce96e13519d841781b40a"

VOXKIT_REPO="LeePepe/VoxKit"
VOXKIT_TAG="0.2.3"
VOXKIT_TAG_OBJECT="a28150c48c20998dd65027bab3e2586508281c1f"
VOXKIT_SHA="316ae3c8007e5623c7844c2f779cf5ebf4785a1e"

APPLE_UI_TESTING_REPO="LeePepe/AppleUITesting"
APPLE_UI_TESTING_SHA="e6be2fcdf83341a9f3000a4cc489237655461a07"

root="$(git rev-parse --show-toplevel)"
# Never let an inherited GIT_DIR (hooks) redirect the dependency checkouts into this repository.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
dest="${1:-$(cd "$root/.." && pwd)}"

# Manifests select exact 0.2.0; this guard fails if its annotated tag is ever retargeted.
# Package.resolved is gitignored per repo policy.
verify_lokikit_tag() {
    local refs sha ref peeled="" plain=""
    if ! refs="$(git ls-remote "https://github.com/$LOKIKIT_REPO.git" "refs/tags/$LOKIKIT_TAG^{}" "refs/tags/$LOKIKIT_TAG")"; then
        refs=""
    fi
    while read -r sha ref; do
        case "$ref" in
            "refs/tags/$LOKIKIT_TAG^{}") peeled="$sha" ;;
            "refs/tags/$LOKIKIT_TAG") plain="$sha" ;;
        esac
    done <<< "$refs"
    if [ -z "$plain" ] || [ -z "$peeled" ]; then
        echo "[deps] error: cannot verify annotated LokiKit $LOKIKIT_TAG from $LOKIKIT_REPO" >&2
        exit 1
    fi
    if [ "$plain" != "$LOKIKIT_TAG_OBJECT" ] || [ "$peeled" != "$LOKIKIT_SHA" ]; then
        echo "[deps] error: LokiKit $LOKIKIT_TAG object/commit is $plain/$peeled, expected $LOKIKIT_TAG_OBJECT/$LOKIKIT_SHA" >&2
        exit 1
    fi
    echo "[deps] LokiKit $LOKIKIT_TAG $LOKIKIT_TAG_OBJECT -> $LOKIKIT_SHA"
}

# Manifests select exact 0.2.0; this guard fails if its annotated tag is retargeted.
verify_voxkit_tag() {
    local refs sha ref peeled="" plain=""
    if ! refs="$(git ls-remote "https://github.com/$VOXKIT_REPO.git" "refs/tags/$VOXKIT_TAG^{}" "refs/tags/$VOXKIT_TAG")"; then
        refs=""
    fi
    while read -r sha ref; do
        case "$ref" in
            "refs/tags/$VOXKIT_TAG^{}") peeled="$sha" ;;
            "refs/tags/$VOXKIT_TAG") plain="$sha" ;;
        esac
    done <<< "$refs"
    if [ -z "$plain" ] || [ -z "$peeled" ]; then
        echo "[deps] error: cannot verify annotated VoxKit $VOXKIT_TAG from $VOXKIT_REPO" >&2
        exit 1
    fi
    if [ "$plain" != "$VOXKIT_TAG_OBJECT" ] || [ "$peeled" != "$VOXKIT_SHA" ]; then
        echo "[deps] error: VoxKit $VOXKIT_TAG object/commit is $plain/$peeled, expected $VOXKIT_TAG_OBJECT/$VOXKIT_SHA" >&2
        exit 1
    fi
    echo "[deps] VoxKit $VOXKIT_TAG $VOXKIT_TAG_OBJECT -> $VOXKIT_SHA"
}

fetch() {
    local repo="$1" sha="$2" name="$3" dir="$dest/$3" have status
    case "$name" in
        ''|.|..|*/*) echo "[deps] error: invalid dependency directory name" >&2; exit 1 ;;
    esac
    if [ -z "$dest" ] || [ "$dir" != "$dest/$name" ]; then
        echo "[deps] error: invalid dependency destination" >&2
        exit 1
    fi
    if [ -z "${CI:-}" ] && [ -e "$dir" ]; then
        have="$(git -C "$dir" rev-parse HEAD 2>/dev/null || true)"
        if [ "$have" = "$sha" ]; then echo "[deps] $name at $sha"; return 0; fi
        echo "[deps] keeping existing local $name (${have:-not a git checkout}); CI uses $sha"
        return 0
    fi
    if [ -n "${CI:-}" ] && { [ -e "$dir" ] || [ -L "$dir" ]; }; then
        local parent
        parent="$(CDPATH='' cd -P -- "$dest" && pwd)"
        case "$root/" in
            "${parent%/}/$name/"*) echo "[deps] error: refusing to replace the caller's checkout" >&2; exit 1 ;;
        esac
        if [ ! -L "$dir" ] && [ -d "$dir/.git" ] && [ ! -L "$dir/.git" ] &&
            have="$(git -C "$dir" rev-parse HEAD 2>/dev/null)" && [ "$have" = "$sha" ] &&
            status="$(git -C "$dir" status --porcelain --untracked-files=normal --ignored=matching)" && [ -z "$status" ]; then
            echo "[deps] $name at $sha"
            return 0
        fi
        echo "[deps] replacing existing CI checkout of $name with $sha"
        rm -rf -- "$dir"
    fi
    git init -q -- "$dir"
    git -C "$dir" fetch -q --depth=1 "https://github.com/$repo.git" "$sha"
    git -C "$dir" checkout -q --detach FETCH_HEAD
    [ "$(git -C "$dir" rev-parse HEAD)" = "$sha" ] || { echo "[deps] $name is not $sha" >&2; exit 1; }
    echo "[deps] $name <- $repo@$sha"
}

verify_lokikit_tag
verify_voxkit_tag
fetch "$APPLE_UI_TESTING_REPO" "$APPLE_UI_TESTING_SHA" AppleUITesting
