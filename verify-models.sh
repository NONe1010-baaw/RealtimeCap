#!/bin/bash
# 本地模型的「手动管理」验收。
#
# 三件事必须分开取证,少一条都可能是"界面上写了、实际没做":
#   1 手动模式下 prepare() 真的在下载前就停下(探针走正式构造点,不靠界面文案自证)
#   2 设置页那颗开关能按、按了立刻落盘、再按能回来
#   3 缺模型时确实有可点的「下载」按钮(辅助功能接口按名字找,不靠屏幕坐标)
#
# 为什么不测"自动模式会真下载":那会往这台机器上装几十上百 MB 的包,
# 而且是不可逆的(系统不给第三方删模型)。自动模式只验开关的读取与回显。
#
# 用法: ./verify-models.sh
set -u

cd "$(dirname "$0")" || exit 1
APP="./build/RealtimeCap.app"
DOMAIN=com.realtimecap.desktop
LOG=/tmp/rtcap.log
TMP=$(mktemp -d /tmp/rtcap-model.XXXXXX)
FAILED=0
SPEECH_ASSETS="/System/Library/AssetsV2/com_apple_MobileAsset_UAF_Speech_AutomaticSpeechRecognition/purpose_auto"

say() { printf '%s\n' "$*"; }
# 用 -9:普通 killall 会让 App 在退出时把 cfprefsd 里的旧偏好写回去,
# 把紧接着 `defaults write` 的调试键**覆盖掉** —— 表现为"设了 RTCAP_OPENSETTINGS 却没开窗"。
cleanup() { killall -9 RealtimeCap 2>/dev/null; sleep 1; }
trap cleanup EXIT

# 写偏好并回读确认:被写回覆盖时当场看得见,不用等到界面不出来才猜。
setkey() { # $1=key $2=true|false
  defaults write "$DOMAIN" "$1" -bool "$2"
  local want=0
  [ "$2" = "true" ] && want=1
  local got
  got=$(defaults read "$DOMAIN" "$1" 2>/dev/null)
  [ "$got" = "$want" ] || say "  [WARN] 偏好 $1 写入后被覆盖(got=$got want=$want)"
}

cat > "$TMP/ax.swift" <<'SWIFT'
import ApplicationServices
import AppKit

func attr(_ e: AXUIElement, _ k: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil
}
struct Hit { let el: AXUIElement; let role: String; let value: String }

func collect(_ wantWindow: String, _ wantLabel: String) -> [Hit] {
    var hits: [Hit] = []
    func walk(_ e: AXUIElement, _ depth: Int, _ win: String) {
        guard depth < 9 else { return }
        let role = attr(e, kAXRoleAttribute) as? String ?? ""
        let desc = attr(e, kAXDescriptionAttribute) as? String ?? ""
        let title = attr(e, kAXTitleAttribute) as? String ?? ""
        let label = desc.isEmpty ? title : desc
        var w = win
        if role == "AXWindow" { w = title }
        if w == wantWindow && label == wantLabel {
            let v = attr(e, kAXValueAttribute).map { "\($0)" } ?? "-"
            hits.append(Hit(el: e, role: role, value: v))
        }
        if w == wantWindow, let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] {
            // macOS 27 的 SwiftUI Toggle：文字是同行的 AXStaticText(value)，开关是空标签的 AXCheckBox。
            let hasLabel = kids.contains { k in
                (attr(k, kAXRoleAttribute) as? String ?? "") == "AXStaticText"
                    && (attr(k, kAXValueAttribute) as? String ?? "") == wantLabel
            }
            if hasLabel, let ctl = kids.first(where: { k in
                let r = attr(k, kAXRoleAttribute) as? String ?? ""
                return r == "AXCheckBox" || r == "AXButton"
            }) {
                let r = attr(ctl, kAXRoleAttribute) as? String ?? ""
                let v = attr(ctl, kAXValueAttribute).map { "\($0)" } ?? "-"
                hits.append(Hit(el: ctl, role: r, value: v))
            }
        }
        if let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] {
            for k in kids { walk(k, depth + 1, w) }
        }
    }
    for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "com.realtimecap.desktop" {
        walk(AXUIElementCreateApplication(app.processIdentifier), 0, "-")
    }
    return hits
}

func dumpAll() {
    func walk(_ e: AXUIElement, _ depth: Int, _ win: String) {
        guard depth < 9 else { return }
        let role = attr(e, kAXRoleAttribute) as? String ?? ""
        let desc = attr(e, kAXDescriptionAttribute) as? String ?? ""
        let title = attr(e, kAXTitleAttribute) as? String ?? ""
        var w = win
        if role == "AXWindow" { w = title }
        let v = attr(e, kAXValueAttribute).map { "\($0)" } ?? ""
        if !desc.isEmpty || !title.isEmpty { print("[\(w)] \(role) desc=\(desc) title=\(title) value=\(v)") }
        if let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] {
            for k in kids { walk(k, depth + 1, w) }
        }
    }
    for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "com.realtimecap.desktop" {
        walk(AXUIElementCreateApplication(app.processIdentifier), 0, "-")
    }
}

let a = CommandLine.arguments
guard a.count >= 2 else { exit(2) }
switch a[1] {
case "locked":
    // 锁屏时 AX 会把窗口元素报成 AXApplication、size 报 illegal argument,
    // 看着像"窗口不存在"。这里先问清楚,免得把环境问题当成 App 的问题。
    let d = CGSessionCopyCurrentDictionary() as? [String: Any]
    print((d?["CGSSessionScreenIsLocked"] as? Int) == 1 ? "1" : "0")
case "dump":
    dumpAll()
case "exists":
    guard a.count >= 4 else { exit(2) }
    let hits = collect(a[2], a[3])
    print(hits.isEmpty ? "not-found" : "found")
    exit(hits.isEmpty ? 1 : 0)
case "press", "value":
    guard a.count >= 4 else { exit(2) }
    let hits = collect(a[2], a[3]).filter { $0.role == "AXButton" || $0.role == "AXCheckBox" }
    guard let h = hits.first else { print("not-found"); exit(1) }
    if a[1] == "value" { print(h.value); exit(0) }
    let err = AXUIElementPerformAction(h.el, kAXPressAction as CFString)
    print("press \(h.role) err=\(err.rawValue)")
    exit(err == .success ? 0 : 1)
default:
    exit(2)
}
SWIFT

if ! /usr/bin/swiftc -O "$TMP/ax.swift" -o "$TMP/ax" 2>"$TMP/cc.log"; then
  say "无法编译验收小工具:"; cat "$TMP/cc.log"; exit 1
fi
ax() { "$TMP/ax" "$@"; }
value() { defaults read "$DOMAIN" "$1" 2>/dev/null; }

check() { # $1=项 $2=期望 $3=实际
  if [ "$2" = "$3" ]; then say "  [PASS] $1 = $3"
  else say "  [FAIL] $1 期望 $2 实际 $3"; FAILED=1; fi
}

# ---------- 备份 ----------
cleanup
defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
ASSETS_BEFORE=$(ls -d "$SPEECH_ASSETS"/*.asset 2>/dev/null | wc -l | tr -d ' ')
say "备份: $TMP   识别资产目录当前 $ASSETS_BEFORE 个包"
for k in RTCAP_AUTOSTART RTCAP_SETTINGSDUMP RTCAP_DEMO RTCAP_MODELPROBE RTCAP_MODELPOLICY \
         RTCAP_OPENSETTINGS RTCAP_SETTINGSTEST RTCAP_DISPLAYPROBE RTCAP_SETTINGSWRITE; do
  defaults delete "$DOMAIN" "$k" 2>/dev/null
done
defaults write "$DOMAIN" speechVolume -float 0

# ---------- A 手动模式:prepare 在下载前就停 ----------
say ""
say "== A 手动管理拦住了下载(ja-JP 未装,走正式构造点)=="
setkey autoInstallModels false
setkey RTCAP_MODELPOLICY true
: > "$LOG"
open "$APP"
for _ in $(seq 1 20); do
  grep -q "modelpolicy:" "$LOG" 2>/dev/null && break
  sleep 1
done
sleep 2
POLICY=$(grep "modelpolicy:" "$LOG" 2>/dev/null | tail -3)
echo "$POLICY" | sed 's/^/    /'
echo "$POLICY" | grep -q "manual=stopped manual_flag=1" \
  && say "  [PASS] A1 缺模型时按手动停下(没装也没下)" \
  || { say "  [FAIL] A1 手动模式没有在 prepare 阶段停下"; FAILED=1; }
grep -q "正在下载语音模型" "$LOG" \
  && { say "  [FAIL] A2 日志里出现了「正在下载语音模型」"; FAILED=1; } \
  || say "  [PASS] A2 全程没有触发下载"
ASSETS_AFTER=$(ls -d "$SPEECH_ASSETS"/*.asset 2>/dev/null | wc -l | tr -d ' ')
check "A3 磁盘上识别包数量没变" "$ASSETS_BEFORE" "$ASSETS_AFTER"

# ---------- B 设置页那颗开关 ----------
say ""
say "== B 设置页「自动安装系统语音资产」= 同一份存储 =="
LOCKED=$(ax locked 2>/dev/null)
if [ "$LOCKED" = "1" ]; then
  say "  [SKIP] 屏幕已锁:锁屏时 AX 把窗口报成 AXApplication、size 报非法参数,"
  say "         任何 UI 断言都会假失败。解锁后重跑本脚本即可补上 B / C 两段。"
else
cleanup
defaults delete "$DOMAIN" RTCAP_MODELPOLICY 2>/dev/null
setkey autoInstallModels false
setkey RTCAP_OPENSETTINGS true
# 「自动安装系统语音资产」开关只在「兜底识别 = 系统 SpeechTranscriber」时出现。
defaults write "$DOMAIN" asrFallbackModel -string system
defaults write "$DOMAIN" runMode -string fallback_only
# 设置窗口按分段(通用 / 字幕 / 语音 / 模型)切换,模型相关控件在「模型」段。
defaults write "$DOMAIN" settingsPane -string models
: > "$LOG"
open "$APP"
for _ in $(seq 1 25); do
  ax value 设置 自动安装系统语音资产 >/dev/null 2>&1 && break
  sleep 1
done
if ax value 设置 自动安装系统语音资产 | grep -q not-found; then
  say ""
  say "找不到「自动安装系统语音资产」开关。若界面明明开着,多半是没给终端/WorkBuddy"
  say "「辅助功能」权限。当前无障碍树:"
  ax dump | head -40
  exit 1
fi
check "B1 存储 autoInstallModels" 0 "$(value autoInstallModels)"
check "B2 设置页开关回显" 0 "$(ax value 设置 自动安装系统语音资产)"

ax press 设置 自动安装系统语音资产 >/dev/null; sleep 1
check "B3 按一下 → 存储" 1 "$(value autoInstallModels)"
check "B4 按一下 → 开关自身" 1 "$(ax value 设置 自动安装系统语音资产)"

ax press 设置 自动安装系统语音资产 >/dev/null; sleep 1
check "B5 再按 → 存储" 0 "$(value autoInstallModels)"
check "B6 再按 → 开关自身" 0 "$(ax value 设置 自动安装系统语音资产)"
fi

# ---------- C 缺模型时有可点的下载按钮 ----------
say ""
say "== C 缺模型 → 有「下载」按钮(ja-JP 未装) =="
if [ "$LOCKED" = "1" ]; then
  say "  [SKIP] 屏幕已锁,锁屏下读不到控件树"
else
cleanup
defaults write "$DOMAIN" sourceLocale "ja-JP"
setkey RTCAP_OPENSETTINGS true
# 设置窗口按分段(通用 / 字幕 / 语音 / 模型)切换,模型相关控件在「模型」段。
defaults write "$DOMAIN" settingsPane -string models
: > "$LOG"
open "$APP"
for _ in $(seq 1 25); do
  ax exists 设置 下载系统语音资产 >/dev/null 2>&1 && break
  sleep 1
done
if [ "$(ax exists 设置 下载系统语音资产)" = "found" ]; then
  say "  [PASS] C1 语音识别那一行有「下载」按钮"
else
  say "  [FAIL] C1 找不到「下载系统语音资产」按钮"; ax dump | grep -i "下载\|模型" | head -20; FAILED=1
fi
fi

# ---------- D 重启后仍然记得 ----------
say ""
say "== D 重启后仍是手动 =="
cleanup
defaults delete "$DOMAIN" RTCAP_OPENSETTINGS 2>/dev/null
defaults delete "$DOMAIN" sourceLocale 2>/dev/null
setkey autoInstallModels false
setkey RTCAP_SETTINGSDUMP true
: > "$LOG"
open "$APP"
for _ in $(seq 1 25); do
  grep -q "settingsdump:" "$LOG" 2>/dev/null && break
  sleep 1
done
DUMP=$(grep "settingsdump:" "$LOG" | tail -1)
if [ -n "$DUMP" ]; then
  echo "$DUMP" | /usr/bin/python3 -c '
import sys, json
d = json.loads(sys.stdin.read().split("settingsdump:", 1)[1].strip())
print("  dump: autoInstallModels=%s" % d["autoInstallModels"])
sys.exit(0 if d["autoInstallModels"] is False else 1)
' && say "  [PASS] D1 重启后内存值仍是手动" \
  || { say "  [FAIL] D1 重启后没记住"; FAILED=1; }
else
  say "  [FAIL] D1 没拿到 settingsdump"; FAILED=1
fi

# ---------- 还原 ----------
cleanup
defaults delete "$DOMAIN" RTCAP_SETTINGSDUMP 2>/dev/null
defaults delete "$DOMAIN" RTCAP_MODELPOLICY 2>/dev/null
defaults delete "$DOMAIN" RTCAP_OPENSETTINGS 2>/dev/null
defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say ""
say "已还原设置。备份: $TMP"
[ "$FAILED" -eq 0 ] && say "结果:全部通过" || say "结果:有失败项"
exit "$FAILED"
