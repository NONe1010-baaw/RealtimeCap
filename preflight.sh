#!/bin/bash
# 改动预检:跑验收脚本,输出影响面汇总。
#
#   ./preflight.sh          快检(6 个核心脚本,约 1.5 分钟)
#   ./preflight.sh --full   全量(全部 verify-*.sh,约 5 分钟)
#
# 退出码 0 = 全部通过;非 0 = 有失败,按 docs/change-checklist.md 决定回退还是改断言。
set -u

cd "$(dirname "$0")" || exit 1
MODE="${1:---quick}"

QUICK=(verify-lines verify-hold verify-dup verify-queue verify-position verify-logfile)
FULL=()
for f in verify-*.sh; do
  FULL+=("${f%.sh}")
done

if [ "$MODE" = "--full" ]; then
  LIST=("${FULL[@]}")
  TITLE="全量(${#LIST[@]} 个脚本)"
else
  LIST=("${QUICK[@]}")
  TITLE="快检(${#LIST[@]} 个核心脚本)"
fi

echo "== 预检:$TITLE =="
echo
echo "-- 模块依赖门禁 --"
if ! ./scripts/check-imports.sh; then
  echo "结论:模块依赖违规,未进入验收脚本"
  exit 1
fi
echo

echo "-- 模型锁结构校验（总纲 §2 发布锁定清单） --"
if python3 scripts/verify-model-lock.py --no-local; then
  echo "  [PASS] models.lock.json 结构校验"
else
  echo "  [FAIL] models.lock.json 结构校验失败"
  exit 1
fi
echo

echo "-- 提示词资源校验（总纲 §5 资源化/版本化） --"
if python3 - <<'PYCHK'
import json, re, sys
from pathlib import Path
root = Path("Resources/prompts")
src = Path("Sources/RTTranslation/PromptLibrary.swift").read_text()
m = re.search(r'version\s*=\s*"([^"]+)"', src)
if not m:
    print("  [FAIL] PromptLibrary.version 缺失"); sys.exit(1)
ver = m.group(1)
params = json.loads((root / f"params-{ver}.json").read_text())
assert params.get("version") == ver, "params version mismatch"
required = ["translate-zh", "time-scope-zh", "translate-strict-zh", "translate-zh-other", "translate-other",
            "translate-strict-other", "translate-literal-zh", "translate-literal-other",
            "translate-literal-zh-other", "review-zh", "review-other"]
for base in required:
    f = root / f"{base}-{ver}.txt"
    assert f.is_file() and f.read_text().strip(), f"缺少/空模板 {f}"
print(f"  [PASS] 提示词版本 {ver}：{len(required)} 个模板 + params 一致")
PYCHK
then
  :
else
  echo "  [FAIL] 提示词资源校验失败"
  exit 1
fi
echo

echo "-- ASR 断句/静音门控 Python 单测 --"
ASR_PYTHON=python3
RUNTIME_PYTHON="$HOME/Library/Application Support/RealtimeCap/Runtime/python-3.12/python/bin/python3"
if ! python3 -c 'import numpy' >/dev/null 2>&1 && [ -x "$RUNTIME_PYTHON" ]; then
  ASR_PYTHON="$RUNTIME_PYTHON"
fi
if ( cd "$(dirname "$0")" && PYTHONPATH=Resources "$ASR_PYTHON" -m unittest discover -s Tests/Python > /tmp/preflight-python.log 2>&1 ); then
  echo "  [PASS] $(grep -E 'Ran [0-9]+ tests' /tmp/preflight-python.log | tail -1)"
else
  echo "  [FAIL] Python 单测失败，见 /tmp/preflight-python.log"
  tail -20 /tmp/preflight-python.log
  exit 1
fi
echo

PASS=0; FAIL=0; FAILED_LIST=()
printf "%-22s %-6s %-6s %-6s %s\n" "脚本" "结果" "通过" "失败" "耗时"
for s in "${LIST[@]}"; do
  [ -x "./$s.sh" ] || continue
  start=$(date +%s)
  ./"$s.sh" > "/tmp/preflight-$s.log" 2>&1
  code=$?
  elapsed=$(( $(date +%s) - start ))
  p=$(grep -c "\[PASS\]" "/tmp/preflight-$s.log" 2>/dev/null); p=${p:-0}
  f=$(grep -c "\[FAIL\]" "/tmp/preflight-$s.log" 2>/dev/null); f=${f:-0}
  if [ "$code" = 0 ]; then
    printf "%-22s %-6s %-6s %-6s %ss\n" "$s" "PASS" "$p" "$f" "$elapsed"
    PASS=$((PASS+1))
  else
    printf "%-22s %-6s %-6s %-6s %ss\n" "$s" "FAIL" "$p" "$f" "$elapsed"
    FAIL=$((FAIL+1)); FAILED_LIST+=("$s")
  fi
done

echo
if [ "$FAIL" = 0 ]; then
  echo "结论:全部通过($PASS 个脚本)"
  echo "仍需人工确认:采集链路、真机版面(宽高/底边零变化)、译文质量、连续重复"
else
  echo "结论:$FAIL 个脚本失败:${FAILED_LIST[*]}"
  echo "按 docs/change-checklist.md 判定:queue/dup/lines/logfile 失败 → 直接回退"
fi
[ "$FAIL" = 0 ] || exit 1
