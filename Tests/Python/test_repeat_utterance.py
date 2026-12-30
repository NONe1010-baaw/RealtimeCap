#!/usr/bin/env python3
"""HV-33 重复语音/同文新句在句子槽状态机下的契约测试。

每遍重复都分配新 seq/句子事件（不按文本去重）；已定稿句不重发；EOF 保留所有重复句。
"""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "Resources"))
import asr_sentence_cutter as m  # noqa: E402


class RepeatUtterancePythonTests(unittest.TestCase):

    def _drive(self, c, full, audio_start=0, block_ms=300, blocks=3):
        finals = []
        for i in range(blocks):
            f, _ = c.feed(full, audio_ms=audio_start + block_ms * (i + 1), block_start_ms=audio_start)
            finals.extend(f)
        return finals

    def test_chinese_short_repeat_three_times(self):
        c = m.SentenceCutter()
        finals = self._drive(c, "好的。好的。好的。", 0)
        self.assertEqual([e.text for e in finals], ["好的。", "好的。", "好的。"])
        self.assertEqual(len({e.seq for e in finals}), 3)
        self.assertTrue(all(e.boundary_reason == "punctuation_stable" for e in finals))

    def test_chinese_long_repeat(self):
        c = m.SentenceCutter()
        full = "这个方案我觉得可以。这个方案我觉得可以。"
        finals = self._drive(c, full, 0)
        self.assertEqual([e.text for e in finals], ["这个方案我觉得可以。"] * 2)
        self.assertEqual(len({e.seq for e in finals}), 2)

    def test_pause_reset_then_repeat_still_emits_new_seq(self):
        c = m.SentenceCutter()
        f1 = self._drive(c, "好的。", 0)
        self.assertEqual([e.text for e in f1], ["好的。"])
        ep0, seq0 = c.epoch, f1[0].seq
        c.reset()
        f2 = self._drive(c, "好的。", 0)
        self.assertEqual([e.text for e in f2], ["好的。"])
        self.assertEqual(f2[0].stream_epoch, ep0 + 1)
        self.assertGreater(f2[0].seq, seq0)
        # 一次静音后同一 full 内重复两遍仍各自新 seq
        c.reset()
        f3 = self._drive(c, "好的。好的。", 0)
        self.assertEqual([e.text for e in f3], ["好的。", "好的。"])
        self.assertEqual(len({e.seq for e in f3}), 2)

    def test_chorus_variants_and_elongation(self):
        c = m.SentenceCutter()
        full = "You found me, you found me. You found me-e-e-e-e."
        finals = self._drive(c, full, 0)
        self.assertEqual([e.text for e in finals],
                         ["You found me, you found me.", "You found me-e-e-e-e."])
        c.reset()
        full2 = "You found me. You found me, you found me. You found me-e-e-e-e."
        f2 = self._drive(c, full2, 0)
        self.assertEqual([e.text for e in f2], [
            "You found me.", "You found me, you found me.", "You found me-e-e-e-e."
        ])
        self.assertEqual(len({e.seq for e in f2}), 3)

    def test_okay_wait_and_eof_flush_repeats(self):
        c = m.SentenceCutter()
        finals = self._drive(c, "Okay. Wait! Okay. Wait!", 0)
        self.assertEqual([e.text for e in finals], ["Okay.", "Wait!", "Okay.", "Wait!"])
        c.reset()
        f2 = self._drive(c, "Okay. Okay. Okay.", 0)
        self.assertEqual([e.text for e in f2], ["Okay."] * 3)
        c.reset()
        c.feed("Wait! Wait!", audio_ms=300, decode_id=1, stable_text="Wait! Wait!",
               voiced_ms=300, speech_probability=0.9)
        evs = c.finish(full="Wait! Wait!", audio_ms=500, decode_id=2,
                       stable_text="Wait! Wait!", voiced_ms=500, speech_probability=0.9)
        self.assertEqual([e.text for e in evs], ["Wait!", "Wait!"])
        self.assertEqual(len({e.seq for e in evs}), 2)
        self.assertTrue(all(e.boundary_reason for e in evs))

    def test_continuation_not_lost(self):
        c = m.SentenceCutter()
        f1, p1 = c.feed("Once upon a time.", audio_ms=300, block_start_ms=0)
        self.assertEqual(f1, [])
        self.assertEqual(p1.revision, 0)
        full = "Once upon a time, a few mistakes ago, I was in your sights."
        f2, p2 = c.feed(full, audio_ms=600)
        self.assertEqual(f2, [])
        self.assertEqual((p2.seq, p2.revision, p2.text), (1, 1, full))
        c.reset()
        f3 = self._drive(c, full + " " + full, 0)
        self.assertEqual([e.text for e in f3], [full, full])
        self.assertEqual(len({e.seq for e in f3}), 2)

    def test_unpunctuated_300_chars_and_empty(self):
        c = m.SentenceCutter()
        long_sentence = "好" * 299 + "。"
        f, _ = c.feed(long_sentence, audio_ms=300, block_start_ms=0, decode_id=1,
                      stable_text=long_sentence, voiced_ms=300, speech_probability=0.9)
        self.assertEqual(f, [])
        evs = c.finish(full=long_sentence, audio_ms=600, decode_id=2,
                       stable_text=long_sentence, voiced_ms=400, speech_probability=0.9)
        self.assertEqual([e.text for e in evs], [long_sentence])
        c.reset()
        self.assertEqual(c.cut_sentences(""), ("", []))
        self.assertEqual([e.text for e in c.finish(full="", audio_ms=300)], [])

    def test_emitted_audit_never_gates(self):
        c = m.SentenceCutter()
        self._drive(c, "Repeat me.", 0)
        self.assertTrue(c.emitted_sentences)
        self.assertEqual(len(c.emitted_sentences[-1]), 3)
        self.assertFalse(c._is_emitted("Repeat me."))
        c.reset()
        f = self._drive(c, "Repeat me.", 0)
        self.assertEqual([e.text for e in f], ["Repeat me."])

    def test_atomic_sentence_not_split(self):
        c = m.SentenceCutter()
        f, _ = c.feed("Our song is.", audio_ms=200, block_start_ms=0)
        self.assertEqual(f, [])
        f2, p2 = c.feed("Our song is a win.", audio_ms=400)
        self.assertEqual(f2, [])
        self.assertEqual((p2.seq, p2.revision), (1, 1))


if __name__ == "__main__":
    unittest.main()
