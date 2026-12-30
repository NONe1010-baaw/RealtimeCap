#!/bin/bash
# B-4「验证前 vs 验证后」规则/结果契约对照夹具（RTCAP_RATESPROBE）。
# 注意：语料/延迟/修正文本为固定契约夹具，measurement_kind=contract_fixture，不代表真实模型准确率/延迟；
# 真实识别/翻译/复核准确率以 eval/run.sh 的真实全链路评测为准。
# 四配置同一固定语料（10 句：数字/时间、短碎片、长句、重复短句）：
#   A 验证关 / B 规则开 / C 规则+复核 4B / D 规则+复核 0.8B（与当前翻译模型相同）
# 产出：$RTCAP_RATES_OUT（默认 docs/rates-report/latest）/rates-detail.csv + rates-summary.md
# 门禁：仅做契约夹具一致性（cutter_stall_sec==0、shown/nonempty 相对 A 下降 ≤5%、必须标记
# measurement_kind=contract_fixture / not_accuracy_measurement=1）；不再把 C 分支的夹具自增
# review_adopted 当成真实复核正确率门禁，真实复核以真实模型/金标准集单独评测。
set -u
cd "$(dirname "$0")" || exit 1
APP="${RTCAP_VERIFY_APP:-./build/RealtimeCap.app}"
case "$APP" in /*) ;; *) APP="$(pwd)/${APP#./}" ;; esac
OUT="${RTCAP_RATES_OUT:-$(pwd)/docs/rates-report/latest}"
TMP=$(mktemp -d /tmp/rtcap-rates.XXXXXX)
AT="$TMP/RealtimeCapRates.app"
DOMAIN=com.realtimecap.desktop.ratestest
LOG="$TMP/log.txt"
STYLE="$TMP/style.json"
FAILED=0
say() { printf '%s\n' "$*"; }
cleanup() {
  pkill -f "$AT/Contents/MacOS/RealtimeCap" 2>/dev/null
  sleep 0.2
  rm -rf "$TMP"
}
trap cleanup EXIT
if [ ! -d "$APP" ]; then echo "!! 缺 App，先 ./build.sh"; exit 2; fi
pkill -f "RealtimeCapRates.app/Contents/MacOS/RealtimeCap" 2>/dev/null
cp -R "$APP" "$AT"
PB=/usr/libexec/PlistBuddy
$PB -c "Set :CFBundleIdentifier $DOMAIN" "$AT/Contents/Info.plist"
$PB -c "Set :CFBundleName 实时翻译率对照" "$AT/Contents/Info.plist"
$PB -c "Set :CFBundleDisplayName 实时翻译率对照" "$AT/Contents/Info.plist"
xattr -cr "$AT"
codesign --force --deep --sign - "$AT" >/dev/null 2>&1
mkdir -p "$OUT"
: > "$TMP/all-rows.log"
: > "$TMP/all-summary.log"

run_cfg() {
  local cfg="$1" enabled="$2" review="$3" model="$4"
  pkill -f "$AT/Contents/MacOS/RealtimeCap" 2>/dev/null
  sleep 0.2
  : > "$LOG"
  defaults write "$DOMAIN" sourceLocale -string "en-US"
  defaults write "$DOMAIN" targetLocale -string "zh-Hans"
  defaults write "$DOMAIN" processVerificationEnabled -bool "$enabled"
  defaults write "$DOMAIN" processReviewEnabled -bool "$review"
  defaults write "$DOMAIN" processReviewModel -string "$model"
  defaults write "$DOMAIN" runMode -string "transformer"
  defaults write "$DOMAIN" RTCAP_RATESPROBE -bool YES
  defaults write "$DOMAIN" RTCAP_RATES_CONFIG -string "$cfg"
  rm -f "$STYLE" "$LOG"
  open -g -n --env RTCAP_STYLE_PATH="$STYLE" --env RTCAP_LOG_PATH="$LOG" "$AT" --args -RTCAP_RATESPROBE YES
  for _ in $(seq 1 120); do
    grep -q "ratesprobe: done" "$LOG" 2>/dev/null && break
    sleep 0.1
  done
  pkill -f "$AT/Contents/MacOS/RealtimeCap" 2>/dev/null
  defaults delete "$DOMAIN" RTCAP_RATESPROBE 2>/dev/null
  grep -E "ratesrow: |ratessummary: " "$LOG" | sed 's/^.*ratesrow: //;s/^.*ratessummary: //' > "$TMP/rows-$cfg.txt"
  grep "ratessummary: " "$LOG" | sed 's/^.*ratessummary: //' > "$TMP/sum-$cfg.txt"
  cat "$TMP/rows-$cfg.txt" >/dev/null
  say "== 配置 $cfg 汇总 =="
  cat "$TMP/sum-$cfg.txt" | sed 's/^/  /'
}

run_cfg A NO NO auto
run_cfg B YES NO auto
run_cfg C YES YES qwen3.5-4b
run_cfg D YES YES same-as-translation

/usr/bin/python3 - "$TMP" "$OUT" <<'PY'
import sys, os, csv, glob
tmp, out = sys.argv[1], sys.argv[2]
header = ["config","sentence_id","source_ref","asr_raw","asr_final","verify_actions",
          "shown_text","translation","final_state","latency_ms","stall_sec"]
rows = []
sums = {}
bad = 0
for cfg in ["A","B","C","D"]:
    p = os.path.join(tmp, f"rows-{cfg}.txt")
    if os.path.exists(p):
        for line in open(p, errors="replace"):
            line = line.rstrip("\n")
            parts = line.split("|")
            if len(parts) >= 11 and parts[0] in "ABCD":
                rows.append(parts[:11])
    sp = os.path.join(tmp, f"sum-{cfg}.txt")
    if os.path.exists(sp):
        line = open(sp, errors="replace").read().strip()
        for tok in line.split():
            if "=" in tok:
                k, v = tok.split("=", 1)
                sums.setdefault(cfg, {})[k] = v
details = os.path.join(out, "rates-detail.csv")
with open(details, "w", newline="", encoding="utf-8") as f:
    w = csv.writer(f)
    w.writerow(header); w.writerows(rows)

def chk(name, ok, detail=""):
    global bad
    print(("  [PASS] " if ok else "  [FAIL] ") + name + ("" if ok else " → " + detail))
    if not ok: bad += 1

chk("四配置 A/B/C/D 都产出逐句明细", all(any(r[0] == c for r in rows) for c in "ABCD"))
chk("逐句 CSV 列齐全（11 列）", all(len(r) == 11 for r in rows) and len(rows) == 40, f"rows={len(rows)}")
if len(rows) == 40:
    pass
for c in "ABCD":
    s = sums.get(c)
    if not s:
        chk(f"配置 {c} 有汇总", False, "无 ratessummary"); continue
    chk(f"配置 {c}：cutter_stall_sec = 0", s.get("cutter_stall_sec","1") in ("0","0.0","0.00"), str(s))
    chk(f"配置 {c}：声明为契约夹具、不得冒充准确率", s.get("measurement_kind") == "contract_fixture" and s.get("not_accuracy_measurement") == "1", str(s))
    if c != "A":
        a = sums["A"]
        ds = float(a["shown_rate"]) - float(s["shown_rate"])
        dn = float(a["translated_nonempty_rate"]) - float(s["translated_nonempty_rate"])
        chk(f"配置 {c}：shown_rate 相对 A 下降 ≤5%", ds <= 0.05 + 1e-9, f"A={a['shown_rate']} {c}={s['shown_rate']}")
        chk(f"配置 {c}：translated_nonempty_rate 相对 A 下降 ≤5%", dn <= 0.05 + 1e-9, f"A={a['translated_nonempty_rate']} {c}={s['translated_nonempty_rate']}")
# 删除 HV-30 同类假绿门禁：review_adopted/review_rejected 是 RatesProbe 夹具分支自增，
# 只作接线观测，绝不作为复核正确率/模型效果门禁（真实复核正确率由 eval/review_cases 金标准评测）。
chk("夹具接线字段存在（仅观测，不作准确率门禁）",
    "review_adopted" in sums.get("C", {}) and "review_rejected" in sums.get("D", {}), str(sums.get("C")))

summary_path = os.path.join(out, "rates-summary.md")
with open(summary_path, "w", encoding="utf-8") as f:
    f.write("# 验证前 / 验证后识别率与翻译率对照（B-4）\n\n")
    f.write("固定 10 句语料（含数字/时间、短碎片、长句、重复短句）；A=验证关，B=规则开，C=规则+复核4B，D=规则+复核0.8B（与当前翻译模型相同）。\n\n")
    f.write("> 注意：本脚本是**规则/结果契约夹具**（`measurement_kind=contract_fixture`），语料、延迟和修正文本为固定值，不调用真实 ASR/翻译/复核模型；**不能作为真实准确率或延迟证据**。真实全链路评测见 `eval/run.sh`。\n\n")
    keys = ["shown_rate","translated_nonempty_rate","translated_valid_rate","degraded_rate","fallback_machine_rate","review_adopted","review_rejected","latency_p50_ms","latency_p95_ms","cutter_stall_sec"]
    f.write("| 指标 | " + " | ".join("ABCD") + " |\n|---|---|---|---|---|\n")
    for k in keys:
        f.write("| " + k + " | " + " | ".join(sums.get(c,{}).get(k,"-") for c in "ABCD") + " |\n")
    f.write("\n逐句明细见 `rates-detail.csv`。\n\n")
    f.write("门禁：cutter_stall_sec == 0；shown_rate / translated_nonempty_rate 相对 A 下降 ≤ 5%；所有配置必须带 contract_fixture 标记。\n")
    f.write("本夹具不作为识别率/翻译正确率/复核正确率的证据。\n")
print(f"\nCSV: {details}\n汇总: {summary_path}\n__BAD__={bad}")
sys.exit(0 if bad == 0 else 1)
PY
rc=$?
if [ "$rc" != 0 ]; then FAILED=1; fi
if [ "$FAILED" = 0 ]; then say "结论: 四配置对照 PASS（产出 $OUT/rates-detail.csv 与 rates-summary.md）"; else say "结论: 有失败项"; fi
exit "$FAILED"
