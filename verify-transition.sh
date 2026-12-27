#!/bin/bash
# 「字幕浮层过渡动效」验收（2026-12-27 第三版：原地交叉淡化 —— 按设计截图回到「块不移动」）。
#
# 规则：换句时新块按最终位置与大小出现、不透明度 0→1；老块（切换前屏幕上那一整块冻结快照）保持原位置原大小
# 不透明度 1→0；两者同时进行、同一时长 transition.duration（默认 0.30s，ease-in-out）；淡出结束移除老块。
# 两块各自对齐到同一个九宫格定位点；过渡还没结束又来新句：立即丢弃正在淡出的老块，用当前块当新老块重新开始
# （始终最多两块）；静音清屏：当前块 + 正在淡出的老块一起淡出；cut 直接切换无过渡；
# 首次 show / 预览浮层：直接出现在最终位置只做淡入；同句内变长/灰转白/补全：原地换字不做任何过渡。
#
# 两路证据互相印证：
#   ① 逐帧日志（RTCAP_ANIMPROBE，60Hz tick）：每帧打两块（cur=当前 / old=正在淡出的老块）的
#      不透明度 a、块框 r、块内文字包围盒 tb（TextKit 行盒）、行重叠 ov；共 10 个阶段
#      firstShow / sameGrow / sameProvisional / nextSentence / rapid / clear / cut / restore / preview / done；
#   ② 真实截图（screencapture -x -o -l <窗口号> -t png，三路并行 ≥10 帧/秒）：
#      用编译出来的 analtool 解码 PNG（带 alpha），逐帧量墨迹包围盒与各区域 alpha 均值、圆角像素。
#
# 隔离约定（不打扰用户正在用的 /Applications/实时翻译.app 与其配置）：
#   - 永远用 ./build/RealtimeCap.app 拷出来的独立副本（$TMP/RealtimeCapAnim.app，bundle id
#     com.realtimecap.desktop.animtest），只按自身路径 pkill，绝不 killall RealtimeCap；
#   - 样式/日志走环境变量 RTCAP_STYLE_PATH / RTCAP_LOG_PATH 指到 $TMP，不读写用户的
#     ~/Library/Application Support/RealtimeCap/style.json 与 user defaults；
#   - open -g -n（后台启动，不抢前台/不抢鼠标）。
#
# 依赖：swiftc（Xcode 命令行工具，用来编 analtool）、screencapture、/usr/bin/python3。
# 用法：./verify-transition.sh
#       RTCAP_TR_KEEP=1 ./verify-transition.sh   保留 $TMP（截图、日志、analtool）便于排查
#
# 新规则：换句时新句在主位置淡入（0→1，transition.duration 默认 0.30s）；老句整块一帧移到新句正上方
# （底边贴新句顶边 + 8pt，不滑动），保持清晰（a=1）到「读完所需时间 − 已完整显示多久」满足，
# 再按新增的 oldFadeDuration（默认 0.8s）淡出并移除。同句更新原地换字；新句变高老句跟着上让；
# 老句被补翻改写则原地换字并重新计时；清屏两块一起淡出；cut 无过渡；预览/首次只淡入。
#
# 两路证据互相印证：
#   ① 逐帧日志（RTCAP_ANIMPROBE，60Hz tick）：每帧打两块（cur=当前 / old=上方老块）的
#      不透明度 a、块框 r、块内文字包围盒 tb（TextKit 行盒）、行重叠 ov，加 oldphase（hold/fade/none）与
#      剩余可读时间 rem；另有事件行 old-shift / old-hold / old-fade begin / old-update / old-remove / oldconf；
#   ② 真实截图（screencapture -x -o -l <窗口号> -t png，三路并行 ≥10 帧/秒）：
#      用编译出来的 analtool 解码 PNG（带 alpha），逐帧量墨迹包围盒与各区域 alpha 均值、圆角像素。
#
# 验收的过程（探针 runAnimProbe 顺序驱动，走正式路径，不另写假布局）：
#   firstShow       首次显示：只在最终位置淡入 0→1，无老句、无位移
#   sameGrow        同句文字变长撑高：底边不动向上长、原地换字（update 行），无过渡
#   sameProvisional 同句译文灰/白切换：原地换色、无过渡
#   nextSentence    换句（老句未读够）：新句 0→1；老句一帧上移 8pt 保持 a=1 约 1.3s，再 0.8s 淡出移除
#   nextRead        换句（老句已读够 3s > 1.6s）：老句上移即开始 0.8s 淡出（没有 hold 帧）
#   sameGrowOld     同句变高把老句往上顶：老句上移量 = 新句增高量、间距仍 8pt、不重叠
#   oldUpdate       老句补翻改写：原地换字（a 仍 1）、改字后重新补足 1.6s 再淡出
#   rapid           0.10s 连换 3 句：始终最多两块；老块一帧补到完全清晰（哪怕上一块还在淡入）
#   clear           清屏：当前块 + 上方老块一起 0.30s 淡出（不等老句阅读时间）
#   cut             直接切换：没有任何淡入淡出、不保留老句
#   restore         切回 fade 后清屏（单块淡出）
#   preview         预览浮层：空屏→只淡入；预览结束只淡出
#
# 隔离约定（不打扰用户正在用的 /Applications/实时翻译.app 与其配置）：
#   - 永远用 ./build/RealtimeCap.app 拷出来的独立副本（$TMP/RealtimeCapAnim.app，bundle id
#     com.realtimecap.desktop.animtest），只按自身路径 pkill，绝不 killall RealtimeCap；
#   - 样式/日志走环境变量 RTCAP_STYLE_PATH / RTCAP_LOG_PATH 指到 $TMP，不读写用户的
#     ~/Library/Application Support/RealtimeCap/style.json 与 user defaults；
#   - open -g -n（后台启动，不抢前台/不抢鼠标）。
#
# 依赖：swiftc（Xcode 命令行工具，用来编 analtool）、screencapture、/usr/bin/python3。
# 用法：./verify-transition.sh
#       RTCAP_TR_KEEP=1 ./verify-transition.sh   保留 $TMP（截图、日志、analtool）便于排查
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

# ---------- 独立副本（独立 bundle id + 独立显示名） ----------
pkill -f "RealtimeCapAnim.app/Contents/MacOS/RealtimeCap" 2>/dev/null
sleep 0.2
cp -R "$SRC" "$AT"
PB=/usr/libexec/PlistBuddy
$PB -c "Set :CFBundleIdentifier $DOMAIN" "$AT/Contents/Info.plist"
$PB -c "Set :CFBundleName 实时翻译动效测试" "$AT/Contents/Info.plist"
$PB -c "Set :CFBundleDisplayName 实时翻译动效测试" "$AT/Contents/Info.plist"
xattr -cr "$AT"
codesign --force --deep --sign - "$AT" >/dev/null 2>&1

# ---------- 编译 analtool（窗口查找 + PNG 像素统计） ----------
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

# ---------- 启动探针实例（后台、不带用户配置） ----------
: > "$LOG"
rm -f "$STYLE"
mkdir -p "$TMP/frames"
say "== 启动独立副本 ${DOMAIN}（-g -n，RTCAP_STYLE_PATH/RTCAP_LOG_PATH 指到 ${TMP}） =="
open -g -n --env RTCAP_STYLE_PATH="$STYLE" --env RTCAP_LOG_PATH="$LOG" "$AT" --args -RTCAP_ANIMPROBE YES

# 等 canvas 行（overlay.show 后即写）→ 按 owner 名 + 画布尺寸找字幕窗口号 → 赶在 firstShow 淡入之前开抓
for _ in $(seq 1 300); do
  grep -q 'animprobe: canvas' "$LOG" 2>/dev/null && break
  sleep 0.05
done
CANV=$(grep -o 'animprobe: canvas x=[-0-9]* y=[-0-9]* w=[0-9]* h=[0-9]*' "$LOG" 2>/dev/null | head -1)
CW=$(echo "$CANV" | sed -E 's/.* w=([0-9]+) h=([0-9]+).*/\1/')
CH=$(echo "$CANV" | sed -E 's/.* w=([0-9]+) h=([0-9]+).*/\2/')
if [ -z "$CW" ] || [ -z "$CH" ]; then say "!! 等不到 animprobe: canvas 行（app 没起来？看 ${LOG}）"; exit 2; fi

for _ in $(seq 1 100); do
  WID=$("$TMP/analtool" win 实时翻译动效测试 2>/dev/null | awk -v w="$CW" -v h="$CH" '$2==w && $3==h {print $1; exit}')
  [ -n "$WID" ] && break
  sleep 0.03
done
if [ -z "$WID" ]; then say "!! 找不到字幕窗口（owner=实时翻译动效测试 ${CW}x${CH}）"; exit 2; fi
say "字幕窗口号 ${WID}（画布 ${CW}x${CH} pt）；开三路并行 screencapture 抓帧…"

# 抓帧并行数 = 3。实测（2026-12-27 晚，机器被音乐/视频/实时翻译占满、load 9–13 时）：
#   3 路 → 7–9 帧/秒；6 路反而降到 5.8 帧/秒（screencapture 的 PNG 编码是 CPU 瓶颈，加路数只增争抢）。
# 所以这组「≥10 帧/秒」的断言只在机器空闲时能过（空闲实测 19.4 帧/秒）；有负载时请等负载降下来再跑。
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

# 等探针跑完（10 个阶段共 ~16s）
for _ in $(seq 1 600); do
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

# ---------- 分析：日志逐帧断言 + 截图像素逐帧断言 ----------
cat > "$TMP/analyze.py" <<'PY_EOF'
#!/usr/bin/env python3
# 「原地交叉淡化」过渡验收分析（2026-12-27 第三版）：日志逐帧断言 + screencapture 像素逐帧断言
# 用法：analyze.py <TMP目录>（内含 log.txt、frames/、analtool）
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
    return dict(a=float(mm.group(1)), r=rc(mm.group(2)), tb=rc(mm.group(3)), ov=int(mm.group(4)), n=int(mm.group(5)))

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
        entries.append(dict(f=int(m.group(1)), t=int(m.group(2)), kind=m.group(3), blocks=int(m.group(4)),
                            cur=blk(m.group(5)), old=blk(m.group(6)), oldphase=m.group(7),
                            rem=int(m.group(8)), ph=cur_phase))
        continue
    events.append((cur_phase, l))

name2t = dict(phases)
by = defaultdict(list)
for e in entries:
    by[e['ph']].append(e)
ev_by = defaultdict(list)
for ph, l in events:
    ev_by[ph].append(l)

def kv(l):
    return dict(re.findall(r'([A-Za-z]+)=([^\s]+)', l))

REQ_PHASES = ('firstShow', 'sameGrow', 'sameProvisional', 'nextSentence', 'rapid', 'clear', 'cut', 'restore', 'preview', 'done')
print('== 探针阶段 ==')
info(' · '.join('%s(+%.1fs)' % (n, (t - phases[0][1]) / 1000.0) for n, t in phases) if phases else '无')
info('canvas=%s 逐帧日志 %d 条 事件 %d 条' % (canvas, len(entries), len(events)))
for req in REQ_PHASES:
    if req not in name2t:
        chk('探针阶段齐全', False, '缺 phase=' + req)
chk('探针 10 个阶段全部出现', all(k in name2t for k in REQ_PHASES))
chk('canvas 行存在', canvas is not None and canvas[2] > 0 and canvas[3] > 0, str(canvas))
CW, CH = canvas[2], canvas[3]

# ---------------------------------------------------------------- 通用日志断言
def tb_inside(r, tb):
    if r is None or tb is None:
        return False
    return (tb[0] >= -1.0 and tb[1] >= -1.0 and
            tb[0] + tb[2] <= r[2] + 1.0 and tb[1] + tb[3] <= r[3] + 1.0)

def cx(r):
    return r[0] + r[2] / 2.0

print('\n== 日志：全局断言（逐帧日志 %d 条） ==' % len(entries))
chk('任意帧同屏块数 ≤ 2（始终最多两块）', all(e['blocks'] <= 2 for e in entries),
    str([e['blocks'] for e in entries if e['blocks'] > 2][:5]))
chk('blocks 计数与 cur/old 是否存在一致',
    all(e['blocks'] == (1 if e['cur']['r'] is not None else 0) + (1 if e['old']['r'] is not None else 0) for e in entries))
chk('oldphase 与老块存在一致（有老块 ⇔ fade；无老块 ⇔ none）',
    all((e['old']['r'] is not None) == (e['oldphase'] == 'fade') for e in entries),
    str([(e['f'], e['oldphase'], e['old']['r'] is not None) for e in entries if (e['old']['r'] is not None) != (e['oldphase'] == 'fade')][:3]))
chk('任意帧两块不透明度都在 [0,1]',
    all(0 <= e['cur']['a'] <= 1.0 + 1e-9 and 0 <= e['old']['a'] <= 1.0 + 1e-9 for e in entries))

oob, tbo, ovl, pad_bad = [], [], [], []
for e in entries:
    for role in ('cur', 'old'):
        b = e[role]
        if b['r'] is None:
            continue
        x, y, w, h = b['r']
        if x < -0.01 or y < -0.01 or x + w > CW + 0.01 or y + h > CH + 0.01:
            oob.append((e['f'], role, b['r']))
        if b['n'] == 0:
            continue
        if not tb_inside(b['r'], b['tb']):
            tbo.append((e['f'], role, b['r'], b['tb']))
        if b['ov'] != 0:
            ovl.append((e['f'], role))
        r, tb = b['r'], b['tb']
        if tb and min(tb[0], tb[1], r[2] - tb[0] - tb[2], r[3] - tb[1] - tb[3]) < 2.5:
            pad_bad.append((e['f'], role, tb, r))
chk('任意帧块框都在画布内（无出框）', not oob, str(oob[:3]))
chk('任意帧每块文字包围盒 tb 都在自己块框内（无裁切/出框）', not tbo, str(tbo[:3]))
chk('任意帧块内各行不重叠（ov=0）', not ovl, str(ovl[:3]))
chk('文字包围盒与块框边缘留出内边距（≥2.5pt，含 1.56pt 描边）', not pad_bad, str(pad_bad[:3]))
chk('同屏两块水平中心对齐同一个定位点（九宫格锚点，块不移动）',
    all(abs(cx(e['cur']['r']) - cx(e['old']['r'])) <= 0.6
        for e in entries if e['cur']['r'] is not None and e['old']['r'] is not None),
    str([(e['f'], e['cur']['r'], e['old']['r']) for e in entries
         if e['cur']['r'] is not None and e['old']['r'] is not None and abs(cx(e['cur']['r']) - cx(e['old']['r'])) > 0.6][:3]))

all_ev = [l for _, l in events]
conf = [l for l in all_ev if l.startswith('oldconf ')]
chk('旧配置兼容：缺 oldFadeDuration → 0.80、越界 → 夹到 2.00、label=交叉淡化',
    len(conf) == 1 and 'missing=0.80' in conf[0] and 'clamped=2.00' in conf[0] and 'label=交叉淡化' in conf[0], str(conf))
chk('没有 old-drop 行（无丢弃老块的特殊分支）', not any(l.startswith('old-drop') for l in all_ev))
chk('没有 old-update 行（老块冻结，不随新句更新）', not any(l.startswith('old-update') for l in all_ev))
chk('没有 old-hold / old-shift 事件（老块不再上移/保持）',
    not any(l.startswith('old-hold') or l.startswith('old-shift') for l in all_ev))
chk('换句都走 blockWillBeReplaced（≥6 次：nextSentence 1 + rapid 3 + clear 1 + cut 1）',
    len([l for l in all_ev if l.startswith('ev blockWillBeReplaced')]) >= 6,
    str(len([l for l in all_ev if l.startswith('ev blockWillBeReplaced')])))

# ---------------------------------------------------------------- 小工具
def mono_nondec(v, tol=1e-9):
    return all(v[i + 1] >= v[i] - tol for i in range(len(v) - 1))

def mono_noninc(v, tol=1e-9):
    return all(v[i + 1] <= v[i] + tol for i in range(len(v) - 1))

def n_inter(v, lo=0.02, hi=0.98):
    return sum(1 for x in v if lo < x < hi)

def dur_of(es):
    return (es[-1]['t'] - es[0]['t']) / 1000.0

def seq(e):
    return ' '.join('%s(cur=%.2f/old=%.2f/%s,b=%d)' % (x['kind'], x['cur']['a'], x['old']['a'], x['oldphase'], x['blocks'])
                    for x in e[:8]) + (' …' if len(e) > 8 else '')

def rect_at(phase, role='cur', which=0, pred=None):
    es = [e for e in by.get(phase, []) if (pred(e) if pred else True) and e[role]['r'] is not None]
    return es[which][role]['r'] if len(es) > which else None

# ---------------------------------------------------------------- firstShow
print('\n== 日志：firstShow（首次显示：只在最终位置淡入、只动透明度，无老块） ==')
es = by.get('firstShow', [])
R_SHORT = rect_at('firstShow', 'cur', 0)
info('R_SHORT=%s' % (R_SHORT,))
chk('参照几何可用：R_SHORT 单行短块', R_SHORT is not None and R_SHORT[3] > 40)
ok_shape = len(es) >= 4 and es[0]['kind'] == 'fade' and es[-1]['kind'] == 'done' and all(e['blocks'] <= 1 for e in es) and all(e['old']['r'] is None for e in es)
chk('结构：fade → tick*N → done，仅一块、无老块', ok_shape, seq(es))
cv = [e['cur']['a'] for e in es]
chk('新块不透明度单调 0→1（0.000 起、1.000 止）', mono_nondec(cv) and abs(cv[0]) < 1e-9 and abs(cv[-1] - 1.0) < 1e-9,
    str(cv[:6]) + '...' + str(cv[-3:]))
chk('中间帧 ≥ 3（0<a<1）', n_inter(cv) >= 3, 'n=%d' % n_inter(cv))
chk('时长 ≈ transition.duration 0.30s（0.20–0.45s）', 0.20 <= dur_of(es) <= 0.45, '%.3fs' % dur_of(es))
chk('淡入全程块 rect 不变（无位移/尺寸动画）', set(e['cur']['r'] for e in es) == {R_SHORT}, str(set(e['cur']['r'] for e in es)))

# ---------------------------------------------------------------- sameGrow / sameProvisional
print('\n== 日志：同句内更新（原地换字，不产生淡入淡出/位移） ==')
for ph in ('sameGrow', 'sameProvisional'):
    es2 = by.get(ph, [])
    chk('%s：无老块（同句更新不触发过渡）' % ph, all(e['old']['r'] is None for e in es2), seq(es2))
    chk('%s：全程当前块不透明度恒为 1.000（无淡入淡出）' % ph,
        bool(es2) and all(abs(e['cur']['a'] - 1.0) < 1e-9 for e in es2 if e['cur']['r'] is not None), seq(es2))
    chk('%s：有 update 帧（走原地换字路径）' % ph, any(e['kind'] == 'update' for e in es2), seq(es2))
sg_rects = set(e['cur']['r'] for e in by.get('sameGrow', []) if e['cur']['r'] is not None)
sg_last = by['sameGrow'][-1]['cur']['r'] if by.get('sameGrow') else None
chk('sameGrow：块框从短块长高（h 变大）且底部锚点边不动（底边 y 相同、中心 x 相同）',
    sg_last is not None and R_SHORT is not None and sg_last[3] > R_SHORT[3]
    and len(set(r[1] + r[3] for r in sg_rects | {R_SHORT})) == 1
    and abs(cx(sg_last) - cx(R_SHORT)) <= 0.6, '%s -> %s' % (R_SHORT, sg_last))
R_PRE_SWITCH = by['sameProvisional'][-1]['cur']['r'] if by.get('sameProvisional') else None

# ---------------------------------------------------------------- nextSentence
print('\n== 日志：nextSentence（交叉淡化：新块原地 0→1、老块原地 1→0，同时同长，块不移动） ==')
es = by.get('nextSentence', [])
sw = es[0] if es else None
chk('首帧为 switch：cur 出现(a=0)、old 出现(a=1, phase=fade)、blocks=2',
    bool(sw) and sw['kind'] == 'switch' and sw['blocks'] == 2
    and abs(sw['cur']['a']) < 1e-9 and abs(sw['old']['a'] - 1.0) < 1e-9 and sw['oldphase'] == 'fade', seq(es))
R_NEW = sw['cur']['r'] if sw else None
R_OLD = sw['old']['r'] if sw else None
chk('老块 = 切换前屏幕上那一整块的冻结快照（rect 与切换前完全一致）', R_OLD is not None and R_OLD == R_PRE_SWITCH, '%s vs %s' % (R_OLD, R_PRE_SWITCH))
chk('新老两块尺寸不同（各自按自身内容排版），水平中心对齐同一锚点',
    R_NEW is not None and R_OLD is not None and R_NEW != R_OLD and abs(cx(R_NEW) - cx(R_OLD)) <= 0.6)
cur_ser = [(e['t'], e['cur']['a']) for e in es if e['cur']['r'] is not None]
old_ser = [(e['t'], e['old']['a']) for e in es if e['old']['r'] is not None]
cva = [a for _, a in cur_ser]; ova = [a for _, a in old_ser]
chk('新块不透明度单调 0→1，中间帧 ≥3', len(cva) >= 5 and mono_nondec(cva) and cva[0] < 1e-9 and abs(cva[-1] - 1.0) < 1e-9 and n_inter(cva) >= 3,
    str([round(x, 3) for x in cva]))
chk('老块不透明度单调 1→0，中间帧 ≥3', len(ova) >= 5 and mono_noninc(ova) and abs(ova[0] - 1.0) < 1e-9 and ova[-1] < 0.06 and n_inter(ova) >= 3,
    str([round(x, 3) for x in ova]))
cur_fade_t = [t for t, a in cur_ser if a >= 1.0 - 1e-9]
t_cur1 = cur_fade_t[0] if cur_fade_t else None
t_old_end = old_ser[-1][0] if old_ser else None
chk('新块淡入时长 ≈ 0.30s（0.20–0.45s）', t_cur1 is not None and 0.20 <= (t_cur1 - sw['t']) / 1000.0 <= 0.45,
    '%.3fs' % (((t_cur1 or 0) - sw['t']) / 1000.0))
chk('老块淡出时长 ≈ 0.30s（0.22–0.50s，落盘到移除）', t_old_end is not None and 0.22 <= (t_old_end - sw['t']) / 1000.0 <= 0.50,
    '%.3fs' % (((t_old_end or 0) - sw['t']) / 1000.0))
both_mid = [(e['f'], e['cur']['a'], e['old']['a']) for e in es
            if e['cur']['r'] is not None and e['old']['r'] is not None
            and 0.05 < e['cur']['a'] < 0.95 and 0.05 < e['old']['a'] < 0.95]
chk('时间区间重叠：存在同一帧新块与老块都处于中间透明度（确实是同时淡入淡出）', len(both_mid) >= 2, str(both_mid[:4]))
ov_len = len(set(e['t'] for e in es if e['old']['r'] is not None) & set(e['t'] for e in es if e['cur']['r'] is not None and e['cur']['a'] < 1.0))
chk('重合时长 ≥ 0.20s（两边过渡窗口基本重合）', ov_len >= 3, 'n=%d' % ov_len)
chk('过渡期间两块 rect 全程不变（块不移动）',
    set(e['cur']['r'] for e in es if e['cur']['r'] is not None) == {R_NEW}
    and set(e['old']['r'] for e in es if e['old']['r'] is not None) == {R_OLD})
chk('淡出结束后移除老块（之后的帧 blocks=1、old 无、oldphase=none）',
    all(e['old']['r'] is None and e['blocks'] == 1 and e['oldphase'] == 'none' for e in es if t_old_end is not None and e['t'] > t_old_end))
chk('nextSentence 没有 update 帧（老块内容不随新句变）', not any(e['kind'] == 'update' for e in es), seq(es))

# ---------------------------------------------------------------- rapid
print('\n== 日志：rapid（0.10s 连换 3 句：始终最多两块；新句一来立即丢弃旧老块，用当前块作新老块） ==')
es = by.get('rapid', [])
sws = [e for e in es if e['kind'] == 'switch']
chk('rapid 里正好 3 次 switch', len(sws) == 3, str(len(sws)))
ok_sw = True
bad_sw = []
prev_cur_rect = R_NEW
for s in sws:
    ok = (s['blocks'] == 2 and abs(s['cur']['a']) < 1e-9 and abs(s['old']['a'] - 1.0) < 1e-9
          and s['oldphase'] == 'fade' and s['old']['r'] == prev_cur_rect)
    if not ok:
        ok_sw = False; bad_sw.append((s['f'], s['cur']['r'], s['old']['r'], prev_cur_rect))
    prev_cur_rect = s['cur']['r']
chk('每次 switch：blocks=2、cur a=0、old a=1 且 old = 上一块的冻结快照', ok_sw, str(bad_sw[:3]))
chk('rapid 全程 blocks ≤ 2', all(e['blocks'] <= 2 for e in es),
    str([(e['f'], e['blocks']) for e in es if e['blocks'] > 2][:5]))
chk('rapid 有中间透明度帧（确实在交叉淡化）',
    any(0.05 < e['cur']['a'] < 0.95 for e in es) and any(0.05 < e['old']['a'] < 0.95 for e in es))
chk('rapid 结束时只剩当前块（old 已移除、blocks=1、cur a=1）',
    es[-1]['blocks'] == 1 and es[-1]['old']['r'] is None and abs(es[-1]['cur']['a'] - 1.0) < 1e-9, seq(es[-4:]))
chk('rapid 中没有 update 帧', not any(e['kind'] == 'update' for e in es))
# 同一段淡化里块不移动（每个 old 存在期间 rect 唯一）
seg_rects = defaultdict(set)
seg = 0
for e in es:
    if e['kind'] == 'switch': seg += 1
    if e['old']['r'] is not None: seg_rects[seg].add(e['old']['r'])
chk('rapid 各段老块 rect 不漂移', all(len(v) == 1 for v in seg_rects.values()), str(dict(seg_rects)))

# ---------------------------------------------------------------- clear
print('\n== 日志：clear（新句上来 0.10s 就清屏：当前块 + 正在淡出的老块一起淡出到 0） ==')
es = by.get('clear', [])
i_clr = next((i for i, e in enumerate(es) if e['kind'] == 'clear'), None)
chk('有 switch 与 clear 帧，且 clear 时两块都在（淡出中途）',
    i_clr is not None and i_clr >= 1 and es[i_clr]['blocks'] == 2
    and es[i_clr]['cur']['r'] is not None and es[i_clr]['old']['r'] is not None, seq(es))
if i_clr is not None:
    post = es[i_clr:]
    cva = [e['cur']['a'] for e in post if e['cur']['r'] is not None]
    ova = [e['old']['a'] for e in post if e['old']['r'] is not None]
    chk('清屏后当前块不透明度单调递减到 0', len(cva) >= 3 and mono_noninc(cva, 1e-6) and cva[-1] < 0.06 and n_inter(cva) >= 2, str([round(x, 3) for x in cva]))
    chk('清屏后老块不透明度单调递减到 0', len(ova) >= 3 and mono_noninc(ova, 1e-6) and ova[-1] < 0.06 and n_inter(ova) >= 2, str([round(x, 3) for x in ova]))
    chk('清屏淡出时长 ≈ 0.30s（0.20–0.45s）', 0.20 <= dur_of(post) <= 0.45, '%.3fs' % dur_of(post))
    chk('清屏结束：两块都移除（blocks=0）、末尾 kind=done', post[-1]['blocks'] == 0 and post[-1]['kind'] == 'done', seq(post[-3:]))

# ---------------------------------------------------------------- cut
print('\n== 日志：cut（直接切换：没有任何淡入淡出，不保留老块） ==')
es = by.get('cut', [])
chk('cut 全程无老块、oldphase=none、blocks≤1', all(e['old']['r'] is None and e['oldphase'] == 'none' and e['blocks'] <= 1 for e in es), seq(es))
vals = [e['cur']['a'] for e in es if e['cur']['r'] is not None]
chk('cut 当前块不透明度恒为 0 或 1（无中间帧）', bool(vals) and all((a < 1e-9 or abs(a - 1.0) < 1e-9) for a in vals), str(sorted(set(vals))[:8]))
chk('cut 有 cut 帧、没有 fade 帧', any(e['kind'] == 'cut' for e in es) and not any(e['kind'] == 'fade' for e in es), seq(es))
chk('cut 每次换句一帧完成（≥2 次 cut 帧、无 fade 中间帧）', sum(1 for e in es if e['kind'] == 'cut') >= 2,
    str([e['kind'] for e in es][:12]))

# ---------------------------------------------------------------- restore
print('\n== 日志：restore（切回 fade 后清屏：单块 1→0，无老块） ==')
es = by.get('restore', [])
chk('restore 有 clear 帧、无老块', any(e['kind'] == 'clear' for e in es) and all(e['old']['r'] is None for e in es), seq(es))
cva = [e['cur']['a'] for e in es if e['cur']['r'] is not None]
chk('单块淡出：不透明度单调 1→0、中间帧 ≥3、结束 blocks=0',
    len(cva) >= 4 and mono_noninc(cva) and abs(cva[0] - 1.0) < 1e-9 and cva[-1] < 0.06 and n_inter(cva) >= 3 and es[-1]['blocks'] == 0,
    str([round(x, 3) for x in cva]))

# ---------------------------------------------------------------- preview
print('\n== 日志：preview（空屏→只淡入；预览结束只淡出；无老块） ==')
es = by.get('preview', [])
R_PREV = rect_at('preview', 'cur', 0)
chk('preview 全程无老块、最多一块', all(e['old']['r'] is None and e['blocks'] <= 1 for e in es), seq(es))
rise = []
for e in es:
    if e['cur']['r'] is not None and e['cur']['a'] < 0.98 and e['kind'] != 'clear':
        rise.append(e['cur']['a'])
    elif e['cur']['r'] is not None and e['cur']['a'] >= 0.98:
        break
chk('预览出现：只淡入 0→1（中间帧 ≥3）', len(rise) >= 4 and mono_nondec(rise) and rise[0] < 1e-9 and n_inter(rise) >= 3,
    str([round(x, 3) for x in rise]))
chk('预览期间块 rect 不变', len(set(e['cur']['r'] for e in es if e['cur']['r'] is not None)) == 1, str(set(e['cur']['r'] for e in es if e['cur']['r'] is not None)))
i_clr = next((i for i, e in enumerate(es) if e['kind'] == 'clear'), None)
chk('预览结束有 clear 帧', i_clr is not None, seq(es))
if i_clr is not None:
    post = es[i_clr:]
    cva = [e['cur']['a'] for e in post if e['cur']['r'] is not None]
    chk('预览结束：只淡出 1→0（中间帧 ≥3）', len(cva) >= 3 and mono_noninc(cva, 1e-6) and cva[-1] < 0.06 and n_inter(cva) >= 2,
        str([round(x, 3) for x in cva]))
    chk('预览结束后画布清空（blocks=0）', post[-1]['blocks'] == 0, seq(post[-2:]))

chk('phase=done 之后没有任何帧（收尾干净、画布已清空）', len(by.get('done', [])) == 0)

# ---------------------------------------------------------------- 截图 & 像素断言
files = sorted([f for f in glob.glob(os.path.join(FRAMES, '*.png')) if os.path.getsize(f) > 0], key=os.path.getmtime)
print('\n== 截帧（screencapture -x -o -l <窗口号>） ==')
if len(files) < 30:
    chk('采集到足够帧数', False, 'n=%d' % len(files))
    sys.exit(1)
mt = {i + 1: os.path.getmtime(f) for i, f in enumerate(files)}

t_start = mt[1] * 1000.0
t_end = mt[len(files)] * 1000.0
span = (t_end - t_start) / 1000.0
fps = (len(files) - 1) / span if span > 0 else 0
done_t = name2t.get('done', int(t_end))
cap_span = (min(t_end, done_t) - max(t_start, phases[0][1])) / 1000.0
n_until_done = sum(1 for i in range(1, len(files) + 1) if mt[i] * 1000 <= done_t)
fps_eff = (n_until_done - 1) / cap_span if cap_span > 0 else 0
info('总帧数 %d，时间跨度 %.2fs，平均 %.1f 帧/秒；探针运行期间 %d 帧 / %.2fs = %.1f 帧/秒' % (len(files), span, fps, n_until_done, cap_span, fps_eff))
chk('抓帧速率 ≥ 10 帧/秒', fps_eff >= 10.0, '%.1f' % fps_eff)

def phase_of(t_ms):
    ph = None
    for name, tp in phases:
        if tp <= t_ms:
            ph = name
        else:
            break
    return ph

fph = defaultdict(list)
for i in range(1, len(files) + 1):
    fph[phase_of(mt[i] * 1000.0)].append(i)

with open(os.path.join(TMP, 'frames.list'), 'w') as fo:
    for i, f in enumerate(files, 1):
        fo.write('%d\t%s\n' % (i, f))
open(os.path.join(TMP, 'q0.tsv'), 'w').close()
r = subprocess.run([ANAL, 'frames', os.path.join(TMP, 'frames.list'), os.path.join(TMP, 'q0.tsv'), os.path.join(TMP, 'out0.tsv')],
                   capture_output=True, text=True)
if r.returncode != 0:
    chk('analtool 运行成功', False, r.stderr[-300:])
    sys.exit(1)
F = {}
for l in open(os.path.join(TMP, 'out0.tsv')):
    p = l.rstrip('\n').split('\t')
    if p[0] == 'F' and len(p) >= 10 and p[2] != 'ERR':
        F[int(p[1])] = dict(w=int(p[2]), h=int(p[3]), bx0=int(p[4]), by0=int(p[5]), bx1=int(p[6]), by1=int(p[7]), cnt=int(p[8]), maxA=int(p[9]))
W_img = F[1]['w']; H_img = F[1]['h']
SC = W_img / float(CW)
info('截帧分辨率 %dx%d（窗口 %.0fx%.0f pt → 缩放 ×%.2f）' % (W_img, H_img, CW, CH, SC))
chk('截帧分辨率与窗口画布成同一比例', abs(W_img / float(CW) - H_img / float(CH)) < 0.01, '%dx%d vs %dx%d' % (W_img, H_img, CW, CH))

def P(v):
    return int(round(v * SC))

# 覆盖所有出现过的块 rect 的并集：任何墨迹都不能跑到这块区域外
all_rects = [e[role]['r'] for e in entries for role in ('cur', 'old') if e[role]['r'] is not None]
ux0 = min(r[0] for r in all_rects); uy0 = min(r[1] for r in all_rects)
ux1 = max(r[0] + r[2] for r in all_rects); uy1 = max(r[1] + r[3] for r in all_rects)
R_UNION = (ux0, uy0, ux1 - ux0, uy1 - uy0)

def strip_only(a, b):
    """rect a 中不被 rect b 遮住的一条竖直/水平条带（≥ 12pt 宽/高），没有则返回 None。"""
    ax, ay, aw, ah = a; bx, by, bw, bh = b
    # 左侧
    lw = min(ax + aw, bx) - ax
    if lw >= 12: return (ax, ay, lw, ah)
    # 右侧
    rx = max(ax, bx + bw); rw = ax + aw - rx
    if rw >= 12: return (rx, ay, rw, ah)
    # 顶部
    th = min(ay + ah, by) - ay
    if th >= 12: return (ax, ay, aw, th)
    # 底部
    by2 = max(ay, by + bh); bh2 = ay + ah - by2
    if bh2 >= 12: return (ax, by2, aw, bh2)
    return None

OLD_ONLY = strip_only(R_OLD, R_NEW) if (R_OLD and R_NEW) else None
NEW_ONLY = strip_only(R_NEW, R_OLD) if (R_OLD and R_NEW) else None
# 取清屏开始时两块并集的包围盒（像素：整体 1→0）
cl_es = by.get('clear', [])
cl_i = next((i for i, e in enumerate(cl_es) if e['kind'] == 'clear'), None)
R_CLR = None
if cl_i is not None:
    rs = [cl_es[cl_i][role]['r'] for role in ('cur', 'old') if cl_es[cl_i][role]['r'] is not None]
    if rs:
        x0 = min(r[0] for r in rs); y0 = min(r[1] for r in rs)
        x1 = max(r[0] + r[2] for r in rs); y1 = max(r[1] + r[3] for r in rs)
        R_CLR = (x0, y0, x1 - x0, y1 - y0)
# cut 第一句的块 rect
R_CUT = by['cut'][0]['cur']['r'] if by.get('cut') else None

rects_q = dict(
    short=R_SHORT,
    union=R_UNION,
    oldonly=OLD_ONLY,
    newonly=NEW_ONLY,
    clr=R_CLR,
    cut_r=R_CUT,
    prev_r=R_PREV,
    corner=(R_SHORT[0], R_SHORT[1], 2, 2),
)
info('像素区域：union=%s oldonly=%s newonly=%s clr=%s prev=%s' % (R_UNION, OLD_ONLY, NEW_ONLY, R_CLR, R_PREV))
qs = []
for i in range(1, len(files) + 1):
    for nm, rc_ in rects_q.items():
        if rc_ is None:
            continue
        x, y, w, h = rc_
        qs.append('%s_%d\t%d\t%d\t%d\t%d\t%d' % (nm, i, i, P(x), P(y), P(w), P(h)))
qp = os.path.join(TMP, 'q.tsv')
open(qp, 'w').write('\n'.join(qs) + '\n')
r = subprocess.run([ANAL, 'frames', os.path.join(TMP, 'frames.list'), qp, os.path.join(TMP, 'out.tsv')], capture_output=True, text=True)
if r.returncode != 0:
    chk('analtool 查询运行成功', False, r.stderr[-300:])
    sys.exit(1)
Q = {}
for l in open(os.path.join(TMP, 'out.tsv')):
    p = l.rstrip('\n').split('\t')
    if p[0] == 'Q' and len(p) >= 4:
        Q[p[1]] = (float(p[2]), int(p[3]))

def qv(name, i):
    return Q.get('%s_%d' % (name, i), (0.0, 0))[0]

def qc(name, i):
    return Q.get('%s_%d' % (name, i), (0.0, 0))[1]

FULL = {}
for nm in rects_q:
    FULL[nm] = max([qv(nm, i) for i in range(1, len(files) + 1)] or [0.0])

def tol_mono(v, up=True, tol=0.6):
    for a, b in zip(v, v[1:]):
        if up and b < a - tol:
            return False
        if (not up) and b > a + tol:
            return False
    return True

def n_mid(v, full, lo=0.05, hi=0.95):
    return sum(1 for x in v if lo * full < x < hi * full)

def fmt(v):
    return '[' + ', '.join('%.1f' % x for x in v) + ']'

def phase_series(phase, nm):
    ids = fph.get(phase, [])
    return ids, [qv(nm, i) for i in ids]

print('\n== 像素：全局（任意帧墨迹都在字幕区域并集内 —— 块外 0 像素；无飞出框/多余元素） ==')
outside = [(i, F[i]['cnt'], qc('union', i)) for i in range(1, len(files) + 1) if F[i]['cnt'] != qc('union', i)]
chk('任意帧墨迹全部落在字幕区域内（块外 0 像素）', not outside, str(outside[:3]))

print('\n== 像素：firstShow（首次显示：只淡入 0→1，块内 alpha 单调上升，无位移） ==')
ids, s = phase_series('firstShow', 'short')
FS = FULL['short']
chk('firstShow 窗口拿到 ≥6 帧截图', len(ids) >= 6, 'n=%d' % len(ids))
chk('像素：块内 alpha 均值单调上升 0→满（full=%.1f）' % FS,
    tol_mono(s, True) and bool(s) and s[0] < 0.05 * FS and s[-1] > 0.95 * FS, fmt(s))
chk('像素：中间过渡帧 ≥1（0.05–0.95 full）', n_mid(s, FS) >= 1, 'n=%d' % n_mid(s, FS))
info('firstShow 像素序列：' + fmt(s))

print('\n== 像素：sameGrow / sameProvisional（同句更新期间块内 alpha 保持满幅、没有淡入淡出闪烁） ==')
for ph in ('sameGrow', 'sameProvisional'):
    ids, s = phase_series(ph, 'short')
    tail = s[1:] if (s and s[0] > 0.95 * FS) else s   # 丢掉切换瞬间漏进来的旧阶段帧
    chk('%s 窗口拿到 ≥4 帧' % ph, len(ids) >= 4, 'n=%d' % len(ids))
    chk('%s 像素：块内 alpha 全程 ≥0.95×满幅（无变暗/闪烁）' % ph,
        bool(tail) and all(x >= 0.95 * FS for x in tail), fmt(s[:14]))
    info('%s 像素序列：%s' % (ph, fmt(s[:14])))

print('\n== 像素：nextSentence（老块独占区 1→0；新块变亮；整体亮度不跌 —— 同一 0.30s 窗口） ==')
if OLD_ONLY is None:
    chk('能取到「老块独占区」像素区域（老块比新块高/宽的露出部分）', False, 'old=%s new=%s' % (R_OLD, R_NEW))
else:
    ids_o, so = phase_series('nextSentence', 'oldonly')
    ids_n, sn = phase_series('nextSentence', 'newonly')
    ids_u, su = phase_series('nextSentence', 'union')
    FO = FULL['oldonly']
    j0 = next((k for k, x in enumerate(so) if x >= 0.75 * FO), 0)
    so2 = so[j0:]; ids_o2 = ids_o[j0:]
    chk('nextSentence 窗口 ≥8 帧', len(ids_o) >= 8, 'n=%d' % len(ids_o))
    chk('像素：老块独占区 alpha 单调 1→0（有中间帧 ≥1）',
        len(so2) >= 3 and tol_mono(so2, False) and so2[0] > 0.85 * FO and so2[-1] < 0.08 * FO and n_mid(so2, FO) >= 1,
        fmt(so2))
    mid_o = [k for k, i in enumerate(ids_o2) if 0.05 * FO < qv('oldonly', i) < 0.95 * FO]
    to = [mt[ids_o2[k]] for k in mid_o]
    # 采样抖动兜底：若中间帧只跨了 1 个采样间隔（<0.10s），用「首中间帧前一帧 → 末中间帧后一帧」的括号时长佐证
    # 淡出确实持续 ≥0.15s（括号两端一边还 ≥0.95 满幅、另一边已 ≤0.05），不是一帧闪掉。
    to_bracket = (mt[ids_o2[min(mid_o[-1] + 1, len(ids_o2) - 1)]] - mt[ids_o2[max(mid_o[0] - 1, 0)]]) if mid_o else 0.0
    chk('像素：老块淡出持续 ≥0.15s（中间帧横跨一段时间，不是一帧闪掉）',
        (len(to) >= 2 and (max(to) - min(to)) >= 0.10) or (len(to) >= 1 and to_bracket >= 0.15),
        str([round(x, 3) for x in to]) + ' bracket=%.3f' % to_bracket)
    if NEW_ONLY is not None:
        FN = FULL['newonly']
        k1 = next((k for k, x in enumerate(sn) if x <= 0.25 * FN), 0)
        sn2 = sn[k1:]; ids_n2 = ids_n[k1:]
        chk('像素：新块独占区 alpha 单调 0→1（有中间帧 ≥1）',
            len(sn2) >= 3 and tol_mono(sn2, True) and sn2[0] < 0.15 * FN and sn2[-1] > 0.9 * FN and n_mid(sn2, FN) >= 1,
            fmt(sn2))
        tn = [mt[i] for i in ids_n2 if 0.05 * FN < qv('newonly', i) < 0.95 * FN]
        chk('像素：老块变淡与新块变亮发生在同一 0.30s 窗口内（中间帧时间区间重叠）',
            bool(to) and bool(tn) and max(min(to), min(tn)) <= min(max(to), max(tn)) + 0.05,
            'old %s new %s' % ([round(x, 3) for x in to], [round(x, 3) for x in tn]))
        info('新块独占区像素：' + fmt(sn2))
    else:
        info('（新块矩形被老块完全包住：同一锚点、新块更小 → 新块淡入由日志逐帧（cur 0→1 单调）与 firstShow/preview 像素序列共同覆盖）')
    chk('像素：交叉淡化全程亮度只从老块满幅平滑降到新块稳态（不低于新块稳态、无闪黑）',
        bool(su) and min(su) >= 0.95 * su[-1] and tol_mono(su, False), fmt(su[:16]))
    info('老块独占区像素：' + fmt(so2))
    info('nextSentence 并集像素：' + fmt(su[:16]))

print('\n== 像素：rapid（快速连换：出现中间透明度，墨迹始终在并集区域内） ==')
ids = fph.get('rapid', [])
s = [qv('union', i) for i in ids]
FR = FULL['union']
mid = [x for x in s if 0.08 * FR < x < 0.92 * FR]
chk('rapid 窗口 ≥10 帧', len(ids) >= 10, 'n=%d' % len(ids))
chk('像素：rapid 中存在 ≥1 帧整体中间透明度（淡入/淡出在画面里确实发生）', len(mid) >= 1, 'mid=%d %s' % (len(mid), fmt(s)))
chk('像素：rapid 全程墨迹都在字幕区域并集内（未出现第三块/出框）', all(F[i]['cnt'] == qc('union', i) for i in ids))
info('rapid 像素（并集整框）：' + fmt(s[:24]))

print('\n== 像素：clear（清屏：两块并集区域 alpha 单调 1→0，有中间帧） ==')
if R_CLR is None:
    chk('能取到清屏区域', False, 'clear 帧缺失')
else:
    ids = fph.get('clear', [])
    lst = [(mt[i] * 1000.0, qv('clr', i)) for i in ids]
    t_clr = cl_es[cl_i]['t']
    fall = [x for t, x in lst if t >= t_clr]
    FC = max(fall) if fall else 0.0
    if fall:
        k_peak = fall[:8].index(max(fall[:8]))
        fall2 = fall[k_peak:]
    else:
        fall2 = []
    chk('clear 窗口拿到 ≥6 帧', len(ids) >= 6, 'n=%d' % len(ids))
    chk('像素：清屏后并集区域 alpha 单调下降至 0（中间帧 ≥1）',
        len(fall2) >= 3 and tol_mono(fall2, False) and fall2[0] > 0.85 * FC and fall2[-1] < 0.06 * FC and n_mid(fall2, FC) >= 1,
        fmt(fall2[:16]))
    info('clear 像素（并集整框）：' + fmt([round(x, 1) for x in fall[:16]]))

print('\n== 像素：cut（直接切换：像素上没有任何中间态） ==')
if R_CUT is None:
    chk('能取到 cut 块区域', False, 'cut 阶段缺失')
else:
    ids = fph.get('cut', [])
    s = [qv('cut_r', i) for i in ids]
    FCT = FULL['cut_r']
    chk('cut 窗口 ≥8 帧', len(ids) >= 8, 'n=%d' % len(ids))
    mid = [x for x in s if 0.05 * FCT < x < 0.95 * FCT]
    chk('像素：cut 窗口内 alpha 只有 0 或满两档（无过渡中间帧）', not mid, fmt(s))
    info('cut 像素：' + fmt(s[:20]))

print('\n== 像素：preview（预览：只淡入 0→1；结束只淡出） ==')
es_p = by.get('preview', [])
if not es_p or R_PREV is None or next((i for i, e in enumerate(es_p) if e['kind'] == 'clear'), None) is None:
    chk('preview 阶段完整', False, seq(es_p))
else:
    t_p = es_p[0]['t']
    i_clr_p = next(i for i, e in enumerate(es_p) if e['kind'] == 'clear')
    t_pclr = es_p[i_clr_p]['t']
    t_pdone = es_p[-1]['t']
    FP = FULL['prev_r']
    pv_ids = fph.get('preview', [])
    lst = [(mt[i] * 1000.0, qv('prev_r', i)) for i in pv_ids]
    rise = [x for t, x in lst if t_p <= t < t_p + 450]
    if rise and rise[0] > 0.9 * FP:
        rise = rise[1:]
    chk('preview 窗口 ≥10 帧', len(pv_ids) >= 10, 'n=%d' % len(pv_ids))
    chk('像素：预览淡入段 alpha 单调上升 0→满、中间帧 ≥1',
        len(rise) >= 2 and tol_mono(rise, True) and rise[0] < 0.6 * FP and rise[-1] > 0.95 * FP and n_mid(rise, FP) >= 1, fmt(rise))
    fall = [x for t, x in lst if t_pclr <= t <= t_pdone + 200]
    chk('像素：预览结束后 alpha 单调回落至 0（只淡出，有中间帧）',
        len(fall) >= 2 and tol_mono(fall, False) and fall[-1] < 0.05 * FP and n_mid(fall, FP) >= 1, fmt(fall[:16]))
    info('preview 淡入段：' + fmt(rise))
    info('preview 淡出段：' + fmt(fall[:16]))

print('\n== 像素：圆角裁剪（每块内容裁剪在自己的圆角框内） ==')
corner_bad = []
for i in range(1, len(files) + 1):
    if F[i]['cnt'] == 0:
        continue
    # 屏上墨迹只在短块区域（或空）的帧检查短块左上角圆角处 alpha=0
    if abs(F[i]['by0'] - P(R_SHORT[1])) <= 2 and F[i]['cnt'] == qc('short', i):
        if qv('corner', i) > 4.0:
            corner_bad.append((i, qv('corner', i)))
chk('短块显示的帧：左上角圆角像素 alpha=0（内容被圆角框裁剪）', not corner_bad, str(corner_bad[:5]))

print('\n__BAD__=%d' % bad)
sys.exit(0 if bad == 0 else 1)
PY_EOF

/usr/bin/python3 "$TMP/analyze.py" "$TMP" | tee "$TMP/analyze.out"
rc=${PIPESTATUS[0]}
if [ "$rc" != 0 ]; then FAILED=1; fi

say ""
if [ "$FAILED" = 0 ]; then
  say "结论: 全部通过（日志逐帧 + 截图像素逐帧）"
else
  say "结论: 有失败项（见上方 [FAIL]）"
fi
exit "$FAILED"
