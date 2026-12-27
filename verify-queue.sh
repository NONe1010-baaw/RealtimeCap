#!/bin/bash
# 「保序队列」验收。
#
# 需求:快语速下前句不许被后句覆盖;积压超过 3 句时降低字幕不透明度。
# 语料:五句连着定稿(200ms 间隔),译文乱序返回(乙最早、甲最晚)。
#
# 用法: ./verify-queue.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
LOG=/tmp/rtcap.log
DOMAIN=com.realtimecap.desktop
TMP=$(mktemp -d /tmp/rtcap-queue.XXXXXX)
FAILED=0
say() { printf '%s\n' "$*"; }

cleanup() { killall RealtimeCap 2>/dev/null; sleep 1; }
trap cleanup EXIT

defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
cleanup
: > "$LOG"
defaults write "$DOMAIN" RTCAP_QUEUEPROBE -bool YES
open "$APP"
for _ in $(seq 1 25); do grep -q "queueprobe: done" "$LOG" 2>/dev/null && break; sleep 1; done
defaults delete "$DOMAIN" RTCAP_QUEUEPROBE 2>/dev/null

say "== 探针输出 =="
grep -E "queueprobe: (入队完毕|顺序|结束)" "$LOG" | sed 's/^/  /'

ORDER=$(grep "queueprobe: 顺序=" "$LOG" | sed 's/.*顺序=\([^ ]*\).*/\1/')
PAIRS=$(grep "queueprobe: 顺序=" "$LOG" | sed 's/.*配对=//')
END=$(grep "queueprobe: 结束" "$LOG")
END_PENDING=$(echo "$END" | sed 's/.*pending=\([0-9]*\).*/\1/')
END_ALPHA=$(echo "$END" | sed 's/.*alpha=\([0-9.]*\).*/\1/')
END_CUES=$(echo "$END" | sed 's/.*cues=\([0-9]*\).*/\1/')
PEAK_ALPHA=$(grep "queueprobe: 入队完毕" "$LOG" | sed 's/.*alpha=\([0-9.]*\).*/\1/')

say ""
say "== 断言 =="
chk() { if [ "$2" = "1" ]; then say "  [PASS] $1"; else say "  [FAIL] $1  $3"; FAILED=1; fi; }

chk "上屏顺序 = 甲乙丙丁戊" "$([ "${ORDER:-}" = "甲乙丙丁戊" ] && echo 1 || echo 0)" "实际 ${ORDER:-空}"
chk "五条全部上屏(前句不丢)" "$([ "${END_CUES:-0}" = "5" ] && echo 1 || echo 0)" "实际 ${END_CUES:-空}"
chk "积压 5 句时降到 0.75" "$([ "${PEAK_ALPHA:-}" = "0.75" ] && echo 1 || echo 0)" "实际 ${PEAK_ALPHA:-空}"
chk "队列清空" "$([ "${END_PENDING:-x}" = "0" ] && echo 1 || echo 0)" "实际 ${END_PENDING:-空}"
chk "消化完恢复 1.0" "$([ "${END_ALPHA:-}" = "1.0" ] && echo 1 || echo 0)" "实际 ${END_ALPHA:-空}"

# 配对:每条的译文必须属于自己那句(甲→甲译 …)
BAD=""
for c in 甲 乙 丙 丁 戊; do
  case "$PAIRS" in
    *"${c}→${c}译"*) ;;
    *) BAD="$BAD $c" ;;
  esac
done
chk "译文没有错配(甲→甲译 …)" "$([ -z "$BAD" ] && echo 1 || echo 0)" "错配:$BAD"

say ""
cleanup
[ -f "$TMP/defaults.plist" ] && defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say "已还原配置"
say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
