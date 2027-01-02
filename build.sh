#!/bin/bash
# 打包为可运行的 .app
# 本机只有 Command Line Tools,没有 Xcode,因此手动组装 bundle。
set -euo pipefail

cd "$(dirname "$0")"

APP="build/RealtimeCap.app"
BIN=".build/release/RealtimeCap"

echo "▸ 编译"
/usr/bin/swift build -c release --disable-sandbox -debug-info-format none

echo "▸ 组装 bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/RealtimeCap"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# 图标由 icon.swift 生成(见该文件头的设计说明),已签入 Resources
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# 本地识别桥(2026-12-27): Swift 侧 LocalASR.swift 起 Python 子进程跑它
cp Resources/asr_bridge.py "$APP/Contents/Resources/asr_bridge.py"
# 断句模块(2026-12-27): 从 asr_bridge.py 拆出的独立文件, 桥会 import 它
cp Resources/asr_sentence_cutter.py "$APP/Contents/Resources/asr_sentence_cutter.py"
cp Resources/asr_turns.py "$APP/Contents/Resources/asr_turns.py"
cp Resources/asr_audio_timeline.py "$APP/Contents/Resources/asr_audio_timeline.py"
# 提示词与调用参数（总纲 §5：版本化资源，不写死在代码字符串里）
rm -rf "$APP/Contents/Resources/prompts"
cp -R Resources/prompts "$APP/Contents/Resources/prompts"
# 模型下载链接配置（不把链接写死在程序里）
cp Resources/models_link.json "$APP/Contents/Resources/models_link.json"
# 本机模型测速固定音频样本（2026-12-30 自动推荐）
rm -rf "$APP/Contents/Resources/benchmark"
cp -R Resources/benchmark "$APP/Contents/Resources/benchmark"

# 设置页预览照片(如已生成/提供)
if [ -f Resources/preview-landscape.jpeg ]; then
  cp Resources/preview-landscape.jpeg "$APP/Contents/Resources/preview-landscape.jpeg"
fi

# 签名前必须清扩展属性。
# 仓库拷到桌面/下载目录、或从 zip 解压后,文件会带上 com.apple.FinderInfo /
# com.apple.provenance / 资源分支,codesign 会直接拒绝:
#   "resource fork, Finder information, or similar detritus not allowed"
# 在原始工作目录里构建是过的,换个位置才炸 —— 这里统一清掉,不依赖目录位置。
xattr -cr "$APP"

echo "▸ 签名 (ad-hoc)"
# TCC 权限需要稳定的签名标识;ad-hoc 足够本地运行
# 优先用固定的自签名证书("RealtimeCap Dev")。
# ad-hoc 签名(codesign -s -)的 designated requirement 是 cdhash,每次重编都变,
# 系统就当成另一个 App,TCC 权限要重新给一遍。用证书签名后 requirement 变成
# "identifier + certificate leaf",重编不变,权限只授权一次。
SIGN_ID="RealtimeCap Dev"
if ! security find-certificate -c "$SIGN_ID" >/dev/null 2>&1; then
  SIGN_ID="-"   # 没有证书时回退 ad-hoc
fi
echo "▸ 签名身份: $SIGN_ID"
if ! codesign --force --deep --sign "$SIGN_ID" "$APP" 2>&1 | tail -2; then
  echo "  [FAIL] 签名失败。若提示 resource fork / Finder information,说明扩展属性没清干净:"
  echo "         xattr -cr \"$APP\" 后重试"
  exit 1
fi

echo "▸ 完成: $APP"
codesign -dv "$APP" 2>&1 | head -4
