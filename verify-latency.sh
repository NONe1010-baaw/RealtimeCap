#!/bin/bash
# 「延迟」验收(A 预热 + B 队列提速)。
#
# 断言两件可证伪的事:
#   1 启动后会预热翻译通道,且预热本身不太慢(否则等于把延迟挪个地方)
#   2 队列已经就绪时,排空速度受 queueTickInterval 限制,每句等待应在百毫秒内
#
# 用法: ./verify-latency.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
LOG=/tmp/rtcap.log
DOMAIN=com.realtimecap.desktop
TMP=$(mktemp -d /tmp/rtcap-lat.XXXXXX)
FAILED=0
say() { printf '%s\n' "$*"; }

cleanup() { killall RealtimeCap 2>/dev/null; sleep 1; }
trap cleanup EXIT

defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
cleanup
: > "$LOG"
defaults write "$DOMAIN" RTCAP_BACKLOGPROBE -bool YES
open "$APP"
for _ in $(seq 1 20); do grep -q "backlogprobe: done" "$LOG" 2>/dev/null && break; sleep 1; done
defaults delete "$DOMAIN" RTCAP_BACKLOGPROBE 2>/dev/null

say "== 探针输出 =="
grep -E "engine: 预热|lat: " "$LOG" | sed 's/^/  /'

WARM=$(grep "engine: 预热完成" "$LOG" | sed 's/.*预热完成 \([0-9]*\)ms.*/\1/' | head -1)
MAXWAIT=$(grep -oE "定稿→上屏 [0-9]+ms" "$LOG" | sed 's/[^0-9]//g' | sort -n | tail -1)
N=$(grep -c "lat: " "$LOG")

say ""
say "== 断言 =="
chk() { if [ "$2" = "1" ]; then say "  [PASS] $1"; else say "  [FAIL] $1  $3"; FAILED=1; fi; }

chk "启动后确实预热了翻译通道" "$([ -n "${WARM:-}" ] && echo 1 || echo 0)" "没有预热日志"
chk "预热耗时 < 400ms" "$([ "${WARM:-9999}" -lt 400 ] && echo 1 || echo 0)" "实际 ${WARM:-空}ms"
chk "五句都上屏了" "$([ "${N:-0}" = "5" ] && echo 1 || echo 0)" "实际 $N 句"
chk "就绪队列排空:每句等待 < 150ms" "$([ "${MAXWAIT:-9999}" -lt 150 ] && echo 1 || echo 0)" "最大 ${MAXWAIT:-空}ms"

say ""
cleanup
[ -f "$TMP/defaults.plist" ] && defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say "已还原配置"
say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
