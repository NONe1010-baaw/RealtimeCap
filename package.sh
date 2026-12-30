#!/bin/bash
# 打交付件:编译 → 组装 → 校验 → zip + dmg
#
# 约定:**交付件不带模型**。识别与翻译的模型都是系统资产(Apple 端侧),
# 由 App 里的「本地模型」段按需下载,进了 bundle 反而会让包大一倍以上、
# 还绕不过系统的语言对校验。这里做了硬校验:发现模型文件直接失败,
# 免得以后有人顺手把模型目录拷进 Resources。
set -euo pipefail

cd "$(dirname "$0")"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
MINOS=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" Resources/Info.plist)
APP="build/RealtimeCap.app"
NAME="实时翻译"
DIST="releases"
STAGE="$DIST/.stage"

say() { echo "$@"; }

# ---------- 1 编译 ----------
./build.sh

ARCH=$(lipo -archs "$APP/Contents/MacOS/RealtimeCap")
say ""
say "▸ 版本 $VERSION  架构 $ARCH  最低系统 macOS $MINOS"

# ---------- 2 校验:不带模型 ----------
say ""
say "▸ 校验:成品里不该有模型"
MODELS=$(find "$APP" \( -name "*.mlmodel" -o -name "*.mlmodelc" -o -name "*.gguf" \
        -o -name "*.bin" -o -name "*.assets" -o -name "*.coremldata" \) -print 2>/dev/null || true)
if [ -n "$MODELS" ]; then
  say "  [FAIL] 发现模型文件,拒绝打包:"
  echo "$MODELS" | sed 's/^/    /'
  exit 1
fi

# 除可执行文件与图标外,任何超过 512KB 的载荷都值得怀疑(模型通常几十 MB 起)。
# 图标是唯一允许的大件:1024 那档渐变 PNG 压不下去,但它有明确出处(icon.swift 生成)。
BIG=$(find "$APP" -type f -size +512k \
      ! -path "*/MacOS/RealtimeCap" \
      ! -path "*/Resources/AppIcon.icns" -print 2>/dev/null || true)
if [ -n "$BIG" ]; then
  say "  [FAIL] 发现可疑大文件:"
  echo "$BIG" | sed 's/^/    /'
  exit 1
fi
say "  [PASS] 无模型文件、无大体积载荷"

# 外部依赖只允许系统框架
NONSYS=$(otool -L "$APP/Contents/MacOS/RealtimeCap" \
         | tail -n +2 | awk '{print $1}' \
         | grep -v '^/System/Library/' | grep -v '^/usr/lib/' || true)
if [ -n "$NONSYS" ]; then
  say "  [FAIL] 存在非系统动态库依赖(用户机器上会启动失败):"
  echo "$NONSYS" | sed 's/^/    /'
  exit 1
fi
say "  [PASS] 只依赖系统框架,可直接拷到别的 Mac"

# ---------- 3 组装暂存 ----------
mkdir -p "$DIST"
rm -rf "$STAGE"
mkdir -p "$STAGE"
# 交付件用中文名:双击后 Finder/Dock 显示的就是「实时翻译」。
# bundle 内部的可执行文件名保持 ASCII(CFBundleExecutable=RealtimeCap),
# 改它没有收益,反而要同步改 Package.swift 的产物名。
DIST_APP="$STAGE/$NAME.app"
ditto "$APP" "$DIST_APP"
xattr -cr "$DIST_APP"

if [ ! -f "$DIST_APP/Contents/Resources/AppIcon.icns" ]; then
  say "  [FAIL] bundle 里没有 AppIcon.icns,图标不会显示"
  exit 1
fi
say "  [PASS] 图标已打包 ($(du -h "$DIST_APP/Contents/Resources/AppIcon.icns" | awk '{print $1}'))"

cat > "$STAGE/首次运行说明.txt" <<TXT
实时翻译 $VERSION ($ARCH)

系统要求:macOS $MINOS 或更高

本包不含任何模型文件（识别模型、翻译模型和运行时都不随 DMG 打包）。
  首次使用请打开 App：
  1) 在「模型管理 › 运行时」点「一键安装运行时（Python + llama.cpp）」，或在首次启动页点同名按钮；
     App 会自动下载并安装 Python 3.12（mlx_qwen3_asr + sherpa_onnx）与 llama-server 到
     ~/Library/Application Support/RealtimeCap/Runtime/，无需命令行。
  2) 在「模型管理 › 获取模型」里安装模型包（标准包 / 高精度包 / 标准包自由版 / 高精度包自由版可选）；
     模型默认保存在 ~/Library/Application Support/RealtimeCap/Models/，装好之后完全离线可用。

首次打开如果被系统拦住:
  右键 → 打开,或在终端执行
    xattr -dr com.apple.quarantine "/Applications/实时翻译.app"

第一次点「开始」会请求两项权限(读取系统音频、语音识别),请点允许。
本 App 用 ad-hoc 签名,重新编译后系统会再问一次,属正常现象。
TXT

codesign --verify --deep --strict --verbose=2 "$DIST_APP" 2>&1 | sed 's/^/  /'
say "  [PASS] 签名自校验通过"

# ---------- 4 出包 ----------
ZIP="$DIST/$NAME-$VERSION-$ARCH.zip"
DMG="$DIST/$NAME-$VERSION-$ARCH.dmg"

ditto -c -k --sequesterRsrc --keepParent "$DIST_APP" "$ZIP"

ln -s /Applications "$STAGE/Applications"   # dmg 里可直接拖进「应用程序」
hdiutil create -quiet -volname "$NAME $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG"

rm -rf "$STAGE"   # 暂存区只是给 dmg 用的中间物,留着只会让 releases 看起来有两个 App

say ""
say "▸ 产物"
for f in "$ZIP" "$DMG"; do
  printf "  %-42s %s\n" "$(basename "$f")" "$(du -h "$f" | awk '{print $1}')"
done
printf "  %-42s %s\n" "$NAME.app (未压缩)" "$(du -sh "$APP" | awk '{print $1}')"
