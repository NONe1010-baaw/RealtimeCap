#!/usr/bin/env python3
"""RealtimeCap 本地 ASR 桥（Swift 子进程 ↔ Python）。

App 端（LocalASR.swift）把系统音频重采样成 16 kHz 单声道 float32，按 0.2s 一块写进本进程的
stdin；本进程把识别结果按行 JSON 写到 stdout。一行一条，UTF-8，不缓冲（每行 flush）。

stdin : little-endian float32 PCM，16 kHz 单声道（无文件头）
stdout: 每行一个 JSON 对象（HV-32：每个结果带话语实例元数据）
    {"type":"ready","backend":"qwen3","load_ms":512}
    {"type":"partial","text":"...","audio_t":2.0,"decode_ms":340.2,
     "stream_epoch":0,"seq":1,"audio_start_ms":0,"audio_end_ms":2000,"is_replay_candidate":false}
    {"type":"final","text":"...","audio_t":4.0,"decode_ms":120.5,
     "stream_epoch":0,"seq":1,"audio_start_ms":0,"audio_end_ms":4000,"is_replay_candidate":false}
    {"type":"log","message":"..."}
    {"type":"error","message":"..."}

--backend 二选一（对应三种运行模式）：
    qwen3       mlx-qwen3-asr 流式（窗口重解码）      —— 多模态 Transformer
    sensevoice  sherpa-onnx SenseVoice + silero VAD   —— 本地老式（段内预览，段尾定稿）
    zipformer   sherpa-onnx zipformer 流式            —— 本地老式（原生流式）

语义：
  * partial.text = 当前这一句到目前为止的文本（会不断变长/改写）
  * final.text   = 这一句定稿的文本（句末标点、VAD 段尾或静音端点）
  * audio_t      = 已经喂进解码器的音频秒数（从本进程收到的第一块算起）
  * decode_ms    = 产生这次结果的那次解码耗时

本文件不改任何模型权重，也不改 App 的旧识别路径（系统 SpeechTranscriber 保留在 RTCore 里）。
"""
import argparse
import json
import math
import os
import queue
import select
import signal
import sys
import threading
import time
from collections import deque

import numpy as np

# The entry point and its local imports live in the signed app bundle.
# A .pyc created next to them invalidates the bundle after its first launch.
if __name__ == "__main__":
    sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from asr_turns import SpeakerTurns
from asr_sentence_cutter import SentenceCutter, SentenceEvent, ends_sentence, has_valid_text, normalize_text  # 断句模块（句子槽状态机，见其头部注释）
from asr_audio_timeline import (AudioInputQueue, DecodeBudgetTracker, FrameDecoder, FramedAudioAssembler,
                                KIND_AUDIO, KIND_GAP)  # 采集时钟/分帧/丢块队列/解码预算

BLOCK = 3200  # 0.2 s @ 16 kHz
BLOCK_SEC = BLOCK / 16000.0
# B2 实时容量契约：Qwen3 流式窗口重解码成本随窗口线性增长（旧 30s 在持续对白下会让
# 单次 decode/静音端点 finish 阻塞数秒，直接打满输入队列）。限制到 12s 上限，单句字幕语义足够，
# 同时把最长解码时间限定在实时预算内（配合 --chunk-sec 与容量准入）。
STREAM_MAX_CONTEXT_SEC = 12.0
# P1-5：主循环每次只喂 0.2s（1 块），不再攒 4 块（0.8s）再解码——旧逻辑给长句平白加了
# 0.8s 固定分块滞后，也让 1.7B/0.6B 流式分块解码的起点整体后移。读取仍由独立线程持续吞吐。
STREAM_FEED_BLOCKS = 1
# 根因修复（阶段三发现）：BLOCK 是“采样点数”（3200 = 0.2s @16kHz），stdin 是 float32（4 字节/采样）。
# 阶段二改成 need = BLOCK * STREAM_FEED_BLOCKS 漏了 *4，把 0.2s 块切成了 0.05s（800 采样），
# 使 silence 计时/音频时钟按 4 倍速前进，批量喂入时 4.9s 音频变成 98 块超过读线程队列上限而丢块。
FLOAT32_BYTES = 4
BLOCK_BYTES = BLOCK * FLOAT32_BYTES * STREAM_FEED_BLOCKS


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def is_replay_candidate_full(stream_epoch, prev_epoch_full, full, epoch_audio_ms):
    """HV-32 B-4：静音 reset 后新 epoch 几乎没有新音频推进却回填上一 epoch 旧全文 → 回放候选。

    只看音频推进 + 全文关系，不靠文本指纹做上屏否决；正常新唱/新说同文（音频已推进或全文不同）不误标。
    """
    stripped = (full or "").strip()
    old = (prev_epoch_full or "").strip()
    if stream_epoch <= 0 or not old or not stripped or epoch_audio_ms > 500:
        return False
    return (stripped == old
            or (len(old) >= 20 and stripped in old)
            or (len(old) >= 20 and old in stripped))


# ------------------------------------------------------------------ 静音门控（P0-2）


def block_dbfs(block):
    """0.2s float32 音频块的 RMS 电平（dBFS）。纯 numpy，不依赖模型。"""
    arr = np.asarray(block, dtype=np.float32)
    if arr.size == 0:
        return -120.0
    rms = float(np.sqrt(np.mean(np.square(arr, dtype=np.float64))))
    return 20.0 * math.log10(max(rms, 1e-9))


def soft_speech_probability(is_voice, dbfs, floor_dbfs=-65.0, ceiling_dbfs=-12.0):
    """VAD 语音态 + 连续电平置信度：非语音=0；语音在 [0.5, 1.0] 随 dBFS 平滑变化。"""
    if not is_voice:
        return 0.0
    span = max(1.0, float(ceiling_dbfs) - float(floor_dbfs))
    x = min(1.0, max(0.0, (float(dbfs) - float(floor_dbfs)) / span))
    return round(0.5 + 0.5 * x, 3)


class AdaptiveVoiceDetector:
    """相对底噪/峰值的自适应人声判定（纯逻辑，不依赖模型）。

    2026-12-28 用户外部采集 0 句：固定 -45 dBFS 把音量偏低（7/5 通道语音处理下混后）
    的麦克风人声全判成静音。改为：
      · 最近 8 秒（40 块）能量滑窗：20% 分位当底噪 noise_floor，95% 分位当峰值 peak；
      · 底噪与峰值差 >= 12 dB（有明确静音/语音对比）→ 阈值 = max(底噪 + margin, 绝对兜底)；
      · 恒定电平（连续说话或恒定底噪，无对比）→ 阈值 = max(峰值 − dynamic_range, 绝对兜底)，
        保证连续说话不会被自己的历史“抬高底噪”后误判成静音（宁可喂模型也不漏字）；
      · 绝对兜底默认 -65 dBFS（比旧 -45 更低），数字静音/很安静的底噪仍会被门控。
      历史不足 min_history 块时返回 False，由 SilenceGate 的启动期逻辑处理（preroll 保留音频）。
    """

    def __init__(self, window_sec=8.0, block_sec=BLOCK_SEC, margin_db=4.0,
                 dynamic_range_db=28.0, min_voice_dbfs=-65.0, min_history=3):
        self.window = deque(maxlen=max(1, int(round(window_sec / block_sec))))
        self.margin_db = margin_db
        self.dynamic_range_db = dynamic_range_db
        self.min_voice_dbfs = min_voice_dbfs
        self.min_history = min_history

    def observe(self, dbfs):
        self.window.append(float(dbfs))
        if len(self.window) < self.min_history:
            return False
        vals = sorted(self.window)
        floor = vals[int(0.20 * (len(vals) - 1))]
        peak = vals[int(0.95 * (len(vals) - 1))]
        if peak - floor >= 12.0:
            threshold = max(floor + self.margin_db, self.min_voice_dbfs)
        else:
            threshold = max(peak - self.dynamic_range_db, self.min_voice_dbfs)
        return dbfs > threshold


class SileroVoiceDetector:
    """HV-34：复用 silero_vad.onnx 做语音存在/声学概率证据（不再用 dBFS 冒充人声）。

    纯逻辑薄包装，按 0.2s 块喂入；返回 (is_speech, probability)。旧环境缺少 sherpa_onnx
    或模型时由调用方回退到能量门控（兼容旧后端/单测）。
    """

    def __init__(self, model_path, threshold=0.5, min_silence_duration=0.25,
                 min_speech_duration=0.1, max_speech_duration=30.0):
        import sherpa_onnx

        cfg = sherpa_onnx.VadModelConfig()
        cfg.silero_vad.model = model_path
        cfg.silero_vad.threshold = threshold
        cfg.silero_vad.min_silence_duration = min_silence_duration
        cfg.silero_vad.min_speech_duration = min_speech_duration
        cfg.silero_vad.max_speech_duration = max_speech_duration
        cfg.silero_vad.window_size = 512
        cfg.sample_rate = 16000
        cfg.num_threads = 1
        self._sherpa = sherpa_onnx
        self.vad = sherpa_onnx.VoiceActivityDetector(cfg, buffer_size_in_seconds=120)

    def accept(self, block, dbfs=None):
        arr = np.asarray(block, dtype=np.float32)
        self.vad.accept_waveform(arr)
        speech = bool(self.vad.is_speech_detected())
        # 弹出已完成片段，防止内部队列积累；检测状态由当前内部状态决定，不受 pop 影响。
        while not self.vad.empty():
            self.vad.pop()
        # sherpa_onnx 的 VoiceActivityDetector 只暴露布尔语音状态；用块电平在
        # [floor, -12 dBFS] 区间内映射连续声学置信度（0.5–1.0），给复核低置信/声学门槛提供连续量。
        prob = soft_speech_probability(speech, dbfs if dbfs is not None else block_dbfs(arr))
        return speech, prob

    def reset(self):
        try:
            self.vad.reset()
        except Exception:  # noqa: BLE001
            pass


def resume_audio(preroll, block, start_ms):
    """Recover the attack of the first syllable, before VAD confirmed speech.

    The ring contains only unprocessed blocks. Use at most one contiguous
    block, never pad a gap or replay audio from a previous capture epoch.
    """
    if preroll and preroll[-1][2] == start_ms:
        previous, start_ms, _ = preroll[-1]
        block = np.concatenate((previous, block))
    preroll.clear()
    return block, start_ms


class SilenceGate:
    """Qwen3 流式静音门控纯状态机（不碰模型/IO，单独可测）。

    0.2s 一块：
      · 连续静音 < gate_sec(0.3s)         → feed（仅保留约 0.2–0.3s 句尾尾音）
      · 连续静音 >= gate_sec               → skip（立即停喂 Qwen3，避免把 0.8s 静音喂给模型产生幻觉）
      · 连续静音 >= reset_sec(2.5s)        → 第一次返回 reset_and_skip（重置流式上下文）
      · 静音门控中重新检测到声音           → resume（带回最后一个尚未解码的块）
    """

    FEED = "feed"
    SKIP = "skip"
    RESET = "reset_and_skip"
    RESUME = "resume"

    def __init__(self, gate_sec=0.3, reset_sec=2.5, block_sec=BLOCK_SEC):
        self.gate_sec = gate_sec
        self.reset_sec = reset_sec
        self.block_sec = block_sec
        self.silence = 0.0
        self.gating = False
        self._did_reset = False
        # 还没听到第一声人声前，纯静音不喂模型（否则 0.5s 静音就可能让 Qwen3 幻觉出 "I." 之类）。
        self._leading_silence = True

    def step(self, is_voice):
        if is_voice:
            was_gating = self.gating
            self.gating = False
            self.silence = 0.0
            self._did_reset = False
            self._leading_silence = False
            return self.RESUME if was_gating else self.FEED
        self.silence += self.block_sec
        if self._leading_silence:
            self.gating = True
            return self.SKIP
        if self.silence >= self.reset_sec and not self._did_reset:
            self._did_reset = True
            self.gating = True
            return self.RESET
        if self.silence >= self.gate_sec:
            self.gating = True
            return self.SKIP
        return self.FEED


# ------------------------------------------------------------------ backends


class Qwen3Backend:
    """mlx-qwen3-asr 官方流式 recipe（窗口重解码 + 文本前缀回滚）。"""

    name = "qwen3"

    def __init__(self, model_dir, lang, chunk_sec, context=""):
        self.model_dir = model_dir
        self.lang = lang
        self.chunk_sec = chunk_sec
        self.context = (context or "").strip()
        self.model = None
        self.state = None

    def load(self):
        from mlx_qwen3_asr import load_model
        from mlx_qwen3_asr.streaming import init_streaming

        self.model, _cfg = load_model(self.model_dir)
        self.state = init_streaming(
            model=self.model_dir,
            chunk_size_sec=self.chunk_sec,
            max_context_sec=STREAM_MAX_CONTEXT_SEC,
            language=self.lang,
            context=self.context,
        )

    def feed(self, block):
        """HV-34：返回结构化解码更新 {decode_id, raw_text, stable_text, is_new_decode}。

        state.chunk_id 只在真正进行了一次新解码时递增；桥 200ms 回调可能多次拿到同一个
        chunk_id（同一猜测重复出现），断句器只把新解码提交当稳定性证据。
        """
        from mlx_qwen3_asr.streaming import feed_audio

        prev_id = int(getattr(self.state, "chunk_id", 0) or 0)
        self.state = feed_audio(block, self.state, model=self.model)
        decode_id = int(getattr(self.state, "chunk_id", 0) or 0)
        raw_text = getattr(self.state, "text", "") or ""
        stable_text = getattr(self.state, "stable_text", None)
        if stable_text is None:
            stable_text = raw_text
        return {
            "decode_id": decode_id,
            "raw_text": raw_text,
            "stable_text": stable_text or "",
            "is_new_decode": decode_id != prev_id,
        }

    def reset_stream(self):
        """静音重置：重新 init_streaming（保留语言），清空 30s 上下文与累计幻觉。"""
        from mlx_qwen3_asr.streaming import init_streaming

        self.state = init_streaming(
            model=self.model_dir,
            chunk_size_sec=self.chunk_sec,
            max_context_sec=STREAM_MAX_CONTEXT_SEC,
            language=self.lang,
            context=self.context,
        )

    def finish(self):
        from mlx_qwen3_asr.streaming import finish_streaming

        prev_id = int(getattr(self.state, "chunk_id", 0) or 0)
        self.state = finish_streaming(self.state, model=self.model)
        decode_id = int(getattr(self.state, "chunk_id", 0) or 0)
        raw_text = getattr(self.state, "text", "") or ""
        stable_text = getattr(self.state, "stable_text", None)
        if stable_text is None:
            stable_text = raw_text
        return {
            "decode_id": decode_id,
            "raw_text": raw_text,
            "stable_text": stable_text or "",
            "is_new_decode": decode_id != prev_id or True,
        }


class SenseVoiceBackend:
    """sherpa-onnx SenseVoice（离线）+ silero VAD 分段：段内预览，段尾用完整音频定稿。"""

    name = "sensevoice"
    VAD_WINDOW = 512
    PREVIEW_INTERVAL = 16000  # 1s @ 16 kHz

    def __init__(self, model_dir, vad_model, lang, threads):
        self.model_dir = model_dir
        self.vad_model = vad_model
        self.lang = lang or "auto"
        self.threads = threads
        self.rec = None
        self.vad = None

    def load(self):
        import sherpa_onnx

        self.rec = sherpa_onnx.OfflineRecognizer.from_sense_voice(
            model=f"{self.model_dir}/model.int8.onnx",
            tokens=f"{self.model_dir}/tokens.txt",
            num_threads=self.threads,
            use_itn=True,
            language=self.lang,
        )
        if not self.vad_model:
            raise RuntimeError("sensevoice 需要 --vad silero_vad.onnx")
        cfg = sherpa_onnx.VadModelConfig()
        cfg.silero_vad.model = self.vad_model
        cfg.silero_vad.threshold = 0.5
        cfg.silero_vad.min_silence_duration = 0.25
        cfg.silero_vad.min_speech_duration = 0.25
        cfg.silero_vad.max_speech_duration = 4.0
        cfg.silero_vad.window_size = self.VAD_WINDOW
        cfg.sample_rate = 16000
        cfg.num_threads = 1
        self.vad = sherpa_onnx.VoiceActivityDetector(cfg, buffer_size_in_seconds=120)
        self.reset_stream()

    def reset_stream(self):
        self.vad.reset()
        self.tail = np.empty(0, dtype=np.float32)
        self.samples = 0
        self.seq = 1
        self._reset_preview()

    def _reset_preview(self):
        self.next_preview = None
        self.last_text = ""
        self.tentative = ""
        self.revision = 0

    def _decode(self, samples):
        s = self.rec.create_stream()
        s.accept_waveform(16000, samples)
        self.rec.decode_stream(s)
        return (s.result.text or "").strip()

    def _recognize(self, segment, final):
        start = max(0, int(segment.start))
        arr = np.asarray(segment.samples, dtype=np.float32)
        if not len(arr):
            return None
        t0 = time.monotonic()
        text = self._decode(arr)
        dt = (time.monotonic() - t0) * 1000.0
        if not has_valid_text(text):
            return None
        if not final:
            if text == self.last_text:
                return None
            token = normalize_text(text)
            # 一个英文猜词再等一块确认，真实短句到段尾直接定稿。
            if len(text.split()) == 1 and token.isascii() and token.isalpha() and token != self.tentative:
                self.tentative = token
                self.next_preview = self.samples + self.VAD_WINDOW
                return None
        if text != self.last_text:
            self.revision += 1
            self.last_text = text
        event = SentenceEvent(seq=self.seq, revision=self.revision,
                              state="stable_final" if final else "provisional", text=text,
                              audio_start_ms=round(start / 16), audio_end_ms=round(self.samples / 16),
                              boundary_reason="backend_final" if final else "")
        return event, dt

    def _drain(self):
        results = []
        while not self.vad.empty():
            result = self._recognize(self.vad.front, final=True)
            self.vad.pop()
            if result:
                results.append(result)
            self.seq += 1
            self._reset_preview()
        return results

    def feed(self, block, allow_preview=True):
        # 每块 3200 个样本，逐个 512 样本窗送 VAD，保存不足一窗的尾部。
        pcm = np.concatenate((self.tail, block)) if len(self.tail) else block
        n = len(pcm) // self.VAD_WINDOW * self.VAD_WINDOW
        for i in range(0, n, self.VAD_WINDOW):
            self.vad.accept_waveform(pcm[i:i + self.VAD_WINDOW])
        self.tail = pcm[n:].copy()
        self.samples += n
        results = self._drain()
        if not self.vad.is_speech_detected():
            return results
        if self.next_preview is None:
            self.next_preview = self.samples + self.VAD_WINDOW
        elif allow_preview and self.samples >= self.next_preview:
            self.next_preview = self.samples + self.PREVIEW_INTERVAL
            segment = self.vad.current_segment
            if self.samples - segment.start <= 8 * 16000:
                result = self._recognize(segment, final=False)
                if result:
                    results.append(result)
        return results

    def finish(self):
        if len(self.tail):
            self.vad.accept_waveform(self.tail)
            self.samples += len(self.tail)
            self.tail = np.empty(0, dtype=np.float32)
        self.vad.flush()
        return self._drain()


class ZipformerBackend:
    """sherpa-onnx zipformer 中英流式（原生流式，自带端点）。"""

    name = "zipformer"

    def __init__(self, model_dir, threads):
        self.model_dir = model_dir
        self.threads = threads
        self.rec = None
        self.stream = None
        self.cutter = SentenceCutter()
        self.last_change_t = 0.0  # 文本最后一次变化的「已喂音频秒数」
        self.total_t = 0.0
        self._pending_finals = []
        self._last_full_text = ""

    def load(self):
        import sherpa_onnx

        d = self.model_dir
        self.rec = sherpa_onnx.OnlineRecognizer.from_transducer(
            tokens=f"{d}/tokens.txt",
            encoder=f"{d}/encoder.int8.onnx",
            decoder=f"{d}/decoder.onnx",
            joiner=f"{d}/joiner.onnx",
            num_threads=self.threads,
            sample_rate=16000,
            feature_dim=80,
            decoding_method="greedy_search",
            enable_endpoint_detection=False,
        )
        self.stream = self.rec.create_stream()

    def feed(self, block):
        self.total_t += len(block) / 16000.0
        if self._pending_finals:
            final = self._pending_finals.pop(0)
            return None, ("final", final)
        self.stream.accept_waveform(16000, block)
        while self.rec.is_ready(self.stream):
            self.rec.decode_stream(self.stream)
        full = self.rec.get_result(self.stream)
        full = getattr(full, "text", full) or ""
        audio_ms = int(self.total_t * 1000)
        finals, prov = self.cutter.feed(full, audio_ms=audio_ms)
        partial = prov.text if prov else ""
        if finals:
            texts = [e.text for e in finals]
            self.last_change_t = self.total_t
            return ("partial", partial) if partial else (None, None), ("final", texts[0])
        if full.strip():
            changed = full.strip() != getattr(self, "_last_full_text", "")
            self._last_full_text = full.strip()
            if changed:
                self.last_change_t = self.total_t
            elif (self.total_t - self.last_change_t) >= 0.8:
                # 真实静音端点：zipformer 无标点，0.8s 文本不变 → silence 定稿（不按文本去重）
                evs = self.cutter.finalize_open("silence", audio_ms=audio_ms)
                self.rec.reset(self.stream)
                self.cutter.reset()
                self.last_change_t = self.total_t
                self._last_full_text = ""
                if evs:
                    texts = [e.text for e in evs]
                    self._pending_finals = texts[1:]
                    return None, ("final", texts[0])
                return None, None
        if partial:
            return ("partial", partial), None
        return None, None

    def finish(self):
        self.stream.input_finished()
        while self.rec.is_ready(self.stream):
            self.rec.decode_stream(self.stream)
        full = self.rec.get_result(self.stream)
        full = getattr(full, "text", full) or ""
        return self.cutter.flush(full)


# ------------------------------------------------------------------ 看门狗（2026-12-28 根治）


class CutterWatchdog:
    """断句器看门狗（B-1.2：纯监控/告警观测器，不承担业务恢复，纯逻辑可单测）。

    - 只在断句器处于「等待/前缀不一致」且连续 5 块（1 秒）无输出时触发一次观测；
    - 写日志 `cutter: 看门狗告警（停滞 N 块…）`，并调用一次状态机 `reconcile(full)`（若产出则返回给上层 emit）；
    - 不重置流式上下文、不退出/Qwen.reset；断句恢复完全由 B-0 状态机保证（reconcile 永不返回 None）。
    - `reset_stream` 参数仅为旧调用签名兼容保留，不再执行。
    """

    def __init__(self, cutter, reset_stream=None, log=None, trigger_blocks=5):
        self.cutter = cutter
        self._reset_stream = reset_stream  # 兼容旧签名；B-1.2 起不再作为恢复逻辑调用
        self._log = log
        self.trigger_blocks = max(1, int(trigger_blocks))
        self.streak = 0
        self.alerts = 0
        self.last_action = ""

    def _emit_log(self, msg):
        if self._log is not None:
            self._log(msg)

    def reset_streak(self, clear_failures=False):
        self.streak = 0
        _ = clear_failures

    def _needs_watchdog(self, full):
        """仅当『等待/重同步不一致』时计数；正常已对齐流等下一句不误报。"""
        if getattr(self.cutter, "slot_machine", False):
            return False  # HV-33：句子槽状态机不做墙钟/游标恢复，等待稳定块属正常
        try:
            if getattr(self.cutter, "_wait_frames", 0) > 0:
                return True
            cut = getattr(self.cutter, "cut", 0)
            prefix = getattr(self.cutter, "committed_prefix", "") or ""
            if len(full) < len(prefix):
                return True
            if full[:len(prefix)] != prefix:
                return True
            if cut != len(prefix) and not (cut == 0 and prefix == ""):
                return True
            return False
        except Exception:  # noqa: BLE001
            return True

    def observe(self, full, had_output):
        """在 cutter.cut_sentences(full) 之后调用；纯监控：告警 + 调一次 reconcile。

        had_output = 本帧 cutter 是否产出了 final 或 partial。
        返回 None（未告警）或 (partial, finals)（观测调用 reconcile 本帧产生的内容，由上层 emit）。
        """
        text = (full or "").strip()
        if had_output:
            prev = self.last_action
            self.streak = 0
            self.last_action = ""
            if prev == "alert":
                self._emit_log("看门狗观测：已恢复正常输出（前次告警后）")
            return None
        if not text:
            self.streak = 0
            return None
        if not self._needs_watchdog(full):
            self.streak = 0
            return None
        self.streak += 1
        if self.streak < self.trigger_blocks:
            return None
        streak = self.streak
        self.streak = 0
        old_cut = getattr(self.cutter, "cut", 0)
        # 观测：状态机 reconcile 是唯一断句恢复入口（不再 force_resync 补丁/不再重置流）。
        p, finals = "", []
        action = "noop"
        try:
            if hasattr(self.cutter, "reconcile"):
                res = self.cutter.reconcile(full)
                p = getattr(res, "partial", "") or ""
                finals = list(getattr(res, "finals", []) or [])
                action = getattr(getattr(res, "action", "noop"), "value", getattr(res, "action", "noop"))
            else:
                p, finals = self.cutter.cut_sentences(full)
        except Exception as exc:  # noqa: BLE001 - 观测器不能把桥打崩
            self._emit_log("看门狗告警后 reconcile 异常：%s" % exc)
        new_cut = getattr(self.cutter, "cut", 0)
        self.alerts += 1
        self.last_action = "alert"
        self._emit_log("看门狗告警（停滞 %d 块，全文 %d 字，cut %d→%d，reconcile=%s，输出=%d 句）"
                       % (streak, len(text), old_cut, new_cut, action, len(finals) + (1 if p else 0)))
        return (p, finals)


# ------------------------------------------------------------------ main loop


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--backend", required=True, choices=["qwen3", "sensevoice", "zipformer"])
    ap.add_argument("--model-dir", required=True)
    ap.add_argument("--vad", default=None, help="silero_vad.onnx（sensevoice 分段与 qwen3 声学门控共用；qwen3 未传时自动找模型目录同级 silero_vad.onnx）")
    ap.add_argument("--lang", default=None, help="en/zh/ja/ko/...；None=自动")
    ap.add_argument("--chunk-sec", type=float, default=0.5)
    ap.add_argument("--threads", type=int, default=6)
    ap.add_argument("--context", default="", help="可选领域热词/专名（Qwen3-ASR system context，空=不使用）")
    ap.add_argument("--silence-dbfs", type=float, default=-65.0,
                    help="qwen3 人声电平绝对兜底（dBFS，默认 -65；另按最近 8s 底噪/峰值自适应）")
    ap.add_argument("--silence-margin-db", type=float, default=4.0,
                    help="自适应阈值：底噪以上多少 dB 算人声（默认 4）")
    ap.add_argument("--silence-window-sec", type=float, default=8.0,
                    help="自适应底噪/峰值统计窗口（秒，默认 8）")
    ap.add_argument("--silence-gate-sec", type=float, default=0.3,
                    help="qwen3 连续静音超过该秒数后暂停喂块（默认 0.3，仅保留 0.2–0.3s 尾音）")
    ap.add_argument("--endpoint-silence-ms", type=int, default=500,
                    help="声学静音端点阈值（毫秒）：连续静音达到后整句原子定稿")
    ap.add_argument("--silence-reset-sec", type=float, default=2.5,
                    help="qwen3 连续静音超过该秒数后重置流式上下文（默认 2.5）")
    ap.add_argument("--debug-levels", action="store_true",
                    help="每秒输出一行输入电平/门控决策日志（level: ... dBFS）")
    ap.add_argument("--batch-input", action="store_true",
                    help="离线/评测批量输入：读线程队列满时阻塞反压而不是丢最旧块（实时采集不传此参数）")
    ap.add_argument("--framed-stdin", action="store_true",
                    help="带帧头的 stdin 协议（Swift FramedAudioWriter）：帧头携带绝对样本号与显式 gap 帧")
    ap.add_argument("--max-audio-queue-sec", type=float, default=2.0,
                    help="实时输入队列积压上限（秒，默认 2.0；超过丢最旧块并在桥端记录 gap/reset）")
    args = ap.parse_args()

    # HV-34：qwen3 声学门控默认找模型目录同级的 silero_vad.onnx；缺失时回退能量门控（兼容旧环境）
    vad_path = args.vad
    if args.backend == "qwen3":
        if not vad_path:
            cand = os.path.join(os.path.dirname(os.path.abspath(args.model_dir.rstrip("/"))), "silero_vad.onnx")
            if os.path.exists(cand):
                vad_path = cand
        if vad_path and not os.path.exists(vad_path):
            emit({"type": "log", "message": "vad: %s 不存在，qwen3 回退能量门控" % vad_path})
            vad_path = None

    t_load = time.monotonic()
    try:
        if args.backend == "qwen3":
            backend = Qwen3Backend(args.model_dir, args.lang, args.chunk_sec, context=args.context)
        elif args.backend == "sensevoice":
            if vad_path:
                args.vad = vad_path
            backend = SenseVoiceBackend(args.model_dir, args.vad, args.lang, args.threads)
        else:
            backend = ZipformerBackend(args.model_dir, args.threads)
        backend.load()
    except Exception as e:  # noqa: BLE001 - 任何加载失败都要告诉 App 端，不能静默
        emit({"type": "error", "message": f"load {args.backend} failed: {e}"})
        return 2
    emit({"type": "ready", "backend": args.backend,
          "load_ms": round((time.monotonic() - t_load) * 1000)})

    stdin = sys.stdin.buffer
    total = 0            # 已喂进去的采样数
    prev_text = ""       # 上一句「已发出」的文本（仅同一句连续 partial 去重用）
    last_full = ""       # 最近一次 Qwen3 流式全文（App resync / 看门狗用）
    # HV-32 话语实例协议：stream_epoch 每次 reset/真流重开递增；seq 全局单调；音频区间按 epoch 估算。
    stream_epoch = 0
    final_seq = 0
    legacy_seq = 0
    legacy_partial_rev = 0
    epoch_base_samples = 0
    epoch_audio_samples = 0
    epoch_voiced_ms = 0
    last_final_audio_ms = 0
    last_decode_id = 0
    last_stable_text = ""
    prev_partial_sig = None
    prev_epoch_full = ""
    replay_candidate = False
    cutter = (SentenceCutter(confirm_wait=args.chunk_sec,
                             endpoint_silence_ms=args.endpoint_silence_ms,
                             log=lambda m: emit({"type": "log", "message": "cutter: " + m}))
              if args.backend == "qwen3" else None)
    qgate = (SilenceGate(args.silence_gate_sec, args.silence_reset_sec, BLOCK_SEC)
             if args.backend == "qwen3" else None)
    vdet = (AdaptiveVoiceDetector(window_sec=args.silence_window_sec, block_sec=BLOCK_SEC,
                                  margin_db=args.silence_margin_db,
                                  min_voice_dbfs=args.silence_dbfs)
            if args.backend == "qwen3" else None)
    silero = None
    if args.backend == "qwen3" and vad_path:
        try:
            silero = SileroVoiceDetector(vad_path)
            emit({"type": "log", "message": "vad: qwen3 使用 silero_vad.onnx 声学门控（threshold=0.5）"})
        except Exception as e:  # noqa: BLE001
            emit({"type": "log", "message": "vad: silero_vad.onnx 加载失败(%s)，回退能量门控" % e})
            silero = None
    # Silero 需要一段连续人声才能开门。保留上一块，避免丢掉开头的弱辅音。
    preroll = deque(maxlen=1)
    turns = SpeakerTurns()
    last_probability = [0.0]
    epoch_min_probability = [1.0]
    debug_last_t = -1.0
    # App 级看门狗发 SIGUSR1（resync 指令）→ 立即重同步断句；同时强制绕过静音门控 1 秒，
    # 避免自适应门控误判安静人声造成「采集有人声但桥永远不喂模型」。
    resync_requested = [False]
    force_feed_blocks = 0
    endpoint_flushed = [False]

    def _on_sigusr1(signum, frame):  # noqa: ARG001
        resync_requested[0] = True

    try:
        # 某些启动环境会继承被屏蔽的 SIGUSR1（测试/代理 shell 常见）；先解除屏蔽再装 handler。
        if hasattr(signal, "pthread_sigmask"):
            signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGUSR1})
    except (AttributeError, ValueError, OSError):
        pass
    try:
        signal.signal(signal.SIGUSR1, _on_sigusr1)
    except (AttributeError, ValueError, OSError):
        pass

    def _epoch_audio_ms():
        return int(round(epoch_audio_samples / 16000.0 * 1000.0))

    def _global_audio_t_for_ms(end_ms):
        """epoch 真实音频毫秒 → 本进程全局 audio_t 秒（由采样时钟换算，非字数估算）。"""
        return round((epoch_base_samples + int(end_ms) * 16) / 16000.0, 3)

    def _send_event(ev, dt_ms):
        """发 SentenceEvent：partial=provisional 更新；final=stable_final（含 seq/revision/真实音频区间/原因）。"""
        nonlocal prev_text, prev_partial_sig, last_final_audio_ms
        text = (ev.text or "").strip()
        if not text:
            return
        last_final_audio_ms = max(last_final_audio_ms, int(ev.audio_end_ms))
        has_voice = args.backend == "qwen3"
        # P1-3：事件时间协议 = 本 epoch 本地毫秒 + epoch_base_ms（全局音频时钟基准）；
        # App 端用 global_* 或 epoch_base_ms + 本地区间还原，reset 后不会把延迟算成 epoch 归零的大数。
        epoch_base_ms = int(round(epoch_base_samples / 16.0))
        global_start_ms = epoch_base_ms + int(ev.audio_start_ms)
        global_end_ms = epoch_base_ms + int(ev.audio_end_ms)
        base = {
            "text": text,
            "audio_t": _global_audio_t_for_ms(ev.audio_end_ms),
            "separate_progress": has_voice,
            "decode_ms": round(dt_ms, 1),
            "stream_epoch": int(stream_epoch),
            "seq": int(ev.seq),
            "revision": int(ev.revision),
            "audio_start_ms": int(ev.audio_start_ms),
            "audio_end_ms": int(ev.audio_end_ms),
            "epoch_base_ms": epoch_base_ms,
            "global_audio_start_ms": global_start_ms,
            "global_audio_end_ms": global_end_ms,
            "boundary_reason": ev.boundary_reason,
            "is_replay_candidate": bool(ev.is_replay_candidate or replay_candidate),
            "decode_id": int(getattr(ev, "decode_id", 0) or 0),
            "stable_text": ((getattr(ev, "stable_text", "") or last_stable_text)
                            if args.backend == "qwen3" else ""),
            "voiced_ms": int(getattr(ev, "voiced_ms", 0) or 0) if has_voice else -1,
            "speech_probability": (round(float(getattr(ev, "speech_probability", 0.0) or 0.0), 3)
                                   if has_voice else -1.0),
            "tail_complete": bool(getattr(ev, "tail_complete", True)),
        }
        turn = turns.prefix(ev.seq, text, ev.audio_start_ms, ev.audio_end_ms)
        if turn:
            base["turn_prefix"] = turn
        if ev.state == "provisional":
            sig = (stream_epoch, ev.seq, ev.revision, text, turn, bool(ev.is_replay_candidate or replay_candidate))
            if sig == prev_partial_sig:
                return
            prev_partial_sig = sig
            prev_text = text
            base["type"] = "partial"
            base["state"] = "provisional"
            emit(base)
        else:
            prev_partial_sig = None
            prev_text = ""
            base["type"] = "final"
            base["state"] = "stable_final"
            emit(base)

    def emit_partial(text, dt_ms):
        """兼容旧后端（zipformer）/日志：发 provisional 事件（带完整实例字段）。"""
        nonlocal prev_text, legacy_seq, legacy_partial_rev
        t = (text or "").strip()
        if not t or t == prev_text:
            return
        if t != prev_text:
            legacy_partial_rev += 1
        prev_text = t
        now_ms = _epoch_audio_ms()
        start_ms = last_final_audio_ms
        end_ms = max(start_ms + 1, now_ms)
        ev = SentenceEvent(seq=legacy_seq + 1, revision=legacy_partial_rev, state="provisional",
                           text=t, audio_start_ms=start_ms, audio_end_ms=end_ms,
                           stream_epoch=stream_epoch, is_replay_candidate=bool(replay_candidate))
        _send_event(ev, dt_ms)

    def emit_final(text, dt_ms, boundary_reason="backend_final"):
        """兼容旧后端/EOF：发 stable_final 事件（独立 seq 与真实音频块区间，不使用字数估算）。"""
        nonlocal prev_text, legacy_seq, legacy_partial_rev
        t = (text or "").strip()
        if not t:
            return
        prev_text = ""
        legacy_seq += 1
        legacy_partial_rev = 0
        now_ms = _epoch_audio_ms()
        start_ms = last_final_audio_ms
        end_ms = max(now_ms, start_ms + 1)
        ev = SentenceEvent(seq=legacy_seq, revision=0, state="stable_final",
                           text=t, audio_start_ms=start_ms, audio_end_ms=end_ms,
                           boundary_reason=boundary_reason, stream_epoch=stream_epoch,
                           is_replay_candidate=bool(replay_candidate))
        _send_event(ev, dt_ms)

    def _reset_stream_context(base_samples=None):
        nonlocal prev_text, last_full, stream_epoch, epoch_audio_samples, epoch_voiced_ms
        nonlocal last_final_audio_ms, prev_epoch_full, replay_candidate, epoch_base_samples, prev_partial_sig
        nonlocal last_decode_id, last_stable_text, force_feed_blocks, turns
        turns = SpeakerTurns()
        prev_epoch_full = last_full
        prev_text = ""
        last_full = ""
        last_stable_text = ""
        last_decode_id = 0
        replay_candidate = False
        prev_partial_sig = None
        epoch_min_probability[0] = 1.0
        stream_epoch += 1
        # 权威采集时钟：默认取当前已处理块末尾（total=当前块绝对 end_sample）；
        # gap reset 时显式传入下一块绝对 start_sample，后续事件自动跳过缺口，不永久落后。
        epoch_base_samples = int(base_samples) if base_samples is not None else int(total)
        epoch_audio_samples = 0
        epoch_voiced_ms = 0
        last_final_audio_ms = 0
        endpoint_flushed[0] = False
        force_feed_blocks = 0
        preroll.clear()
        if qgate is not None:
            qgate.silence = 0.0
            qgate.gating = False
            qgate._did_reset = False
            qgate._leading_silence = True
        if silero is not None:
            silero.reset()
        if hasattr(backend, "reset_stream"):
            backend.reset_stream()
        if cutter is not None:
            cutter.reset()

    def _handle_audio_gap(gap_start_sample, gap_end_sample, next_start_sample, source):
        """显式音频缺口：先把旧 epoch 未定稿槽定稿，再重置流式上下文到下一块绝对样本号。"""
        gap_samples = max(0, int(gap_end_sample) - int(gap_start_sample))
        if gap_samples <= 0:
            return
        gap_ms = int(round(gap_samples / 16.0))
        old_epoch = stream_epoch
        if cutter is not None and cutter.slots:
            try:
                evs = cutter.finalize_open(boundary_reason="audio_gap",
                                           audio_ms=_epoch_audio_ms(),
                                           replay_candidate=replay_candidate)
                for ev in evs:
                    _send_event(ev, 0.0)
            except Exception as e:  # noqa: BLE001
                emit({"type": "log", "message": "cutter: audio_gap 定稿异常：%s" % e})
        if args.backend == "sensevoice":
            for ev, dt in backend.finish():
                ev.boundary_reason = "audio_gap"
                _send_event(ev, dt)
        _reset_stream_context(base_samples=int(next_start_sample))
        emit({
            "type": "health",
            "kind": "queue_drop",
            "source": source,
            "dropped_ms": int(gap_ms),
            "stream_epoch": int(old_epoch),
            "new_stream_epoch": int(stream_epoch),
        })
        emit({
            "type": "gap",
            "source": source,
            "stream_epoch": int(old_epoch),
            "new_stream_epoch": int(stream_epoch),
            "gap_start_sample": int(gap_start_sample),
            "gap_end_sample": int(gap_end_sample),
            "dropped_samples": int(gap_samples),
            "dropped_ms": int(gap_ms),
            "gap_ms": int(gap_ms),
            "global_audio_start_ms": int(round(gap_start_sample / 16.0)),
            "global_audio_end_ms": int(round(gap_end_sample / 16.0)),
        })
        emit({"type": "log", "message": "audio_gap: 跳过 %.1fs（%d 样本，来源=%s），旧流定稿并重置上下文 epoch %d→%d" % (
            gap_ms / 1000.0, gap_samples, source, old_epoch, stream_epoch)})

    wd = (CutterWatchdog(cutter,
                         log=lambda m: emit({"type": "log", "message": "cutter: " + m}))
          if cutter is not None else None)
    decode_budget = DecodeBudgetTracker(float(args.chunk_sec))

    def process_qwen_block(b, audio_ms=None, block_start_ms=None, voiced_ms=None, speech_probability=None,
                           confirming=False):
        """HV-34：喂一块给 qwen3 → 结构化解码更新 → 句子槽状态机（新解码才确认稳定 + 声学证据）。
        confirming=True：静音端点补一次确认解码——不更新声学概率（避免把尾部静音的 0 概率写进槽），
        只让同文跨第二个 decode_id 稳定，满足 P0-3「任何 final 至少两次解码确认」不变量。"""
        nonlocal prev_text, last_full, last_stable_text, epoch_voiced_ms, replay_candidate, last_decode_id
        now_ms = _epoch_audio_ms() if audio_ms is None else int(audio_ms)
        if block_start_ms is None:
            block_start_ms = max(0, now_ms - int(round(len(b) / 16.0)))
        d0 = time.monotonic()
        upd = backend.feed(b)
        if isinstance(upd, dict):
            raw_text = upd.get("raw_text") or ""
            stable_text = upd.get("stable_text")
            decode_id = int(upd.get("decode_id", 0) or 0)
            is_new_decode = bool(upd.get("is_new_decode", True))
        else:
            raw_text = upd or ""
            stable_text = None
            decode_id = None
            is_new_decode = True
        last_full = raw_text
        if stable_text is not None:
            last_stable_text = stable_text
        if decode_id is not None and is_new_decode:
            last_decode_id = decode_id
        # HV-32 B-4：静音 reset 后若新 epoch 几乎没有新音频推进却回填上一 epoch 旧全文 → 回放候选。
        replay_candidate = is_replay_candidate_full(
            stream_epoch, prev_epoch_full, raw_text, now_ms)
        dt = (time.monotonic() - d0) * 1000.0
        # 一次有效解码只报一次实际处理进度。分句时间、端点补确认和静音不参与健康计数。
        if is_new_decode and not confirming and (speech_probability is None or speech_probability >= 0.5):
            emit({"type": "decode_progress", "processed_t": _global_audio_t_for_ms(now_ms),
                  "stream_epoch": int(stream_epoch), "decode_ms": round(dt, 1)})
        # B2 前瞻健康信号：decode 耗时超过块预算（连续 2 次）就在结果返回前告知 App，
        # 自动兜底不再等 ASR lag 累积到 1800ms 或 120s 长解码卡死之后才反应。
        health = decode_budget.observe(dt, time.monotonic(), int(stream_epoch))
        if health is not None:
            emit(health)
            emit({"type": "log", "message": "health: decode %.0fms 超过块预算 %.0fms（连续 %d 次），已发前瞻过载信号" % (
                dt, decode_budget.budget_ms, decode_budget.consecutive_slow)})
        vms = epoch_voiced_ms if voiced_ms is None else int(voiced_ms)
        if confirming:
            sprob = None
        elif epoch_voiced_ms > 0:
            # 用 epoch 内有声块的最小语音概率，而非触发本次解码的当前块概率：
            # 解码常由尾部静音块触发（当前块 prob=0），不能因此把有效语音槽判成噪声。
            sprob = min(float(epoch_min_probability[0]), 1.0)
        else:
            sprob = 0.0 if speech_probability is None else float(speech_probability)
        finals, prov = cutter.feed(raw_text, audio_ms=now_ms,
                                   block_start_ms=block_start_ms,
                                   replay_candidate=replay_candidate,
                                   decode_id=decode_id,
                                   is_new_decode=is_new_decode,
                                   stable_text=stable_text,
                                   voiced_ms=vms,
                                   speech_probability=sprob)
        had_output = bool(finals or prov)
        for ev in finals:
            _send_event(ev, dt)
        if prov is not None:
            _send_event(prov, dt)
        if wd is not None:
            # 句子槽状态机：看门狗只保留纯观测，不再做旧式 reconcile/重同步输出
            wd.observe(raw_text, had_output)

    def flush_qwen_endpoint():
        """静音端点用 finish_streaming 把 streaming 的滞后 stable_text 提升为整句并喂入断句器。
        真实 Qwen3 流式 stable_text 只稳定到前缀（尾词要更多右侧上下文），静音时不会自己前进；
        这里做一次收尾解码（不额外请求模型，只是 flush pending tail）并让断句器同文确认 ≥2 次后
        仍走统一 _can_finalize（stable_ok + 同文确认 + 声学证据）。每个静音段只做一次。"""
        nonlocal last_full, last_stable_text, last_decode_id
        if args.backend != "qwen3" or not cutter.slots or endpoint_flushed[0]:
            return
        try:
            # R2-4：收尾前补 0.4s 右上下文静音再解码，避免 Qwen3 流式尾词（如 kidding m）截断定稿。
            try:
                upd = backend.feed(__import__("numpy").zeros(6400, dtype=__import__("numpy").float32))
                if isinstance(upd, dict) and upd.get("raw_text"):
                    last_full = (upd.get("raw_text") or "").strip()
            except Exception:  # noqa: BLE001
                pass
            upd = backend.finish()
        except Exception as e:  # noqa: BLE001
            emit({"type": "log", "message": "cutter: endpoint finish 异常：%s" % e})
            endpoint_flushed[0] = True
            return
        full = (upd.get("raw_text") or "").strip() if isinstance(upd, dict) else str(upd or "").strip()
        stable = (upd.get("stable_text") or full) if isinstance(upd, dict) else full
        did = int(upd.get("decode_id", 0) or 0) if isinstance(upd, dict) else int(last_decode_id + 1)
        endpoint_flushed[0] = True
        if not full:
            return
        last_full = full
        last_stable_text = stable
        if did > last_decode_id:
            last_decode_id = did
        now_ms = _epoch_audio_ms()
        try:
            finals, prov = cutter.feed(full, audio_ms=now_ms,
                                       block_start_ms=max(0, now_ms - int(round(len(full) / 16.0))),
                                       replay_candidate=replay_candidate,
                                       decode_id=did or (last_decode_id + 1),
                                       is_new_decode=True, stable_text=stable,
                                       voiced_ms=epoch_voiced_ms, speech_probability=None)
            for ev in finals:
                _send_event(ev, 0.0)
        except Exception as e:  # noqa: BLE001
            emit({"type": "log", "message": "cutter: endpoint feed 异常：%s" % e})
        if args.debug_levels:
            slinfo = [(getattr(sl, "text", "")[:30], getattr(sl, "stable_ok", None), getattr(sl, "stable_confirm_count", None),
                       getattr(sl, "stable_since_decode", None), getattr(sl, "text_first_decode", None),
                       getattr(sl, "same_text_count", None), getattr(sl, "complete", None),
                       getattr(sl, "voiced_ms", None), getattr(sl, "speech_probability", None)) for sl in cutter.slots]
            emit({"type": "log", "message": "endpoint-finish: full=%r stable=%r did=%d decidx=%s slots=%r" % (
                full[:80], stable[:80], did, getattr(cutter, "decode_index", None), slinfo)})

    def confirm_pending_on_silence():
        """静音端点补一次确认解码（P0-3）：短句/停顿前往往只有 1 次 decode，直接 on_silence 会因
        stable_confirm_count<2 无法定稿并在 2.5s reset 时丢句。这里只喂静音块推动一次新解码，
        不改声学证据；若新解码已由 cutter 定稿则不再重复。"""
        nonlocal force_feed_blocks
        if args.backend != "qwen3" or not cutter.slots:
            return
        # 只在槽仍缺第二次确认时才补（已 2 次确认的直接交给 on_silence）
        need = any(getattr(sl, "stable_confirm_count", 0) < 2 or getattr(sl, "stable_since_decode", -1) < 0
                   for sl in cutter.slots)
        if not need:
            return
        before = last_decode_id
        block_ms = int(round(BLOCK / 16.0))
        now_ms = _epoch_audio_ms()
        start_ms = max(0, now_ms - block_ms)
        silence = np.zeros(BLOCK, dtype=np.float32)
        # 端点补确认最多 2 块（1 次新解码通常即推进 decode_id；原 5 块在静音端点会造成 ~1.5s 同步阻塞）。
        max_blocks = 2
        for k in range(max_blocks):
            if not cutter.slots:
                break
            process_qwen_block(silence, audio_ms=now_ms, block_start_ms=start_ms,
                               voiced_ms=epoch_voiced_ms, speech_probability=None, confirming=True)
            if args.debug_levels:
                emit({"type": "log", "message": "confirm-silence: block=%d before=%d now=%d slots=%d full=%r stable=%r" % (
                    k + 1, before, last_decode_id, len(cutter.slots), (last_full or "")[:80], (last_stable_text or "")[:80])})
            if last_decode_id > before:
                break

    def handle_app_resync():
        """App 级看门狗（LocalASR SIGUSR1）：句子槽状态机不做文本重同步；仅绕过静音门控强制喂块。"""
        nonlocal force_feed_blocks
        force_feed_blocks = max(force_feed_blocks, 5)
        if qgate is not None:
            qgate.gating = False
            qgate.silence = 0.0
            qgate._did_reset = True
            qgate._leading_silence = False
        if cutter is not None and (last_full or "").strip():
            emit({"type": "log",
                  "message": "cutter: App resync 指令 → 句子槽状态机保持已定稿句不可变（全文 %d 字，等待稳定/静音端点）" % len(last_full)})
        else:
            _reset_stream_context()
            emit({"type": "log", "message": "cutter: App resync 指令 → 重置识别流并强制喂块 1s"})
        if wd is not None:
            wd.reset_streak(clear_failures=True)

    need = BLOCK_BYTES
    fd = sys.stdin.fileno()
    # 根因修复：stdin 读取与解码解耦；每块携带绝对采集样本号，队列满时丢最旧块但样本号入账，
    # 主循环通过 take_gaps_before() 得到真实缺口并重置流式上下文（不再用已处理样本数当时钟）。
    max_queue_blocks = max(1, int(round(max(0.4, float(args.max_audio_queue_sec)) / BLOCK_SEC)))
    audio_in = AudioInputQueue(max_blocks=max_queue_blocks, batch_input=args.batch_input)
    frame_decoder = FrameDecoder(framed=bool(args.framed_stdin))
    # 根因修复：Swift 的 framed stdin 是每音频回调 ~20ms 的小帧，必须先拼成 0.2s 块，
    # 否则队列容量/静音时钟会被按块数/20ms 放大 10 倍（真机表现为持续 queue_drop + 上下文重置）。
    frame_assembler = FramedAudioAssembler(BLOCK) if args.framed_stdin else None

    def _enqueue_assembled(packets):
        for pkt in packets:
            if pkt.kind == "gap":
                audio_in.submit_framed(KIND_GAP, 0, pkt.start_sample, pkt.n_samples, b"")
            else:
                audio_in.submit_framed(KIND_AUDIO, 0, pkt.start_sample, pkt.n_samples, pkt.data)

    def _stdin_reader():
        pending = b""
        try:
            while True:
                try:
                    part = os.read(fd, max(1, 65536))
                except OSError:
                    break
                if not part:
                    break
                if args.framed_stdin:
                    pending += part
                    try:
                        frames = frame_decoder.feed(pending)
                    except ValueError as e:
                        emit({"type": "error", "message": "framed stdin 解析失败: %s" % e})
                        break
                    pending = bytes(frame_decoder._buf)  # 保留半帧
                    frame_decoder._buf.clear()
                    for kind, _seq, start, n, payload in frames:
                        if frame_assembler is not None:
                            _enqueue_assembled(frame_assembler.feed(kind, _seq, start, n, payload))
                        elif kind == KIND_GAP:
                            audio_in.submit_framed(KIND_GAP, _seq, start, n, b"")
                        else:
                            audio_in.submit_framed(KIND_AUDIO, _seq, start, n, payload)
                else:
                    pending += part
                    while len(pending) >= need:
                        audio_in.submit_raw(pending[:need])
                        pending = pending[need:]
        finally:
            if frame_assembler is not None:
                _enqueue_assembled(frame_assembler.finish())
            audio_in.finish()

    threading.Thread(target=_stdin_reader, daemon=True, name="asr-stdin-reader").start()
    last_qlog_t = time.monotonic()
    last_processed_end_sample = None
    last_dropped_packets_logged = 0
    while True:
        if resync_requested[0]:
            resync_requested[0] = False
            try:
                handle_app_resync()
            except Exception as e:  # noqa: BLE001
                emit({"type": "log", "message": "cutter: App resync 处理异常：%s" % e})
        if args.backend == "qwen3" and args.debug_levels and time.monotonic() - last_qlog_t >= 1.0:
            last_qlog_t = time.monotonic()
            qs = audio_in.qsize()
            dropped_delta = audio_in.dropped_packets_total - last_dropped_packets_logged
            if qs >= max(2, max_queue_blocks // 2) or dropped_delta > 0:
                emit({"type": "log", "message": "queue: 音频积压 %.1fs（%d 块），已丢最旧 %d 块（累计丢 %.1fs）" % (
                    qs * BLOCK_SEC, qs, dropped_delta, audio_in.dropped_samples_total / 16000.0)})
                last_dropped_packets_logged = audio_in.dropped_packets_total
        try:
            packet = audio_in.get(timeout=0.2)
        except queue.Empty:
            continue
        except EOFError:
            break
        if packet.kind == "gap":
            _handle_audio_gap(packet.start_sample, packet.end_sample, packet.end_sample, "swift_pending_drop")
            last_processed_end_sample = max(last_processed_end_sample or 0, packet.end_sample)
            continue
        # 队列丢块区间：处理下一块前先结算 gap + 重置上下文，绝不让缺口两侧拼成一句。
        dropped = audio_in.take_gaps_before(packet.start_sample)
        discontinuity = (last_processed_end_sample is not None
                         and packet.start_sample > last_processed_end_sample)
        if dropped or discontinuity:
            # 缺口合并为一次重置：首尾按绝对样本号，_handle_audio_gap 统计总跳过时长。
            gap_start = dropped[0][0] if dropped else last_processed_end_sample
            if discontinuity:
                gap_end = packet.start_sample
            else:
                gap_end = dropped[-1][1]
            _handle_audio_gap(gap_start, gap_end, packet.start_sample,
                              "queue_drop" if dropped else "capture_discontinuity")
        if packet.kind == "audio" and packet.start_sample >= 0:
            total = packet.end_sample
            # 绝对采集样本号 → 本 epoch 本地毫秒；reset 后自动从 0 开始，不再累计漂移。
            epoch_audio_samples = max(0, total - epoch_base_samples)
            block = np.frombuffer(packet.data, dtype="<f4").astype(np.float32)
            last_processed_end_sample = packet.end_sample
            try:
                d0 = time.monotonic()
                turns.observe(block, max(0, _epoch_audio_ms() - round(len(block) / 16)))
                if args.backend == "qwen3":
                    block_end_ms = _epoch_audio_ms()
                    block_start_ms = max(0, block_end_ms - int(round(len(block) / 16.0)))
                    dbfs = block_dbfs(block)
                    if silero is not None:
                        is_voice, speech_prob = silero.accept(block, dbfs)
                    else:
                        is_voice = vdet.observe(dbfs)
                        speech_prob = soft_speech_probability(is_voice, dbfs)
                    last_probability[0] = float(speech_prob)
                    if is_voice:
                        epoch_voiced_ms += int(round(len(block) / 16.0))
                        if speech_prob > 0:
                            epoch_min_probability[0] = min(epoch_min_probability[0], float(speech_prob))
                        endpoint_flushed[0] = False
                    action = qgate.step(is_voice)
                    if force_feed_blocks > 0:
                        force_feed_blocks -= 1
                        action = SilenceGate.FEED
                        qgate.gating = False
                        qgate.silence = 0.0
                        qgate._did_reset = True
                        qgate._leading_silence = False
                    if args.debug_levels and (audio_in.captured_samples / 16000.0 - debug_last_t) >= 1.0:
                        debug_last_t = audio_in.captured_samples / 16000.0
                        emit({"type": "log",
                              "message": "level: %.1f dBFS voice=%d prob=%.2f action=%s silence=%.1fs" % (
                                  dbfs, 1 if is_voice else 0, speech_prob, action, qgate.silence)})
                    if action == SilenceGate.SKIP:
                        preroll.append((block, block_start_ms, block_end_ms))
                        # HV-33/34：真实静音端点达到阈值 → 句子槽状态机以 silence 定稿（声学证据不足的碎片丢弃）
                        if cutter is not None and cutter.slots and qgate.silence * 1000.0 >= cutter.endpoint_silence_ms:
                            confirm_pending_on_silence()
                            flush_qwen_endpoint()
                            evs = cutter.on_silence(int(qgate.silence * 1000.0), _epoch_audio_ms(),
                                                    replay_candidate=replay_candidate)
                            for ev in evs:
                                _send_event(ev, 0.0)
                            # 根因修复：短停顿定稿后保留流式上下文，只有 SilenceGate.RESET（2.5s 长静音）
                            # 才重建上下文；避免每个句末重置解码器带来的冷启动误差与额外开销。
                        if wd is not None:
                            wd.reset_streak()
                        continue
                    if action == SilenceGate.RESET:
                        # reset 前先让未定稿槽以 silence 定稿，保证文本不丢；再重置模型上下文
                        if cutter is not None and cutter.slots:
                            confirm_pending_on_silence()
                            flush_qwen_endpoint()
                            evs = cutter.on_silence(max(cutter.endpoint_silence_ms, int(qgate.silence * 1000.0)),
                                                    _epoch_audio_ms(), replay_candidate=replay_candidate)
                            for ev in evs:
                                _send_event(ev, 0.0)
                        emit({"type": "log",
                              "message": "silence: 连续静音 %.1fs，重置 Qwen3 流式上下文" % qgate.silence})
                        _reset_stream_context()
                        if wd is not None:
                            wd.reset_streak(clear_failures=True)
                        continue
                    if action == SilenceGate.RESUME:
                        # 一起送入解码器，既不新增一次确认，也不重复累计采样数或 voiced_ms。
                        block, block_start_ms = resume_audio(preroll, block, block_start_ms)
                        if wd is not None:
                            wd.reset_streak()
                        process_qwen_block(block, audio_ms=block_end_ms, block_start_ms=block_start_ms,
                                           voiced_ms=epoch_voiced_ms, speech_probability=speech_prob)
                        continue
                    process_qwen_block(block, audio_ms=block_end_ms, block_start_ms=block_start_ms,
                                       voiced_ms=epoch_voiced_ms, speech_probability=speech_prob)
                elif args.backend == "sensevoice":
                    if args.debug_levels and (audio_in.captured_samples / 16000.0 - debug_last_t) >= 1.0:
                        debug_last_t = audio_in.captured_samples / 16000.0
                        emit({"type": "log", "message": "level: %.1f dBFS voice=1 action=feed" % block_dbfs(block)})
                    # 积压时只跳过预览，始终处理定稿。
                    for ev, dt in backend.feed(block, allow_preview=args.batch_input or audio_in.qsize() < 2):
                        _send_event(ev, dt)
                else:
                    partial, final = backend.feed(block)
                    dt = (time.monotonic() - d0) * 1000.0
                    if final:
                        emit_final(final[1], dt)
                    elif partial:
                        emit_partial(partial[1], dt)
            except Exception as e:  # noqa: BLE001
                emit({"type": "error", "message": f"feed failed: {e}"})
                return 1
            continue

    # EOF：收尾
    try:
        if args.backend == "qwen3":
            t0 = time.monotonic()
            upd = backend.finish()
            if isinstance(upd, dict):
                full = upd.get("raw_text") or ""
                stable_text = upd.get("stable_text")
                decode_id = int(upd.get("decode_id", 0) or 0)
            else:
                full = upd or ""
                stable_text = None
                decode_id = None
            last_stable_text = stable_text or full
            dt = (time.monotonic() - t0) * 1000.0
            # HV-33/34：EOF 由句子槽状态机统一把剩余槽以 eof 定稿，不拆句截尾、不丢文本；
            # 有解码证据时仍要求有效语音时长（无语音的纯静音/幻觉片段会被丢弃）。
            evs = cutter.finish(full=full, audio_ms=_epoch_audio_ms(),
                                replay_candidate=replay_candidate,
                                decode_id=decode_id, is_new_decode=True,
                                stable_text=stable_text,
                                voiced_ms=epoch_voiced_ms,
                                speech_probability=last_probability[0])
            for ev in evs:
                _send_event(ev, dt)
        elif args.backend == "sensevoice":
            for ev, dt in backend.finish():
                _send_event(ev, dt)
        else:
            text = backend.finish()
            if text:
                emit_final(text, 0.0)
    except Exception as e:  # noqa: BLE001
        emit({"type": "error", "message": f"finish failed: {e}"})
    emit({"type": "done"})
    return 0


if __name__ == "__main__":
    sys.exit(main())
