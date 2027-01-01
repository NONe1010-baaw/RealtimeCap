#!/usr/bin/env python3
"""阶段2：重复语音/同文新句在声学整句句子槽下的契约测试。

每遍重复（由静音端点分隔）分配新 seq/句子事件，不按文本去重；
已定稿句不重发；同一连续发声片段内的重复保留整条不拆。
"""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "Resources"))
import asr_sentence_cutter as m  # noqa: E402


class RepeatUtterancePythonTests(unittest.TestCase):

    def _settle(self, c, full, ms, did, blocks=2):
        """在当前累计 full 上做 blocks 次新解码，再以静音端点定稿；返回 (events, ms, did)。"""
        finals = []
        for _ in range(blocks):
            ms += 300
            did += 1
            f, _p = c.feed(full, audio_ms=ms, block_start_ms=ms - 300,
                           decode_id=did, stable_text=full,
                           voiced_ms=ms, speech_probability=0.9)
            finals.extend(f)
        ms += 1200
        finals.extend(c.on_silence(1200, audio_ms=ms))
        return finals, ms, did

    def test_chinese_short_repeat_three_times(self):
        c = m.SentenceCutter()
        got, ms, did = [], 0, 0
        for k in range(3):
            ev, ms, did = self._settle(c, "好的。" * (k + 1), ms, did)
            got.extend(ev)
        self.assertEqual([e.text for e in got], ["好的。"] * 3)
        self.assertEqual(len({e.seq for e in got}), 3)
        self.assertTrue(all(e.boundary_reason == "silence" for e in got))


    def test_qwen3_non_speech_caption_tags_never_become_subtitles(self):
        # Qwen3-ASR 在笑声/掌声上生成的声学事件标签不是对白，必须过滤。
        for tag in ["Laughter.", "[LAUGHTER]", "(Applause)", "（笑声）", "Music playing.", "[Laughter and applause]"]:
            c = m.SentenceCutter()
            got, _, _ = self._settle(c, tag, 0, 0)
            self.assertEqual([e.text for e in got], [], f"{tag} 不应上屏")
            self.assertTrue(m.is_non_speech_annotation(tag), tag)
        # 真实对白中出现同一单词/短语不能误杀
        for real in ["I heard laughter.", "Laughter is good."]:
            self.assertFalse(m.is_non_speech_annotation(real), real)
            self.assertEqual(m.strip_non_speech_annotations(real), real)
            c = m.SentenceCutter()
            got, _, _ = self._settle(c, real, 0, 0)
            self.assertEqual([e.text for e in got], [real])

    def test_laughter_tag_does_not_reset_hey_repeat_guard(self):
        # 旧问题：Laughter. 插在 Hey! 之间会重置“连续同文”计数，导致 Hey! 无限循环上屏。
        c = m.SentenceCutter()
        got, ms, did = [], 0, 0
        for k in range(5):
            full = "Hey! " + "Laughter. " * k
            ev, ms, did = self._settle(c, full, ms, did)
            got.extend(ev)
        self.assertGreaterEqual(len(got), 1)
        self.assertTrue(all(e.text == "Hey!" for e in got), [e.text for e in got])
        self.assertLessEqual(len(got), 3, "过滤 Laughter 后连续 Hey! 必须受重复护栏限制")

    def test_chinese_long_repeat(self):
        c = m.SentenceCutter()
        first, ms, did = self._settle(c, "这个方案我觉得可以。", 0, 0)
        self.assertEqual([e.text for e in first], ["这个方案我觉得可以。"])
        second, ms, did = self._settle(c, "这个方案我觉得可以。这个方案我觉得可以。", ms, did)
        self.assertEqual([e.text for e in second], ["这个方案我觉得可以。"])
        self.assertNotEqual(first[0].seq, second[0].seq)

    def test_pause_reset_then_repeat_still_emits_new_seq(self):
        c = m.SentenceCutter()
        f1, ms, did = self._settle(c, "好的。", 0, 0)
        self.assertEqual([e.text for e in f1], ["好的。"])
        ep0, seq0 = c.epoch, f1[0].seq
        c.reset()
        f2, _, _ = self._settle(c, "好的。", 0, 0)
        self.assertEqual([e.text for e in f2], ["好的。"])
        self.assertEqual(f2[0].stream_epoch, ep0 + 1)
        self.assertGreater(f2[0].seq, seq0)
        # 一次静音后同一 full 内重复两遍（两次声学端点）仍各自新 seq
        c.reset()
        f3a, ms, did = self._settle(c, "好的。", 0, 0)
        f3b, ms, did = self._settle(c, "好的。好的。", ms, did)
        self.assertEqual([e.text for e in f3a + f3b], ["好的。", "好的。"])
        self.assertEqual(len({e.seq for e in f3a + f3b}), 2)

    def test_chorus_variants_and_elongation(self):
        c = m.SentenceCutter()
        f1, ms, did = self._settle(c, "You found me, you found me.", 0, 0)
        self.assertEqual([e.text for e in f1], ["You found me, you found me."])
        f2, ms, did = self._settle(c, "You found me, you found me. You found me-e-e-e-e.", ms, did)
        self.assertEqual([e.text for e in f2], ["You found me-e-e-e-e."])
        c.reset()
        full2 = "You found me. You found me, you found me. You found me-e-e-e-e."
        a, ms, did = self._settle(c, "You found me.", 0, 0)
        b, ms, did = self._settle(c, "You found me. You found me, you found me.", ms, did)
        d, ms, did = self._settle(c, full2, ms, did)
        got = a + b + d
        self.assertEqual([e.text for e in got], [
            "You found me.", "You found me, you found me.", "You found me-e-e-e-e."
        ])
        self.assertEqual(len({e.seq for e in got}), 3)

    def test_okay_wait_and_eof_flush_repeats(self):
        c = m.SentenceCutter()
        got, ms, did = [], 0, 0
        full = ""
        for part in ["Okay.", "Wait!", "Okay.", "Wait!"]:
            full = (full + " " + part).strip()
            ev, ms, did = self._settle(c, full, ms, did)
            got.extend(ev)
        self.assertEqual([e.text for e in got], ["Okay.", "Wait!", "Okay.", "Wait!"])
        c.reset()
        got2, ms, did = [], 0, 0
        full = ""
        for _ in range(3):
            full = (full + " Okay.").strip()
            ev, ms, did = self._settle(c, full, ms, did)
            got2.extend(ev)
        self.assertEqual([e.text for e in got2], ["Okay."] * 3)
        c.reset()
        c.feed("Wait! Wait!", audio_ms=300, decode_id=1, stable_text="Wait! Wait!",
               voiced_ms=300, speech_probability=0.9)
        evs = c.finish(full="Wait! Wait!", audio_ms=500, decode_id=2,
                       stable_text="Wait! Wait!", voiced_ms=500, speech_probability=0.9)
        # 无静音端点的连续重复属于同一发声片段：一条完整字幕，不按标点硬拆
        self.assertEqual([e.text for e in evs], ["Wait! Wait!"])
        self.assertEqual(len({e.seq for e in evs}), 1)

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
        f3, ms, did = self._settle(c, full, 0, 0)
        f4, ms, did = self._settle(c, full + " " + full, ms, did)
        self.assertEqual([e.text for e in f3 + f4], [full, full])
        self.assertEqual(len({e.seq for e in f3 + f4}), 2)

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
        self._settle(c, "Repeat me.", 0, 0)
        self.assertTrue(c.emitted_sentences)
        self.assertEqual(len(c.emitted_sentences[-1]), 3)
        self.assertFalse(c._is_emitted("Repeat me."))
        c.reset()
        f, _, _ = self._settle(c, "Repeat me.", 0, 0)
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
