#!/bin/bash
# 「重复定稿」验收。
#
# 场景:视频被打断(切桌面、暂停、音频流断)后,识别器会把最后一句反复定稿。
# 这里按最坏情况喂 10 次同一句,断言:
#   1 同句重复只落一条历史记录,其余被挡下
#   2 判重不能误杀真正的下一句
#
# 用法: ./verify-dup.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
LOG=/tmp/rtcap.log
DOMAIN=com.realtimecap.desktop
TMP=$(mktemp -d /tmp/rtcap-dup.XXXXXX)
FAILED=0
say() { printf '%s\n' "$*"; }

cleanup() { killall RealtimeCap 2>/dev/null; sleep 1; }
trap cleanup EXIT

cleanup
defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
defaults delete "$DOMAIN" RTCAP_AUTOSTART 2>/dev/null
defaults delete "$DOMAIN" RTCAP_DEMO 2>/dev/null
defaults write "$DOMAIN" RTCAP_DUPPROBE -bool YES
: > "$LOG"
open "$APP"
for _ in $(seq 1 20); do
  grep -q "dupprobe: done" "$LOG" 2>/dev/null && break
  sleep 1
done
defaults delete "$DOMAIN" RTCAP_DUPPROBE 2>/dev/null

say "== 探针输出 =="
grep -E "dupprobe: (round 1 |round 10|换句后|done)|同句重复定稿原位更新|跳过重复定稿" "$LOG" | sed 's/^/  /'

say ""
say "== 断言 =="
COMMITS=$(grep -c "cue: We thought" "$LOG")
SKIPS=$(grep -cE "同句重复定稿原位更新|跳过重复定稿|重复定稿但有了译文" "$LOG")
FINAL=$(grep "dupprobe: done" "$LOG" | sed 's/.*cues=//; s/ .*//' | tr -d ' ')
AT10=$(grep "dupprobe: round 10" "$LOG" | sed 's/.*cues=//; s/ .*//' | tr -d ' ')
AFTER=$(grep "dupprobe: 换句后" "$LOG" | sed 's/.*cues=//; s/ .*//' | tr -d ' ')

chk() { # name ok detail
  if [ "$2" = "1" ]; then say "  [PASS] $1"; else say "  [FAIL] $1  $3"; FAILED=1; fi
}

chk "10 次重复定稿只落 1 条历史记录" "$([ "${COMMITS:-0}" = "1" ] && echo 1 || echo 0)" "实际 $COMMITS"
chk "其余 9 次被挡下" "$([ "${SKIPS:-0}" = "9" ] && echo 1 || echo 0)" "实际 $SKIPS"
chk "探针正常收尾" "$([ -n "${FINAL:-}" ] && echo 1 || echo 0)" "缺 done 行"
chk "第 10 次重复时 cues 仍为 1" "$([ "${AT10:-0}" = "1" ] && echo 1 || echo 0)" "实际 $AT10"
chk "换句不被误杀,能落到第 2 条" "$([ "${AFTER:-0}" = "2" ] && echo 1 || echo 0)" "实际 $AFTER"

say ""
cleanup
[ -f "$TMP/defaults.plist" ] && defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say "已还原配置"
say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
