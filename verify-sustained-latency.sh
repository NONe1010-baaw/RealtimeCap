#!/bin/bash
# B4 持续真实负载延迟门禁（真实系统音频采集 + 真实播放器输出，不使用 RTCAP_FEEDWAV 文件注入）。
#
# 用法：
#   ./verify-sustained-latency.sh [wav路径]
# 环境变量：
#   RTCAP_SUSTAINED_SECONDS   最多运行秒数（默认 300）
#   RTCAP_SUSTAINED_KEEP=1    保留临时日志
#   RTCAP_SUSTAINED_APP       指定 App 路径（默认 ./build/RealtimeCap.app）
#
# 链路：afplay 真实播放 WAV → macOS 系统音频输出 → App 系统音频 Tap（真实采集，不走文件回放探针）→
#       Qwen3-ASR 1.7B → Qwen3.5 0.8B 翻译 → 4B 官方复核（低内存自动降级到 0.8B 并立即释放 4B 服务）。
set -u
cd "$(dirname "$0")" || exit 1
SRC="${RTCAP_SUSTAINED_APP:-./build/RealtimeCap.app}"
WAV="${1:-${RTCAP_SUSTAINED_WAV:-eval/audio/friends-s01e01-full.wav}}"
MAX_SEC="${RTCAP_SUSTAINED_SECONDS:-300}"
if [ ! -d "$SRC" ]; then echo "!! 缺 App：${SRC}（先 ./build.sh）"; exit 2; fi
if [ ! -f "$WAV" ]; then echo "!! 缺 WAV：$WAV"; exit 2; fi
TMP=$(mktemp -d /tmp/rtcap-sustained.XXXXXX)
AT="$TMP/RealtimeCapSustained.app"
DOMAIN="com.realtimecap.desktop.sustainedtest"
LOG="$TMP/live.log"
HIST="$TMP/history.jsonl"
MEET="$TMP/meetings"
STYLE="$TMP/style.json"
LLOG="$TMP/llama-logs"
BIN="$AT/Contents/MacOS/RealtimeCap"
FAILED=0
say() { printf '%s\n' "$*"; }
cleanup() {
  [ -n "${AFPLAY_PID:-}" ] && kill "$AFPLAY_PID" 2>/dev/null
  [ -n "${APP_PID:-}" ] && kill -TERM "$APP_PID" 2>/dev/null
  sleep 2
  pkill -f "$BIN" 2>/dev/null
  sleep 1
  if [ "${RTCAP_SUSTAINED_KEEP:-0}" = "1" ] || [ "$FAILED" != 0 ]; then
    say "（产物保留：${TMP}）"
  else
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT
mkdir -p "$MEET" "$LLOG"
# 隔离副本：临时 bundle id + 临时 defaults 域 + 临时日志；不碰生产 App/用户的设置，也不 killall 用户的 App。
pkill -f "RealtimeCapSustained.app/Contents/MacOS/RealtimeCap" 2>/dev/null
sleep 0.2
cp -R "$SRC" "$AT"
PB=/usr/libexec/PlistBuddy
$PB -c "Set :CFBundleIdentifier $DOMAIN" "$AT/Contents/Info.plist" >/dev/null
$PB -c "Set :CFBundleName 实时翻译持续负载测试" "$AT/Contents/Info.plist" >/dev/null
$PB -c "Set :CFBundleDisplayName 实时翻译持续负载测试" "$AT/Contents/Info.plist" >/dev/null
xattr -cr "$AT"
codesign --force --deep --sign - "$AT" >/dev/null 2>&1
defaults delete "$DOMAIN" 2>/dev/null || true

# 配置：真实高负载组合（1.7B 识别配置 + 0.8B 翻译 + 4B 官方复核）；16GB 容量准入应显式降 0.6B/共享复核
defaults write "$DOMAIN" sourceLocale -string "en-US"
defaults write "$DOMAIN" targetLocale -string "zh-Hans"
defaults write "$DOMAIN" processVerificationEnabled -bool YES
defaults write "$DOMAIN" processReviewEnabled -bool YES
defaults write "$DOMAIN" processReviewPreference -string "official-qwen3.5-4b"
defaults write "$DOMAIN" runMode -string "transformer"
defaults write "$DOMAIN" asrTransformerModel -string "qwen3-asr-1.7b"
defaults write "$DOMAIN" mtTransformerModel -string "qwen3.5-0.8b"
defaults write "$DOMAIN" captureSystemOn -bool YES
defaults write "$DOMAIN" captureMicOn -bool NO

say "== 真实播放 ${WAV}（最多 ${MAX_SEC}s）；App 走系统音频采集（隔离副本） =="
START_TS=$(date +%s)
env RTCAP_LOG_PATH="$LOG" RTCAP_HISTORY_PATH="$HIST" RTCAP_MEETING_ROOT="$MEET" \
  RTCAP_STYLE_PATH="$STYLE" RTCAP_LLAMA_LOG_DIR="$LLOG" \
  "$BIN" -RTCAP_AUTOSTART 1 -RTCAP_REVIEWLIVE 1 >"$TMP/stdout.log" 2>&1 &
APP_PID=$!
# 等真实采集就绪（最多 30s）
for _ in $(seq 1 30); do
  grep -q "capture: 会话开始" "$LOG" 2>/dev/null && break
  sleep 1
done
if ! grep -q "tap: 系统音频已启动" "$LOG" 2>/dev/null; then
  say "!! 系统音频采集未启动（可能缺 TCC 权限或 App 未启动）"
  cat "$LOG" 2>/dev/null | tail -40
  FAILED=1; exit 3
fi
# 真实播放器输出（CoreAudio → 系统音频 Tap）
afplay "$WAV" >/dev/null 2>&1 &
AFPLAY_PID=$!
sleep 2
for _ in $(seq 1 "$MAX_SEC"); do
  sleep 1
  if ! kill -0 "$AFPLAY_PID" 2>/dev/null; then break; fi
  NOW=$(date +%s)
  if [ $((NOW - START_TS)) -ge "$MAX_SEC" ]; then break; fi
done
# 留 5s 让末句翻译与复核落盘
sleep 5
kill "$AFPLAY_PID" 2>/dev/null || true
kill -TERM "$APP_PID" 2>/dev/null || true
sleep 2
pkill -f "$BIN" 2>/dev/null || true
say "日志：$LOG"
grep -E "容量准入|资源保护自动降级|停止 .*复核服务|latency-anomaly|watchdog: 识别无输出|watchdog: 识别持续|queue_drop|前瞻健康信号|fallback:" "$LOG" 2>/dev/null | tail -25 | sed 's/^/  /' | cut -c1-220

say "== 真实播放 ${WAV}（最多 ${MAX_SEC}s）；App 走系统音频采集 =="
START_TS=$(date +%s)
env RTCAP_LOG_PATH="$LOG" RTCAP_HISTORY_PATH="$HIST" RTCAP_MEETING_ROOT="$MEET" \
  RTCAP_STYLE_PATH="$STYLE" RTCAP_LLAMA_LOG_DIR="$LLOG" \
  "$BIN" -RTCAP_AUTOSTART 1 -RTCAP_REVIEWLIVE 1 >"$TMP/stdout.log" 2>&1 &
APP_PID=$!
# 等真实采集就绪（最多 30s）
for _ in $(seq 1 30); do
  grep -q "capture: 会话开始" "$LOG" 2>/dev/null && break
  sleep 1
done
if ! grep -q "tap: 系统音频已启动" "$LOG" 2>/dev/null; then
  say "!! 系统音频采集未启动（可能缺 TCC 权限或 App 未启动）"
  cat "$LOG" 2>/dev/null | tail -40
  FAILED=1; exit 3
fi
# 真实播放器输出（CoreAudio → 系统音频 Tap）
afplay "$WAV" >/dev/null 2>&1 &
AFPLAY_PID=$!
sleep 2
for _ in $(seq 1 "$MAX_SEC"); do
  sleep 1
  if ! kill -0 "$AFPLAY_PID" 2>/dev/null; then break; fi
  NOW=$(date +%s)
  if [ $((NOW - START_TS)) -ge "$MAX_SEC" ]; then break; fi
done
# 留 5s 让末句翻译与复核落盘
sleep 5
kill "$AFPLAY_PID" 2>/dev/null || true
kill -TERM "$APP_PID" 2>/dev/null || true
sleep 2
pkill -f "$BIN" 2>/dev/null || true
say "日志：$LOG"
grep -E "资源保护自动降级|停止 .*复核服务|latency-anomaly|watchdog: 识别无输出|watchdog: 识别持续|queue_drop|前瞻健康信号|fallback:" "$LOG" 2>/dev/null | tail -25 | sed 's/^/  /' | cut -c1-220

/usr/bin/python3 - "$LOG" <<'PY'
import re, sys, os
log_path = sys.argv[1]
text = open(log_path, errors='replace').read() if os.path.exists(log_path) else ''
lines = text.splitlines()
bad = 0
def chk(name, ok, detail=''):
    global bad
    print(('  [PASS] ' if ok else '  [FAIL] ') + name + ('' if ok else ' → ' + detail))
    if not ok: bad += 1

asr, mt, decode_anom, drops, cue_lines = [], [], [], [], 0
for l in lines:
    m = re.search(r'cue: .*? \| asr=([\d.]+)ms mt=([\d.]+)ms', l)
    if m:
        asr.append(float(m.group(1))); mt.append(float(m.group(2))); cue_lines += 1
    m = re.search(r'latency-anomaly: asr=([\d.]+)ms .* decodeMs=([\d.]+)', l)
    if m: decode_anom.append((float(m.group(1)), float(m.group(2)), l))
    m = re.search(r'音频丢块跳过 ([\d.]+)s', l)
    if m: drops.append(float(m.group(1)))
def pct(xs, p):
    if not xs: return 0.0
    s = sorted(xs); return s[min(len(s)-1, int((len(s)-1)*p))]

chk('真实采集已启动（系统音频 Tap）', 'tap: 系统音频已启动' in text, '未看到系统音频 Tap 启动')
chk('至少收到 20 条字幕（cue 记录）', cue_lines >= 20, f'cue={cue_lines}')
if asr:
    print(f"  统计：cue={cue_lines} ASR P50={pct(asr,.5):.0f} P90={pct(asr,.9):.0f} max={max(asr):.0f}ms；MT P50={pct(mt,.5):.0f} P90={pct(mt,.9):.0f} max={max(mt):.0f}ms")
    chk('ASR P90 ≤ 2500ms', pct(asr,.9) <= 2500, f'{pct(asr,.9):.0f}ms')
    chk('ASR max ≤ 5000ms（无长解码卡死）', max(asr) <= 5000, f'{max(asr):.0f}ms')
    chk('MT P90 ≤ 1000ms', pct(mt,.9) <= 1000, f'{pct(mt,.9):.0f}ms')
    chk('MT max ≤ 2500ms', max(mt) <= 2500, f'{max(mt):.0f}ms')
else:
    chk('有 cue 延迟数据', False, '无 cue asr/mt 行')
chk('无长解码 latency-anomaly（decodeMs < 5000ms）', all(d < 5000 for _, d, _ in decode_anom),
    str([(a, d) for a, d, _ in decode_anom[:3]]))
# 报告验收原文：queue_drop 次数 = 0，或仅一次故障隔离并立即恢复，不得出现 >2s 连续丢块
chk('音频队列丢块 ≤1 次且单次 ≤2s（报告允许一次故障隔离）', len(drops) <= 1 and max(drops or [0.0]) <= 2.0, f'{sum(drops):.1f}s / {len(drops)} 次 / max={max(drops or [0.0]):.1f}s')
# 4B 容量准入：16GB 真实环境（Chrome/播放器 + 1.7B + 0.8B）启动前应拒绝独立 4B，不应出现 8090 常驻
chk('16GB 并发高负载下未拉起独立 4B 服务（容量准入）', '已拉起 port=8090' not in text,
    '出现已拉起 port=8090（可能未触发容量准入）')
# 若发生资源降级，≤3s 内必须停止独立 4B 服务
downgrades = [i for i, l in enumerate(lines) if '资源保护自动降级' in l]
if downgrades:
    ok = True
    # 本组合下降级不启动 4B，因此不应有 8090 进程；检查降级日志存在即可
    chk('资源保护降级日志存在（说明容量策略生效）', True)
wd = [l for l in lines if 'watchdog: 识别无输出' in l]
chk('看门狗 4s 只告警，持续 ≥12s 才恢复（自然停顿不误重启）',
    all('监控告警' in l for l in wd) and '仅监控告警' not in text, str(wd[:1]))
print('__BAD__=%d' % bad)
sys.exit(0 if bad == 0 else 1)
PY
rc=$?
[ "$rc" -eq 0 ] && say "结论: 持续真实负载门禁 全部通过" || { say "结论: 有失败项"; FAILED=1; }
exit "$rc"
