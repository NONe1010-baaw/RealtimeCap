#!/bin/bash
# 模块依赖门禁（阶段 4）：每个 SwiftPM target 只能 import 允许的内部模块。
# 允许表与 Package.swift 的 dependencies 一一对应；另外强制两条硬规则：
#   1) 只有 RTCapApp 能 import RTCapApp
#   2) 只有 RTProbes / RTUI / RTCapApp 能 import RTProbes
# 退出码 0 = 通过。
set -u
cd "$(dirname "$0")/.." || exit 1

MODULES="RTCore RTModel RTModels RTASR RTTranslation RTStyle RTVerify RTPipeline RTUI RTProbes RTCapApp"
allow_for() {
  case "$1" in
    RTCore)        echo "" ;;
    RTModel)       echo "" ;;
    RTModels)      echo "RTModel RTCore" ;;
    RTASR)         echo "RTModel RTCore" ;;
    RTTranslation) echo "RTModel RTCore" ;;
    RTStyle)       echo "RTModel" ;;
    RTVerify)      echo "RTModel RTASR RTTranslation RTCore" ;;
    RTPipeline)    echo "RTModel RTModels RTASR RTTranslation RTVerify RTStyle RTCore" ;;
    RTUI)          echo "RTModel RTModels RTStyle RTVerify RTPipeline RTTranslation RTCore" ;;
    RTProbes)      echo "RTModel RTModels RTASR RTTranslation RTStyle RTVerify RTPipeline RTUI RTCore" ;;
    RTCapApp)      echo "RTModel RTModels RTASR RTTranslation RTStyle RTVerify RTPipeline RTUI RTProbes RTCore" ;;
    rtcap)         echo "RTCore" ;;
    *)             echo "" ;;
  esac
}

FAIL=0
for dir in Sources/*/; do
  target=$(basename "$dir")
  allowed=" $(allow_for "$target") "
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    while IFS= read -r mod; do
      [ -n "$mod" ] || continue
      case " $MODULES " in *" $mod "*) ;; *) continue ;; esac
      if [ "$mod" = "$target" ]; then continue; fi
      if [ "$mod" = "RTCapApp" ] && [ "$target" != "RTCapApp" ]; then
        echo "  [FAIL] $f: 只有 RTCapApp 能 import RTCapApp"; FAIL=1; continue
      fi
      if [ "$mod" = "RTProbes" ] && [ "$target" != "RTProbes" ] && [ "$target" != "RTUI" ] && [ "$target" != "RTCapApp" ]; then
        echo "  [FAIL] $f: 只有 RTProbes/RTUI/RTCapApp 能 import RTProbes"; FAIL=1; continue
      fi
      case "$allowed" in
        *" $mod "*) ;;
        *) echo "  [FAIL] $f: target $target 不允许 import $mod（允许:$allowed）"; FAIL=1 ;;
      esac
    done < <(sed -nE 's/^[[:space:]]*(@testable[[:space:]]+)?import[[:space:]]+((struct|class|enum|func|protocol|var|let|typealias)[[:space:]]+)?([A-Za-z0-9_]+).*/\4/p' "$f")
  done < <(find "$dir" -name '*.swift' | sort)
done

if [ "$FAIL" = 0 ]; then
  echo "  [PASS] 模块依赖符合允许表（$(find Sources -name '*.swift' | wc -l | tr -d ' ') 个 Swift 文件）"
  exit 0
else
  exit 1
fi
