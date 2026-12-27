#!/bin/bash
# 「显示译文 / 显示原文」两个开关的验收。
#
# 这两项最容易出的错不是"点了没反应",而是**两者被悄悄绑在一起**:
# 关译文顺手关掉原文、或只开原文时仍按副行规则只画一行(半句被截断)。
# 所以断言落在三处:
#   A 解析层:四种组合各自解析出哪几行、原文行数上限是多少。
#   B 测量层:浮层尺寸随组合变化 —— 两行必须比一行高,两行都关必须是空。
#   C 落盘层:探针跑完把开关原样还原,不留副作用。
#
# 用法: ./verify-display.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
LOG=/tmp/rtcap.log
STYLE="$HOME/Library/Application Support/RealtimeCap/style.json"
DOMAIN=com.realtimecap.desktop
TMP=$(mktemp -d /tmp/rtcap-display.XXXXXX)
FAILED=0
say() { printf '%s\n' "$*"; }

cleanup() { killall RealtimeCap 2>/dev/null; sleep 1; }
trap cleanup EXIT

cleanup
mkdir -p "$(dirname "$STYLE")"
[ -f "$STYLE" ] && cp "$STYLE" "$TMP/style.json.bak"
defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null

# 只测渲染与开关逻辑,不需要真采集(避免多一次系统音频授权弹窗)
defaults delete "$DOMAIN" RTCAP_AUTOSTART 2>/dev/null
defaults delete "$DOMAIN" RTCAP_DEMO 2>/dev/null
defaults write "$DOMAIN" RTCAP_DISPLAYPROBE -bool YES
: > "$LOG"
open "$APP"
for _ in $(seq 1 20); do
  grep -q "displayprobe: 已还原" "$LOG" 2>/dev/null && break
  sleep 1
done
defaults delete "$DOMAIN" RTCAP_DISPLAYPROBE 2>/dev/null

say "== 探针原始输出 =="
grep "displayprobe:" "$LOG" | sed 's/^/  /'

say ""
say "== 断言 =="
/usr/bin/python3 - "$LOG" <<'PY' > "$TMP/check.txt"
import re, sys

lines = [l for l in open(sys.argv[1], errors='replace') if 'displayprobe:' in l]
pat = re.compile(r'译文=(\d) 原文=(\d) 行=(\d)/(\d) 原文行数=(\d) 空=(true|false) w=(\d+) h=(\d+)')
combos = {}
for l in lines:
    m = pat.search(l)
    if m:
        key = (int(m.group(1)), int(m.group(2)))
        combos[key] = dict(t=int(m.group(3)), s=int(m.group(4)),
                           smax=int(m.group(5)), empty=(m.group(6) == 'true'),
                           w=int(m.group(7)), h=int(m.group(8)))

bad = 0
def chk(name, ok, detail=""):
    global bad
    print(("  [PASS] " if ok else "  [FAIL] ") + name + ("" if ok else "  " + detail))
    if not ok: bad += 1

chk("四种组合都跑到了", len(combos) == 4, f"实际 {sorted(combos)}")
if len(combos) == 4:
    a, b, c, d = combos[(1,1)], combos[(1,0)], combos[(0,1)], combos[(0,0)]

    # A 解析层
    chk("译文+原文 → 两行都画", a['t'] == 1 and a['s'] == 1, str(a))
    chk("只译文 → 只有译文行", b['t'] == 1 and b['s'] == 0, str(b))
    chk("只原文 → 只有原文行", c['t'] == 0 and c['s'] == 1, str(c))
    chk("两项都关 → 无内容", d['empty'], str(d))

    # 关译文不会连带关原文(反之亦然):这正是"独立"的含义
    chk("关译文后原文仍在", c['s'] == 1, str(c))
    chk("关原文后译文仍在", b['t'] == 1, str(b))

    # 原文独占字幕时不再受"副行一行"限制
    chk("原文为副行时上限 1 行", a['smax'] == 1, f"got {a['smax']}")
    chk("原文独占时上限 >1 行", c['smax'] > 1, f"got {c['smax']}")

    # B 测量层
    chk("两行比一行高", a['h'] > b['h'] > 0, f"两行 {a['h']} / 一行 {b['h']}")
    chk("只原文也算得出有效尺寸", c['w'] > 0 and c['h'] > 0, str(c))
    chk("无内容时尺寸为 0", d['w'] == 0 and d['h'] == 0, str(d))

print(f"__BAD__={bad}")
PY
cat "$TMP/check.txt"
grep -q "__BAD__=0" "$TMP/check.txt" || FAILED=1

say ""
say "== C 副作用检查 =="
# 探针跑完必须把开关原样还原,不能因为验收把用户的显示设置改了
/usr/bin/python3 - "$STYLE" "$TMP/style.json.bak" <<'PY'
import json, os, sys
cur, bak = sys.argv[1], sys.argv[2]
if not os.path.exists(bak):
    print("  [SKIP] 验收前没有 style.json,无法比对"); sys.exit(0)
a = json.load(open(cur))["style"]
b = json.load(open(bak))["style"]
try:
    same = all(a.get(k, True) == b.get(k, True) for k in ("showTarget", "showSource"))
except Exception as e:
    print("  [FAIL] 读取失败", e); sys.exit(1)
print(("  [PASS] " if same else "  [FAIL] ")
      + f"开关已还原 译文={a.get('showTarget', True)} 原文={a.get('showSource', True)}")
sys.exit(0 if same else 1)
PY
[ $? -ne 0 ] && FAILED=1

say ""
cleanup
[ -f "$TMP/style.json.bak" ] && cp "$TMP/style.json.bak" "$STYLE"
[ -f "$TMP/defaults.plist" ] && defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say "已还原配置"

say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
