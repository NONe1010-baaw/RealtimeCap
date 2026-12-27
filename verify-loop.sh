#!/bin/bash
# 「打断后循环输出」验收。
#
# 真实故障:暂停/切桌面后识别器每 3–4 秒重吐同一句。3 秒墙钟窗口刚好过期,
# 每次都放行一条(日志里 1207 次"跳过重复定稿"全在窗口内)。
# 这里按 3.5 秒间隔重复提交 4 次,断言历史只留一条、且合并发生在提交环节。
#
# 用法: ./verify-loop.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
LOG=/tmp/rtcap.log
DOMAIN=com.realtimecap.desktop
TMP=$(mktemp -d /tmp/rtcap-loop.XXXXXX)
FAILED=0
say() { printf '%s\n' "$*"; }

cleanup() { killall RealtimeCap 2>/dev/null; sleep 1; }
trap cleanup EXIT

defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
cleanup
: > "$LOG"
defaults write "$DOMAIN" RTCAP_LOOPPROBE -bool YES
open "$APP"
for _ in $(seq 1 30); do grep -q "loopprobe: done" "$LOG" 2>/dev/null && break; sleep 1; done
defaults delete "$DOMAIN" RTCAP_LOOPPROBE 2>/dev/null

say "== 探针输出 =="
grep -E "loopprobe|近似重复,合并" "$LOG" | sed 's/^/  /'

CUES=$(grep "loopprobe: done" "$LOG" | sed 's/.*cues=//' | tr -d ' ' | head -1)
MERGED=$(grep -c "近似重复,合并到上一条" "$LOG")
ROUNDS=$(grep -c "loopprobe: round" "$LOG")

say ""
say "== 断言 =="
chk() { if [ "$2" = "1" ]; then say "  [PASS] $1"; else say "  [FAIL] $1  $3"; FAILED=1; fi; }

chk "探针跑了 4 轮" "$([ "${ROUNDS:-0}" = "4" ] && echo 1 || echo 0)" "实际 ${ROUNDS:-空}"
chk "4 次重复提交只留 1 条记录" "$([ "${CUES:-0}" = "1" ] && echo 1 || echo 0)" "实际 ${CUES:-空}"
chk "后 3 次都被合并拦下" "$([ "${MERGED:-0}" = "3" ] && echo 1 || echo 0)" "实际 ${MERGED:-空}"

say ""
cleanup
[ -f "$TMP/defaults.plist" ] && defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say "已还原配置"
say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
