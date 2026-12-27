#!/bin/bash
# 「行组合」验收。
#
# 规则(用户 2026-10-25 明确):
#   双语时:先行句(上一句)只显示译文,不带原文;当前句显示译文 + 原文
#   单语时:每句按选中那种语言完整显示
#   另外:译文缺失(target 退回原文)时不能把同一句画两行
#
# 断言的是 `lines()` 这个纯函数,不依赖截图。
#
# 用法: ./verify-lines.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
LOG=/tmp/rtcap.log
DOMAIN=com.realtimecap.desktop
TMP=$(mktemp -d /tmp/rtcap-lines.XXXXXX)
FAILED=0
say() { printf '%s\n' "$*"; }

cleanup() { killall RealtimeCap 2>/dev/null; sleep 1; }
trap cleanup EXIT

defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
cleanup
: > "$LOG"
defaults write "$DOMAIN" RTCAP_LINEPROBE -bool YES
open "$APP"
for _ in $(seq 1 15); do grep -q "lineprobe: done" "$LOG" 2>/dev/null && break; sleep 1; done
defaults delete "$DOMAIN" RTCAP_LINEPROBE 2>/dev/null

say "== 探针输出 =="
grep "lineprobe:" "$LOG" | sed 's/^/  /'

line() { grep "lineprobe: $1 " "$LOG" | head -1; }
ok() { if [ "$2" = "1" ]; then say "  [PASS] $1"; else say "  [FAIL] $1  $3"; FAILED=1; fi; }

say ""
say "== 断言 =="
BI=$(line "双语")
ok "双语:当前句同时有译文与原文" \
   "$(echo "$BI" | grep -q 't=当前译文 s=当前原文' && echo 1 || echo 0)" "$BI"
ok "双语:上一句只有译文,不带原文" \
   "$(echo "$BI" | grep -q 'prev=上一句译文' && echo 1 || echo 0)" "$BI"
ok "双语:原文行限 1 行(不挤占画面)" \
   "$(echo "$BI" | grep -q 'sMax=1' && echo 1 || echo 0)" "$BI"

SAME=$(line "译文缺失")
ok "译文缺失时不重复画同一句" \
   "$(echo "$SAME" | grep -q 's=\[\]' && echo 1 || echo 0)" "$SAME"

TO=$(line "只看译文")
ok "只看译文:没有原文行" \
   "$(echo "$TO" | grep -q 's= ' && echo 1 || echo 0)" "$TO"
ok "只看译文:上一句仍是译文" \
   "$(echo "$TO" | grep -q 'prev=上一句译文' && echo 1 || echo 0)" "$TO"

SO=$(line "只看原文")
ok "只看原文:没有译文行" \
   "$(echo "$SO" | grep -q 't= ' && echo 1 || echo 0)" "$SO"
ok "只看原文:原文放开到多行" \
   "$(echo "$SO" | grep -q 'sMax=2' && echo 1 || echo 0)" "$SO"

NP=$(line "双语不留上一句")
ok "关闭保留上一句后 prev 为空" \
   "$(echo "$NP" | grep -q 'prev= ' && echo 1 || echo 0)" "$NP"

say ""
cleanup
[ -f "$TMP/defaults.plist" ] && defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say "已还原配置"
say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
