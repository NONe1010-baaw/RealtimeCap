#!/bin/bash
# 「过程验证」第二层 · Transformer 复核验收（2026-12-28）：RTCAP_REVIEWPROBE 走 AppModel 正式调度 /
# 门禁 / 采纳 / 拒绝 / 取消链路，逐项断言 8 步（日志前缀 `reviewprobe:`）。
#
# 隔离约定：用 ./build/RealtimeCap.app 拷出来的独立副本（$TMP/RealtimeCapReview.app，bundle id
# com.realtimecap.desktop.reviewtest），只按自身路径 pkill；样式/日志走 RTCAP_STYLE_PATH / RTCAP_LOG_PATH；
# open -g -n 后台启动，不抢前台/不抢鼠标。预置：en-US→zh-Hans、过程验证开、复核开、runMode=transformer。
set -u
cd "$(dirname "$0")" || exit 1
SRC="./build/RealtimeCap.app"
TMP=$(mktemp -d /tmp/rtcap-review.XXXXXX)
AT="$TMP/RealtimeCapReview.app"
LOG="$TMP/log.txt"
STYLE="$TMP/style.json"
DOMAIN=com.realtimecap.desktop.reviewtest
KEEP="${RTCAP_REVIEW_KEEP:-0}"
FAILED=0
say() { printf '%s\n' "$*"; }
if [ ! -d "$SRC" ]; then say "!! 缺 ${SRC}，先 ./build.sh"; exit 2; fi
cleanup() {
  pkill -f "$AT/Contents/MacOS/RealtimeCap" 2>/dev/null
  sleep 0.2
  if [ "$FAILED" = 0 ] && [ "$KEEP" != "1" ]; then rm -rf "$TMP"; else say "（产物保留在 ${TMP}）"; fi
}
trap cleanup EXIT

pkill -f "RealtimeCapReview.app/Contents/MacOS/RealtimeCap" 2>/dev/null
sleep 0.2
cp -R "$SRC" "$AT"
PB=/usr/libexec/PlistBuddy
$PB -c "Set :CFBundleIdentifier $DOMAIN" "$AT/Contents/Info.plist"
$PB -c "Set :CFBundleName 实时翻译复核测试" "$AT/Contents/Info.plist"
$PB -c "Set :CFBundleDisplayName 实时翻译复核测试" "$AT/Contents/Info.plist"
xattr -cr "$AT"
codesign --force --deep --sign - "$AT" >/dev/null 2>&1

# 独立 defaults 域：默认语言对、总开关开、二级开关开、翻译通道固定 transformer（复核门禁放行）
defaults write "$DOMAIN" sourceLocale -string "en-US"
defaults write "$DOMAIN" targetLocale -string "zh-Hans"
defaults write "$DOMAIN" processVerificationEnabled -bool YES
defaults write "$DOMAIN" processReviewEnabled -bool YES
defaults write "$DOMAIN" runMode -string "transformer"
rm -f "$STYLE" "$LOG"
say "== 启动独立副本 ${DOMAIN}（-g -n，RTCAP_REVIEWPROBE） =="
open -g -n --env RTCAP_STYLE_PATH="$STYLE" --env RTCAP_LOG_PATH="$LOG" "$AT" --args -RTCAP_REVIEWPROBE YES
for _ in $(seq 1 600); do
  grep -q 'reviewprobe: done' "$LOG" 2>/dev/null && break
  sleep 0.1
done
sleep 0.3
pkill -f "$AT/Contents/MacOS/RealtimeCap" 2>/dev/null
REVIEW_AFTER=$(defaults read "$DOMAIN" processReviewEnabled 2>/dev/null || echo "?")
say "日志："
grep -E 'reviewprobe:' "$LOG" | sed 's/^/  /' | cut -c1-240

/usr/bin/python3 - "$LOG" "$REVIEW_AFTER" <<'PY'
import sys
log = open(sys.argv[1], errors='replace').read()
review_after = sys.argv[2].strip()
bad = 0
def chk(name, ok, detail=''):
    global bad
    print(('  [PASS] ' if ok else '  [FAIL] ') + name + ('' if ok else '  → ' + detail))
    if not ok: bad += 1
def line(prefix):
    for l in log.splitlines():
        if prefix in l: return l
    return ''

chk('probe 跑完（reviewprobe: done）', 'reviewprobe: done' in log)

# ① 触发规则（纯静态）
l = line('reviewprobe: rules ')
chk('触发规则：普通句不送 / 第 5 句抽样送 / 规则标记送 / 含数字送 / 长句送 / 专名送 / I\'m 缩写不算专名',
    'plain=0 sample5=1 flagged=1 digit=1 long=1 proper=1 contraction=0' in l, l)

# ② 回复解析（纯静态）
l = line('reviewprobe: parse ')
chk('回复解析：OK / ok。→ pass；修正译文 → corr；空 → unusable(空回复)；解释 → unusable(像解释不像译文)',
    'ok=pass' in l and 'ok2=pass' in l and 'corr=corr(会议明天下午 3:30 开始。)' in l
    and 'empty=unusable(空回复)' in l and 'explanation=unusable(像解释不像译文)' in l, l)

# ③a 桩回 OK（通过）
l = line('reviewprobe: pass ')
chk('复核通过：reviewed +1、不采纳、无最近修正（reviewed=1 adopted=0 recent=0）',
    'reviewed=1 adopted=0 recent=0' in l, l)

# ③b 桩回合法修正（当前句 3:30 漏了 → 补全）
l = line('reviewprobe: adopt ')
chk('复核采纳：当前句原位换字、历史同步、采纳 +1（screen=1 history=1 adopted=1）',
    'screen=1' in l and 'history=1' in l and 'adopted=1' in l, l)
chk('最近修正记一条「定稿译文经复核已修正（…）→ 已原位换字」',
    '定稿译文经复核已修正' in l and '已原位换字' in l, l)

# ③c 桩回非法修正（目标是中文却回法语）
l = line('reviewprobe: reject ')
chk('复核拒绝：当前句不动、采纳不增（targetUnchanged=1 adopted=0）',
    'targetUnchanged=1' in l and 'adopted=0' in l, l)
chk('最近修正记一条「未通过校验（…）→ 已忽略，不改屏」',
    '未通过校验' in l and '已忽略，不改屏' in l, l)

# ④ 翻译忙（空档不足）
l = line('reviewprobe: busy ')
chk('翻译忙：等 0.5s 空档放弃，不调模型、统计不变（skipped=1 calls=0 reviewedUnchanged=1）',
    'skipped=1' in l and 'calls=0' in l and 'reviewedUnchanged=1' in l, l)

# ⑤ 慢复核被新句取消
l = line('reviewprobe: stale ')
chk('慢复核被新句取消：旧结果不写屏、统计不变（staleNotApplied=1 reviewedDelta=0 adoptedDelta=0）',
    'staleNotApplied=1' in l and 'reviewedDelta=0' in l and 'adoptedDelta=0' in l, l)

# ⑥ 门禁
l = line('reviewprobe: gates ')
chk('四道门禁全拦：总开关关 / 二级开关关 / 非 Transformer 通道 / 模拟延迟 → 不发复核、统计不变',
    'disabledCalls=0' in l and 'subOffCalls=0' in l and 'fallbackCalls=0' in l and 'simCalls=0' in l
    and 'reviewedUnchanged=1' in l, l)

# ⑦ 真模型冒烟（llama-server 在线时）：pass 或 corr/adopt；不在线时 skip(...) 也算不崩
l = line('reviewprobe: live good=')
chk('真模型冒烟（好译文）：pass / corr/adopt 或 skip(...)',
    ('live good=pass' in l) or ('live good=corr/adopt' in l) or ('live good=skip(' in l), l)
l2 = line('reviewprobe: live bad=')
chk('真模型冒烟（漏 3:30 译文）：有结论（pass / corr/adopt / corr/reject / skip）',
    any(k in l2 for k in ('live bad=pass', 'live bad=corr/adopt', 'live bad=corr/reject', 'live bad=skip(')), l2)

chk('二级开关探针结束后恢复为开（defaults processReviewEnabled=1）', review_after in ('1', 'true', 'YES'), review_after)

print('\n__BAD__=%d' % bad)
sys.exit(0 if bad == 0 else 1)
PY
rc=$?
if [ "$rc" != 0 ]; then FAILED=1; fi
say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过（Transformer 复核 8 步）"; else say "结论: 有失败项（见上方 [FAIL]）"; fi
exit "$FAILED"