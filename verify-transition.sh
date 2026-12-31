#!/bin/bash
# 「字幕浮层换句动效」验收 —— 老句上移 + 读完保底 + 再淡出。
#
# 验收口径：
#   - 换句：新句在主位置按最终大小出现、不透明度 0→1（transition.duration 默认 0.30s）；
#   - 老句（切换前屏幕上的整块冻结快照）一帧移到新句正上方：底边贴新句顶边 + 8pt、不滑动；
#   - 老句保持完全清晰，直到「读完所需时间 − 已完整显示多久」满足，再按 oldFadeDuration（默认 0.8s）
#     淡出并移除；已经读够则上移后立刻淡出；
#   - 同句内更新原地换字；当前句变高时上方老块跟着瞬时上让；老块被补翻回填原地改字并重新计可读时间；
#   - 快速连换最多两块（老块一帧补到完全清晰，更早的直接丢弃）；清屏时当前块 + 老块一起按 transition.duration 淡出；
#   - 直接切换无过渡、不留老块；关闭「保留上一句」不留老块；顶部锚点上方放不下不留老块；
#   - 首次显示 / 预览浮层只淡入，预览结束只淡出。
#
# 两路证据互相印证：
#   ① 逐帧日志（RTCAP_ANIMPROBE，60Hz tick）：cur/old 的不透明度、块框、文字包围盒、oldphase（hold/fade/none）、
#      剩余可读时间 rem；事件行 oldconf / old-shift / old-hold / old-fade begin / old-update / old-remove；
#   ② 真实截图（screencapture -x -o -l <窗口号>，三路并行）：窗口分辨率、所有帧墨迹不出块区域、
#      老块保持期间「上方老块区域 + 当前块区域」都有墨迹、老块移除后上方区域无墨迹。
#
# 探针阶段（runAnimProbe 正式路径驱动）：
#   firstShow / sameGrow / sameProvisional / nextSentence / sameGrowOld / oldUpdate / nextRead /
#   rapid / clear / cut / restore / keepPrevOff / topNoSpace / targetOnly / visibility / preview / done
#
# 隔离约定（不打扰用户正在用的 /Applications/实时翻译.app 与其配置）：
#   - 用 ./build/RealtimeCap.app 拷出来的独立副本（bundle id com.realtimecap.desktop.animtest）；
#   - 样式/日志走 RTCAP_STYLE_PATH / RTCAP_LOG_PATH 指到临时目录；
#   - open -g -n 后台启动，不抢前台/不抢鼠标；只按副本路径 pkill。
#
# 用法：./verify-transition.sh
#       RTCAP_TR_KEEP=1 ./verify-transition.sh   保留临时目录便于排查
set -u

cd "$(dirname "$0")" || exit 1

SRC="./build/RealtimeCap.app"
TMP=$(mktemp -d /tmp/rtcap-tr.XXXXXX)
AT="$TMP/RealtimeCapAnim.app"
LOG="$TMP/log.txt"
STYLE="$TMP/style.json"
DOMAIN=com.realtimecap.desktop.animtest
KEEP="${RTCAP_TR_KEEP:-0}"
FAILED=0
WID=""
WORKER_PIDS=()
say() { printf '%s\n' "$*"; }

if [ ! -d "$SRC" ]; then say "!! 缺 ${SRC}，先 ./build.sh"; exit 2; fi
command -v swiftc >/dev/null 2>&1 || { say "!! 缺 swiftc（xcode-select --install）"; exit 2; }

stop_capture() {
  for p in "${WORKER_PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
  [ -n "$WID" ] && pkill -f "screencapture -x -o -l $WID" 2>/dev/null
  return 0
}
cleanup() {
  stop_capture
  pkill -f "$AT/Contents/MacOS/RealtimeCap" 2>/dev/null
  sleep 0.2
  if [ "$FAILED" = 0 ] && [ "$KEEP" != "1" ]; then
    rm -rf "$TMP"
  else
    say "（产物保留在 ${TMP}）"
  fi
}
trap cleanup EXIT

# ---------- 独立副本 ----------
pkill -f "RealtimeCapAnim.app/Contents/MacOS/RealtimeCap" 2>/dev/null
sleep 0.2
cp -R "$SRC" "$AT"
PB=/usr/libexec/PlistBuddy
$PB -c "Set :CFBundleIdentifier $DOMAIN" "$AT/Contents/Info.plist"
$PB -c "Set :CFBundleName 实时翻译动效测试" "$AT/Contents/Info.plist"
$PB -c "Set :CFBundleDisplayName 实时翻译动效测试" "$AT/Contents/Info.plist"
xattr -cr "$AT"
codesign --force --deep --sign - "$AT" >/dev/null 2>&1

# ---------- analtool（窗口查找 + PNG 像素统计） ----------
cat > "$TMP/analtool.swift" <<'SWIFT_EOF'
// analtool：验收辅助（只读）
//   analtool win <ownerNameSubstr>
//       → 打印 "windowNumber W H layer"，供脚本按 owner 名/尺寸找字幕浮层窗口
//   analtool frames <frames.list> <queries.tsv> <out.tsv>
//       → 逐帧解码 screencapture 的 PNG（带 alpha）：
//         F<TAB>i<TAB>W<TAB>H<TAB>bx0<TAB>by0<TAB>bx1<TAB>by1<TAB>cntAll<TAB>maxA   （整帧墨迹=alpha>4 的包围盒）
//         Q<TAB>qid<TAB>meanAlpha(0-255)<TAB>cntA>4                                  （矩形区域 alpha 均值）
//         frames.list: "idx<TAB>png路径"；queries.tsv: "qid<TAB>frameIdx<TAB>x<TAB>y<TAB>w<TAB>h"（像素，左上为原点）
import Foundation
import CoreGraphics
import ImageIO

let args = CommandLine.arguments
if args.count >= 3 && args[1] == "win" {
    let key = args[2]
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list {
        let owner = w[kCGWindowOwnerName as String] as? String ?? ""
        if owner.contains(key) {
            let num = w[kCGWindowNumber as String] as? Int ?? -1
            let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let bw = (b["Width"] as? Double) ?? 0, bh = (b["Height"] as? Double) ?? 0
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            print("\(num) \(Int(bw.rounded())) \(Int(bh.rounded())) \(layer)")
        }
    }
    exit(0)
}

guard args.count == 5, args[1] == "frames" else {
    FileHandle.standardError.write("usage: analtool win <owner> | analtool frames <list> <queries.tsv> <out.tsv>\n".data(using: .utf8)!)
    exit(2)
}

struct Frame { let w: Int; let h: Int; let data: [UInt8] }

func loadFrame(_ path: String) -> Frame? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    let w = img.width, h = img.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    buf.withUnsafeMutableBytes { (ptr: UnsafeMutableRawBufferPointer) in
        guard let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return Frame(w: w, h: h, data: buf)
}

var frameIdx: [Int: String] = [:]
var idxOrder: [Int] = []
if let txt = try? String(contentsOfFile: args[2], encoding: .utf8) {
    for line in txt.split(separator: "\n") {
        let p = line.split(separator: "\t", maxSplits: 1).map(String.init)
        guard p.count == 2, let i = Int(p[0].trimmingCharacters(in: .whitespaces)) else { continue }
        frameIdx[i] = p[1].trimmingCharacters(in: .whitespaces)
        idxOrder.append(i)
    }
}

struct Query { let qid: String; let idx: Int; let x: Int; let y: Int; let w: Int; let h: Int }
var queries: [Query] = []
if let txt = try? String(contentsOfFile: args[3], encoding: .utf8) {
    for line in txt.split(separator: "\n") {
        let p = line.split(separator: "\t").map { String($0) }
        guard p.count >= 6, let idx = Int(p[1]), let x = Int(p[2]), let y = Int(p[3]), let w = Int(p[4]), let h = Int(p[5]) else { continue }
        queries.append(Query(qid: p[0], idx: idx, x: x, y: y, w: w, h: h))
    }
}

let THR: UInt8 = 4
var out: [String] = []
var frames: [Int: Frame] = [:]
var fstats: [Int: String] = [:]

for i in idxOrder {
    guard let path = frameIdx[i], let f = loadFrame(path) else {
        fstats[i] = "F\t\(i)\tERR"
        continue
    }
    frames[i] = f
    let d = f.data
    var bx0 = f.w, by0 = f.h, bx1 = -1, by1 = -1, cnt = 0
    var maxA: UInt8 = 0
    for y in 0..<f.h {
        let row = y * f.w * 4
        for x in 0..<f.w {
            let a = d[row + x * 4 + 3]
            if a > maxA { maxA = a }
            if a > THR {
                cnt += 1
                if x < bx0 { bx0 = x }
                if x > bx1 { bx1 = x }
                if y < by0 { by0 = y }
                if y > by1 { by1 = y }
            }
        }
    }
    if cnt == 0 { bx0 = -1; by0 = -1; bx1 = -1; by1 = -1 }
    fstats[i] = "F\t\(i)\t\(f.w)\t\(f.h)\t\(bx0)\t\(by0)\t\(bx1)\t\(by1)\t\(cnt)\t\(Int(maxA))"
}
for i in idxOrder { if let s = fstats[i] { out.append(s) } }

for q in queries {
    guard let f = frames[q.idx] else { out.append("Q\t\(q.qid)\tERR\t0"); continue }
    let d = f.data
    let x0 = max(0, q.x), y0 = max(0, q.y), x1 = min(f.w, q.x + q.w), y1 = min(f.h, q.y + q.h)
    var sum = 0, cnt = 0, n = 0
    if x1 > x0 && y1 > y0 {
        for y in y0..<y1 {
            let row = y * f.w * 4
            for x in x0..<x1 {
                let a = Int(d[row + x * 4 + 3])
                sum += a
                if a > Int(THR) { cnt += 1 }
                n += 1
            }
        }
    }
    let mean = n > 0 ? Double(sum) / Double(n) : 0
    out.append("Q\t\(q.qid)\t\(String(format: "%.3f", mean))\t\(cnt)")
}
try! (out.joined(separator: "\n") + "\n").write(toFile: args[4], atomically: true, encoding: .utf8)
SWIFT_EOF

if ! swiftc -O "$TMP/analtool.swift" -o "$TMP/analtool" 2>"$TMP/swiftc.err"; then
  say "!! analtool 编译失败："; cat "$TMP/swiftc.err"; exit 2
fi

# ---------- 启动隔离探针实例 ----------
: > "$LOG"
rm -f "$STYLE"
mkdir -p "$TMP/frames"
say "== 启动独立副本 ${DOMAIN}（后台、独立配置） =="
open -g -n --env RTCAP_STYLE_PATH="$STYLE" --env RTCAP_LOG_PATH="$LOG" \
  --env RTCAP_HISTORY_PATH="$TMP/history.txt" --env RTCAP_LLAMA_LOG_DIR="$TMP/llm" \
  --env RTCAP_LLAMA_LEDGER_PATH="$TMP/ledger.json" "$AT" --args -RTCAP_ANIMPROBE YES -translationMode local

for _ in $(seq 1 400); do
  grep -q 'animprobe: canvas' "$LOG" 2>/dev/null && break
  sleep 0.05
done
CANV=$(grep -o 'animprobe: canvas x=[-0-9]* y=[-0-9]* w=[0-9]* h=[0-9]*' "$LOG" 2>/dev/null | head -1)
CW=$(echo "$CANV" | sed -E 's/.* w=([0-9]+) h=([0-9]+).*/\1/')
CH=$(echo "$CANV" | sed -E 's/.* w=([0-9]+) h=([0-9]+).*/\2/')
if [ -z "$CW" ] || [ -z "$CH" ]; then say "!! 等不到 animprobe: canvas 行（看 ${LOG}）"; exit 2; fi

for _ in $(seq 1 120); do
  WID=$("$TMP/analtool" win 实时翻译动效测试 2>/dev/null | awk -v w="$CW" -v h="$CH" '$2==w && $3==h {print $1; exit}')
  [ -n "$WID" ] && break
  sleep 0.03
done
if [ -z "$WID" ]; then say "!! 找不到字幕窗口（owner=实时翻译动效测试 ${CW}x${CH}）"; exit 2; fi
say "字幕窗口号 ${WID}（画布 ${CW}x${CH} pt）；开三路并行抓帧…"

for wkr in 1 2 3; do
  (
    n=0
    while :; do
      n=$((n + 1))
      screencapture -x -o -l "$WID" -t png "$TMP/frames/wk${wkr}_$(printf %04d "$n").png" 2>/dev/null || break
    done
  ) &
  WORKER_PIDS+=("$!")
done

for _ in $(seq 1 800); do
  grep -q 'animprobe: phase=done' "$LOG" 2>/dev/null && break
  sleep 0.1
done
sleep 0.25
stop_capture
pkill -f "$AT/Contents/MacOS/RealtimeCap" 2>/dev/null
sleep 0.3
NF=$(ls "$TMP/frames" 2>/dev/null | wc -l | tr -d ' ')
say "抓帧 $NF 张；逐帧日志 $(grep -c 'animprobe: f=' "$LOG" 2>/dev/null || echo 0) 条"
say ""

# ---------- 日志逐帧 + 截图像素分析 ----------
cat > "$TMP/analyze.py" <<'PY_EOF'
#!/usr/bin/env python3
# 字幕换句动效验收分析：日志逐帧断言 + 截图像素证据
# 用法：analyze.py <TMP目录>（含 log.txt、frames/、analtool）
import sys, os, re, glob, subprocess
from collections import defaultdict

TMP = sys.argv[1]
LOG = os.path.join(TMP, 'log.txt')
FRAMES = os.path.join(TMP, 'frames')
ANAL = os.path.join(TMP, 'analtool')

bad = 0
def chk(name, ok, detail=''):
    global bad
    print(('  [PASS] ' if ok else '  [FAIL] ') + name + ('' if ok else '  → ' + detail))
    if not ok:
        bad += 1

def info(msg):
    print('  · ' + msg)

# ---------------------------------------------------------------- 日志解析
canvas = None
phases = []
entries = []
events = []
cur_phase = None
blk_re = re.compile(r'a=([\d.]+) r=(\S+) tb=(\S+) ov=(\d) n=(\d+)')
tick_re = re.compile(r'f=(\d+) t=(\d+) kind=([\w-]+) blocks=(\d+) cur\{(.*?)\} old\{(.*?)\} oldphase=(\w+) rem=(\d+)')

def rc(x):
    return None if x == '-' else tuple(float(v) for v in x.split(','))

def blk(s):
    mm = blk_re.match(s)
    if not mm:
        raise ValueError('bad block: ' + s)
    return dict(a=float(mm.group(1)), r=rc(mm.group(2)), tb=rc(mm.group(3)),
                ov=int(mm.group(4)), n=int(mm.group(5)))

for raw in open(LOG, errors='replace'):
    if 'animprobe:' not in raw:
        continue
    l = raw.split('animprobe:', 1)[1].strip()
    m = re.match(r'canvas x=(-?\d+) y=(-?\d+) w=(\d+) h=(\d+)', l)
    if m:
        canvas = tuple(int(v) for v in m.groups())
        continue
    m = re.match(r'phase=(\w+) t=(\d+) window=(\d+)', l)
    if m:
        cur_phase = m.group(1)
        phases.append((cur_phase, int(m.group(2))))
        continue
    m = tick_re.match(l)
    if m:
        entries.append(dict(f=int(m.group(1)), t=int(m.group(2)), kind=m.group(3),
                            blocks=int(m.group(4)), cur=blk(m.group(5)), old=blk(m.group(6)),
                            oldphase=m.group(7), rem=int(m.group(8)), ph=cur_phase))
        continue
    events.append((cur_phase, l))

name2t = dict(phases)
by = defaultdict(list)
for e in entries:
    by[e['ph']].append(e)
ev_by = defaultdict(list)
for ph, l in events:
    ev_by[ph].append(l)

def ev_time(l):
    m = re.search(r'\bt=(\d+)', l)
    return int(m.group(1)) if m else None

def ev_match(ph, prefix):
    return [l for l in ev_by.get(ph, []) if l.startswith(prefix)]

def gap_center(e):
    cr, orr = e['cur']['r'], e['old']['r']
    if cr is None or orr is None:
        return None, None
    gap = cr[1] - (orr[1] + orr[3])
    cx = abs((cr[0] + cr[2] / 2.0) - (orr[0] + orr[2] / 2.0))
    return gap, cx

def fmt_rect(r):
    return 'None' if r is None else '(%.0f,%.0f,%.0f,%.0f)' % r

REQ_PHASES = ('firstShow', 'sameGrow', 'sameProvisional', 'nextSentence', 'sameGrowOld',
              'oldUpdate', 'nextRead', 'rapid', 'clear', 'cut', 'restore', 'keepPrevOff',
              'topNoSpace', 'targetOnly', 'visibility', 'preview', 'done')
print('== 探针阶段 ==')
info(' · '.join('%s(+%.1fs)' % (n, (t - phases[0][1]) / 1000.0) for n, t in phases) if phases else '无')
info('canvas=%s 逐帧日志 %d 条 事件 %d 条' % (canvas, len(entries), len(events)))
chk('探针 %d 个阶段全部出现且顺序正确' % len(REQ_PHASES),
    all(p in name2t for p in REQ_PHASES) and [p for p, _ in phases] == list(REQ_PHASES),
    str([p for p, _ in phases]))
if canvas is None:
    chk('canvas 行存在', False)
    sys.exit(1)
CW, CH = canvas[2], canvas[3]
chk('canvas 尺寸有效', CW > 100 and CH > 100, str(canvas))

# 旧配置兼容与界面叫法
conf = [l for ph, l in events if l.startswith('oldconf')]
chk('oldconf：缺省 0.80 / 越界夹 2.00 / 标签=老句上移',
    len(conf) == 1 and 'missing=0.80' in conf[0] and 'clamped=2.00' in conf[0] and 'label=老句上移' in conf[0],
    str(conf))

# ---------------------------------------------------------------- 全局逐帧不变量
geobad = []
statebad = []
ovbad = []
for e in entries:
    nblk = (1 if e['cur']['r'] else 0) + (1 if e['old']['r'] else 0)
    if e['blocks'] != nblk or e['blocks'] > 2:
        statebad.append((e['ph'], e['f'], e['blocks'], nblk))
    if (e['oldobject'] if False else False):
        pass
    if e['oldphase'] in ('hold', 'fade') and e['old']['r'] is None:
        statebad.append((e['ph'], e['f'], 'oldphase-without-old', e['oldphase']))
    if e['old']['r'] is not None and e['oldphase'] not in ('hold', 'fade'):
        statebad.append((e['ph'], e['f'], 'old-without-phase', e['oldphase']))
    if e['cur']['ov'] != 0 or e['old']['ov'] != 0:
        ovbad.append((e['ph'], e['f']))
    if e['cur']['r'] and e['old']['r']:
        g, cx = gap_center(e)
        if abs(g - 8.0) > 1.3 or cx > 0.8 or g < 6.0:
            geobad.append((e['ph'], e['f'], round(g, 2), round(cx, 2)))
chk('全部帧 stage 状态自洽（oldphase/old 块一致、≤2 块）', not statebad, str(statebad[:5]))
chk('全部帧块内文字无重叠（ov=0）', not ovbad, str(ovbad[:5]))
chk('同屏两块：老块始终贴当前块上方 8pt（±1.3pt）、水平居中对齐、不重叠',
    not geobad, str(geobad[:6]))

# ---------------------------------------------------------------- firstShow
print('\n== firstShow（首次显示：只淡入，无老块、无位移） ==')
es = by['firstShow']
if len(es) < 8:
    chk('firstShow 帧数 ≥8', False, 'n=%d' % len(es))
else:
    al = [e['cur']['a'] for e in es]
    rects = set(e['cur']['r'] for e in es)
    mids = [a for a in al if 0.05 < a < 0.95]
    chk('始终只有当前一块、没有老块', all(e['old']['r'] is None and e['blocks'] == 1 for e in es))
    chk('当前块位置尺寸固定不变（原地淡入）', len(rects) == 1, str(rects))
    chk('alpha 从 0 单调升到 1（≥3 个中间帧）',
        al[0] <= 0.02 and al[-1] >= 0.995 and len(mids) >= 3 and
        all(al[i] <= al[i+1] + 0.01 for i in range(len(al)-1)) and
        all(0 <= a <= 1.001 for a in al),
        'first=%.3f last=%.3f mids=%d' % (al[0], al[-1], len(mids)))
    info('alpha 序列: %s' % ' '.join('%.2f' % a for a in al[:8]) + ' ...')

# ---------------------------------------------------------------- sameGrow
print('\n== sameGrow（同句变长：原地换字、底部锚点往上长、无过渡） ==')
es = by['sameGrow']
prev_es = by['firstShow']
if es and prev_es:
    r0 = prev_es[-1]['cur']['r']
    e0 = es[0]
    chk('同句更新为 update 事件、只一块、alpha 保持 1',
        e0['kind'] == 'update' and e0['blocks'] == 1 and e0['old']['r'] is None and
        all(e['cur']['a'] >= 0.995 for e in es) and
        all(e['kind'] == 'update' for e in es),
        'kinds=%s alpha=%s' % ([e['kind'] for e in es], [e['cur']['a'] for e in es]))
    chk('当前块高度变高、底边保持不动（向上长）',
        e0['cur']['r'][3] > r0[3] + 10 and abs((e0['cur']['r'][1] + e0['cur']['r'][3]) - (r0[1] + r0[3])) <= 1.2,
        'before=%s after=%s' % (fmt_rect(r0), fmt_rect(e0['cur']['r'])))
else:
    chk('sameGrow 阶段完整', False)

# ---------------------------------------------------------------- sameProvisional
print('\n== sameProvisional（灰/白切换：原地换色、无过渡） ==')
es = by['sameProvisional']
prev_es = by['sameGrow']
if es and prev_es:
    r_prev = prev_es[-1]['cur']['r']
    chk('只有当前一块、无老块、无透明度过渡',
        all(e['old']['r'] is None and e['blocks'] == 1 and e['cur']['a'] >= 0.995 for e in es) and
        all(e['kind'] == 'update' for e in es),
        str([(e['kind'], e['cur']['a']) for e in es]))
    chk('块位置尺寸保持不变', all(e['cur']['r'] == r_prev for e in es), fmt_rect(r_prev))
else:
    chk('sameProvisional 阶段完整', False)

# ---------------------------------------------------------------- nextSentence / sameGrowOld / oldUpdate / nextRead
print('\n== 老句上移 + 读完保持 + 淡出（nextSentence → sameGrowOld → oldUpdate → nextRead） ==')
ns = by['nextSentence']
if not ns or not by['sameProvisional']:
    chk('nextSentence 阶段完整', False)
    ns_sw = ns_rm = t_upd = t_fade = t_rm = None
    old_rect_stable = cur_rect_stable = None
else:
    sw = ns[0]
    prev_r = by['sameProvisional'][-1]['cur']['r']
    expected_old = (prev_r[0], sw['cur']['r'][1] - 8.0 - prev_r[3], prev_r[2], prev_r[3])
    chk('首帧 switch：新块 a=0 在原位出现；老块 a=1、phase=hold',
        sw['kind'] == 'switch' and sw['cur']['a'] <= 0.01 and sw['old']['a'] >= 0.995 and
        sw['oldphase'] == 'hold' and sw['blocks'] == 2,
        'kind=%s cur_a=%.3f old_a=%.3f phase=%s' % (sw['kind'], sw['cur']['a'], sw['old']['a'], sw['oldphase']))
    chk('老块是一帧上移到新块正上方（不是原地变化）',
        all(abs(sw['old']['r'][i] - expected_old[i]) <= 1.2 for i in range(4)),
        'old=%s expected=%s' % (fmt_rect(sw['old']['r']), fmt_rect(expected_old)))
    chk('老块保持清晰（a=1），剩余可读时间约 1.10s',
        sw['old']['a'] >= 0.995 and 850 <= sw['rem'] <= 1300,
        'rem=%d' % sw['rem'])
    t_sw = sw['t']
    # 淡入时长从首个可见帧（a≈0）算到首次 a≥0.98；把 switch 与第一帧之间的调度延迟排除在外
    sgo = by['sameGrowOld']
    fade_seq = [e for e in (ns + sgo) if e['t'] >= t_sw and e['cur']['r'] is not None]
    t_f0 = next((e['t'] for e in fade_seq if e['cur']['a'] < 0.10), t_sw)
    t_f1 = next((e['t'] for e in fade_seq if e['t'] > t_f0 and e['cur']['a'] >= 0.98), None)
    fade_ms = (t_f1 - t_f0) if t_f1 is not None else 99999
    chk('新块约 0.30s 淡入到完全清晰（0.22–0.45s；排除首帧前调度延迟）',
        220 <= fade_ms <= 450,
        'fade=%dms seq=%s' % (fade_ms, [(e['t'] - t_sw, round(e['cur']['a'], 2)) for e in fade_seq[:4]]))
    # 老块在 nextSentence + sameGrowOld 内一直 hold、a=1、rem 递减
    hold_pre = [e for e in (ns + sgo) if e['old']['r'] is not None]
    chk('老块保持阶段没有提前淡出（下一阶段开始前仍 hold、a=1）',
        len(hold_pre) >= 5 and all(e['oldphase'] == 'hold' and e['old']['a'] >= 0.995 for e in hold_pre) and
        all(hold_pre[i]['rem'] >= hold_pre[i+1]['rem'] - 15 for i in range(len(hold_pre)-1)),
        'frames=%d phases=%s' % (len(hold_pre), sorted(set(e['oldphase'] for e in hold_pre))))
    # sameGrowOld：当前变高，老块跟着上让
    if sgo:
        before = by['nextSentence'][-1] if by['nextSentence'] else sgo[0]
        upd = next((e for e in sgo if e['kind'] == 'update'), None)
        if upd is None:
            chk('sameGrowOld 有 update 帧', False)
        else:
            dcur = before['cur']['r'][1] - upd['cur']['r'][1]
            dold = before['old']['r'][1] - upd['old']['r'][1]
            chk('当前块变高时，老块跟着瞬时上让相同距离、仍保持 8pt、不打断 hold',
                upd['cur']['r'][3] > before['cur']['r'][3] + 10 and dcur > 5 and
                abs(dold - dcur) <= 1.3 and upd['old']['r'][3] == before['old']['r'][3] and
                upd['old']['a'] >= 0.995 and upd['oldphase'] == 'hold' and
                upd['rem'] <= before['rem'] + 5,
                'dcur=%.1f dold=%.1f before=%s after=%s' % (
                    dcur, dold, fmt_rect(before['old']['r']), fmt_rect(upd['old']['r'])))
            old_rect_stable = upd['old']['r']
            cur_rect_stable = upd['cur']['r']
    # oldUpdate：补翻回填，重新计 1.6s hold，再 0.8s 淡出
    ou = by['oldUpdate']
    upd_ev = ev_match('oldUpdate', 'old-update')
    fade_ev = ev_match('oldUpdate', 'old-fade begin')
    rm_ev = ev_match('oldUpdate', 'old-remove')
    t_upd = ev_time(upd_ev[0]) if upd_ev else None
    t_fade = ev_time(fade_ev[0]) if fade_ev else None
    t_rm = ev_time(rm_ev[0]) if rm_ev else None
    chk('oldUpdate：补翻改写事件存在（text=1, need=1.60）',
        len(upd_ev) >= 1 and 'text=1' in upd_ev[0] and 'need=1.60' in upd_ev[0],
        str(upd_ev))
    chk('oldUpdate：淡出与移除事件齐全',
        len(fade_ev) == 1 and len(rm_ev) == 1 and 'reason=faded' in rm_ev[0] and
        t_upd is not None and t_fade is not None and t_rm is not None,
        'fade=%s rm=%s' % (fade_ev, rm_ev))
    if t_upd is not None and t_fade is not None and t_rm is not None:
        hold_ms = t_fade - t_upd
        fade_ms = t_rm - t_fade
        chk('oldUpdate：改字后重新补足约 1.60s 可读保持（1.35–1.85s）',
            1350 <= hold_ms <= 1850, 'hold=%dms' % hold_ms)
        chk('oldUpdate：保持到点后按 oldFadeDuration 0.80s 淡出（0.60–1.05s）',
            600 <= fade_ms <= 1050, 'fade=%dms' % fade_ms)
        hold_frames = [e for e in ou if e['oldphase'] == 'hold' and e['old']['r'] is not None]
        fade_frames = [e for e in ou if e['oldphase'] == 'fade' and e['old']['r'] is not None]
        al_f = [e['old']['a'] for e in fade_frames]
        chk('oldUpdate：保持期间 a 恒为 1；淡出单调下降且 ≥4 个中间帧；结束后移除只剩当前块',
            len(hold_frames) >= 15 and all(e['old']['a'] >= 0.995 for e in hold_frames) and
            len(al_f) >= 4 and all(al_f[i] >= al_f[i+1] - 0.02 for i in range(len(al_f)-1)) and
            any(0.05 < a < 0.95 for a in al_f) and al_f[-1] < 0.15 and
            ou[-1]['old']['r'] is None and ou[-1]['blocks'] == 1 and
            all(e['cur']['a'] >= 0.995 for e in ou if e['cur']['r']),
            'hold_n=%d fade_n=%d fade_last=%.3f' % (len(hold_frames), len(al_f), al_f[-1] if al_f else -1))
        chk('oldUpdate：改字后老块仍贴当前块上方 8pt、不叠字',
            all(abs(gap_center(e)[0] - 8.0) <= 1.3 for e in ou if e['old']['r'] is not None and e['cur']['r'] is not None),
            str(sorted(set(round(gap_center(e)[0], 1) for e in ou if e['old']['r'] is not None and e['cur']['r'] is not None))))
        # 记录稳定保持区（oldUpdate 后、淡出前）的矩形用于截图像素检查
        st_hold = [e for e in ou if e['oldphase'] == 'hold' and e['old']['r'] is not None]
        if st_hold:
            old_rect_stable = st_hold[-1]['old']['r']
            cur_rect_stable = st_hold[-1]['cur']['r']
        ns_sw, ns_rm = sw, None
    # nextRead：已读够，上移后立刻 fade，没有 hold
    nr = by['nextRead']
    if nr:
        nr_sw = nr[0]
        nr_shift = ev_match('nextRead', 'old-shift')
        nr_fade = ev_match('nextRead', 'old-fade begin')
        nr_rm = ev_match('nextRead', 'old-remove')
        fade_frames = [e for e in nr if e['oldphase'] == 'fade' and e['old']['r'] is not None]
        al_f2 = [e['old']['a'] for e in fade_frames]
        t_nr_fade = ev_time(nr_fade[0]) if nr_fade else None
        t_nr_rm = ev_time(nr_rm[0]) if nr_rm else None
        chk('nextRead：老句已读够，上移首帧即 fade（无 hold 帧）',
            nr_sw['kind'] == 'switch' and nr_sw['cur']['a'] <= 0.01 and nr_sw['old']['a'] >= 0.995 and
            nr_sw['oldphase'] == 'fade' and not any(e['oldphase'] == 'hold' for e in nr) and
            len(nr_shift) == 1 and 'hold=0.00' in nr_shift[0] and len(nr_fade) == 1,
            'phase=%s shift=%s' % (nr_sw['oldphase'], nr_shift))
        chk('nextRead：淡出约 0.80s、a 单调下降、结束后移除',
            t_nr_fade is not None and t_nr_rm is not None and 600 <= (t_nr_rm - t_nr_fade) <= 1050 and
            len(al_f2) >= 4 and all(al_f2[i] >= al_f2[i+1] - 0.02 for i in range(len(al_f2)-1)) and
            any(0.05 < a < 0.95 for a in al_f2) and al_f2[-1] < 0.15 and
            nr[-1]['old']['r'] is None,
            'fade=%sms frames=%d' % (None if (t_nr_fade is None or t_nr_rm is None) else (t_nr_rm - t_nr_fade), len(al_f2)))
    else:
        chk('nextRead 阶段完整', False)

# ---------------------------------------------------------------- rapid
print('\n== rapid（0.1s 连换 3 句：始终最多两块，老块一帧补到完全清晰） ==')
es = by['rapid']
sws = [e for e in es if e['kind'] == 'switch']
if len(sws) != 3:
    chk('rapid 有 3 次 switch', False, 'n=%d' % len(sws))
else:
    gaps_sw = [sws[i+1]['t'] - sws[i]['t'] for i in range(2)]
    chk('3 次 switch 相隔约 0.10s', all(55 <= g <= 210 for g in gaps_sw), str(gaps_sw))
    chk('每次 switch：旧老块被替换成「当前块快照」并一帧补到 a=1、仍 hold 在上方',
        all(s['blocks'] == 2 and s['cur']['a'] <= 0.01 and s['old']['a'] >= 0.995 and
            s['oldphase'] == 'hold' and abs(gap_center(s)[0] - 8.0) <= 1.3 for s in sws),
        str([(s['cur']['a'], s['old']['a'], s['oldphase']) for s in sws]))
    chk('全程最多两块、无第三块、老块未提前淡出',
        all(e['blocks'] <= 2 for e in es) and
        all(e['old']['r'] is None or e['old']['a'] >= 0.995 for e in es) and
        len(ev_match('rapid', 'old-shift')) == 3,
        'shift_ev=%d' % len(ev_match('rapid', 'old-shift')))
    chk('最后一句 0.30s 淡入到 a=1', any(e['cur']['a'] >= 0.99 and e['t'] >= sws[-1]['t'] + 250 for e in es))

# ---------------------------------------------------------------- clear
print('\n== clear（清屏：当前块 + 上方老块一起按 0.30s 淡出） ==')
es = by['clear']
clr = next((e for e in es if e['kind'] == 'clear'), None)
done = next((e for e in es if e['blocks'] == 0 and e['kind'] == 'done'), None)
if clr is None or done is None:
    chk('clear 有开始帧和清空完成帧', False, str([e['kind'] for e in es]))
else:
    chk('清屏开始时同时存在当前块 + 上方老块（两块）',
        clr['blocks'] == 2 and clr['cur']['r'] is not None and clr['old']['r'] is not None and
        clr['oldphase'] == 'fade' and abs(gap_center(clr)[0] - 8.0) <= 1.3,
        'blocks=%d cur=%s old=%s' % (clr['blocks'], fmt_rect(clr['cur']['r']), fmt_rect(clr['old']['r'])))
    body = [e for e in es if clr['t'] <= e['t'] < done['t'] and e['blocks'] == 2]
    c0, o0 = clr['cur']['a'], clr['old']['a']
    norm_bad = []
    for e in body:
        rc_ = e['cur']['a'] / c0 if c0 > 0.01 else 1
        ro_ = e['old']['a'] / o0 if o0 > 0.01 else 1
        if abs(rc_ - ro_) > 0.06:
            norm_bad.append((e['f'], round(rc_, 3), round(ro_, 3)))
    dur = done['t'] - clr['t']
    mids = [e for e in body if 0.05 < (e['cur']['a'] / c0 if c0 > 0.01 else 0) < 0.95]
    chk('两块按同一进度一起淡出（归一化 alpha 一致）', not norm_bad, str(norm_bad[:5]))
    chk('清屏不等老块 1.6s 阅读时间：约 0.30s 淡完（≤0.55s），有中间帧，结束两块全清',
        180 <= dur <= 550 and len(mids) >= 1 and
        all(body[i]['cur']['a'] >= body[i+1]['cur']['a'] - 0.02 for i in range(len(body)-1)) and
        all(body[i]['old']['a'] >= body[i+1]['old']['a'] - 0.02 for i in range(len(body)-1)) and
        done['blocks'] == 0 and done['cur']['r'] is None and done['old']['r'] is None,
        'dur=%dms mids=%d blocks_end=%d' % (dur, len(mids), done['blocks']))
    info('清屏 alpha：cur %.2f→0，old %.2f→0，用时 %dms' % (c0, o0, dur))

# ---------------------------------------------------------------- cut
print('\n== cut（直接切换：无过渡、无老块） ==')
es = by['cut']
chk('cut 全程单块、alpha 只有 1、无淡入淡出、无老块',
    len(es) >= 2 and all(e['kind'] == 'cut' and e['blocks'] == 1 and e['old']['r'] is None and
                          e['cur']['a'] >= 0.999 for e in es),
    str([(e['kind'], e['blocks'], e['cur']['a']) for e in es]))
cut_intervals = [b['t'] - a['t'] for a, b in zip(es, es[1:])]
chk('cut 短句约 0.8s、长句约 1.7s，读完后各换一次',
    len(cut_intervals) == 2 and 750 <= cut_intervals[0] <= 1050 and 1650 <= cut_intervals[1] <= 1950,
    'intervals=%s ms' % cut_intervals)

# ---------------------------------------------------------------- restore
print('\n== restore（切回 fade 后清屏：单块 0.30s 淡出） ==')
es = by['restore']
clr = next((e for e in es if e['kind'] == 'clear'), None)
done = next((e for e in es if e['blocks'] == 0 and e['kind'] == 'done'), None)
if clr and done:
    body = [e for e in es if clr['t'] <= e['t'] < done['t'] and e['blocks'] == 1]
    al = [e['cur']['a'] for e in body]
    dur = done['t'] - clr['t']
    chk('restore：单块淡出约 0.30s、单调下降、有中间帧、无老块',
        clr['blocks'] == 1 and clr['old']['r'] is None and 180 <= dur <= 550 and
        len([a for a in al if 0.05 < a < 0.95]) >= 2 and
        all(al[i] >= al[i+1] - 0.02 for i in range(len(al)-1)) and
        all(e['old']['r'] is None for e in es),
        'dur=%dms frames=%d' % (dur, len(al)))
else:
    chk('restore 有开始/完成帧', False)

# ---------------------------------------------------------------- keepPrevOff
print('\n== keepPrevOff（关闭「保留上一句」：换句不保留老块） ==')
es = by['keepPrevOff']
sws = [e for e in es if e['kind'] == 'switch']
chk('keepPrevOff：换句首帧仅当前一块（a=0 淡入），无老块、无 old-shift 事件',
    len(sws) == 1 and sws[0]['blocks'] == 1 and sws[0]['old']['r'] is None and
    sws[0]['cur']['a'] <= 0.01 and all(e['old']['r'] is None for e in es) and
    all(e['blocks'] <= 1 for e in es) and not ev_match('keepPrevOff', 'old-shift'),
    str([(e['kind'], e['blocks'], e['oldphase']) for e in es[:4]]))

# ---------------------------------------------------------------- topNoSpace
print('\n== topNoSpace（顶部锚点上方放不下：不保留老块） ==')
es = by['topNoSpace']
sws = [e for e in es if e['kind'] == 'switch']
rm_ev = ev_match('topNoSpace', 'old-remove')
chk('topNoSpace：换句仅当前一块、无老块，old-remove reason=nofit，无 old-shift',
    len(sws) == 1 and sws[0]['blocks'] == 1 and sws[0]['old']['r'] is None and
    sws[0]['cur']['a'] <= 0.01 and all(e['old']['r'] is None for e in es) and
    all(e['blocks'] <= 1 for e in es) and len(rm_ev) == 1 and 'reason=nofit' in rm_ev[0] and
    not ev_match('topNoSpace', 'old-shift'),
    str(rm_ev))

# ---------------------------------------------------------------- targetOnly
print('\n== targetOnly（等待译文期间老块可见，预览到达后迅速淡入） ==')
es = by['targetOnly']
sws = [e for e in es if e['kind'] == 'switch']
upd = next((e for e in es if e['kind'] == 'update' and e['blocks'] == 2), None)
waiting = [e for e in es if sws and upd and sws[0]['t'] <= e['t'] < upd['t']]
chk('仅译文：等待时上方整块保持清晰，下方没有空白背景',
    len(sws) == 1 and len(waiting) >= 2 and
    all(e['cur']['r'] is None and e['old']['a'] >= 0.99 for e in waiting))
chk('仅译文：1 秒过渡下，首稿到达后 250ms 内两块都清晰可见',
    upd is not None and any(0 <= e['t'] - upd['t'] <= 250 and e['cur']['a'] >= 0.99
                            and e['old']['a'] >= 0.99 for e in es))

visibility = ev_match('visibility', 'visibility ')
chk('切换仅译文、仅原文和双语后，新老两块都只显示所选行',
    len(visibility) == 3 and all(e.endswith('matches=true') for e in visibility), str(visibility))

# ---------------------------------------------------------------- preview
print('\n== preview（预览浮层：空屏只淡入；结束只淡出） ==')
es = by['preview']
act = [e for e in es if e['cur']['r'] is not None and e['blocks'] == 1]
if len(act) >= 8:
    rise_end = max(i for i, e in enumerate(act) if e['cur']['a'] >= 0.995 and
                   (i == 0 or act[i-1]['cur']['a'] < 0.995 or i > 4))
    rise = [e['cur']['a'] for e in act[:rise_end+1]]
    # 找第一次掉头下降的位置（预览结束）
    peak_i = next((i for i in range(1, len(act)) if act[i]['cur']['a'] < act[i-1]['cur']['a'] - 0.02), None)
    chk('preview：无老块、全程一块', all(e['old']['r'] is None and e['blocks'] <= 1 for e in es))
    chk('preview：淡入单调升到满、有中间帧',
        len(rise) >= 3 and rise[-1] >= 0.99 and rise[0] <= 0.05 and
        any(0.05 < a < 0.95 for a in rise) and
        all(rise[i] <= rise[i+1] + 0.02 for i in range(len(rise)-1)),
        str([round(a, 2) for a in rise[:8]]))
    if peak_i is None:
        chk('preview：预览结束有淡出段', False, '没有下降')
    else:
        fall = [e['cur']['a'] for e in act[peak_i-1:]]
        gap = act[peak_i]['t'] - act[peak_i-1]['t']
        chk('preview：结束后单调淡出至 0、有中间帧（单块淡出）',
            len(fall) >= 4 and fall[-1] <= 0.03 and any(0.05 < a < 0.95 for a in fall) and
            all(fall[i] >= fall[i+1] - 0.02 for i in range(len(fall)-1)) and
            es[-1]['blocks'] == 0,
            'tail=%s' % str([round(a, 2) for a in fall[-8:]]))
else:
    chk('preview 阶段完整', False, 'frames=%d' % len(act))

# ---------------------------------------------------------------- 截图像素证据
print('\n== 截图像素证据 ==')
files = sorted(glob.glob(os.path.join(FRAMES, '*.png')), key=os.path.getmtime)
chk('抓到截图帧 ≥20 张', len(files) >= 20, 'n=%d' % len(files))
if len(files) >= 1 and canvas is not None:
    # 画布所有出现过的块矩形并集 + 4pt 容差
    xs0, ys0, xs1, ys1 = [], [], [], []
    for e in entries:
        for key in ('cur', 'old'):
            r = e[key]['r']
            if r:
                xs0.append(r[0]); ys0.append(r[1]); xs1.append(r[0]+r[2]); ys1.append(r[1]+r[3])
    ux0 = max(0.0, min(xs0) - 4.0) if xs0 else 0.0
    uy0 = max(0.0, min(ys0) - 4.0) if ys0 else 0.0
    ux1 = min(float(CW), max(xs1) + 4.0) if xs1 else float(CW)
    uy1 = min(float(CH), max(ys1) + 4.0) if ys1 else float(CH)

    # 时间窗与矩形（用于像素核对老块在上方、移除后干净）
    ou_entries = by['oldUpdate']
    oldupd_ev = ev_match('oldUpdate', 'old-update')
    oldfade_ev = ev_match('oldUpdate', 'old-fade begin')
    oldrm_ev = ev_match('oldUpdate', 'old-remove')
    t_upd = ev_time(oldupd_ev[0]) if oldupd_ev else None
    t_fade = ev_time(oldfade_ev[0]) if oldfade_ev else None
    t_rm = ev_time(oldrm_ev[0]) if oldrm_ev else None
    t_nr = name2t.get('nextRead')
    hold_rect = cur_rect_hold = None
    if old_rect_stable is not None and cur_rect_stable is not None and by['oldUpdate']:
        # 用 oldUpdate 最新 hold 帧的矩形（目标短了高度会变，但始终 8pt 在 cur 上方）
        hf = [e for e in by['oldUpdate'] if e['oldphase'] == 'hold' and e['old']['r'] and e['cur']['r']]
        if hf:
            hold_rect = hf[-1]['old']['r']
            cur_rect_hold = hf[-1]['cur']['r']
    frames_meta = [(i + 1, f, os.path.getmtime(f) * 1000.0) for i, f in enumerate(files)]
    hold_ids = []
    empty_ids = []
    if t_upd and t_fade and hold_rect:
        hold_ids = [(i, f, mt) for i, f, mt in frames_meta if t_upd + 500 <= mt <= t_fade - 90]
    if t_rm and t_nr and hold_rect:
        empty_ids = [(i, f, mt) for i, f, mt in frames_meta if t_rm + 180 <= mt <= t_nr - 90]

    # 构造 frames.list / queries.tsv
    flist = os.path.join(TMP, 'frames.list')
    with open(flist, 'w') as fh:
        for i, f, mt in frames_meta:
            fh.write('%d\t%s\n' % (i, f))
    scale_guess = 1.0  # 先用第一帧 F 结果再换算？analtool 需要先有 queries；用 2x 重试不可取。
    # 先用一个仅查 1px 的占位查询拿分辨率，再用真实 queries 重跑一次解码太重；
    # 直接按系统 backing scale 2.0 生成，analtool 输出 F 帧里校验宽高比是否为整数/匹配。
    # 由于字体/窗口截图在 Retina 下固定 2x，先探测第一帧像素宽度。
    probe_tsv = os.path.join(TMP, 'probe_q.tsv')
    probe_out = os.path.join(TMP, 'probe_out.tsv')
    open(probe_tsv, 'w').write('probe\t1\t0\t0\t1\t1\n')
    subprocess.run([ANAL, 'frames', flist, probe_tsv, probe_out], check=True)
    fw = fh_ = None
    for line in open(probe_out):
        if line.startswith('F\t'):
            p = line.rstrip('\n').split('\t')
            if p[1] == '1':
                fw, fh_ = int(p[2]), int(p[3])
    if not fw:
        chk('截图可解码', False)
        scale = None
    else:
        scale = fw / float(CW)
        chk('截图分辨率与画布匹配（像素=pt×%.2f）' % scale,
            abs(fh_ - CH * scale) <= 2 and scale >= 1.0,
            '%dx%d vs canvas %dx%d' % (fw, fh_, CW, CH))

        def px_rect(r, inset=0.0):
            x0 = int(round((r[0] + inset) * scale))
            y0 = int(round((r[1] + inset) * scale))
            w = int(round((r[2] - 2 * inset) * scale))
            h = int(round((r[3] - 2 * inset) * scale))
            return x0, y0, max(1, w), max(1, h)

        queries = []
        qid = 0
        qmap = []  # (qid, kind, idx)
        def add_q(kind, idx, rect_pt, inset=0.0):
            global qid
            qid += 1
            name = '%s_%d' % (kind, idx)
            x, y, w, h = px_rect(rect_pt, inset)
            queries.append((name, idx, x, y, w, h))
            qmap.append((name, kind, idx))

        # 1) 每帧四块外侧透明区域（全帧墨迹必须在所有出现过块矩形的并集内 + 容差）
        for i, f, mt in frames_meta:
            for kind, r in (
                ('out_l', (0, 0, max(0.0, ux0), CH)),
                ('out_r', (ux1, 0, max(0.0, CW - ux1), CH)),
                ('out_t', (ux0, 0, max(0.0, ux1 - ux0), uy0)),
                ('out_b', (ux0, uy1, max(0.0, ux1 - ux0), max(0.0, CH - uy1))),
            ):
                if r[2] >= 1 and r[3] >= 1:
                    add_q(kind, i, r)
        # 2) 老块保持窗口：上方老块区 + 当前块区都要有墨迹
        if hold_rect and cur_rect_hold:
            for i, f, mt in hold_ids:
                add_q('oldh', i, hold_rect)
                add_q('curh', i, cur_rect_hold)
                # 8pt 间隙区域（仅记录，不强制为 0，避免阴影误判）
                gap_rect = (cur_rect_hold[0], hold_rect[1] + hold_rect[3],
                            cur_rect_hold[2], max(0.0, cur_rect_hold[1] - (hold_rect[1] + hold_rect[3])))
                if gap_rect[3] >= 1:
                    add_q('gaph', i, gap_rect)
        # 3) 老块移除后窗口：旧老块区域应无墨迹、当前块仍有墨迹
        if hold_rect and cur_rect_hold:
            for i, f, mt in empty_ids:
                add_q('olde', i, hold_rect)
                add_q('cure', i, cur_rect_hold)
        qtsv = os.path.join(TMP, 'queries.tsv')
        with open(qtsv, 'w') as fhq:
            for q in queries:
                fhq.write('%s\t%d\t%d\t%d\t%d\t%d\n' % q)
        outtsv = os.path.join(TMP, 'out.tsv')
        subprocess.run([ANAL, 'frames', flist, qtsv, outtsv], check=True)
        F = {}
        Q = {}
        for line in open(outtsv):
            p = line.rstrip('\n').split('\t')
            if p[0] == 'F':
                i = int(p[1])
                F[i] = dict(w=int(p[2]), h=int(p[3]), bx0=int(p[4]), by0=int(p[5]),
                            bx1=int(p[6]), by1=int(p[7]), cnt=int(p[8]), maxA=int(p[9]))
            elif p[0] == 'Q':
                Q[(p[1], int(p[1].split('_')[-1]))] = (float(p[2]), int(p[3]))
        chk('全部截图帧尺寸一致、与画布比例一致',
            all(v['w'] == fw and v['h'] == fh_ for v in F.values()) and len(F) == len(frames_meta),
            'decoded=%d expected=%d' % (len(F), len(frames_meta)))
        # 外侧透明：所有帧的四条外侧区域墨迹像素为 0（允许 ≤2 像素抗锯齿）
        out_bad = []
        for (name, kind, idx) in qmap:
            if kind.startswith('out_'):
                mean, cnt = Q.get((name, idx), (0, 9999))
                if cnt > 2:
                    out_bad.append((idx, kind, cnt))
        chk('像素：所有帧墨迹都在字幕块区域内（外侧透明，无残留/重影）',
            not out_bad, str(out_bad[:6]))
        if hold_rect:
            chk('像素：老块保持窗口抓到 ≥1 帧', len(hold_ids) >= 1,
                'window=[%s,%s] frames=%d' % (t_upd + 500 if t_upd else '?', t_fade - 90 if t_fade else '?', len(hold_ids)))
            bad_hold = []
            gap_stats = []
            for i, f, mt in hold_ids:
                _, oc = Q.get(('oldh_%d' % i, i), (0, 0))
                _, cc = Q.get(('curh_%d' % i, i), (0, 0))
                if oc < 25 or cc < 25:
                    bad_hold.append((i, oc, cc))
                if ('gaph_%d' % i, i) in Q:
                    gap_stats.append(round(Q[('gaph_%d' % i, i)][0], 2))
            chk('像素：老块保持期间「上方老块区」和「当前块区」都真实有墨迹（两块上下分离可见）',
                not bad_hold and bool(hold_ids), str(bad_hold))
            info('hold 像素帧数=%d，间隙 alpha 均值=%s' % (len(hold_ids), gap_stats))
            chk('像素：老块移除后窗口抓到 ≥1 帧', len(empty_ids) >= 1,
                'window=[%s,%s] frames=%d' % (t_rm + 180 if t_rm else '?', t_nr - 90 if t_nr else '?', len(empty_ids)))
            bad_empty = []
            for i, f, mt in empty_ids:
                _, oc = Q.get(('olde_%d' % i, i), (0, 0))
                _, cc = Q.get(('cure_%d' % i, i), (0, 0))
                if oc > 2 or cc < 25:
                    bad_empty.append((i, oc, cc))
            chk('像素：老块移除后上方原区域无墨迹、当前块仍在',
                not bad_empty and bool(empty_ids), str(bad_empty))
        else:
            chk('能取到老块保持矩形做像素核对', False)

print('\n__BAD__=%d' % bad)
sys.exit(0 if bad == 0 else 1)
PY_EOF

/usr/bin/python3 "$TMP/analyze.py" "$TMP" | tee "$TMP/analyze.out"
rc=${PIPESTATUS[0]}
if [ "$rc" != 0 ]; then FAILED=1; fi

say ""
if [ "$FAILED" = 0 ]; then
  say "结论: 全部通过（日志逐帧 + 截图像素）"
else
  say "结论: 有失败项（见上方 [FAIL]）"
fi
exit "$FAILED"
