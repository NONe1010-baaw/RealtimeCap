#!/usr/bin/env python3
"""RealtimeCap 本地 ASR 桥（Swift 子进程 ↔ Python）。

App 端（LocalASR.swift）把系统音频重采样成 16 kHz 单声道 float32，按 0.2s 一块写进本进程的
stdin；本进程把识别结果按行 JSON 写到 stdout。一行一条，UTF-8，不缓冲（每行 flush）。

stdin : little-endian float32 PCM，16 kHz 单声道（无文件头）
stdout: 每行一个 JSON 对象
    {"type":"ready","backend":"qwen3","load_ms":512}
    {"type":"partial","text":"...","audio_t":2.0,"decode_ms":340.2}
    {"type":"final","text":"...","audio_t":4.0,"decode_ms":120.5}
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
import os
import sys
import time

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from asr_sentence_cutter import SentenceCutter, ends_sentence  # 断句模块（独立文件，见其头部注释）

BLOCK = 3200  # 0.2 s @ 16 kHz


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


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
        self.stream.accept_waveform(16000, block)
        while self.rec.is_ready(self.stream):
            self.rec.decode_stream(self.stream)
        full = self.rec.get_result(self.stream)
        full = getattr(full, "text", full) or ""
        partial, final = self.cutter.cut_sentence(full)
        if partial:
            self.last_change_t = self.total_t
        if final:
            self.last_change_t = self.total_t
            return ("partial", partial), ("final", final)
        # 静音端点：zipformer 不吐标点，文本 0.8s 不再变化就当一句说完
        if full.strip() and (self.total_t - self.last_change_t) >= 0.8:
            self.rec.reset(self.stream)
            self.cutter.reset()
            self.last_change_t = self.total_t
            return None, ("final", full.strip())
        if partial:
            return ("partial", partial), None
        return None, None

    def finish(self):
        self.stream.input_finished()
        while self.rec.is_ready(self.stream):
            self.rec.decode_stream(self.stream)
        full = self.rec.get_result(self.stream)
        full = getattr(full, "text", full) or ""
        text = full[self.cutter.cut:].strip() if len(full) >= self.cutter.cut else full.strip()
        return text


# ------------------------------------------------------------------ main loop


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--backend", required=True, choices=["qwen3", "sensevoice", "zipformer"])
    ap.add_argument("--model-dir", required=True)
    ap.add_argument("--vad", default=None, help="silero_vad.onnx（sensevoice 用）")
    ap.add_argument("--lang", default=None, help="en/zh/ja/ko/...；None=自动")
    ap.add_argument("--chunk-sec", type=float, default=2.0)
    ap.add_argument("--threads", type=int, default=6)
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
    prev_text = ""       # 上一句「已发出」的文本（去重用）
    cutter = SentenceCutter(confirm_wait=args.chunk_sec) if args.backend == "qwen3" else None

    def emit_partial(text, dt_ms):
        nonlocal prev_text
        t = (text or "").strip()
        if not t or t == prev_text:
            return
        prev_text = t
        emit({"type": "partial", "text": t,
              "audio_t": round(total / 16000.0, 3),
              "decode_ms": round(dt_ms, 1)})

    def emit_final(text, dt_ms):
        nonlocal prev_text
        t = (text or "").strip()
        if not t:
            return
        prev_text = ""
        emit({"type": "final", "text": t,
              "audio_t": round(total / 16000.0, 3),
              "decode_ms": round(dt_ms, 1)})

    need = BLOCK * 4
    raw = b""
    while True:
        part = stdin.read(need - len(raw)) if len(raw) < need else b""
        if not part:
            break
        raw += part
        while len(raw) >= need:
            chunk_bytes, raw = raw[:need], raw[need:]
            block = np.frombuffer(chunk_bytes, dtype="<f4").astype(np.float32)
            total += block.size
            try:
                d0 = time.monotonic()
                if args.backend == "qwen3":
                    full = backend.feed(block)
                    dt = (time.monotonic() - d0) * 1000.0
                    partial, final = cutter.cut_sentence(full)
                    if final:
                        emit_final(final, dt)
                    if partial:
                        emit_partial(partial, dt)
                elif args.backend == "sensevoice":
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

    # EOF：收尾
    try:
        if args.backend == "qwen3":
            t0 = time.monotonic()
            full = backend.finish()
            dt = (time.monotonic() - t0) * 1000.0
            _, final = cutter.cut_sentence(full)
            if final:
                emit_final(final, dt)
            # 收尾：候选句/未定稿的尾巴强制定稿（不然最后一句会留在 partial 不落）
            tail = full[cutter.cut:].strip()
            if tail:
                emit_final(tail, dt)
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