#!/usr/bin/env python3
"""阶段二 P1-5：桥端逐 0.2s 喂块 + 长句流式分词的音频时钟回归。"""
import os
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "Resources"))

import asr_bridge  # noqa: E402
from asr_sentence_cutter import SentenceCutter  # noqa: E402


class Stage2StreamingTests(unittest.TestCase):
    def test_bridge_feeds_one_200ms_block_not_four(self):
        # 旧逻辑 need = BLOCK * 4 会平白攒 0.8s 再喂流式解码器；P1-5 起每次只喂 1 块（0.2s）。
        self.assertEqual(asr_bridge.STREAM_FEED_BLOCKS, 1)
        self.assertEqual(asr_bridge.BLOCK, 3200)
        self.assertAlmostEqual(asr_bridge.BLOCK_SEC, 0.2, places=6)
        # 阶段三回归：stdin 是 float32（4 字节/采样），0.2s 块必须是 3200*4=12800 字节；
        # 漏 *4 会被切成 0.05s，静音/音频时钟 4 倍速推进并导致批量输入丢块。
        self.assertEqual(asr_bridge.BLOCK_BYTES, 12800)

    def test_long_sentence_streaming_audio_clock_never_stalls(self):
        """6s 无标点长句流式喂入：每个 partial 的 audio_end_ms 必须跟着真实音频时钟前进，不能停在旧分块。"""
        cutter = SentenceCutter()
        words = ["This", "is", "a", "long", "sentence", "that", "keeps", "going",
                 "without", "any", "punctuation", "for", "about", "ten", "seconds"]
        full = ""
        seen_partials = []
        audio_ms = 0
        decode_id = 0
        # 200ms 一块喂 30 块 = 6s（低于 7s clause_stable 阈值）；每 0.6s 一次新解码模拟 Qwen3 流式分块
        for step in range(1, 31):
            audio_ms = step * 200
            if step % 3 == 0 or step == 1 or step == 30:
                decode_id += 1
                idx = min(len(words), max(1, round(step / 30 * len(words))))
                full = " ".join(words[:idx])
                finals, prov = cutter.feed(full, audio_ms=audio_ms, block_start_ms=0,
                                           decode_id=decode_id, is_new_decode=True,
                                           stable_text=None, voiced_ms=audio_ms,
                                           speech_probability=0.95)
                self.assertEqual(finals, [], "长句没有标点/端点前不得提前定稿")
                self.assertIsNotNone(prov, "新解码应给出开放句槽 provisional")
                self.assertEqual(prov.audio_end_ms, audio_ms,
                                 "provisional 音频终点必须跟随当前音频时钟")
                seen_partials.append((audio_ms, prov.audio_end_ms, prov.revision))
            else:
                # 同一解码内的 200ms 回调：只推进音频时钟
                cutter.feed(full, audio_ms=audio_ms, block_start_ms=0,
                            decode_id=decode_id, is_new_decode=False,
                            stable_text=None, voiced_ms=audio_ms,
                            speech_probability=0.95)
        self.assertGreaterEqual(len(seen_partials), 8)
        self.assertTrue(all(end == clock for clock, end, _ in seen_partials))
        self.assertEqual(seen_partials[-1][0], 6000)
        # EOF 定稿：完整文本 + 最新音频终点
        finals = cutter.finish(full=full, audio_ms=6200, voiced_ms=6200,
                               speech_probability=0.95, decode_id=decode_id + 1,
                               is_new_decode=True)
        self.assertEqual(len(finals), 1)
        self.assertEqual(finals[0].text, full)
        self.assertEqual(finals[0].audio_end_ms, 6200)
        self.assertEqual(finals[0].boundary_reason, "eof")


if __name__ == "__main__":
    unittest.main()
