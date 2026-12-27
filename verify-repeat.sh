#!/bin/bash
# 「同段音频重复定稿」验收。
#
# 真实故障:视频暂停/切桌面后,识别器每隔几秒重吐一次完全相同的定稿,
# rangeEnd 不动、asr 延迟不变。按墙钟(3 秒)判重挡不住间隔更长的重复。
# 这里断言"按音频区间判重"的判据本身。
#
# 用法: ./verify-repeat.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
LOG=/tmp/rtcap.log
DOMAIN=com.realtimecap.desktop
TMP=$(mktemp -d /tmp/rtcap-rep.XXXXXX)
FAILED=0
say() { printf '%s\n' "$*"; }

cleanup() { killall RealtimeCap 2>/dev/null; sleep 1; }
trap cleanup EXIT

defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
cleanup
: > "$LOG"
defaults write "$DOMAIN" RTCAP_RANGEPROBE -bool YES
open "$APP"
for _ in $(seq 1 15); do grep -q "rangeprobe: done" "$LOG" 2>/dev/null && break; sleep 1; done
defaults delete "$DOMAIN" RTCAP_RANGEPROBE 2>/dev/null

say "== 探针输出 =="
grep "rangeprobe:" "$LOG" | sed 's/^/  /'

get() { grep "rangeprobe: $1 " "$LOG" | sed 's/.*repeated=//' | head -1; }
say ""
say "== 断言 =="
chk() { if [ "$2" = "1" ]; then say "  [PASS] $1"; else say "  [FAIL] $1  $3"; FAILED=1; fi; }

chk "首次定稿放行" "$([ "$(get 首次)" = "false" ] && echo 1 || echo 0)" "实际 $(get 首次)"
chk "同文本同区间被挡" "$([ "$(get 同文本同区间)" = "true" ] && echo 1 || echo 0)" "实际 $(get 同文本同区间)"
chk "同文本区间微漂(±20ms)仍被挡" "$([ "$(get 同文本微漂)" = "true" ] && echo 1 || echo 0)" "实际 $(get 同文本微漂)"
chk "同文本但音频前进则放行" "$([ "$(get 同文本新音频)" = "false" ] && echo 1 || echo 0)" "实际 $(get 同文本新音频)"
chk "新文本同区间放行" "$([ "$(get 新文本同区间)" = "false" ] && echo 1 || echo 0)" "实际 $(get 新文本同区间)"

say ""
cleanup
[ -f "$TMP/defaults.plist" ] && defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say "已还原配置"
say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
