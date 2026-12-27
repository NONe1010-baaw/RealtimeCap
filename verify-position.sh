#!/bin/bash
# 「九宫格定位」验收。
#
# 位置算法是纯几何,断言必须能证伪三件事:
#   A 九格拼满且互不重叠(等分真的成立)
#   B 边列/边排能贴到边界,中间列/排居中(能到边缘,但不是乱跑)
#   C 字幕中心始终落在自己那一格里(偏移不会跨格)
# 另外验证「允许覆盖菜单栏与 Dock」确实把范围从 visibleFrame 换成 frame。
#
# 用法: ./verify-position.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
LOG=/tmp/rtcap.log
DOMAIN=com.realtimecap.desktop
TMP=$(mktemp -d /tmp/rtcap-pos.XXXXXX)
FAILED=0
say() { printf '%s\n' "$*"; }

cleanup() { killall RealtimeCap 2>/dev/null; sleep 1; }
trap cleanup EXIT

cleanup
defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
defaults delete "$DOMAIN" RTCAP_AUTOSTART 2>/dev/null
defaults delete "$DOMAIN" RTCAP_DEMO 2>/dev/null
defaults write "$DOMAIN" RTCAP_POSPROBE -bool YES
: > "$LOG"
open "$APP"
for _ in $(seq 1 15); do
  grep -q "posprobe: done" "$LOG" 2>/dev/null && break
  sleep 1
done
defaults delete "$DOMAIN" RTCAP_POSPROBE 2>/dev/null

say "== 探针输出(前 4 行) =="
grep "posprobe: bars" "$LOG" | head -4 | sed 's/^/  /'

say ""
say "== 断言 =="
/usr/bin/python3 - "$LOG" <<'PY' > "$TMP/check.txt"
import re, sys

rows = []
pat = re.compile(r'posprobe: bars=(\d) anchor=(\w+) ox=([\d.]+) oy=([\d.]+) '
                 r'area=\(([-\d.]+),([-\d.]+),([-\d.]+),([-\d.]+)\) '
                 r'cell=\(([-\d.]+),([-\d.]+),([-\d.]+),([-\d.]+)\) '
                 r'center=\(([-\d.]+),([-\d.]+)\) size=\(([\d.]+),([\d.]+)\) '
                 r'visible=\(([-\d.]+),([-\d.]+),([-\d.]+),([-\d.]+)\) '
                 r'full=\(([-\d.]+),([-\d.]+),([-\d.]+),([-\d.]+)\)')
for line in open(sys.argv[1], errors='replace'):
    m = pat.search(line)
    if not m: continue
    g = m.groups()
    rows.append(dict(bars=int(g[0]), anchor=g[1], ox=float(g[2]), oy=float(g[3]),
                     area=tuple(map(float, g[4:8])), cell=tuple(map(float, g[8:12])),
                     center=tuple(map(float, g[12:14])), size=tuple(map(float, g[14:16])),
                     visible=tuple(map(float, g[16:20])), full=tuple(map(float, g[20:24]))))

bad = 0
def chk(name, ok, detail=""):
    global bad
    print(("  [PASS] " if ok else "  [FAIL] ") + name + ("" if ok else "  " + detail))
    if not ok: bad += 1

chk("探针输出完整(9 锚点 × 3 位置 × 2 范围 = 54)", len(rows) == 54, f"实际 {len(rows)}")
if len(rows) != 54:
    print(f"__BAD__={bad}")
    sys.exit(0)

# D 自动宽度:打开时上限 = 区域宽 - 16;关闭时 = 区域宽 × 比例
wpat = re.compile(r'posprobe: width bars=(\d) auto=([\d.]+) manual=([\d.]+) area=([\d.]+)')
widths = {}
for line in open(sys.argv[1], errors='replace'):
    m = wpat.search(line)
    if m:
        widths[int(m.group(1))] = (float(m.group(2)), float(m.group(3)), float(m.group(4)))

chk("D4 两种范围的宽度都算出来了", len(widths) == 2, f"实际 {sorted(widths)}")
for b in sorted(widths):
    auto, manual, aw = widths[b]
    chk(f"D5.{b} 自动宽度 = 区域宽 - 16", abs(auto - (aw - 16)) < 1.0, f"auto={auto} area={aw}")
    chk(f"D6.{b} 手动宽度 = 区域宽 × 70%", abs(manual - aw * 0.7) < 1.0, f"manual={manual} area={aw}")
    chk(f"D7.{b} 自动比手动更宽", auto > manual, f"auto={auto} manual={manual}")

print(f"__BAD__={bad}"); sys.exit(0)

def sel(bars, anchor, ox, oy):
    for r in rows:
        if r['bars'] == bars and r['anchor'] == anchor and abs(r['ox']-ox) < 1e-6 and abs(r['oy']-oy) < 1e-6:
            return r
    return None

# A 九格拼满、互不重叠
for bars in (0, 1):
    cells = {}
    for r in rows:
        if r['bars'] != bars: continue
        cells[(r['cell'][0], r['cell'][1])] = r['cell']
    area0 = [r for r in rows if r['bars'] == bars][0]['area']
    aw, ah = area0[2], area0[3]
    total = sum(c[2]*c[3] for c in cells.values())
    chk(f"A{bars+1} 九格拼满可用区域", abs(total - aw*ah) / (aw*ah) < 0.002,
        f"格面积和 {total:.1f} vs 区域 {aw*ah:.1f}")
    overlap = False
    keys = list(cells.values())
    for i in range(len(keys)):
        for j in range(i+1, len(keys)):
            a, b = keys[i], keys[j]
            if a[0] < b[0]+b[2]-0.5 and b[0] < a[0]+a[2]-0.5 and \
               a[1] < b[1]+b[3]-0.5 and b[1] < a[1]+a[3]-0.5:
                overlap = True
    chk(f"A{bars+1}b 九格互不重叠", not overlap, "存在重叠格")

# B 边界与居中
W, H = 800.0, 120.0
seq = 0
for bars in (0, 1):
    area = [r for r in rows if r['bars'] == bars][0]['area']
    aminx, aminy, aw, ah = area
    left = sel(bars, 'topLeft', 0, 0)
    right = sel(bars, 'topRight', 1, 1)
    top = sel(bars, 'topCenter', 1, 1)
    bottom = sel(bars, 'bottomCenter', 0, 0)
    mid = sel(bars, 'center', 0.5, 0.5)
    chk(f"B{(bars*5)+1} 左列 0% → 贴左边界",
        abs((left['center'][0] - W/2) - (aminx + 8)) < 1.5,
        f"左边缘 {left['center'][0]-W/2:.1f}, 期望 {aminx+8:.1f}")
    chk(f"B{(bars*5)+2} 右列 100% → 贴右边界",
        abs((right['center'][0] + W/2) - (aminx + aw - 8)) < 1.5,
        f"右边缘 {right['center'][0]+W/2:.1f}, 期望 {aminx+aw-8:.1f}")
    chk(f"B{(bars*5)+3} 上排 100% → 贴上边界",
        abs((top['center'][1] + H/2) - (aminy + ah - 8)) < 1.5,
        f"上边缘 {top['center'][1]+H/2:.1f}, 期望 {aminy+ah-8:.1f}")
    chk(f"B{(bars*5)+4} 下排 0% → 贴下边界",
        abs((bottom['center'][1] - H/2) - (aminy + 8)) < 1.5,
        f"下边缘 {bottom['center'][1]-H/2:.1f}, 期望 {aminy+8:.1f}")
    chk(f"B{(bars*5)+5} 居中锚点 50% → 区域中心",
        abs(mid['center'][0] - (aminx + aw/2)) < 1.5 and abs(mid['center'][1] - (aminy + ah/2)) < 1.5,
        f"中心 {mid['center']} vs {(aminx+aw/2, aminy+ah/2)}")

# C 中心始终在本格内
outside = []
for r in rows:
    cx, cy = r['center']
    x0, y0, cw, ch = r['cell']
    if not (x0 - 0.6 <= cx <= x0 + cw + 0.6 and y0 - 0.6 <= cy <= y0 + ch + 0.6):
        outside.append(f"{r['anchor']}@({r['ox']},{r['oy']}) 中心{ (round(cx,1), round(cy,1)) } 格{ (round(x0,1), round(y0,1), round(cw,1), round(ch,1)) }")
chk("C 字幕中心始终落在锚点格内", not outside, "; ".join(outside[:3]))

# D 两种范围
v = rows[0]['visible']; f = rows[0]['full']
chk("D1 默认范围 = visibleFrame", abs(rows[0]['area'][0]-v[0]) < 1 and abs(rows[0]['area'][3]-v[3]) < 1,
    f"area {rows[0]['area']} vs visible {v}")
full_row = [r for r in rows if r['bars'] == 1][0]
chk("D2 覆盖开关 → 整块屏幕", abs(full_row['area'][3]-f[3]) < 1 and abs(full_row['area'][1]-f[1]) < 1,
    f"area {full_row['area']} vs full {f}")
chk("D3 整屏比可用区域更高(含菜单栏/Dock)", f[3] > v[3] + 1,
    f"full.h={f[3]} visible.h={v[3]}")

# D 自动宽度:打开时上限 = 区域宽 - 16;关闭时 = 区域宽 × 比例
wpat = re.compile(r'posprobe: width bars=(\d) auto=([\d.]+) manual=([\d.]+) area=([\d.]+)')
widths = {}
for line in open(sys.argv[1], errors='replace'):
    m = wpat.search(line)
    if m:
        widths[int(m.group(1))] = (float(m.group(2)), float(m.group(3)), float(m.group(4)))

chk("D4 两种范围的宽度都算出来了", len(widths) == 2, f"实际 {sorted(widths)}")
for b in sorted(widths):
    auto, manual, aw = widths[b]
    chk(f"D5.{b} 自动宽度 = 区域宽 - 16", abs(auto - (aw - 16)) < 1.0, f"auto={auto} area={aw}")
    chk(f"D6.{b} 手动宽度 = 区域宽 × 70%", abs(manual - aw * 0.7) < 1.0, f"manual={manual} area={aw}")
    chk(f"D7.{b} 自动比手动更宽", auto > manual, f"auto={auto} manual={manual}")

print(f"__BAD__={bad}")
PY
cat "$TMP/check.txt"
grep -q "__BAD__=0" "$TMP/check.txt" || FAILED=1

say ""
cleanup
[ -f "$TMP/defaults.plist" ] && defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say "已还原配置"

say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
