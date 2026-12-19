#!/usr/bin/env bash
# gate-precommit.sh — 增量 layer 级发现(秒级)。全量与重验证在 CI required。
# 只对暂存改动涉及的 Packages/<layer> 跑 swift build + swift test,并跑 frontmatter 防腐。
# 由 .githooks/pre-commit 直接调用;可被本地 --no-verify 绕过(CI 照样拦)。
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"
cd "$REPO"
python3 scripts/gates/check_private_config.py || exit 1

staged="$(git diff --cached --name-only --diff-filter=ACMR)"
[ -z "$staged" ] && exit 0

# frontmatter 一改就校验(秒级、无副作用)
if echo "$staged" | grep -qE '(tech-context\.md|Package\.swift|scripts/gates/check_frontmatter\.py)'; then
  echo "[pre-commit] frontmatter 防腐校验"
  python3 scripts/gates/check_frontmatter.py || exit 1
fi

# 映射到受影响的仓库内 layer(Packages/<name>)
# 若该层在 tech-context.md 声明了轻量 test 过滤（如 VoxPresentation 排除弹窗渲染 target），沿用之，确保零弹窗。
layers="$(echo "$staged" | grep -oE '^Packages/[^/]+' | sort -u)"
fail=0
while IFS= read -r L; do
  [ -z "$L" ] && continue
  [ -d "$L" ] || continue
  name="$(basename "$L")"
  echo "[pre-commit] build+test [$name]"
  swift build --package-path "$L" --explicit-target-dependency-import-check error >/tmp/pc-$name.log 2>&1 \
    || { echo "❌ build [$name]"; tail -25 /tmp/pc-$name.log; fail=1; continue; }
  test_filter=""
  if [ -f "$L/tech-context.md" ]; then
    test_filter="$(sed -nE 's/^test:.*--filter[[:space:]]+([^[:space:]]+).*/\1/p' "$L/tech-context.md" | head -n 1)"
  fi
  if [ -n "$test_filter" ]; then
    swift test --package-path "$L" --explicit-target-dependency-import-check error --filter "$test_filter" >>/tmp/pc-$name.log 2>&1 \
      || { echo "❌ test [$name]"; tail -35 /tmp/pc-$name.log; fail=1; }
  else
    swift test --package-path "$L" --explicit-target-dependency-import-check error >>/tmp/pc-$name.log 2>&1 \
      || { echo "❌ test [$name]"; tail -35 /tmp/pc-$name.log; fail=1; }
  fi
done <<< "$layers"

# 顶层 app 壳(VoxPocket/VoxPocket/**)是分钟级 xcodebuild —— 不在此跑,交 CI required。
if echo "$staged" | grep -qE '^VoxPocket/VoxPocket/'; then
  echo "[pre-commit] ℹ️ 改动含 app 壳(VoxPocket/VoxPocket/**)——其 xcodebuild 全量验证归 CI,不在本地阻塞。"
fi

[ "$fail" -eq 0 ] || { echo "修复后重新 commit(勿 --no-verify;CI 照样拦)"; exit 1; }
exit 0
