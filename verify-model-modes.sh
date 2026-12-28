#!/bin/bash
# 「运行模式」验收：fallback_only / transformer / auto_fallback 三种模式各走一遍探针。
#
# 探针 RTCAP_MODEPROBE 不开采集、不碰音频：直接走 engine.translate 打几枪，看路由落点、
# 切换日志、兜底/切回状态；识别侧的状态机（阈值 → 连续 N 次切兜底 → 到点试切 → 连续 M 次
# 正常切回）用独立实例走一遍并打印结果。
#
# 断言的可证伪事实：
#   fallback_only → asrPlan=fallback/sense-voice，3 次全部 tried=machine route=machine，无任何 transformer 尝试
#   transformer   → asrPlan=transformer/qwen3-asr-0.6b，3 次全部 tried=transformer route=transformer，
#                   译文非空，没有任何 fallback 切换日志
#   auto_fallback → 阶段1（模拟 Transformer 2000ms > 阈值 1800ms）：
#                     #1/#2 tried=transformer 但 route=machine（本次改用兜底机翻，译文不断），
#                     #3 直接 tried=machine；
#                     出现「连续 3 次超阈值 → 切到兜底」日志；阶段1 结束 phase=fallback
#                   阶段2（恢复用「模拟延迟 100ms」：模拟路径只睡不打真实服务，不依赖机器负载；
#                          2026-12-27 以前设回 0ms 走真实 llama-server，高负载时实测 1506ms>1500ms 误判失败）：
#                     #4..#6 全部 route=transformer；出现「连续 3 次正常 → 切回 Transformer」；
#                     阶段2 结束 phase=transformer；探针收尾把 RTCAP_SIM_TRANSFORMER_MS 复位为 0
#                   识别侧状态机：toFallback=true afterFail=fallback canProbe=true began=true
#                                 toTransformer=true final=transformer
#   场景4（fallback_only + 兜底识别=系统 SpeechTranscriber）：
#                   只验配置管线（探针不加载后端）：asrPlan=fallback/system，3 次仍 tried=machine route=machine
#
# 依赖：llama-server 8088（qwen3.5-0.8b）。没起的话脚本会自己拉起一份，结束再关掉。
# 用法: ./verify-model-modes.sh
#
# 并行测试用（不碰用户正在用的 /Applications/实时翻译.app）：
#   RTCAP_VERIFY_APP=~/LocalEngines/rtcap-test/RealtimeCapTest.app     指定被测副本（独立 bundle id）
#   RTCAP_VERIFY_DOMAIN=com.realtimecap.desktop.test                   它的 UserDefaults 域
#   RTCAP_VERIFY_ASSETS=~/LocalEngines/rtcap-test/assets               open 时带 RTCAP_ASSETS_DIR（模型克隆目录）
#   RTCAP_VERIFY_LOG=/tmp/rtcap.log                                    日志路径（App 固定写 /tmp/rtcap.log）
set -u

cd "$(dirname "$0")" || exit 1
APP="${RTCAP_VERIFY_APP:-./build/RealtimeCap.app}"
case "$APP" in /*) ;; *) APP="$(pwd)/${APP#./}" ;; esac
LOG="${RTCAP_VERIFY_LOG:-/tmp/rtcap.log}"
DOMAIN="${RTCAP_VERIFY_DOMAIN:-com.realtimecap.desktop}"
ASSETS_ENV="${RTCAP_VERIFY_ASSETS:-}"
TMP=$(mktemp -d /tmp/rtcap-modes.XXXXXX)
FAILED=0
LLAMA_PID=""
say() { printf '%s\n' "$*"; }

# 只停被测的那份 App（按路径）。不用 killall RealtimeCap：用户可能同时开着 /Applications 里的那份。
stop_app() { pkill -f "$APP/Contents/MacOS/RealtimeCap" 2>/dev/null; }

cleanup() {
  stop_app
  sleep 1
  if [ -n "$LLAMA_PID" ]; then kill "$LLAMA_PID" 2>/dev/null; fi
}
trap cleanup EXIT

# ---------- 备份原配置 ----------
cleanup
defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
# 探针不采集，别让 autostart 把采集拉起来（会多一次系统音频授权弹窗）
defaults delete "$DOMAIN" RTCAP_AUTOSTART 2>/dev/null
defaults delete "$DOMAIN" RTCAP_FEEDWAV 2>/dev/null
defaults delete "$DOMAIN" RTCAP_MODEPROBE 2>/dev/null
# B-4：清除旧版默认值（1500/2）残留，测试新默认 1800ms / 连续 3 次（脚本结尾 import 备份还原）
defaults delete "$DOMAIN" fallbackThresholdMs 2>/dev/null
defaults delete "$DOMAIN" fallbackFailStreak 2>/dev/null
defaults delete "$DOMAIN" fallbackRecoverStreak 2>/dev/null
defaults delete "$DOMAIN" fallbackTrialIntervalSec 2>/dev/null

# ---------- 确认 llama-server 8088 可用 ----------
healthy() { curl -s -m 2 -o /dev/null -w '%{http_code}' http://127.0.0.1:8088/health 2>/dev/null | grep -q 200; }
if ! healthy; then
  SERVER="$HOME/LocalEngines/llama-b13171/llama-server"
  GGUF="$PWD/models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf"
  if [ -x "$SERVER" ] && [ -f "$GGUF" ]; then
    say "llama-server 8088 未就绪，脚本自己拉起一份（只用 0.8B）"
    "$SERVER" -m "$GGUF" -c 8192 -t 6 -ngl 99 --host 127.0.0.1 --port 8088 \
      --alias qwen3.5-0.8b --reasoning off --api-key llama-b00f3cee65daa9e7c515486c3c9de0c5 --no-webui \
      >"$TMP/llama.log" 2>&1 &
    LLAMA_PID=$!
    for _ in $(seq 1 90); do healthy && break; sleep 1; done
  fi
fi
if ! healthy; then
  say "!! llama-server 8088 就绪不了，无法验收（检查 ~/LocalEngines/llama-b13171/llama-server 与 models/mt/ 里的 GGUF）"
  exit 2
fi

chk() { if [ "$2" = "1" ]; then say "  [PASS] $1"; else say "  [FAIL] $1  $3"; FAILED=1; fi; }

# 跑一个模式的探针：$1=模式名，$2=等 done 的最长秒数，$3=兜底识别模型（默认 sense-voice），$4=输出文件名标签（默认同 $1）
run_probe() {
  local mode="$1" wait="$2"
  local fallback="${3:-sense-voice}"
  local tag="${4:-$1}"
  local out="$TMP/$tag.log"
  cleanup
  : > "$LOG"
  defaults write "$DOMAIN" runMode -string "$mode"
  # 固定兜底识别：不然用户手动选过 system/zipformer 时，场景 1 的 asrPlan=fallback/sense-voice 断言会挂
  defaults write "$DOMAIN" asrFallbackModel -string "$fallback"
  defaults write "$DOMAIN" RTCAP_MODEPROBE -bool YES
  if [ -n "$ASSETS_ENV" ]; then
    open -g -n --env RTCAP_ASSETS_DIR="$ASSETS_ENV" "$APP"
  else
    open "$APP"
  fi
  for _ in $(seq 1 "$wait"); do
    grep -q "modeprobe: done" "$LOG" 2>/dev/null && break
    sleep 1
  done
  stop_app
  sleep 1
  defaults delete "$DOMAIN" RTCAP_MODEPROBE 2>/dev/null
  cp "$LOG" "$out"
  say ""
  say "== $tag 探针输出 =="
  grep -E "modeprobe:|fallback: |routing: " "$out" | sed 's/^/  /'
}

# ---------- 1) fallback_only ----------
run_probe fallback_only 60
L="$TMP/fallback_only.log"
say ""
say "== fallback_only 断言 =="
chk "配置显式生效：runMode=fallback_only" "$(grep -q "routing: runMode=fallback_only" "$L" && echo 1 || echo 0)" "没看到 routing 日志"
chk "识别侧计划 = fallback/sense-voice" "$(grep -q "modeprobe: start .*asrPlan=fallback/sense-voice" "$L" && echo 1 || echo 0)" ""
chk "3 次全部落点 machine（tried=machine route=machine）" \
    "$([ "$(grep -c 'modeprobe: #[123] tried=machine route=machine' "$L")" = "3" ] && echo 1 || echo 0)" "实际 $(grep -c 'route=machine' "$L") 条"
chk "没有任何 Transformer 尝试（无 tried=transformer）" "$(grep -q 'tried=transformer' "$L" && echo 0 || echo 1)" "出现了 tried=transformer"
chk "每次都有非空译文（out= 非空）" \
    "$([ "$(grep -cE 'modeprobe: #[123] tried=machine route=machine ms=[0-9]+ out=.+' "$L")" = "3" ] && echo 1 || echo 0)" "有 out= 为空"
chk "探针完整跑完（modeprobe: done）" "$(grep -q 'modeprobe: done' "$L" && echo 1 || echo 0)" ""

# ---------- 2) transformer ----------
run_probe transformer 60
L="$TMP/transformer.log"
say ""
say "== transformer 断言 =="
chk "配置显式生效：runMode=transformer" "$(grep -q "routing: runMode=transformer" "$L" && echo 1 || echo 0)" "没看到 routing 日志"
chk "识别侧计划 = transformer/qwen3-asr-0.6b" "$(grep -q "modeprobe: start .*asrPlan=transformer/qwen3-asr-0.6b" "$L" && echo 1 || echo 0)" ""
chk "3 次全部落点 transformer（tried=transformer route=transformer）" \
    "$([ "$(grep -c 'modeprobe: #[123] tried=transformer route=transformer' "$L")" = "3" ] && echo 1 || echo 0)" "实际 $(grep -c 'route=transformer' "$L") 条"
chk "不触发任何自动兜底（无 fallback: 翻译 日志）" "$(grep -q 'fallback: 翻译' "$L" && echo 0 || echo 1)" "出现了 fallback 切换日志"
chk "每次都有非空译文（out= 非空）" \
    "$([ "$(grep -cE 'modeprobe: #[123] tried=transformer route=transformer ms=[0-9]+ out=.+' "$L")" = "3" ] && echo 1 || echo 0)" "有 out= 为空"
chk "探针完整跑完（modeprobe: done）" "$(grep -q 'modeprobe: done' "$L" && echo 1 || echo 0)" ""

# ---------- 3) auto_fallback ----------
run_probe auto_fallback 150
L="$TMP/auto_fallback.log"
say ""
say "== auto_fallback 断言 =="
chk "配置显式生效：runMode=auto_fallback 阈值 1800ms fail=3 recover=3 trial=15s" \
    "$(grep -q "routing: runMode=auto_fallback .*thresholdMs=1800 failStreak=3 recoverStreak=3 trialIntervalSec=15" "$L" && echo 1 || echo 0)" "routing 行不匹配"
chk "识别侧计划从 transformer/qwen3-asr-0.6b 起步" "$(grep -q "modeprobe: start .*asrPlan=transformer/qwen3-asr-0.6b" "$L" && echo 1 || echo 0)" ""
chk "阶段1：#1 #2 #3 tried=transformer 但本次落点 machine（译文不断）" \
    "$([ "$(grep -c 'modeprobe: #[123] tried=transformer route=machine' "$L")" = "3" ] && echo 1 || echo 0)" ""
chk "阶段1：出现「连续 3 次超阈值 → 切到兜底」日志" "$(grep -q 'fallback: 翻译 Transformer 连续 3 次超阈值.*→ 切到兜底' "$L" && echo 1 || echo 0)" ""
chk "阶段1 结束 phase=fallback / route=兜底机翻（自动兜底中）" \
    "$(grep -q 'modeprobe: 阶段1 结束 phase=fallback route=兜底机翻（自动兜底中）' "$L" && echo 1 || echo 0)" ""
chk "阶段2：过试切间隔后出现「兜底已满 15s，开始试切 Transformer」" \
    "$(grep -q 'fallback: 翻译 兜底已满 15s，开始试切 Transformer' "$L" && echo 1 || echo 0)" ""
chk "阶段2：#4..#6 全部 route=transformer" \
    "$([ "$(grep -c 'modeprobe: #[456] tried=transformer route=transformer' "$L")" = "3" ] && echo 1 || echo 0)" ""
chk "阶段2：出现「连续 3 次正常 → 切回 Transformer」日志" "$(grep -q 'fallback: 翻译 Transformer 连续 3 次正常.*→ 切回 Transformer' "$L" && echo 1 || echo 0)" ""
chk "阶段2 结束 phase=transformer" "$(grep -q 'modeprobe: 阶段2 结束 phase=transformer' "$L" && echo 1 || echo 0)" ""
chk "识别侧状态机：切兜底→到点可试切→开始试切→连续正常切回 全部成立" \
    "$(grep -q 'modeprobe: asrmachine .*toFallback=true afterFail=fallback canProbe=true began=true toTransformer=true final=transformer' "$L" && echo 1 || echo 0)" ""
chk "全程每次都有非空译文（无静默失败）" \
    "$([ "$(grep -cE 'modeprobe: #[1-6] tried=.* route=.* ms=[0-9]+ out=.+' "$L")" = "6" ] && echo 1 || echo 0)" "6 次里有的没有 out="
chk "探针完整跑完（modeprobe: done）" "$(grep -q 'modeprobe: done' "$L" && echo 1 || echo 0)" ""

# ---------- 4) fallback_only + 兜底识别=系统 SpeechTranscriber（配置管线） ----------
run_probe fallback_only 60 system fallback_only_system
L="$TMP/fallback_only_system.log"
say ""
say "== fallback_only + 系统识别 断言 =="
chk "配置显式生效：runMode=fallback_only" "$(grep -q "routing: runMode=fallback_only" "$L" && echo 1 || echo 0)" "没看到 routing 日志"
chk "识别侧计划 = fallback/system（系统 SpeechTranscriber）" "$(grep -q 'modeprobe: start .*asrPlan=fallback/system' "$L" && echo 1 || echo 0)" ""
chk "3 次全部落点 machine（tried=machine route=machine）" \
    "$([ "$(grep -c 'modeprobe: #[123] tried=machine route=machine' "$L")" = "3" ] && echo 1 || echo 0)" "实际 $(grep -c 'route=machine' "$L") 条"
chk "没有任何 Transformer 尝试（无 tried=transformer）" "$(grep -q 'tried=transformer' "$L" && echo 0 || echo 1)" "出现了 tried=transformer"
chk "每次都有非空译文（out= 非空）" \
    "$([ "$(grep -cE 'modeprobe: #[123] tried=machine route=machine ms=[0-9]+ out=.+' "$L")" = "3" ] && echo 1 || echo 0)" "有 out= 为空"
chk "探针完整跑完（modeprobe: done）" "$(grep -q 'modeprobe: done' "$L" && echo 1 || echo 0)" ""

# ---------- 还原配置 ----------
say ""
cleanup
[ -f "$TMP/defaults.plist" ] && defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say "已还原配置"
say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"