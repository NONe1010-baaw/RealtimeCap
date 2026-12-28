#!/bin/bash
# HV-32《重复语音不输出-根因分析与根治方案》验收：
# 1) Python 断句器实例语义契约（口语/歌词/停顿/变体/EOF）
# 2) Swift RepeatUtteranceTests（协调器/车道/历史 mark/静音 60 秒回放/旧带标对象）
# 3) 真实 Qwen3 桥协议字段探针（stream_epoch/seq/audio_start_ms/audio_end_ms/is_replay_candidate）
set -u
cd "$(dirname "$0")" || exit 1
FAILED=0
say() { printf '%s\n' "$*"; }

say "== HV-32 重复语音与话语实例验收 =="
if PYTHONPATH=Resources python3 -m unittest Tests/Python/test_repeat_utterance.py Tests/Python/test_asr_sentence_cutter.py > /tmp/verify-utterance-python.log 2>&1; then
  say "  [PASS] Python 断句/重复契约：$(grep -E 'Ran [0-9]+ tests' /tmp/verify-utterance-python.log | tail -1)"
else
  say "  [FAIL] Python 断句/重复契约失败（见 /tmp/verify-utterance-python.log）"
  tail -15 /tmp/verify-utterance-python.log | sed 's/^/    /'
  FAILED=1
fi

if swift test --disable-sandbox --filter RepeatUtteranceTests > /tmp/verify-utterance-swift.log 2>&1; then
  n=$(grep -E 'Executed [0-9]+ tests' /tmp/verify-utterance-swift.log | tail -1 | sed 's/^[[:space:]]*//')
  say "  [PASS] Swift RepeatUtteranceTests：$n"
else
  say "  [FAIL] Swift RepeatUtteranceTests 失败（见 /tmp/verify-utterance-swift.log）"
  grep -E 'error:|failed' /tmp/verify-utterance-swift.log | head -10 | sed 's/^/    /'
  FAILED=1
fi

VENV_PY=/Users/man/LocalEngines/asr-test/venv/bin/python
MODEL=/Users/man/LocalEngines/models/asr/qwen3-asr-mlx-8bit
AUDIO=/tmp/rtcap_bridge_quiet_in.f32
if [ -x "$VENV_PY" ] && [ -d "$MODEL" ] && [ -f "$AUDIO" ]; then
  timeout 45 "$VENV_PY" Resources/asr_bridge.py --backend qwen3 --model-dir "$MODEL" --lang en \
    < "$AUDIO" > /tmp/verify-utterance-bridge.log 2>&1
  if grep -q '"type": "final"' /tmp/verify-utterance-bridge.log \
     && grep -q '"stream_epoch"' /tmp/verify-utterance-bridge.log \
     && grep -q '"seq"' /tmp/verify-utterance-bridge.log \
     && grep -q '"audio_start_ms"' /tmp/verify-utterance-bridge.log \
     && grep -q '"audio_end_ms"' /tmp/verify-utterance-bridge.log \
     && grep -q '"is_replay_candidate"' /tmp/verify-utterance-bridge.log; then
    say "  [PASS] 真实 Qwen3 桥事件带 stream_epoch/seq/audio 区间/is_replay_candidate"
  else
    say "  [FAIL] 真实桥事件缺实例元数据（见 /tmp/verify-utterance-bridge.log）"
    FAILED=1
  fi
else
  say "  [SKIP] 真实桥探针：缺少 venv/模型/音频环境（不影响纯逻辑门禁）"
fi

say ""
if [ "$FAILED" = 0 ]; then say "结论: 全部通过"; else say "结论: 有失败项"; fi
exit "$FAILED"
