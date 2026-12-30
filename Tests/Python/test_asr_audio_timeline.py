#!/usr/bin/env python3
"""P0-1 回归：采集时钟不随丢块缩水、gap 区间保留、framed 协议解析。"""
import os
import queue
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "Resources"))

from asr_audio_timeline import (AudioInputQueue, FrameDecoder, KIND_AUDIO, KIND_GAP,
                                encode_frame, FRAME_HEADER_BYTES)


class AudioTimelineTests(unittest.TestCase):
    def test_drop_oldest_keeps_capture_clock_and_reports_gap(self):
        q = AudioInputQueue(max_blocks=3)
        packet_size = 3200 * 4  # 0.2s
        for i in range(6):
            q.submit_raw(bytes(packet_size))
        # 实际一共采集了 6 块，无论队列只剩 3 块，采集时钟绝不能缩水
        self.assertEqual(q.captured_samples, 6 * 3200)
        self.assertEqual(q.qsize(), 3)
        self.assertEqual(q.dropped_samples_total, 3 * 3200)
        # 队列里应是最新 3 块：start_sample = 3,4,5 块
        first = q.get(timeout=0.1)
        second = q.get(timeout=0.1)
        third = q.get(timeout=0.1)
        self.assertEqual((first.start_sample, first.end_sample), (3 * 3200, 4 * 3200))
        self.assertEqual((second.start_sample, second.end_sample), (4 * 3200, 5 * 3200))
        self.assertEqual((third.start_sample, third.end_sample), (5 * 3200, 6 * 3200))
        gaps = q.take_gaps_before(first.start_sample)
        self.assertEqual(gaps, [(0, 3200), (3200, 6400), (6400, 9600)])
        self.assertEqual(q.take_gaps_before(third.start_sample), [], "gap 区间只消费一次")

    def test_batch_input_never_drops(self):
        q = AudioInputQueue(max_blocks=2, batch_input=True)
        import threading
        consumed = []

        def take():
            for _ in range(4):
                consumed.append(q.get(timeout=1.0))
        t = threading.Thread(target=take, daemon=True)
        t.start()
        for _ in range(4):
            q.submit_raw(bytes(3200 * 4))
        t.join(timeout=1.0)
        self.assertEqual(len(consumed), 4)
        self.assertEqual(q.dropped_samples_total, 0)
        self.assertEqual(q.captured_samples, 4 * 3200)

    def test_framed_gap_is_queued_and_advances_clock(self):
        q = AudioInputQueue(max_blocks=8)
        pcm = b"\x00" * (3200 * 4)
        a = q.submit_framed(KIND_AUDIO, 0, 0, 3200, pcm)
        gap = q.submit_framed(KIND_GAP, 1, 3200, 6400, b"")
        b = q.submit_framed(KIND_AUDIO, 2, 9600, 3200, pcm)
        self.assertEqual((a.start_sample, a.end_sample), (0, 3200))
        self.assertEqual((gap.kind, gap.start_sample, gap.end_sample), ("gap", 3200, 9600))
        self.assertEqual((b.start_sample, b.end_sample), (9600, 12800))
        self.assertEqual(q.captured_samples, 12800)

    def test_framed_roundtrip_with_split_bytes(self):
        pcm = bytes(range(64)) + bytes(64)
        gap_frame = encode_frame(KIND_GAP, 0, 0, 6400)
        audio_frame = encode_frame(KIND_AUDIO, 1, 6400, len(pcm) // 4, pcm)
        stream = gap_frame + audio_frame
        dec = FrameDecoder(framed=True)
        out = []
        # 故意按 7 字节切片，验证半帧缓存
        for i in range(0, len(stream), 7):
            out.extend(dec.feed(stream[i:i + 7]))
        self.assertEqual(len(out), 2)
        self.assertEqual((out[0][0], out[0][3], out[0][4]), (KIND_GAP, 6400, b""))
        self.assertEqual((out[1][0], out[1][2], out[1][3], out[1][4]), (KIND_AUDIO, 6400, len(pcm) // 4, pcm))

    def test_bad_magic_rejected(self):
        dec = FrameDecoder(framed=True)
        with self.assertRaises(ValueError):
            dec.feed(b"XXXX" + b"\x00" * 20)

    def test_header_size_constant(self):
        self.assertEqual(FRAME_HEADER_BYTES, 21)


if __name__ == "__main__":
    unittest.main()
