#!/bin/bash
# 采集/会议/暂停/抗干扰 自动化验收（隔离副本，不打扰正在运行的 App）。
set -u

cd "$(dirname "$0")" || exit 1
SRC="./build/RealtimeCap.app"
TMP=$(mktemp -d /tmp/rtcap-verify-meeting.XXXXXX)
AT="$TMP/RealtimeCapTest.app"
LOG="$TMP/log.txt"
DOMAIN="com.realtimecap.desktop.verify-meetingtest"
FAILED=0
say() { printf '%s\n' "$*"; }

if [ ! -d "$SRC" ]; then say "!! 缺 ${SRC}，先 ./build.sh"; exit 2; fi

cleanup() {
  pkill -f "$AT/Contents/MacOS/RealtimeCap" 2>/dev/null
  sleep 0.2
  if [ "$FAILED" = 0 ]; then rm -rf "$TMP"; else say "（产物保留在 ${TMP}）"; fi
}
trap cleanup EXIT

pkill -f "RealtimeCapTest.app/Contents/MacOS/RealtimeCap" 2>/dev/null
sleep 0.2
cp -R "$SRC" "$AT"
PB=/usr/libexec/PlistBuddy
$PB -c "Set :CFBundleIdentifier $DOMAIN" "$AT/Contents/Info.plist" >/dev/null
xattr -cr "$AT"
codesign --force --deep --sign - "$AT" >/dev/null 2>&1

: > "$LOG"
open -g -n --env RTCAP_LOG_PATH="$LOG" --env RTCAP_MEETING_ROOT="$TMP/meetings" "$AT" --args -RTCAP_MEETINGPROBE YES
for _ in $(seq 1 30); do
  grep -q "meetingprobe: done" "$LOG" 2>/dev/null && break
  sleep 0.5
done

say "== 探针输出 =="
grep -E "meetingprobe: (PASS|FAIL|done)" "$LOG" | sed 's/^/  /'

FAILED=0
chk() {
  if [ "$2" = "1" ]; then say "  [PASS] $1"; else say "  [FAIL] $1  $3"; FAILED=1; fi
}
check_key() {
  chk "$1" "$(grep -c "meetingprobe: PASS $1\b" "$LOG")" "未通过或未输出"
}
check() {
  chk "$1" "$([ "$2" -ge 1 ] && echo 1 || echo 0)" "$3"
}

say ""
say "== 断言 =="
chk "探针正常收尾" "$(grep -q "meetingprobe: done failures=0" "$LOG" && echo 1 || echo 0)" "缺 done 或 failures>0"
chk "无 FAIL 项" "$([ "$(grep -c "meetingprobe: FAIL" "$LOG")" = "0" ] && echo 1 || echo 0)" "存在 FAIL"
check_key "recorder-wav-format"
check_key "recorder-folder-name"
check_key "recorder-collision"
check_key "recorder-header-backfill"
check_key "recorder-finish-exact"
check_key "recorder-pause-appends-same-file"
check_key "writer-start-marker"
check_key "writer-3-cols"
check_key "writer-pause-markers"
check_key "writer-stop-footer"
check_key "writer-file-exists"
check_key "writer-stopped-ignores"
check_key "writer-late-meeting"
check_key "writer-separate-4-cols"
check_key "meeting-off-no-folder"
check_key "writer-write-failure-hook"

say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
