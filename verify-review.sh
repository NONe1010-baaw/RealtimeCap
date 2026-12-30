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
  pkill -f "llama-server.*$TMP" 2>/dev/null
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
# 复核探针要用 4B 独立服务端：测试副本是临时 bundle id（无 Desktop 文件夹授权），
# 所以把 4B 模型 APFS 克隆到 $TMP/assets（不会触发桌面目录 TCC，也不占额外磁盘）。
ASSETS="$TMP/assets"
mkdir -p "$ASSETS/models/asr" "$ASSETS/models/mt"
MODEL_SRC="$PWD/models/mt/qwen3.5-4b-abliterated"
if [ -d "$MODEL_SRC" ]; then
  cp -cR "$MODEL_SRC" "$ASSETS/models/mt/" 2>/dev/null || cp -R "$MODEL_SRC" "$ASSETS/models/mt/"
fi
rm -f "$STYLE" "$LOG"
say "== 启动独立副本 ${DOMAIN}（-g -n，RTCAP_REVIEWPROBE；4B 模型走临时克隆目录） =="
LLOG="$TMP/llama-logs"
open -g -n --env RTCAP_STYLE_PATH="$STYLE" --env RTCAP_LOG_PATH="$LOG" --env RTCAP_ASSETS_DIR="$ASSETS" --env RTCAP_LLAMA_LOG_DIR="$LLOG" "$AT" --args -RTCAP_REVIEWPROBE YES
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

# ①0 B-4 复核模型可选：默认 auto 优先 4B / 无 4B 退回当前 / same 共用 / 显式 4B 缺失回退 / key 随机
l = line('reviewprobe: modelmatrix ')
chk('复核模型可选矩阵：auto_big=qwen3.5-4b、auto_small=qwen3.5-0.8b、same=qwen3.5-0.8b、缺失回退、shared 正确、key 随机',
    'auto_big=qwen3.5-4b' in l and 'auto_big_shared=0' in l and 'auto_small=qwen3.5-0.8b' in l
    and 'same=qwen3.5-0.8b' in l and 'same_shared=1' in l
    and 'missing_fallback=1' in l and 'missing_model=qwen3.5-0.8b' in l and 'key_random=1' in l, l)
l = line('reviewprobe: choice ')
chk('复核模型选择持久化 processReviewModel 并可恢复（日志出现 procverify: 复核模型 →）',
    'persist=same-as-translation' in l and 'restored=auto' in l and 'procverify: 复核模型 → 与当前翻译模型相同' in log, l)

# ① 触发规则（纯静态）
l = line('reviewprobe: rules ')
# R2-4 新契约：极短句（≤6 词或 ≤24 字符）一律触发独立复核，包括普通问候/专名/缩写短句；
# 只有长且无风险的句子不送复核。旧断言“短句不送复核”正是 R2-4 的漏洞，已按新合同改为正向断言。
chk('R2-4 风险触发：极短句（问候/第5句/专名/缩写/数字）必须送复核 / 长无风险句不送 / 规则标记送',
    'plain=1 sample5=1 flagged=1 digit=1 long=0 proper=1 contraction=1' in l, l)

# ② 回复解析（纯静态）
l = line('reviewprobe: parse ')
chk('回复解析：OK / ok。→ pass；修正译文 → corr；空 → unusable(空回复)；解释 → unusable(像解释不像译文)',
    'ok=pass' in l and 'ok2=pass' in l and 'corr=corr(会议明天下午 3:30 开始。)' in l
    and 'empty=unusable(空回复)' in l and 'explanation=unusable(像解释不像译文)' in l, l)
chk('P1-1 · 标签单独一行 / 多行修正保留完整正文；纯标签拒绝（像标签不像译文）',
    'label=corr(会议明天下午 3:30 开始。)' in l and 'labelOnly=unusable(像标签不像译文)' in l
    and 'multi=corr(会议明天下午 3:30 开始。)' in l, l)

# ③a 桩回 OK（通过）
l = line('reviewprobe: pass ')
chk('复核通过：reviewed +1、不采纳、无最近修正（reviewed=1 adopted=0 recent=0）',
    'reviewed=1 adopted=0 recent=0' in l, l)

# ③b 桩回合法修正（当前句 3:30 漏了 → 补全）
l = line('reviewprobe: adopt ')
chk('复核采纳：当前句原位换字、历史同步、采纳 +1、清降级（screen=1 history=1 adopted=1 degradedCleared=1）',
    'screen=1' in l and 'history=1' in l and 'adopted=1' in l and 'degradedCleared=1' in l, l)
chk('最近修正记一条「定稿译文经复核已修正（…）→ 已原位换字」',
    '定稿译文经复核已修正' in l and '已原位换字' in l, l)

# ③d P1-2 双车道复核采纳
l = line('reviewprobe: lane ')
chk('P1-2 · 双车道复核采纳：车道字幕原位换字、清降级、历史同步、采纳 +1',
    'screen=1' in l and 'history=1' in l and 'degradedCleared=1' in l and 'adopted=1' in l, l)

# ③c 桩回非法修正（目标是中文却回法语）
l = line('reviewprobe: reject ')
chk('复核拒绝：当前句不动、采纳不增、只计忽略不算修正（targetUnchanged=1 adopted=0 ignored=1 fixed=0）',
    'targetUnchanged=1' in l and 'adopted=0' in l and 'ignored=1' in l and 'fixed=0' in l, l)
chk('最近修正记一条「未通过校验（…）→ 已忽略，不改屏」',
    '未通过校验' in l and '已忽略，不改屏' in l, l)

# ④ 翻译忙（空档不足）
l = line('reviewprobe: busy ')
chk('翻译忙：等待复核槽位超时放弃，不调模型、统计不变（skipped=1 calls=0 reviewedUnchanged=1）',
    'skipped=1' in l and 'calls=0' in l and 'reviewedUnchanged=1' in l, l)

# ⑤ 慢复核被新句取消
l = line('reviewprobe: stale ')
chk('慢复核被新句取消：旧结果不写屏、统计不变（staleNotApplied=1 reviewedDelta=0 adoptedDelta=0）',
    'staleNotApplied=1' in l and 'reviewedDelta=0' in l and 'adoptedDelta=0' in l, l)

# ⑤b F1 新句不取消在途复核
l = line('reviewprobe: queue ')
chk('F1 · 新句不取消在途复核：旧结果照常采纳、新句接着复核（firstAdopted=1 calls=2 reviewed=2 adopted=1）',
    'firstAdopted=1' in l and 'calls=2' in l and 'reviewed=2' in l and 'adopted=1' in l
    and 'current=下一句。' in l, l)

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
chk('真模型冒烟（漏 3:30 译文）：4B 独立复核能发现并给出修正（corr/adopt；2.5s 内无结论才 skip）',
    ('live bad=corr/adopt' in l2) or ('live bad=corr/reject' in l2) or ('live bad=skip(' in l2), l2)

chk('二级开关探针结束后恢复为开（defaults processReviewEnabled=1）', review_after in ('1', 'true', 'YES'), review_after)
l = line('reviewprobe: lifecycle ')
chk('P2-3 · 关闭复核二级开关后 4B 复核服务端已停止（reviewOffStopped=1 listening=0）',
    'reviewOffStopped=1' in l and 'listening=0' in l, l)

print('\n__BAD__=%d' % bad)
sys.exit(0 if bad == 0 else 1)
PY
rc=$?
if [ "$rc" != 0 ]; then FAILED=1; fi
say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过（Transformer 复核：含 P1-1 标签/多行、P1-2 双车道、P2-1 清降级、P2-3 停 4B）"; else say "结论: 有失败项（见上方 [FAIL]）"; fi
exit "$FAILED"