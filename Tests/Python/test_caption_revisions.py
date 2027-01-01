import unittest

from asr_sentence_cutter import SentenceCutter


class CaptionRevisionTests(unittest.TestCase):
    """阶段2：标点只作候选，开放槽原位修订；已定稿句上移即冻结，不因后续改写重复出条。"""

    original = "Okay, which one of you guys is going through Central Park?"
    revised = "Okay, which one of you guys is going through Central first?"

    def setUp(self):
        self.cutter = SentenceCutter()
        self.decode = 0

    def feed(self, full, stable=None):
        self.decode += 1
        ms = self.decode * 600
        return self.cutter.feed(full, audio_ms=ms, block_start_ms=ms - 600,
                                decode_id=self.decode, stable_text=full if stable is None else stable,
                                voiced_ms=ms, speech_probability=0.95)

    def settle(self, full):
        events = []
        for _ in range(3):
            finals, _ = self.feed(full)
            self.assertEqual(finals, [], "声学端点前不得提前出 final")
            events.extend(finals)
        ms = self.decode * 600 + 1200
        events.extend(self.cutter.on_silence(1200, audio_ms=ms))
        return [e.text for e in events]

    def test_last_word_revision_happens_inside_one_open_slot(self):
        f1, preview = self.feed(self.original)
        self.assertEqual(f1, [])
        f2, preview2 = self.feed(self.revised)
        self.assertEqual(f2, [])
        self.assertEqual(preview2.seq, preview.seq)
        self.assertEqual(preview2.text, self.revised)
        self.assertGreater(preview2.revision, preview.revision)
        self.assertEqual(self.settle(self.revised), [self.revised])
        self.assertEqual(self.cutter.finalized, [self.revised])

    def test_finalized_sentence_is_frozen_and_next_sentence_gets_new_slot(self):
        self.assertEqual(self.settle(self.original), [self.original])
        full = self.original + " Where's my ring?"
        _, open_slot = self.feed(full)
        self.assertEqual(open_slot.seq, 2)
        self.assertEqual(open_slot.text, "Where's my ring?")
        self.assertEqual(self.settle(full), ["Where's my ring?"])
        self.assertEqual(self.cutter.finalized, [self.original, "Where's my ring?"])

    def test_aligned_rewrite_with_prior_sentence_and_new_repeat(self):
        prefix = "We're leaving. "
        # 声学端点分开三句：每句各自独立槽与事件
        self.assertEqual(self.settle(prefix.strip()), ["We're leaving."])
        full2 = prefix + self.original
        self.assertEqual(self.settle(full2), [self.original])
        full3 = prefix + self.revised + " Yes."
        self.assertEqual(self.settle(full3), ["Yes."])
        self.assertEqual(self.cutter.finalized, ["We're leaving.", self.original, "Yes."])

    def test_new_sentence_and_reset_are_independent_even_with_same_prefix(self):
        self.assertEqual(self.settle(self.original), [self.original])
        self.assertEqual(self.settle(self.original + " " + self.revised), [self.revised])
        self.cutter.reset()
        self.assertEqual(self.settle(self.revised), [self.revised])

    def test_broader_rewrite_is_not_silently_removed(self):
        self.assertEqual(self.settle(self.original), [self.original])
        replacement = "Okay, which one of you guys is going through security tomorrow?"
        # 同一累计流中后续新内容不能因前缀改写被吞
        self.assertEqual(self.settle(self.original + " " + replacement), [replacement])

    def test_unconfirmed_single_word_does_not_start_a_spurious_caption(self):
        for tentative in ("The.", "The。", "And.", "Music."):
            self.cutter.reset()
            finals, preview = self.feed(tentative, "")
            self.assertEqual(finals, [])
            self.assertIsNone(preview)
            self.assertEqual(self.settle("The next train is here."), ["The next train is here."])
        self.cutter.reset()
        # 无静音停顿的连续两句属于同一发声片段：一条字幕，不按标点硬拆
        self.assertEqual(self.settle("Yes. No."), ["Yes. No."])


if __name__ == "__main__":
    unittest.main()
