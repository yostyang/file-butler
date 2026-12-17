#!/bin/bash
# 本地无人值守执行器：由 launchd WatchPaths 监听 .release-queue/ 自动触发
# 支持 mode:
#   - "test"    : 运行完整 FB_REQUIRE_SIGNING=1 ./test.sh（编译 + 自测 + GUI + Golden）
#   - "build"   : 编译正式版并安装到 /Applications/文件管家.app
#   - "release" : 运行完整 ./release.sh <version> <notes> 并清理临时产物
set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
QUEUE_DIR="$REPO_DIR/.release-queue"
TRIGGER="$QUEUE_DIR/trigger.json"
RUNNING="$QUEUE_DIR/running.json"
STATUS="$QUEUE_DIR/status.json"
LOG="$QUEUE_DIR/last-result.log"
LOCK_DIR="$QUEUE_DIR/.lock"

export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export LANG="zh_CN.UTF-8"
export LC_ALL="zh_CN.UTF-8"

mkdir -p "$QUEUE_DIR"

# 没有待执行任务时直接退出（避免状态文件写入引发递归重入）
[ -f "$TRIGGER" ] || exit 0

# 互斥锁：防止并发触发
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  exit 0
fi

cleanup() {
  rm -f "$RUNNING"
  rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT

# 原子认领任务
mv "$TRIGGER" "$RUNNING" 2>/dev/null || exit 0

# 使用系统自带 python3 解析 JSON（安全处理多行中文 release notes）
PARSED=$(/usr/bin/python3 - "$RUNNING" <<'PY'
import json, sys, shlex
with open(sys.argv[1], "r", encoding="utf-8") as f:
    d = json.load(f)
for k in ("id", "mode", "version", "notes"):
    v = str(d.get(k, ""))
    print(f"{k.upper()}={shlex.quote(v)}")
PY
) || {
  echo "❌ 解析 trigger.json 失败" > "$LOG"
  exit 1
}
eval "$PARSED"

STARTED_AT="$(date '+%Y-%m-%d %H:%M:%S')"

write_status() {
  local state="$1"
  local code="$2"
  local finished="${3:-}"
  /usr/bin/python3 - "$STATUS" "$ID" "$MODE" "$VERSION" "$state" "$code" "$STARTED_AT" "$finished" <<'PY'
import json, sys
out, jid, mode, ver, state, code, started, finished = sys.argv[1:]
obj = {
    "id": jid,
    "mode": mode,
    "version": ver,
    "state": state,
    "exit_code": int(code),
    "started_at": started,
    "finished_at": finished,
}
tmp = out + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(obj, f, ensure_ascii=False, indent=2)
import os
os.replace(tmp, out)
PY
}

write_status "running" 0 ""

cd "$REPO_DIR"
{
  echo "=== File Butler Auto-Runner ==="
  echo "Task ID : $ID"
  echo "Mode    : $MODE"
  echo "Version : ${VERSION:-N/A}"
  echo "Started : $STARTED_AT"
  echo "==============================="
} > "$LOG"

EXIT_CODE=0
case "$MODE" in
  test)
    FB_REQUIRE_SIGNING=1 ./test.sh >> "$LOG" 2>&1 || EXIT_CODE=$?
    if [ "$EXIT_CODE" -eq 0 ]; then
      rm -rf build build-test >> "$LOG" 2>&1 || true
    fi
    ;;
  build)
    {
      NODMG=1 ./build.sh &&
      pkill -TERM -x FileButler 2>/dev/null || true
      sleep 1
      rm -rf "/Applications/文件管家.app" &&
      cp -R "build/文件管家.app" /Applications/ &&
      open "/Applications/文件管家.app" &&
      rm -rf build
    } >> "$LOG" 2>&1 || EXIT_CODE=$?
    ;;
  release)
    ./release.sh "$VERSION" "$NOTES" >> "$LOG" 2>&1 || EXIT_CODE=$?
    if [ "$EXIT_CODE" -eq 0 ]; then
      rm -rf build build-test >> "$LOG" 2>&1 || true
    fi
    ;;
  ping)
    echo "pong: auto-runner is active under $(whoami) (HOME=$HOME)" >> "$LOG"
    ;;
  *)
    echo "❌ 未知模式：$MODE" >> "$LOG"
    EXIT_CODE=2
    ;;
esac

FINISHED_AT="$(date '+%Y-%m-%d %H:%M:%S')"
echo "=== Finished ($FINISHED_AT) exit=$EXIT_CODE ===" >> "$LOG"

if [ "$EXIT_CODE" -eq 0 ]; then
  write_status "done" 0 "$FINISHED_AT"
  if [ "$MODE" = "release" ]; then
    /usr/bin/osascript -e "display notification \"v$VERSION 已自动测试并发布上线\" with title \"文件管家自动发版\"" 2>/dev/null || true
  elif [ "$MODE" = "test" ]; then
    /usr/bin/osascript -e "display notification \"完整 4 步测试全部通过\" with title \"文件管家自动测试\"" 2>/dev/null || true
  fi
else
  write_status "failed" "$EXIT_CODE" "$FINISHED_AT"
  /usr/bin/osascript -e "display notification \"$MODE 执行失败（exit $EXIT_CODE），请查看 .release-queue/last-result.log\" with title \"文件管家自动任务\"" 2>/dev/null || true
fi

exit "$EXIT_CODE"
