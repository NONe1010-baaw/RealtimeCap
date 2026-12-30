#!/usr/bin/env python3
"""识别桥输入时间线与分帧协议（与 Swift `FramedAudioWriter` 对齐）。

职责：
  * 给每一块 PCM 绑定绝对采集样本号（即使块因队列积压被丢弃，采集时钟也继续前进）；
  * 字节流分帧（magic + kind + seq + start_sample + n_samples + payload），让 Swift 端
    pending 溢出时显式发送 gap 帧，而不是静默丢音频；
  * 记录队列丢块区间，主循环在处理下一块前查询 `take_gaps_before()` 并重置流式上下文。

协议（小端，Python struct "<4sBIQI" = 21 字节头）：
  magic: 4s = b"RCA1"
  kind:  B = 0 audio / 1 gap
  seq:   I = 帧序号（从 0 单调递增）
  start: Q = 绝对起始样本（16 kHz 单声道）
  n:     I = 样本数（gap 帧无 payload，但 n 表示跳过的样本数）
  payload: audio 帧 n*4 字节 float32；gap 帧 0 字节
"""
from __future__ import annotations

import queue
import struct
import threading
from dataclasses import dataclass
from typing import List, Optional, Tuple

FRAME_MAGIC = b"RCA1"
FRAME_HEADER = struct.Struct("<4sBIQI")
FRAME_HEADER_BYTES = FRAME_HEADER.size
KIND_AUDIO = 0
KIND_GAP = 1


@dataclass(frozen=True)
class AudioPacket:
    kind: str          # "audio" | "gap"
    start_sample: int
    end_sample: int
    data: bytes = b""

    @property
    def n_samples(self) -> int:
        return max(0, self.end_sample - self.start_sample)

    @property
    def duration_ms(self) -> int:
        return int(round(self.n_samples / 16.0))


class FrameDecoder:
    """增量解析 framed stdin；遇到不完整帧时缓存，非法 magic 抛 ValueError。"""

    def __init__(self, framed: bool = True):
        self.framed = framed
        self._buf = bytearray()

    def feed(self, data: bytes) -> List[Tuple[int, int, int, int, bytes]]:
        if not self.framed:
            return [(KIND_AUDIO, 0, 0, 0, data)]
        self._buf.extend(data)
        out = []
        while len(self._buf) >= FRAME_HEADER_BYTES:
            magic, kind, seq, start, n = FRAME_HEADER.unpack_from(self._buf, 0)
            if magic != FRAME_MAGIC:
                raise ValueError("bad frame magic %r" % (magic,))
            if kind not in (KIND_AUDIO, KIND_GAP):
                raise ValueError("bad frame kind %r" % (kind,))
            payload_len = n * 4 if kind == KIND_AUDIO else 0
            total = FRAME_HEADER_BYTES + payload_len
            if len(self._buf) < total:
                break
            payload = bytes(self._buf[FRAME_HEADER_BYTES:total])
            del self._buf[:total]
            out.append((kind, seq, start, n, payload))
        return out


def encode_frame(kind: int, seq: int, start_sample: int, n_samples: int, payload: bytes = b"") -> bytes:
    if kind == KIND_AUDIO and len(payload) != n_samples * 4:
        raise ValueError("audio payload size mismatch")
    if kind == KIND_GAP and payload:
        raise ValueError("gap frame must not carry payload")
    return FRAME_HEADER.pack(FRAME_MAGIC, kind, int(seq) & 0xFFFFFFFF, int(start_sample),
                             int(n_samples) & 0xFFFFFFFF) + payload


_DONE = object()


class AudioInputQueue:
    """带绝对采集时钟、队列积压丢最旧块并记录 gap 的输入队列。

    * max_blocks：非 batch 模式的队列块数上限（默认 10 块 = 2.0s @ 0.2s/块）；
    * batch_input=True 时满队列阻塞反压，不丢块；
    * 被丢弃的块不会被遗忘：`dropped_ranges` 保留区间，主循环通过 `take_gaps_before()`
      消费并复位流式上下文；`captured_samples` 永远统计实际收到的全部样本。
    """

    def __init__(self, max_blocks: int = 10, batch_input: bool = False, maxsize: Optional[int] = None):
        self.max_blocks = max(1, int(max_blocks))
        self.batch_input = bool(batch_input)
        capacity = max(1, int(maxsize)) if maxsize is not None else self.max_blocks
        self._q: "queue.Queue[object]" = queue.Queue(maxsize=capacity)
        self._lock = threading.Lock()
        self.captured_samples = 0
        self._dropped: List[Tuple[int, int]] = []
        self.dropped_samples_total = 0
        self.dropped_packets_total = 0
        self._finished = False

    def _note_captured(self, end_sample: int) -> None:
        with self._lock:
            if end_sample > self.captured_samples:
                self.captured_samples = end_sample

    def submit_raw(self, pcm_bytes: bytes) -> AudioPacket:
        """Legacy raw stdin：按顺序给块分配绝对样本号。"""
        n = len(pcm_bytes) // 4
        with self._lock:
            start = self.captured_samples
            end = start + n
            self.captured_samples = end
        return self._enqueue(AudioPacket("audio", start, end, pcm_bytes))

    def submit_framed(self, kind: int, seq: int, start_sample: int, n_samples: int,
                      payload: bytes = b"") -> AudioPacket:
        """Framed stdin：使用帧头给出的绝对样本号；gap 帧也占时间但不解码。"""
        end = int(start_sample) + int(n_samples)
        self._note_captured(end)
        if kind == KIND_GAP:
            return self._enqueue(AudioPacket("gap", int(start_sample), end, b""))
        if len(payload) != int(n_samples) * 4:
            raise ValueError("audio frame payload %d != n_samples*4 %d" % (len(payload), n_samples * 4))
        return self._enqueue(AudioPacket("audio", int(start_sample), end, payload))

    def _drop_one_locked(self) -> Optional[AudioPacket]:
        try:
            old = self._q.get_nowait()
        except queue.Empty:
            return None
        if old is _DONE or not isinstance(old, AudioPacket):
            return None
        if old.n_samples > 0:
            self._dropped.append((old.start_sample, old.end_sample))
            self.dropped_samples_total += old.n_samples
        self.dropped_packets_total += 1
        return old

    def _enqueue(self, packet: AudioPacket) -> AudioPacket:
        if self.batch_input:
            self._q.put(packet)
            return packet
        while True:
            try:
                self._q.put_nowait(packet)
                return packet
            except queue.Full:
                with self._lock:
                    dropped = self._drop_one_locked()
                if dropped is None:
                    # 队列被 done 标记占满或竞态为空：短暂让出再试
                    continue

    def finish(self) -> None:
        self._finished = True
        if self.batch_input:
            self._q.put(_DONE)
            return
        while True:
            try:
                self._q.put_nowait(_DONE)
                return
            except queue.Full:
                with self._lock:
                    self._drop_one_locked()

    def get(self, timeout: float = 0.2) -> AudioPacket:
        item = self._q.get(timeout=timeout)
        if item is _DONE:
            raise EOFError
        return item  # type: ignore[return-value]

    def take_gaps_before(self, sample: int) -> List[Tuple[int, int]]:
        """取出所有结束位置 <= sample 的队列丢块区间（保持时间顺序）。"""
        with self._lock:
            taken = [(a, b) for (a, b) in self._dropped if b <= sample]
            if taken:
                self._dropped = [(a, b) for (a, b) in self._dropped if b > sample]
            return taken

    def drain_all_gaps(self) -> List[Tuple[int, int]]:
        with self._lock:
            taken = list(self._dropped)
            self._dropped = []
            return taken

    def qsize(self) -> int:
        return self._q.qsize()

    def pending_gaps(self) -> List[Tuple[int, int]]:
        with self._lock:
            return list(self._dropped)