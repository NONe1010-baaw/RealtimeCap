#!/bin/bash
# 「近似重复」验收。
#
# 用户实测:播放中同一句被识别两次,两条只差一个字(水缸/龟缸)、末尾多了省略号。
# 文本相等判重与音频区间判重都拦不住。这里断言"近似判据"与"合并后只留一条"。
#
# 用法: ./verify-near.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
LOG=/tmp/rtcap.log
DOMAIN=com.realtimecap.desktop
TMP=$(mktemp -d /tmp/rtcap-near.XXXXXX)
FAILED=0
say() { printf '%s\n' "$*"; }

cleanup() { killall RealtimeCap 2>/dev/null; sleep 1; }
trap cleanup EXIT

defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
cleanup
: > "$LOG"
defaults write "$DOMAIN" RTCAP_NEARPROBE -bool YES
open "$APP"
for _ in $(seq 1 20); do grep -q "nearprobe: done" "$LOG" 2>/dev/null && break; sleep 1; done
defaults delete "$DOMAIN" RTCAP_NEARPROBE 2>/dev/null

say "== 探针输出 =="
grep -E "nearprobe|近似重复" "$LOG" | sed 's/^/  /'

get() { grep "nearprobe: $1 " "$LOG" | sed 's/.*repeated=//' | head -1; }
CUES=$(grep "nearprobe: cues=" "$LOG" | sed 's/.*cues=\([0-9]*\).*/\1/' | head -1)
LASTLEN=$(grep "nearprobe: cues=" "$LOG" | sed 's/.*末条字数=\([0-9]*\).*/\1/' | head -1)
PENDING=$(grep "nearprobe: cues=" "$LOG" | sed 's/.*pending=\([0-9]*\).*/\1/' | head -1)

say ""
say "== 断言 =="
chk() { if [ "$2" = "1" ]; then say "  [PASS] $1"; else say "  [FAIL] $1  $3"; FAILED=1; fi; }

chk "差一个字的两次识别判为同一句" "$([ "$(get 差一字)" = "true" ] && echo 1 || echo 0)" "实际 $(get 差一字)"
chk "完全不同的句子不误判" "$([ "$(get 完全不同)" = "false" ] && echo 1 || echo 0)" "实际 $(get 完全不同)"
chk "长短悬殊不误判" "$([ "$(get 长短悬殊)" = "false" ] && echo 1 || echo 0)" "实际 $(get 长短悬殊)"
chk "合并后历史只留 1 条" "$([ "${CUES:-0}" = "1" ] && echo 1 || echo 0)" "实际 ${CUES:-空}"
chk "保留的是更完整的那条(43 字)" "$([ "${LASTLEN:-0}" = "43" ] && echo 1 || echo 0)" "实际 ${LASTLEN:-空}"
chk "没有残留在队列里" "$([ "${PENDING:-x}" = "0" ] && echo 1 || echo 0)" "实际 ${PENDING:-空}"

say ""
cleanup
[ -f "$TMP/defaults.plist" ] && defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say "已还原配置"
say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
