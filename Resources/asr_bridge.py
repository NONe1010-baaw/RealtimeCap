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
    sensevoice  sherpa-onnx SenseVoice + silero VAD   —— 本地老式（VAD 一句一解）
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
import select
import signal
import sys
import time
from collections import deque

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from asr_sentence_cutter import SentenceCutter, SentenceEvent, ends_sentence  # 断句模块（句子槽状态机，见其头部注释）

BLOCK = 3200  # 0.2 s @ 16 kHz
BLOCK_SEC = BLOCK / 16000.0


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


class SilenceGate:
    """Qwen3 流式静音门控纯状态机（不碰模型/IO，单独可测）。

    0.2s 一块：
      · 连续静音 < gate_sec(0.8s)         → feed（短停顿照常喂，防止句尾/字头被切）
      · 连续静音 >= gate_sec               → skip（暂停喂 Qwen3，避免在静音上产生幻觉）
      · 连续静音 >= reset_sec(2.5s)        → 第一次返回 reset_and_skip（重置流式上下文）
      · 静音门控中重新检测到声音           → resume（调用方把预存的 0.4s 音频一起喂回）
    """

    FEED = "feed"
    SKIP = "skip"
    RESET = "reset_and_skip"
    RESUME = "resume"

    def __init__(self, gate_sec=0.8, reset_sec=2.5, block_sec=BLOCK_SEC):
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

    def __init__(self, model_dir, lang, chunk_sec):
        self.model_dir = model_dir
        self.lang = lang
        self.chunk_sec = chunk_sec
        self.model = None
        self.state = None

    def load(self):
        from mlx_qwen3_asr import load_model
        from mlx_qwen3_asr.streaming import init_streaming

        self.model, _cfg = load_model(self.model_dir)
        self.state = init_streaming(
            model=self.model_dir,
            chunk_size_sec=self.chunk_sec,
            max_context_sec=30.0,
            language=self.lang,
        )

    def feed(self, block):
        from mlx_qwen3_asr.streaming import feed_audio

        self.state = feed_audio(block, self.state, model=self.model)
        return self.state.text

    def reset_stream(self):
        """静音重置：重新 init_streaming（保留语言），清空 30s 上下文与累计幻觉。"""
        from mlx_qwen3_asr.streaming import init_streaming

        self.state = init_streaming(
            model=self.model_dir,
            chunk_size_sec=self.chunk_sec,
            max_context_sec=30.0,
            language=self.lang,
        )

    def finish(self):
        from mlx_qwen3_asr.streaming import finish_streaming

        self.state = finish_streaming(self.state, model=self.model)
        return self.state.text


class SenseVoiceBackend:
    """sherpa-onnx SenseVoice（离线）+ silero VAD 分段：一句说完解一次。"""

    name = "sensevoice"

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
        cfg.silero_vad.max_speech_duration = 15.0
        cfg.silero_vad.window_size = 512
        cfg.sample_rate = 16000
        cfg.num_threads = 1
        self.vad = sherpa_onnx.VoiceActivityDetector(cfg, buffer_size_in_seconds=120)

    def _decode(self, samples):
        s = self.rec.create_stream()
        s.accept_waveform(16000, samples)
        self.rec.decode_stream(s)
        return (s.result.text or "").strip()

    def feed(self, block):
        """返回 (completed_text, decode_ms)；没说完返回 (\"\", 0)。"""
        self.vad.accept_waveform(block)
        if self.vad.empty():
            return "", 0.0
        t0 = time.monotonic()
        parts = []
        while not self.vad.empty():
            seg = self.vad.front
            arr = np.asarray(seg.samples, dtype=np.float32).copy()
            self.vad.pop()
            txt = self._decode(arr)
            if txt:
                parts.append(txt)
        return "".join(parts), (time.monotonic() - t0) * 1000.0

    def finish(self):
        # 把 VAD 里残留的尾巴冲出来，没被 VAD 判成一段的音频不硬解（宁缺勿错）
        self.vad.flush()
        t0 = time.monotonic()
        parts = []
        while not self.vad.empty():
            seg = self.vad.front
            arr = np.asarray(seg.samples, dtype=np.float32).copy()
            self.vad.pop()
            txt = self._decode(arr)
            if txt:
                parts.append(txt)
        return "".join(parts), (time.monotonic() - t0) * 1000.0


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
    ap.add_argument("--vad", default=None, help="silero_vad.onnx（sensevoice 用）")
    ap.add_argument("--lang", default=None, help="en/zh/ja/ko/...；None=自动")
    ap.add_argument("--chunk-sec", type=float, default=2.0)
    ap.add_argument("--threads", type=int, default=6)
    ap.add_argument("--silence-dbfs", type=float, default=-65.0,
                    help="qwen3 人声电平绝对兜底（dBFS，默认 -65；另按最近 8s 底噪/峰值自适应）")
    ap.add_argument("--silence-margin-db", type=float, default=4.0,
                    help="自适应阈值：底噪以上多少 dB 算人声（默认 4）")
    ap.add_argument("--silence-window-sec", type=float, default=8.0,
                    help="自适应底噪/峰值统计窗口（秒，默认 8）")
    ap.add_argument("--silence-gate-sec", type=float, default=0.8,
                    help="qwen3 连续静音超过该秒数后暂停喂块（默认 0.8）")
    ap.add_argument("--silence-reset-sec", type=float, default=2.5,
                    help="qwen3 连续静音超过该秒数后重置流式上下文（默认 2.5）")
    ap.add_argument("--debug-levels", action="store_true",
                    help="每秒输出一行输入电平/门控决策日志（level: ... dBFS）")
    args = ap.parse_args()

    t_load = time.monotonic()
    try:
        if args.backend == "qwen3":
            backend = Qwen3Backend(args.model_dir, args.lang, args.chunk_sec)
        elif args.backend == "sensevoice":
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
    last_final_audio_ms = 0
    prev_partial_sig = None
    prev_epoch_full = ""
    replay_candidate = False
    cutter = (SentenceCutter(confirm_wait=args.chunk_sec,
                             log=lambda m: emit({"type": "log", "message": "cutter: " + m}))
              if args.backend == "qwen3" else None)
    qgate = (SilenceGate(args.silence_gate_sec, args.silence_reset_sec, BLOCK_SEC)
             if args.backend == "qwen3" else None)
    vdet = (AdaptiveVoiceDetector(window_sec=args.silence_window_sec, block_sec=BLOCK_SEC,
                                  margin_db=args.silence_margin_db,
                                  min_voice_dbfs=args.silence_dbfs)
            if args.backend == "qwen3" else None)
    # 静音门控期间保留最近 1.0s 音频（5 块），恢复说话时一起喂回，防止切掉字头。
    preroll = deque(maxlen=max(1, int(round(1.0 / BLOCK_SEC))))
    debug_last_t = -1.0
    # App 级看门狗发 SIGUSR1（resync 指令）→ 立即重同步断句；同时强制绕过静音门控 1 秒，
    # 避免自适应门控误判安静人声造成「采集有人声但桥永远不喂模型」。
    resync_requested = [False]
    force_feed_blocks = 0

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
        base = {
            "text": text,
            "audio_t": _global_audio_t_for_ms(ev.audio_end_ms),
            "decode_ms": round(dt_ms, 1),
            "stream_epoch": int(stream_epoch),
            "seq": int(ev.seq),
            "revision": int(ev.revision),
            "audio_start_ms": int(ev.audio_start_ms),
            "audio_end_ms": int(ev.audio_end_ms),
            "boundary_reason": ev.boundary_reason,
            "is_replay_candidate": bool(ev.is_replay_candidate or replay_candidate),
        }
        if ev.state == "provisional":
            sig = (stream_epoch, ev.seq, ev.revision, text, bool(ev.is_replay_candidate or replay_candidate))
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
        """兼容旧后端（sensevoice/zipformer）/日志：发 provisional 事件（带完整实例字段）。"""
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

    def _reset_stream_context():
        nonlocal prev_text, last_full, stream_epoch, epoch_audio_samples
        nonlocal last_final_audio_ms, prev_epoch_full, replay_candidate, epoch_base_samples, prev_partial_sig
        prev_epoch_full = last_full
        prev_text = ""
        last_full = ""
        replay_candidate = False
        prev_partial_sig = None
        stream_epoch += 1
        epoch_base_samples = total
        epoch_audio_samples = 0
        last_final_audio_ms = 0
        preroll.clear()
        if hasattr(backend, "reset_stream"):
            backend.reset_stream()
        if cutter is not None:
            cutter.reset()

    wd = (CutterWatchdog(cutter,
                         log=lambda m: emit({"type": "log", "message": "cutter: " + m}))
          if cutter is not None else None)

    def process_qwen_block(b):
        """HV-33：喂一块给 qwen3 → 句子槽状态机 feed（真实块时钟）→ 发 provisional / stable_final。"""
        nonlocal prev_text, last_full, epoch_audio_samples, replay_candidate
        block_start_ms = _epoch_audio_ms()
        epoch_audio_samples += int(len(b))
        d0 = time.monotonic()
        full = backend.feed(b) or ""
        last_full = full
        # HV-32 B-4：静音 reset 后若新 epoch 几乎没有新音频推进却回填上一 epoch 旧全文 → 回放候选。
        replay_candidate = is_replay_candidate_full(
            stream_epoch, prev_epoch_full, full, _epoch_audio_ms())
        dt = (time.monotonic() - d0) * 1000.0
        finals, prov = cutter.feed(full, audio_ms=_epoch_audio_ms(),
                                   block_start_ms=block_start_ms,
                                   replay_candidate=replay_candidate)
        had_output = bool(finals or prov)
        for ev in finals:
            _send_event(ev, dt)
        if prov is not None:
            _send_event(prov, dt)
        if wd is not None:
            # 句子槽状态机：看门狗只保留纯观测，不再做旧式 reconcile/重同步输出
            wd.observe(full, had_output)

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

    need = BLOCK * 4
    raw = b""
    fd = sys.stdin.fileno()
    while True:
        if resync_requested[0]:
            resync_requested[0] = False
            try:
                handle_app_resync()
            except Exception as e:  # noqa: BLE001
                emit({"type": "log", "message": "cutter: App resync 处理异常：%s" % e})
        if len(raw) >= need:
            chunk_bytes, raw = raw[:need], raw[need:]
            block = np.frombuffer(chunk_bytes, dtype="<f4").astype(np.float32)
            total += block.size
            if args.backend != "qwen3":
                epoch_audio_samples += int(block.size)
            try:
                d0 = time.monotonic()
                if args.backend == "qwen3":
                    dbfs = block_dbfs(block)
                    is_voice = vdet.observe(dbfs)
                    action = qgate.step(is_voice)
                    if force_feed_blocks > 0:
                        force_feed_blocks -= 1
                        action = SilenceGate.FEED
                        qgate.gating = False
                        qgate.silence = 0.0
                        qgate._did_reset = True
                        qgate._leading_silence = False
                    if args.debug_levels and (total / 16000.0 - debug_last_t) >= 1.0:
                        debug_last_t = total / 16000.0
                        emit({"type": "log",
                              "message": "level: %.1f dBFS voice=%d action=%s silence=%.1fs" % (
                                  dbfs, 1 if is_voice else 0, action, qgate.silence)})
                    if action == SilenceGate.SKIP:
                        preroll.append((block, dbfs))
                        # HV-33 B-2：真实静音端点达到阈值 → 句子槽状态机以 silence 定稿（不用 App 墙钟/译文标点）
                        if cutter is not None and cutter.slots and qgate.silence * 1000.0 >= cutter.endpoint_silence_ms:
                            evs = cutter.on_silence(int(qgate.silence * 1000.0), _epoch_audio_ms(),
                                                    replay_candidate=replay_candidate)
                            for ev in evs:
                                _send_event(ev, 0.0)
                        if wd is not None:
                            wd.reset_streak()
                        continue
                    if action == SilenceGate.RESET:
                        # reset 前先让未定稿槽以 silence 定稿，保证文本不丢；再重置模型上下文
                        if cutter is not None and cutter.slots:
                            evs = cutter.on_silence(max(cutter.endpoint_silence_ms, int(qgate.silence * 1000.0)),
                                                    _epoch_audio_ms(), replay_candidate=replay_candidate)
                            for ev in evs:
                                _send_event(ev, 0.0)
                        preroll.clear()
                        preroll.append((block, dbfs))
                        emit({"type": "log",
                              "message": "silence: 连续静音 %.1fs，重置 Qwen3 流式上下文" % qgate.silence})
                        _reset_stream_context()
                        if wd is not None:
                            wd.reset_streak(clear_failures=True)
                        continue
                    if action == SilenceGate.RESUME:
                        # 把预存的最近 1.0s + 当前有声块一起喂给新窗口，避免切掉字头。
                        # 纯数字静音块（远低于人声兜底）不喂：否则 1s 纯静音会让模型先幻觉出 "I./Okay."。
                        keep = [b for b, db in list(preroll) + [(block, dbfs)]
                                if db > args.silence_dbfs - 5.0]
                        preroll.clear()
                        if wd is not None:
                            wd.reset_streak()
                        for b in (keep or [block]):
                            process_qwen_block(b)
                        continue
                    process_qwen_block(block)
                elif args.backend == "sensevoice":
                    if args.debug_levels and (total / 16000.0 - debug_last_t) >= 1.0:
                        debug_last_t = total / 16000.0
                        emit({"type": "log", "message": "level: %.1f dBFS voice=1 action=feed" % block_dbfs(block)})
                    text, dt = backend.feed(block)
                    if text:
                        emit_final(text, dt)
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
        # 不足 4 块：用 select 带 0.2s 超时读 stdin，保证 SIGUSR1 能被及时处理。
        try:
            r, _, _ = select.select([fd], [], [], 0.2)
        except (OSError, ValueError):
            r = [fd]
        if not r:
            continue
        try:
            part = os.read(fd, max(1, need - len(raw)))
        except OSError:
            break
        if not part:
            break
        raw += part

    # EOF：收尾
    try:
        if args.backend == "qwen3":
            t0 = time.monotonic()
            full = backend.finish() or ""
            dt = (time.monotonic() - t0) * 1000.0
            # HV-33：EOF 由句子槽状态机统一把剩余槽以 eof 定稿，不拆句截尾、不丢文本
            evs = cutter.finish(full=full, audio_ms=_epoch_audio_ms(),
                                replay_candidate=replay_candidate)
            for ev in evs:
                _send_event(ev, dt)
        elif args.backend == "sensevoice":
            text, dt = backend.finish()
            if text:
                emit_final(text, dt)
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
