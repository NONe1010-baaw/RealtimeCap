#!/bin/bash
# 设置持久化验收。跑三件事,全部要有外部证据(文件/进程外取值),不采信 App 自报"保存成功":
#
#   A 写入路径:不打开设置窗口,直接改 20 项设置 → 检查 style.json 与 UserDefaults 真的变了。
#      (这条专门盯着老 bug:保存曾挂在设置窗口的 onChange 上,窗口一关就不落盘)
#   B 恢复路径:重启 App → 打印内存里**实际生效**的设置 → 与 A 写入的值逐项比对。
#   C 收尾:把测试前的配置原样还原(备份文件 + defaults export)。
#
# 用法: ./verify-settings.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
LOG=/tmp/rtcap.log
STYLE="$HOME/Library/Application Support/RealtimeCap/style.json"
DOMAIN=com.realtimecap.desktop
TMP=$(mktemp -d /tmp/rtcap-verify.XXXXXX)
FAILED=0

cleanup() {
  killall RealtimeCap 2>/dev/null
  sleep 1
}
trap cleanup EXIT

say() { printf '%s\n' "$*"; }

# ---------- 备份 ----------
cleanup
mkdir -p "$(dirname "$STYLE")"
[ -f "$STYLE" ] && cp "$STYLE" "$TMP/style.json.bak"
defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
say "备份: $TMP"
# 验收只测设置,不需要真的开始采集(避免多一次系统音频授权弹窗)
defaults delete "$DOMAIN" RTCAP_AUTOSTART 2>/dev/null

# ---------- A 写入 ----------
say ""
say "== A 写入路径(设置窗口未打开) =="
defaults write "$DOMAIN" translationMode -string online
# B-4：验证页复核模型 Picker 持久化键（默认 auto；这里设 same-as-translation 验重启后仍生效）
defaults write "$DOMAIN" processReviewModel -string same-as-translation
# 2026-12-27：sourceLocale / targetLocale 在共享测试域里可能被别的测试改过（实测被改成 zh-CN / en）→
# 显式预置成期望值，保证下面的 settingsdump 断言可复现（结尾的 defaults import 会还原备份）。
defaults write "$DOMAIN" sourceLocale -string en-US
defaults write "$DOMAIN" targetLocale -string zh-Hans
defaults write "$DOMAIN" RTCAP_SETTINGSWRITE -bool YES
: > "$LOG"
open "$APP"
for _ in $(seq 1 30); do
  grep -q "settingswrite: style.json" "$LOG" 2>/dev/null && break
  sleep 1
done
grep "settingswrite:" "$LOG" | tail -2

if grep -q "settingswrite: style.json 落盘=true" "$LOG"; then
  say "  [PASS] 写盘发生(不依赖设置窗口)"
else
  say "  [FAIL] 写盘没发生"; FAILED=1
fi

# 文件侧独立核对,不看 App 的结论
if /usr/bin/python3 - "$STYLE" <<'PY'
import json,sys
p=sys.argv[1]
d=json.load(open(p))["style"]
ok = (d["size"]["fontSize"]==41 and d["font"]["family"]=="STKaiti"
      and d["position"]["anchor"]=="topLeft"
      and d["showTarget"] is False and d["showSource"] is True)
sys.exit(0 if ok else 1)
PY
then say "  [PASS] style.json 内容已更新(fontSize=41 / STKaiti / topLeft / 显示译文 off + 原文 on)"
else say "  [FAIL] style.json 内容未更新"; FAILED=1; fi

for kv in "clickThrough 0" "alwaysOnTop 0" "speechEnabled 0" "speechRate 0.61" "speechVolume 0.42"; do
  set -- $kv
  got=$(defaults read "$DOMAIN" "$1" 2>/dev/null)
  if /usr/bin/python3 -c "import sys; sys.exit(0 if abs(float('$got')-float('$2'))<1e-6 else 1)" 2>/dev/null; then
    say "  [PASS] $1 = $got"
  else
    say "  [FAIL] $1 = ${got:-<nil>}(期望 $2)"; FAILED=1
  fi
done

# B-4 复核模型 Picker 灰显条件（总开关/复核开关/运行中）静态门禁
if grep -q 'disabled(!proc.enabled || !proc.reviewEnabled || isRunning)' Sources/RTUI/VerifyPaneView.swift \
   && grep -q 'Picker("复核模型"' Sources/RTUI/VerifyPaneView.swift; then
  say "  [PASS] 设置 › 验证 › 复核模型 Picker 存在，且关闭总开关/复核开关/运行中灰显"
else
  say "  [FAIL] 复核模型 Picker 或灰显条件缺失"; FAILED=1
fi

# ---------- B 恢复 ----------
say ""
say "== B 重启后恢复(读内存里实际生效的设置) =="
cleanup
defaults delete "$DOMAIN" RTCAP_SETTINGSWRITE 2>/dev/null
defaults write "$DOMAIN" RTCAP_SETTINGSDUMP -bool YES
: > "$LOG"
open "$APP"
for _ in $(seq 1 25); do
  grep -q "settingsdump:" "$LOG" 2>/dev/null && break
  sleep 1
done
defaults delete "$DOMAIN" RTCAP_SETTINGSDUMP 2>/dev/null

/usr/bin/python3 - "$LOG" <<'PY' > "$TMP/check.txt"
import json,sys
line=[l for l in open(sys.argv[1],errors='replace') if 'settingsdump:' in l][-1]
d=json.loads(line.split('settingsdump:',1)[1].strip())
want={
 "opacity":0.47,"bgKind":"liquidGlass","cornerRadius":21,"fontFamily":"STKaiti","fontWeight":7,
 "sourceScale":0.62,"fontSize":41,"lineSpacing":9,"maxLines":4,
 # 两个显示开关故意设成相反值:都开就验不出"独立",都关则证明不了各自生效
 "showTarget":False,"showSource":True,
 "anchor":"topLeft","offsetX":0.38,"offsetY":0.62,"maxWidthRatio":0.66,
 "clickThrough":False,"alwaysOnTop":False,"speechEnabled":False,
 "speechRate":0.61,"speechVolume":0.42,"sourceLocale":"en-US","targetLocale":"zh-Hans",
 "translationMode":"online","processReviewModel":"same-as-translation",
 "presets":["验收预设A"],"presetIsCurrent":True,
}
bad=0
for k,v in want.items():
    got=d.get(k)
    ok = (abs(got-v)<1e-6) if isinstance(v,float) else (got==v)
    print(("  [PASS] " if ok else "  [FAIL] ")+f"{k} = {got}"+("" if ok else f" (期望 {v})"))
    bad += 0 if ok else 1
print(f"__BAD__={bad}")
PY
cat "$TMP/check.txt"
grep -q "__BAD__=0" "$TMP/check.txt" || FAILED=1

# ---------- C 还原 ----------
say ""
say "== C 还原测试前的配置 =="
cleanup
if [ -f "$TMP/style.json.bak" ]; then cp "$TMP/style.json.bak" "$STYLE"; fi
[ -f "$TMP/defaults.plist" ] && defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say "  已还原 $STYLE 与 $DOMAIN"

say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
