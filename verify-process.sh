#!/bin/bash
# 「过程验证」（设置 › 验证）验收：RTCAP_PROCPROBE 走 AppModel 正式闸门，逐项断言 4 种瑕疵被修好 + 关掉开关回原样。
#
# 隔离约定：用 ./build/RealtimeCap.app 拷出来的独立副本（$TMP/RealtimeCapProc.app，bundle id
# com.realtimecap.desktop.proctest），只按自身路径 pkill；样式/日志走 RTCAP_STYLE_PATH / RTCAP_LOG_PATH；
# open -g -n 后台启动，不抢前台/不抢鼠标。
set -u
cd "$(dirname "$0")" || exit 1
SRC="./build/RealtimeCap.app"
TMP=$(mktemp -d /tmp/rtcap-proc.XXXXXX)
AT="$TMP/RealtimeCapProc.app"
LOG="$TMP/log.txt"
STYLE="$TMP/style.json"
DOMAIN=com.realtimecap.desktop.proctest
KEEP="${RTCAP_PROC_KEEP:-0}"
FAILED=0
say() { printf '%s\n' "$*"; }
if [ ! -d "$SRC" ]; then say "!! 缺 ${SRC}，先 ./build.sh"; exit 2; fi
cleanup() {
  pkill -f "$AT/Contents/MacOS/RealtimeCap" 2>/dev/null
  sleep 0.2
  if [ "$FAILED" = 0 ] && [ "$KEEP" != "1" ]; then rm -rf "$TMP"; else say "（产物保留在 ${TMP}）"; fi
}
trap cleanup EXIT

pkill -f "RealtimeCapProc.app/Contents/MacOS/RealtimeCap" 2>/dev/null
sleep 0.2
cp -R "$SRC" "$AT"
PB=/usr/libexec/PlistBuddy
$PB -c "Set :CFBundleIdentifier $DOMAIN" "$AT/Contents/Info.plist"
$PB -c "Set :CFBundleName 实时翻译过程测试" "$AT/Contents/Info.plist"
$PB -c "Set :CFBundleDisplayName 实时翻译过程测试" "$AT/Contents/Info.plist"
xattr -cr "$AT"
codesign --force --deep --sign - "$AT" >/dev/null 2>&1

# 独立 defaults 域：预置默认语言对（en-US → zh-Hans）与总开关开，避免受别的测试影响
defaults write "$DOMAIN" sourceLocale -string "en-US"
defaults write "$DOMAIN" targetLocale -string "zh-Hans"
defaults write "$DOMAIN" processVerificationEnabled -bool YES
rm -f "$STYLE" "$LOG"
say "== 启动独立副本 ${DOMAIN}（-g -n，RTCAP_PROCPROBE） =="
open -g -n --env RTCAP_STYLE_PATH="$STYLE" --env RTCAP_LOG_PATH="$LOG" "$AT" --args -RTCAP_PROCPROBE YES
for _ in $(seq 1 300); do
  grep -q 'procprobe: done' "$LOG" 2>/dev/null && break
  sleep 0.1
done
sleep 0.3
pkill -f "$AT/Contents/MacOS/RealtimeCap" 2>/dev/null
ENABLED_AFTER=$(defaults read "$DOMAIN" processVerificationEnabled 2>/dev/null || echo "?")
say "日志："
grep -E 'procprobe:' "$LOG" | sed 's/^/  /' | cut -c1-220

/usr/bin/python3 - "$LOG" "$ENABLED_AFTER" <<'PY'
import sys, re
log = open(sys.argv[1], errors='replace').read()
enabled_after = sys.argv[2].strip()
bad = 0
def chk(name, ok, detail=''):
    global bad
    print(('  [PASS] ' if ok else '  [FAIL] ') + name + ('' if ok else '  → ' + detail))
    if not ok: bad += 1
def line(prefix):
    for l in log.splitlines():
        if prefix in l: return l
    return ''
def all_lines(prefix):
    return [l for l in log.splitlines() if prefix in l]

chk('probe 跑完（procprobe: done）', 'procprobe: done' in log)
chk('默认开：enabled=1，语言对 en-US → zh-Hans', 'enabled=1' in line('procprobe: locale') and 'src=en-US' in line('procprobe: locale') and 'tgt=zh-Hans' in line('procprobe: locale'), line('procprobe: locale'))

# 1) 识别重复循环 → 去掉重复尾段
l = line('procprobe: recognition unit=')
chk('识别 · 真实重复不折叠（HV-33）：判为 ok 原样保留', 'unit=ok' in l and 'modelOut=Hahahahaha' in l and 'outLen=10' in l and 'inLen=10' in l, l)
chk('识别 · 真实重复不产生「已去掉重复尾段」修正记录', '最近=-' in l or '已去掉重复尾段' not in l, l)
chk('识别 · 正常句原样放行', 'procprobe: recognition normal=Hello everyone.' in log, line('procprobe: recognition normal='))

# 2) 断句 2 字碎句：HV-33 验证层不再延后/拆句/折叠，只观测
l = line('procprobe: segmentation unit=')
chk('断句 · 2 字碎句：HV-33 不再延后（判为 ok）', 'unit=ok' in l, l)
chk('断句 · 闸门 deferred=0（不再暂不定稿）', 'deferred=0' in l, l)
chk('断句 · 不写「已并到下一句」修正', '已并到下一句' not in l, l)
chk('断句 · 完整句放行（complete=1）', 'procprobe: segmentation complete=1' in log, line('procprobe: segmentation complete='))

# 3) 递进翻译 · 语言不对 → 压回
l = line('procprobe: progressive bad=')
chk('递进翻译 · 语言不对：bad=reject(...)', 'bad=reject(' in l and '语言不对' in l, l)
chk('递进翻译 · 合格草稿 good=ok', 'good=ok' in l, l)
chk('递进翻译 · 闸门拦住（gateBlocked=1）', 'gateBlocked=1' in l, l)
chk('递进翻译 · 最近修正写着「→ 已压回、等定稿」', '已压回、等定稿' in l and '语言不对' in l, l)
chk('递进翻译 · 合格草稿不被拦（goodGateBlocked=0）', 'procprobe: progressive goodGateBlocked=0' in log, line('procprobe: progressive goodGateBlocked='))

# 4) 定稿翻译 · 数字 3:30 漏了
chk('定稿翻译 · 校验：数字 3:30 漏了', 'procprobe: final unit=fixed(数字 3:30 漏了)' in log, line('procprobe: final unit='))
chk('定稿翻译 · 正常句直出「谢谢。」不计修正、不降级', 'procprobe: final normal unit=ok out=谢谢。 checked=1 degraded=0' in log, line('procprobe: final normal '))
l = line('procprobe: final retry ')
chk('定稿翻译 · 重译补全 ok=1 且译文含 3:30、只计 1 条修正、不降级', 'ok=1' in l and '3:30' in l and 'fixed=1' in l and 'failed=0' in l and 'degraded=0' in l, l)
chk('定稿翻译 · 最近修正写着「数字 3:30 漏了 → 已重译补全」', '数字 3:30 漏了 → 已重译补全' in l, l)
l = line('procprobe: final fallback ')
chk('定稿翻译 · 重试仍不行 → 兜底机翻补全 ok=1', 'ok=1' in l and '已用兜底机翻补全' in l, l)
l = line('procprobe: final best ')
chk('P2-1 · 取最好结果（仍未通过校验）→ 标降级 degraded=1，失败不计修正',
    'out=会议明天下午开始吧。' in l and 'degraded=1' in l and 'fixed=0' in l and 'failed=1' in l
    and '仍不达标，取当前最好结果上屏' in l, l)
l = line('procprobe: final degrade ')
chk('定稿翻译 · 都不行 → 保留原文标降级（toSource=1，不空白）', 'toSource=1' in l and '保留原文并标「降级」' in l, l)
chk('定稿翻译 · 失败只计失败/不再算修正（degraded=1 fixed=0 failed=1）', 'degraded=1' in l and 'fixed=0' in l and 'failed=1' in l, l)
chk('F6 · 降级标记传到历史 Cue 与字幕（degraded cue=1）', 'procprobe: degraded cue=1' in log, line('procprobe: degraded '))
# 4b) HV-33：超长多句不截尾、验证层不拆句不改写；真实重复不折叠
l = line('procprobe: segmentation flood ')
chk('HV-33 · 70 句粘连：验证层判 ok、不拆句不截尾（gateSplit=0 fixed=0 info=0）',
    'verdict=ok' in l and 'gateSplit=0' in l and 'fixed=0' in l and 'info=0' in l, l)
l = line('procprobe: segmentation repeat ')
chk('HV-33 · 真实重复不折叠、不改写（verdict=ok replaced= fixed=0）',
    'verdict=ok' in l and 'replaced=' in l and 'fixed=0' in l, l)
# 4c) F5 端点验证
l = line('procprobe: endpoint ')
chk('F5 · 端点验证：没标点刚过 2.2s 多等 / 有标点不拦 / 太早不拦 / 超长只标记',
    'defer=1' in l and 'note=没标点刚过静音阈值（2.30s）' in l and 'punctHold=0' in l and 'earlyHold=0' in l
    and 'long=说话超过 14 秒被强切' in l, l)

# 5) 关掉总开关 → 行为回原样
l = line('procprobe: disabled ')
chk('关掉开关：识别原样、断句不延后、递进不拦、定稿原样、不记修正',
    'recogSame=1' in l and 'segDeferred=0' in l and 'progBlocked=0' in l and 'finalSame=1' in l and 'fixed=0' in l and 'checked=0' in l, l)
chk('探针结束后总开关恢复为开（defaults processVerificationEnabled=1）', enabled_after in ('1', 'true', 'YES'), enabled_after)

# 末尾重放：统计与最近修正（设置页「验证」显示的数据）
chk('统计口径分开计（HV-33）：checked=2 修正=1 失败=0 忽略=0 丢弃=1 暂缓=0 提示=0 recent=2',
    'procprobe: stats checked=2 fixed=1 failed=0 ignored=0 discarded=1 deferred=0 info=0 recent=2' in log,
    line('procprobe: stats '))
rl = line('procprobe: recent=')
chk('最近修正含定稿重译 / 递进压回（真实重复不折叠不记修正）',
    all(k in rl for k in ['[定稿翻译] 数字 3:30 漏了 → 已重译补全', '[递进翻译]']), rl)

print('\n__BAD__=%d' % bad)
sys.exit(0 if bad == 0 else 1)
PY
rc=$?
if [ "$rc" != 0 ]; then FAILED=1; fi
say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过（过程验证 4 种瑕疵 + 开关回原样 + 统计）"; else say "结论: 有失败项（见上方 [FAIL]）"; fi
exit "$FAILED"
