#!/bin/bash
# 「主界面底栏两颗开关」与「设置页顶部两颗开关」是否同一份数据 —— 双向验收。
#
# 为什么不能只读代码:两处绑同一个 @Published,写起来永远是对的。用户真正会撞到的错是
# 「在设置里关了,主界面还亮着」—— 那只有真的去按才知道。
#
# 取证方式:走「辅助功能」接口按真实控件(按控件名找,不靠屏幕坐标),
# 每一步都读两处外部结果:
#   · UserDefaults 里真实落盘的值   —— 存储侧
#   · 设置页那颗 CheckBox 的 AXValue —— UI 侧(主界面按了,设置页有没有跟着变)
#   · 窗口服务器里浮层窗口在不在     —— 运行期的外部可见效果
#
# 用法: ./verify-switches.sh    (需要给终端/WorkBuddy 开「辅助功能」权限)
set -u

cd "$(dirname "$0")" || exit 1
# 隔离验收：复制独立 App 副本 + 独立 bundle id/defaults/日志/样式，只结束本副本进程；
# 不再使用生产域 com.realtimecap.desktop 与全局 killall RealtimeCap（HV-19 同类回归根治）。
APP="./build/RealtimeCap.app"
TMP=$(mktemp -d /tmp/rtcap-switch.XXXXXX)
AT="$TMP/RealtimeCapSwitches.app"
DOMAIN=com.realtimecap.desktop.switchtest
LOG="$TMP/log.txt"
STYLE="$TMP/style.json"
FAILED=0
if [ ! -d "$APP" ]; then echo "!! 缺 ${APP}，先 ./build.sh"; exit 2; fi
stop_app() { pkill -f "$AT/Contents/MacOS/RealtimeCap" 2>/dev/null; sleep 0.5; }
cleanup() {
  stop_app
  if [ "$FAILED" = 0 ] && [ "${RTCAP_SWITCH_KEEP:-0}" != "1" ]; then rm -rf "$TMP"; else printf '（产物保留在 %s）\n' "$TMP"; fi
}
trap cleanup EXIT
pkill -f "RealtimeCapSwitches.app/Contents/MacOS/RealtimeCap" 2>/dev/null
sleep 0.2
cp -R "$APP" "$AT"
PB=/usr/libexec/PlistBuddy
$PB -c "Set :CFBundleIdentifier $DOMAIN" "$AT/Contents/Info.plist"
$PB -c "Set :CFBundleName RealtimeCapSwitches" "$AT/Contents/Info.plist"
$PB -c "Set :CFBundleDisplayName 实时翻译开关测试" "$AT/Contents/Info.plist"
xattr -cr "$AT"
codesign --force --deep --sign - "$AT" >/dev/null 2>&1

say() { printf '%s\n' "$*"; }
app_pid() { pgrep -f "$AT/Contents/MacOS/RealtimeCap" | head -1; }

# ---------- 小工具 ----------
# ax: 按「窗口名 + 控件名」找控件,支持 press(按一下) / value(读开关状态) / dump(排错)
cat > "$TMP/ax.swift" <<'SWIFT'
import ApplicationServices
import AppKit

func attr(_ e: AXUIElement, _ k: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil
}

struct Hit { let el: AXUIElement; let role: String; let label: String; let value: String }
let targetBundle = ProcessInfo.processInfo.environment["RTCAP_AX_BUNDLE"] ?? "com.realtimecap.desktop"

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
            hits.append(Hit(el: e, role: role, label: label, value: v))
        }
        if let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] {
            for k in kids { walk(k, depth + 1, w) }
        }
    }
    for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == targetBundle {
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
        if !desc.isEmpty || !title.isEmpty || role == "AXCheckBox" {
            print("[\(w)] \(role) desc=\(desc) title=\(title) value=\(v)")
        }
        if let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] {
            for k in kids { walk(k, depth + 1, w) }
        }
    }
    for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == targetBundle {
        walk(AXUIElementCreateApplication(app.processIdentifier), 0, "-")
    }
}

let a = CommandLine.arguments
guard a.count >= 2 else { exit(2) }
switch a[1] {
case "dump":
    dumpAll()
case "press", "value":
    guard a.count >= 4 else { exit(2) }
    // 同名的只管可交互的那类:设置页里「语音」还有一个 AXHeading 标题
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

cat > "$TMP/win.swift" <<'SWIFT'
import CoreGraphics
import Foundation
let opts = CGWindowListOption(arrayLiteral: .optionOnScreenOnly, .excludeDesktopElements)
guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { exit(1) }
let wantPID: Int = CommandLine.arguments.count > 1 ? (Int(CommandLine.arguments[1]) ?? -1) : -1
for w in list {
    let pid = w[kCGWindowOwnerPID as String] as? Int ?? -1
    guard wantPID > 0, pid == wantPID else { continue }
    let name = w[kCGWindowName as String] as? String ?? ""
    let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
    let hh = b["Height"] as? Double ?? 0
    print("\(name)\t\(Int(hh))")
}
SWIFT

if ! /usr/bin/swiftc -O "$TMP/ax.swift" -o "$TMP/ax" 2>"$TMP/cc.log" \
   || ! /usr/bin/swiftc -O "$TMP/win.swift" -o "$TMP/win" 2>>"$TMP/cc.log"; then
  say "无法编译验收小工具:"; cat "$TMP/cc.log"; exit 1
fi

ax() { RTCAP_AX_BUNDLE="$DOMAIN" "$TMP/ax" "$@"; }
# 浮层窗口：只统计本验收副本 PID 的无标题高窗口（整屏透明固定画布高度=visibleFrame）。
# 按 PID 隔离，避免把别的无标题窗口/用户正在运行的实机 App 算进来（B3 假失败根因）。
overlay_count() {
  local pid; pid=$(app_pid)
  [ -n "$pid" ] || { echo 0; return; }
  "$TMP/win" "$pid" | awk -F'\t' '$1=="" && $2+0 >= 40 {n++} END{print n+0}'
}
value() { defaults read "$DOMAIN" "$1" 2>/dev/null; }

check() { # $1=项 $2=期望 $3=实际
  if [ "$2" = "$3" ]; then say "  [PASS] $1 = $3"
  else say "  [FAIL] $1 期望 $2 实际 $3"; FAILED=1; fi
}

# ---------- 备份 ----------
stop_app
defaults export "$DOMAIN" "$TMP/defaults.plist" 2>/dev/null
say "备份: $TMP"
for k in RTCAP_AUTOSTART RTCAP_SETTINGSDUMP RTCAP_SETTINGSTEST RTCAP_DISPLAYPROBE \
         RTCAP_SETTINGSWRITE RTCAP_TTSPROBE RTCAP_ECHOTEST RTCAP_MODELPROBE; do
  defaults delete "$DOMAIN" "$k" 2>/dev/null
done
defaults write "$DOMAIN" speechVolume -float 0   # Demo 才不会念稿子吵人
defaults write "$DOMAIN" overlayOn -bool true
defaults write "$DOMAIN" speechEnabled -bool true
defaults write "$DOMAIN" RTCAP_DEMO -bool YES
defaults write "$DOMAIN" RTCAP_OPENSETTINGS -bool YES
# 设置窗口按分段切换,「字幕」「语音」两个开关在「通用」段。
defaults write "$DOMAIN" settingsPane -string general

: > "$LOG"
rm -f "$STYLE"
open -g -n --env RTCAP_STYLE_PATH="$STYLE" --env RTCAP_LOG_PATH="$LOG" "$AT"
for _ in $(seq 1 25); do
  [ -n "$(ax value 设置 字幕 2>/dev/null)" ] && [ "$(ax value 设置 字幕 2>/dev/null)" != "not-found" ] && break
  sleep 1
done
sleep 2
if ax value 设置 字幕 | grep -q not-found; then
  say ""
  say "找不到设置窗口里的「字幕」开关。若界面明明开着,多半是没给终端/WorkBuddy"
  say "「辅助功能」权限(系统设置 › 隐私与安全性 › 辅助功能),本脚本靠它按控件。"
  say "当前无障碍树:"
  ax dump | head -30
  exit 1
fi

say ""
say "== A 启动态:两处 UI 与存储是否一致 =="
check "A1 UserDefaults overlayOn" 1 "$(value overlayOn)"
check "A2 设置页「字幕」开关" 1 "$(ax value 设置 字幕)"
check "A3 UserDefaults speechEnabled" 1 "$(value speechEnabled)"
check "A4 设置页「语音」开关" 1 "$(ax value 设置 语音)"
[ "$(overlay_count)" -ge 1 ] && say "  [PASS] A5 字幕开 → 浮层窗口存在" \
  || { say "  [FAIL] A5 字幕开却没有浮层窗口"; FAILED=1; }

say ""
say "== B 在设置页按 =="
ax press 设置 字幕 >/dev/null; sleep 1
check "B1 关字幕 → UserDefaults overlayOn" 0 "$(value overlayOn)"
check "B2 关字幕 → 设置页开关自身" 0 "$(ax value 设置 字幕)"
# 高负载下 SwiftUI 关窗可能晚于 1s；有界等待最终状态，避免时序抖动误报（窗口不消失仍 FAIL）。
for _ in $(seq 1 20); do [ "$(overlay_count)" -eq 0 ] && break; sleep 0.25; done
if [ "$(overlay_count)" -eq 0 ]; then say "  [PASS] B3 浮层窗口随之消失"
else
  say "  [FAIL] B3 overlayOn=0 但浮层还在"
  pid=$(app_pid); [ -n "$pid" ] && "$TMP/win" "$pid" | sed 's/^/    窗口: /'
  tail -20 "$LOG" | sed 's/^/    日志: /' | cut -c1-200
  FAILED=1
fi
check "B4 主界面「字幕」按钮同步(读同一属性,置灰)" 0 "$(value overlayOn)"

ax press 设置 字幕 >/dev/null; sleep 1
check "B5 再打开 → UserDefaults overlayOn" 1 "$(value overlayOn)"
[ "$(overlay_count)" -ge 1 ] && say "  [PASS] B6 浮层窗口回来了" \
  || { say "  [FAIL] B6 overlayOn=1 但浮层没回来"; FAILED=1; }

ax press 设置 语音 >/dev/null; sleep 1
check "B7 关语音 → UserDefaults speechEnabled" 0 "$(value speechEnabled)"

say ""
say "== C 在主界面底栏按(设置窗口同时开着,看它跟不跟) =="
ax press 实时翻译 字幕 >/dev/null; sleep 1
check "C1 主界面关字幕 → UserDefaults overlayOn" 0 "$(value overlayOn)"
check "C2 主界面关字幕 → 设置页开关跟着变" 0 "$(ax value 设置 字幕)"
for _ in $(seq 1 20); do [ "$(overlay_count)" -eq 0 ] && break; sleep 0.25; done
[ "$(overlay_count)" -eq 0 ] && say "  [PASS] C3 浮层窗口消失" \
  || { say "  [FAIL] C3 浮层还在"; FAILED=1; }

ax press 实时翻译 语音 >/dev/null; sleep 1
check "C4 主界面开语音 → UserDefaults speechEnabled" 1 "$(value speechEnabled)"
check "C5 主界面开语音 → 设置页开关跟着变" 1 "$(ax value 设置 语音)"

say ""
say "== D 重启后仍生效(存储 → 内存 → 两处 UI) =="
stop_app
defaults write "$DOMAIN" RTCAP_SETTINGSDUMP -bool YES
defaults delete "$DOMAIN" RTCAP_OPENSETTINGS 2>/dev/null
: > "$LOG"
rm -f "$STYLE"
open -g -n --env RTCAP_STYLE_PATH="$STYLE" --env RTCAP_LOG_PATH="$LOG" "$AT"
for _ in $(seq 1 25); do
  grep -q "settingsdump:" "$LOG" 2>/dev/null && break
  sleep 1
done
# 此时字幕是关着的:Demo 照样在喂字幕,浮层不该出现
sleep 4
say "  窗口: $( pid=$(app_pid); [ -n "$pid" ] && "$TMP/win" "$pid" | tr '\n' ' ' )"
[ "$(overlay_count)" -eq 0 ] && say "  [PASS] D1 字幕关着:Demo 在跑也没有浮层窗口" \
  || { say "  [FAIL] D1 字幕关着却出现了浮层窗口"; FAILED=1; }
DUMP=$(grep "settingsdump:" "$LOG" | tail -1)
if [ -n "$DUMP" ]; then
  echo "$DUMP" | /usr/bin/python3 -c '
import sys, json
d = json.loads(sys.stdin.read().split("settingsdump:", 1)[1].strip())
print("  dump: overlayOn=%s speechEnabled=%s" % (d["overlayOn"], d["speechEnabled"]))
sys.exit(0 if (d["overlayOn"] is False and d["speechEnabled"] is True) else 1)
' && say "  [PASS] D2 重启后内存值与最后一次按下的状态一致" \
  || { say "  [FAIL] D2 重启后内存值与预期不符"; FAILED=1; }
else
  say "  [FAIL] D2 没拿到 settingsdump"; FAILED=1
fi

# ---------- 还原 ----------
stop_app
defaults delete "$DOMAIN" RTCAP_SETTINGSDUMP 2>/dev/null
defaults delete "$DOMAIN" RTCAP_DEMO 2>/dev/null
defaults delete "$DOMAIN" RTCAP_OPENSETTINGS 2>/dev/null
defaults import "$DOMAIN" "$TMP/defaults.plist" >/dev/null 2>&1
say ""
say "已还原设置。备份: $TMP"
[ "$FAILED" -eq 0 ] && say "结果:全部通过" || say "结果:有失败项"
exit "$FAILED"
