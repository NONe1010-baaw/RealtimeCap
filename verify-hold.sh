#!/bin/bash
# 「字幕停留 / 保留上一句」的验收。
#
# 这段逻辑有两种错法,都不是"看着不对"能发现的:
#   a) 定稿即撤屏 —— 用户根本来不及看第二眼;
#   b) 计时器误伤——上一句的到期计时把**下一句**清掉,表现为字幕偶发一闪就没。
# 所以断言不只问"停了几秒",还要走一遍换句:
#   A 时间线:固定 2 秒是否真的 2 秒后清屏;自动时长是否随字数变长。
#   B 上移:新句到来时旧句是否进入上一行;旧计时是否放过了新句。
#   C 开关:关掉「保留上一句」后同一个动作不再留旧句。
#   D 落盘:固定 6 秒写进 style.json —— 从 App 之外读文件取证。
#
# 用法: ./verify-hold.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
LOG=/tmp/rtcap.log
STYLE="$HOME/Library/Application Support/RealtimeCap/style.json"
DOMAIN=com.realtimecap.desktop
TMP=$(mktemp -d /tmp/rtcap-hold.XXXXXX)
FAILED=0
say() { printf '%s\n' "$*"; }

cleanup() { killall RealtimeCap 2>/dev/null; sleep 1; }
trap cleanup EXIT

# 锁屏时 AX/截图都读不到窗口,但本脚本全部证据来自日志与文件,不依赖 UI,
# 因此不做锁屏跳过 —— 只有设置页截图那一项属于人工证据。
cleanup
mkdir -p "$(dirname "$STYLE")"
[ -f "$STYLE" ] && cp "$STYLE" "$TMP/style.json.bak"
defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null

defaults delete "$DOMAIN" RTCAP_AUTOSTART 2>/dev/null
defaults delete "$DOMAIN" RTCAP_DEMO 2>/dev/null
defaults delete "$DOMAIN" RTCAP_SETTINGSDUMP 2>/dev/null
defaults write "$DOMAIN" RTCAP_HOLDPROBE -bool YES
: > "$LOG"
open "$APP"

# E 段落盘后的 2.6 秒窗口内读文件,所以先等 E 出现,再等 done
for _ in $(seq 1 25); do
  grep -q "holdprobe: E persisted" "$LOG" 2>/dev/null && break
  sleep 1
done

PERSIST_JSON="$TMP/persisted.json"
if [ -f "$STYLE" ]; then cp "$STYLE" "$PERSIST_JSON"; fi

for _ in $(seq 1 12); do
  grep -q "holdprobe: done" "$LOG" 2>/dev/null && break
  sleep 1
done
defaults delete "$DOMAIN" RTCAP_HOLDPROBE 2>/dev/null

say "== 探针原始输出 =="
grep -E "holdprobe:|hold:" "$LOG" | sed 's/^/  /'

say ""
say "== 断言 =="
/usr/bin/python3 - "$LOG" "$PERSIST_JSON" <<'PY' > "$TMP/check.txt"
import json, os, re, sys, datetime

log, persist = sys.argv[1], sys.argv[2]
rows = []
for line in open(log, errors='replace'):
    m = re.match(r'\[(\d+):(\d\d):(\d\d)\] (.*)', line.strip())
    if not m: continue
    t = int(m.group(1)) * 3600 + int(m.group(2)) * 60 + int(m.group(3))
    rows.append((t, m.group(4)))

bad = 0
def chk(name, ok, detail=""):
    global bad
    print(("  [PASS] " if ok else "  [FAIL] ") + name + ("" if ok else "  " + detail))
    if not ok: bad += 1

def find(pred):
    return [(t, s) for t, s in rows if pred(s)]

a_commit = find(lambda s: s.startswith("holdprobe: A commit"))
fixed_hold = find(lambda s: "hold: 停留 2.00s mode=fixed" in s)
expired = find(lambda s: "hold: 到期,清掉当前句" in s)
cleared = find(lambda s: s.startswith("holdprobe: A cleared at "))
a_after = find(lambda s: s.startswith("holdprobe: A after3.4s"))
b_hold = find(lambda s: "mode=auto" in s and "hold: 停留" in s)
b2 = find(lambda s: s.startswith("holdprobe: B2 prev="))
b2_after = find(lambda s: s.startswith("holdprobe: B2 after2.6s"))
c = find(lambda s: s.startswith("holdprobe: C keepPrev=0"))
d = find(lambda s: s.startswith("holdprobe: D keepPrev=1"))
done = find(lambda s: s.startswith("holdprobe: done"))

chk("A1 固定模式按 2.00 秒设定", bool(fixed_hold), "没看到固定 2.00s 的停留日志")
if a_commit and cleared:
    import re as _re
    val = float(_re.search(r'([0-9.]+)s', cleared[0][1]).group(1))
    chk("A2 定稿后约 2 秒才清屏", 1.7 <= val <= 2.8, f"实际 {val}s")
elif a_commit and expired:
    gap = expired[0][0] - a_commit[0][0]
    chk("A2 定稿后约 2 秒才清屏", 1.7 <= gap <= 2.8, f"实际 {gap}s")
else:
    chk("A2 定稿后约 2 秒才清屏", False, "缺 commit 或清屏耗时日志")
chk("A3 3.4 秒后当前句已清空", any("target=0" in s for _, s in a_after),
    str([s for _, s in a_after]))
chk("A4 自动模式按时长估算而非 2 秒", any(float(re.search(r'停留 ([\d.]+)s', s).group(1)) >= 5.0
                                          for _, s in b_hold),
    str([s for _, s in b_hold]))
chk("B1 新句到来时旧句进入上一行", any("prev=1 cur=1" in s for _, s in b2),
    str([s for _, s in b2]))
chk("B2 旧计时没有清掉新句", any("cur=1" in s for _, s in b2_after),
    str([s for _, s in b2_after]))
chk("C 关掉「保留上一句」→ 不留旧句", any("prev=0" in s and "cur=0" in s for _, s in c),
    str([s for _, s in c]))
chk("D 打开「保留上一句」→ 留下旧句", any("prev=1" in s for _, s in d),
    str([s for _, s in d]))
chk("E 探针完整跑完并还原", bool(done), "缺 done")

# D 段:从文件外部取证 —— style.json 里必须真的写着固定 6 秒
if os.path.exists(persist):
    try:
        st = json.load(open(persist))["style"]
        hold = st.get("hold", {})
        chk("D1 style.json 写入 hold.mode=fixed",
            hold.get("mode") == "fixed", f"got {hold.get('mode')}")
        chk("D2 style.json 写入 hold.seconds=6",
            abs(float(hold.get("seconds", 0)) - 6.0) < 0.001, f"got {hold.get('seconds')}")
        chk("D3 style.json 写入 keepPrevious",
            "keepPrevious" in hold, f"got {hold}")
    except Exception as e:
        chk("D style.json 可解析", False, str(e))
else:
    chk("D style.json 存在", False, "探针期间没读到 style.json")

print(f"__BAD__={bad}")
PY
cat "$TMP/check.txt"
grep -q "__BAD__=0" "$TMP/check.txt" || FAILED=1

say ""
say "== 副作用检查 =="
/usr/bin/python3 - "$STYLE" "$TMP/style.json.bak" <<'PY'
import json, os, sys
cur, bak = sys.argv[1], sys.argv[2]
if not os.path.exists(bak):
    print("  [SKIP] 验收前没有 style.json,无法比对"); sys.exit(0)
a = json.load(open(cur))["style"]
b = json.load(open(bak))["style"]
ha, hb = a.get("hold", {}), b.get("hold", {})
same = (ha.get("mode"), round(float(ha.get("seconds", 0)), 2), ha.get("keepPrevious")) == \
       (hb.get("mode"), round(float(hb.get("seconds", 0)), 2), hb.get("keepPrevious"))
print(("  [PASS] " if same else "  [FAIL] ") + f"停留设置已还原 {ha}")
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
