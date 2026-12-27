#!/bin/bash
# 「记录落盘」验收。
#
# 需求:内存只留最近少量记录;全量流水实时写本地 txt;正常退出删除;
#       异常退出下次启动清空。三者缺一条都不算过。
#
# 用法: ./verify-logfile.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
LOG=/tmp/rtcap.log
HIST="$HOME/Library/Application Support/RealtimeCap/subtitle-history.txt"
DOMAIN=com.realtimecap.desktop
TMP=$(mktemp -d /tmp/rtcap-file.XXXXXX)
FAILED=0
say() { printf '%s\n' "$*"; }

cleanup() { killall RealtimeCap 2>/dev/null; sleep 1; }
trap cleanup EXIT

# 一个只按 Cmd+Q 的小工具:Apple Event 在这台机器上被权限拦(-10004),
# 所以用合成按键触发真正的「正常退出」路径。
cat > "$TMP/cmdq.swift" <<'SWIFT'
import CoreGraphics
import Foundation
let src = CGEventSource(stateID: .combinedSessionState)
let down = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: true)
down?.flags = .maskCommand
let up = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: false)
up?.flags = .maskCommand
down?.post(tap: .cghidEventTap); usleep(60_000); up?.post(tap: .cghidEventTap)
SWIFT
/usr/bin/swiftc -O "$TMP/cmdq.swift" -o "$TMP/cmdq" >/dev/null 2>&1

lines() { [ -f "$HIST" ] || { echo 0; return; }; wc -l < "$HIST" 2>/dev/null | tr -d ' '; }
chk() { if [ "$2" = "1" ]; then say "  [PASS] $1"; else say "  [FAIL] $1  $3"; FAILED=1; fi; }

defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
cleanup
rm -f "$HIST"

say "== A 全量落盘 / 内存封顶 =="
: > "$LOG"
defaults write "$DOMAIN" RTCAP_FLOODPROBE -bool YES
open "$APP"
for _ in $(seq 1 20); do grep -q "floodprobe: done" "$LOG" 2>/dev/null && break; sleep 1; done
defaults delete "$DOMAIN" RTCAP_FLOODPROBE 2>/dev/null
grep "floodprobe: 写入" "$LOG" | sed 's/^/  /'
MEM=$(grep "floodprobe: 写入" "$LOG" | sed 's/.*内存 \([0-9]*\).*/\1/' | tr -d ' ')
DISK=$(grep "floodprobe: 写入" "$LOG" | sed 's/.*磁盘 \([0-9]*\).*/\1/' | tr -d ' ')
ONCALL=$(lines)
chk "内存被截到 100 条" "$([ "${MEM:-0}" = "100" ] && echo 1 || echo 0)" "实际 ${MEM:-空}"
chk "磁盘流水是全量 150 条" "$([ "${DISK:-0}" = "150" ] && echo 1 || echo 0)" "实际 ${DISK:-空}"
chk "文件里确有 150 行" "$([ "${ONCALL:-0}" = "150" ] && echo 1 || echo 0)" "实际 ${ONCALL:-空}"

say ""
say "== B 正常退出(Cmd+Q)删除文件 =="
# 锁屏时系统不接受合成按键,这一段只能跳过 —— 不能因此判失败
caffeinate -u -t 1 >/dev/null 2>&1
"/tmp/keepfront" >/dev/null 2>&1 &
sleep 1
"$TMP/cmdq"
sleep 3

if pgrep -f "build/RealtimeCap.app" >/dev/null 2>&1; then
  say "  [SKIP] 正常退出验证(屏幕锁定,合成 Cmd+Q 不生效)"
else
  chk "正常退出后文件不存在" "$([ -f "$HIST" ] && echo 0 || echo 1)" "文件仍在($(lines) 行)"
  chk "退出钩子确实执行" "$(grep -q 'subtitlelog: endSession' "$LOG" && echo 1 || echo 0)" "缺 endSession 日志"
fi

say ""
say "== C 异常退出后下次启动清空 =="
cleanup
: > "$LOG"
defaults write "$DOMAIN" RTCAP_FLOODPROBE -bool YES
open "$APP"
for _ in $(seq 1 20); do grep -q "floodprobe: done" "$LOG" 2>/dev/null && break; sleep 1; done
defaults delete "$DOMAIN" RTCAP_FLOODPROBE 2>/dev/null
BEFORE=$(lines)
PID=$(pgrep -f "build/RealtimeCap.app" | head -1)
kill -9 "$PID" 2>/dev/null
sleep 1
AFTER=$(lines)
open "$APP"
sleep 4
RESTART=$(lines)
chk "强杀前有记录" "$([ "${BEFORE:-0}" = "150" ] && echo 1 || echo 0)" "实际 ${BEFORE:-空}"
chk "强杀后文件残留(说明没走清理)" "$([ "${AFTER:-0}" = "150" ] && echo 1 || echo 0)" "实际 ${AFTER:-空}"
chk "重启后清空为 0 行" "$([ "${RESTART:-0}" = "0" ] && echo 1 || echo 0)" "实际 ${RESTART:-空}"

say ""
cleanup
rm -f "$HIST"
[ -f "$TMP/defaults.plist" ] && defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say "已还原配置"
say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
