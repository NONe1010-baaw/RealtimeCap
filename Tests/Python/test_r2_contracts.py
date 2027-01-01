#!/usr/bin/env python3
"""R2-4/R2-9 回归契约：ASR 词尾完整性与重复幻觉新颖性护栏。"""
import os
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "Resources"))
import asr_sentence_cutter as m  # noqa: E402


def _slot(seq, text, start, end, voiced=1000, voiced_known=False):
    return m._Slot(seq=seq, text=text, revision=0, complete=m.ends_sentence(text),
                   first_chunk=seq, changed_chunk=seq, stable_since=0,
                   audio_start_ms=start, audio_end_ms=end,
                   first_audio_ms=start, stable_since_decode=0, stable_seen_decode=seq,
                   stable_confirm_count=2, stable_ok=True,
                   voiced_ms=voiced, voiced_known=voiced_known,
                   speech_probability=0.95, prob_known=True, decode_id=seq,
                   stable_text=text)


class TailCompletenessTests(unittest.TestCase):
    def test_truncated_word_tail_never_finalized_until_complete(self):
        """原始复现：'kidding m' 不得进入 final；补全 'kidding me.' 后才定稿。"""
        c = m.SentenceCutter()
        f = []
        for i in range(1, 5):
            out, _ = c.feed("You have got to be kidding m", audio_ms=200 * i,
                            block_start_ms=0, decode_id=i,
                            stable_text="You have got to be kidding m", voiced_ms=200 * i,
                            speech_probability=0.95)
            f.extend(out)
        self.assertEqual(f, [], "截断词尾即使稳定也不得 final")
        self.assertEqual(c.finish(audio_ms=1200), [], "EOF 也不得把截断片段当 final 吐出")
        c2 = m.SentenceCutter()
        got = []
        full = "You have got to be kidding me."
        for i in range(1, 5):
            out, _ = c2.feed(full, audio_ms=200 * i, block_start_ms=0, decode_id=i,
                             stable_text=full, voiced_ms=200 * i, speech_probability=0.95)
            got.extend(out)
        self.assertEqual(got, [], "完整词尾仍须等待声学边界")
        got.extend(c2.finish(audio_ms=1200))
        self.assertEqual([e.text for e in got], [full])

    def test_tail_variants(self):
        c = m.SentenceCutter()
        self.assertEqual(c._tail_complete(_slot(1, "I don't", 0, 100)), True)  # 完整缩写
        self.assertEqual(c._tail_complete(_slot(1, "I don'", 0, 100)), False)
        self.assertEqual(c._tail_complete(_slot(1, "I am a", 0, 100)), True)  # 合法单字母 a
        self.assertEqual(c._tail_complete(_slot(1, "I am A", 0, 100)), True)  # 大写首字母
        self.assertEqual(c._tail_complete(_slot(1, "kidding m", 0, 100)), False)
        self.assertEqual(c._tail_complete(_slot(1, "内容", 0, 100)), True)  # 中文单字不误杀
        self.assertEqual(c._tail_complete(_slot(1, "hello -", 0, 100)), False)


class RepeatNoveltyGuardTests(unittest.TestCase):
    def test_same_final_without_new_speech_dropped_and_legit_new_speech_kept(self):
        c = m.SentenceCutter()
        ev1 = c._emit_batch([_slot(1, "Three tables.", 0, 1000, 1000)], 1000, "silence")
        self.assertEqual([e.text for e in ev1], ["Three tables."])
        # 紧邻同文且新增语音仅 400ms（< 600ms）→ 幻觉重复丢弃
        ev2 = c._emit_batch([_slot(2, "Three tables.", 1000, 1400, 400)], 1400, "silence")
        self.assertEqual(ev2, [])
        self.assertEqual(c.repeat_guard_dropped, 1)
        # 中间来了不同文本，再接同文且新增语音 1000ms → 合法重复保留
        ev3 = c._emit_batch([_slot(3, "Hello.", 1400, 2000, 600)], 2000, "silence")
        self.assertEqual([e.text for e in ev3], ["Hello."])
        ev4 = c._emit_batch([_slot(4, "Three tables.", 2000, 3000, 1000)], 3000, "silence")
        self.assertEqual([e.text for e in ev4], ["Three tables."])

    def test_replay_candidate_same_text_always_dropped(self):
        c = m.SentenceCutter()
        c._emit_batch([_slot(1, "Thank you.", 0, 1000, 1000)], 1000, "silence")
        ev = c._emit_batch([_slot(2, "Thank you.", 1000, 3000, 2000)], 3000, "silence",
                           replay_candidate=True)
        self.assertEqual(ev, [])
        self.assertEqual(c.repeat_guard_dropped, 1)

    def test_same_batch_real_repeats_preserved(self):
        c = m.SentenceCutter()
        ev = c._emit_batch([_slot(1, "Wait!", 0, 200, 200),
                            _slot(2, "Wait!", 200, 400, 200)], 400, "eof")
        self.assertEqual([e.text for e in ev], ["Wait!", "Wait!"])
        self.assertEqual(c.repeat_guard_dropped, 0)


if __name__ == "__main__":
    unittest.main()
