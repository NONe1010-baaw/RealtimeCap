#!/usr/bin/env python3
"""SenseVoice 后端预览/定稿契约单测（不加载真实模型，用假 VAD + 假识别器验证事件状态机）。

运行：PYTHONPATH=Resources python3 -m unittest Tests/Python/test_sensevoice_preview.py -v
"""
import os
import sys
import unittest

import numpy as np

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "Resources"))

from asr_bridge import SenseVoiceBackend  # noqa: E402


class _Segment:
    def __init__(self, start, samples):
        self.start = start
        self.samples = samples


class _FakeVAD:
    """按 512 样本窗累计音频；speech_after 样本后开始检测到语音，flush 时把当前段推入结果队列。"""

    def __init__(self, speech_after=512):
        self.speech_after = speech_after
        self.total = 0
        self.queue = []
        self.speech = False
        self.finished = False
        self.cur_start = 0

    def reset(self):
        self.total = 0
        self.queue = []
        self.speech = False
        self.finished = False
        self.cur_start = 0

    def accept_waveform(self, arr):
        before = self.total
        self.total += len(arr)
        if not self.speech and self.total >= self.speech_after:
            self.speech = True
            self.cur_start = before
        if self.finished:
            return

    @property
    def current_segment(self):
        return _Segment(self.cur_start, np.zeros(max(0, self.total - self.cur_start), dtype=np.float32))

    def is_speech_detected(self):
        return self.speech and not self.finished

    def empty(self):
        return not self.queue

    @property
    def front(self):
        return self.queue[0]

    def pop(self):
        self.queue.pop(0)

    def push_segment(self, text_samples):
        """模拟 VAD 判到自然停顿，产出一段完整语音。"""
        seg = _Segment(self.cur_start, np.asarray(text_samples, dtype=np.float32))
        self.queue.append(seg)
        self.speech = False
        self.cur_start = self.total

    def flush(self):
        if self.speech and self.total > self.cur_start:
            self.push_segment(np.zeros(self.total - self.cur_start, dtype=np.float32))
        self.finished = True


class _Stream:
    def __init__(self, text):
        self.result = type("R", (), {"text": text})()

    def accept_waveform(self, sr, samples):
        pass


class _FakeRec:
    def __init__(self, fn):
        self.fn = fn
        self.calls = 0

    def create_stream(self):
        self.calls += 1
        return _Stream(self.fn(self.calls))

    def decode_stream(self, stream):
        pass


class _Harness:
    def __init__(self, fn, speech_after=512):
        self.b = SenseVoiceBackend("unused", "unused", "en", 1)
        self.b.vad = _FakeVAD(speech_after=speech_after)
        self.b.rec = _FakeRec(fn)
        self.b.reset_stream()

    def feed(self, blocks, size=3200, allow_preview=True):
        events = []
        for _ in range(blocks):
            events += self.b.feed(np.zeros(size, dtype=np.float32), allow_preview=allow_preview)
        return events



class SenseVoicePreviewTests(unittest.TestCase):
    def test_preview_emits_during_speech_without_waiting_for_pause(self):
        def decode(n):
            return "hello there" if n <= 1 else ("hello there friend" if n <= 2 else "hello there friend again")

        h = _Harness(decode)
        # 8 * 0.2s = 1.6s 持续语音，期间没有任何 VAD 段结束
        evs = h.feed(8)
        self.assertEqual([(e.state, e.seq) for e, _ in evs], [("provisional", 1), ("provisional", 1)])
        self.assertEqual([e.revision for e, _ in evs], [1, 2])
        self.assertEqual(evs[0][0].text, "hello there")
        self.assertEqual(evs[1][0].text, "hello there friend")
        self.assertEqual(evs[0][0].audio_start_ms, 0)
        self.assertLess(evs[0][0].audio_end_ms, evs[1][0].audio_end_ms)

    def test_single_word_guess_waits_one_block_before_preview(self):
        h = _Harness(lambda n: "Hello." if n <= 1 else ("Hello." if n <= 2 else "Hello there"))
        evs = h.feed(2)
        self.assertEqual(evs, [], "单个英文猜词先等一块确认，不在第一块闪现")
        evs = h.feed(1)
        self.assertEqual([(e.state, e.text) for e, _ in evs], [("provisional", "Hello.")])

    def test_allow_preview_false_skips_previews_but_keeps_finals(self):
        h = _Harness(lambda n: "hello there")
        evs = h.feed(6, allow_preview=False)
        self.assertEqual(evs, [])
        h.b.vad.push_segment(np.zeros(512, dtype=np.float32))
        evs = h.b.feed(np.zeros(3200, dtype=np.float32), allow_preview=False)
        self.assertEqual([(e.state, e.seq, e.boundary_reason) for e, _ in evs],
                         [("stable_final", 1, "backend_final")])
        self.assertEqual(evs[0][0].text, "hello there")

    def test_final_ends_segment_and_next_segment_gets_new_seq(self):
        h = _Harness(lambda n: "hello there")
        evs = h.feed(4)
        self.assertEqual(evs[-1][0].state, "provisional")
        h.b.vad.push_segment(np.zeros(512, dtype=np.float32))
        finals = h.b.feed(np.zeros(512, dtype=np.float32))
        self.assertEqual([(e.state, e.seq, e.boundary_reason) for e, _ in finals],
                         [("stable_final", 1, "backend_final")])
        # 下一段重新从 seq=2 / revision=1 开始
        evs = h.feed(4)
        self.assertEqual([(e.state, e.seq) for e, _ in evs], [("provisional", 2)])
        self.assertEqual(evs[0][0].revision, 1)

    def test_invalid_punctuation_only_preview_is_dropped(self):
        h = _Harness(lambda n: "." )
        evs = h.feed(4)
        self.assertEqual(evs, [])
        h.b.vad.push_segment(np.zeros(512, dtype=np.float32))
        self.assertEqual(h.b.feed(np.zeros(512, dtype=np.float32)), [])

    def test_finish_flushes_queued_segment_and_tail_remainder(self):
        h = _Harness(lambda n: "hello there", speech_after=0)
        # 3200 = 6*512 + 128：128 样本尾巴留在 tail，finish 时补喂并 flush 出定稿
        h.b.feed(np.zeros(3200, dtype=np.float32), allow_preview=False)
        self.assertEqual(len(h.b.tail), 128)
        evs = h.b.finish()
        self.assertEqual(len(h.b.tail), 0)
        self.assertEqual([(e.state, e.seq) for e, _ in evs], [("stable_final", 1)])
        self.assertEqual(evs[0][0].text, "hello there")


if __name__ == "__main__":
    unittest.main()
