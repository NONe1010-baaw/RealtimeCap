import unittest

from asr_sentence_cutter import SentenceCutter


class CaptionRevisionTests(unittest.TestCase):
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
            events.extend(self.feed(full)[0])
        return [e.text for e in events]

    def test_committed_last_word_changes_without_displacing_open_slot(self):
        self.assertEqual(self.settle(self.original), [self.original])
        _, open_slot = self.feed(self.original + " Where's my")
        full = self.revised + " Where's my ring?"
        finals, preview = self.feed(full, self.revised)
        self.assertEqual(finals, [])
        self.assertEqual(preview.seq, open_slot.seq)
        self.assertEqual(preview.text, "Where's my ring?")
        self.assertEqual(self.settle(full), ["Where's my ring?"])
        self.assertEqual(self.cutter.finalized, [self.original, "Where's my ring?"])

    def test_aligned_rewrite_with_prior_sentence_and_new_repeat(self):
        prefix = "We're leaving. "
        self.assertEqual(self.settle(prefix + self.original), ["We're leaving.", self.original])
        self.assertEqual(self.settle(prefix + self.revised + " Yes. Yes."), ["Yes.", "Yes."])

    def test_new_sentence_and_reset_are_independent_even_with_same_prefix(self):
        self.assertEqual(self.settle(self.original), [self.original])
        self.assertEqual(self.settle(self.original + " " + self.revised), [self.revised])
        self.cutter.reset()
        self.assertEqual(self.settle(self.revised), [self.revised])

    def test_broader_rewrite_is_not_silently_removed(self):
        self.assertEqual(self.settle(self.original), [self.original])
        replacement = "Okay, which one of you guys is going through security tomorrow?"
        self.assertEqual(self.settle(replacement), [replacement])

    def test_unconfirmed_single_word_does_not_start_a_spurious_caption(self):
        for tentative in ("The.", "The。", "And.", "Music."):
            self.cutter.reset()
            finals, preview = self.feed(tentative, "")
            self.assertEqual(finals, [])
            self.assertIsNone(preview)
            self.assertEqual(self.settle("The next train is here."), ["The next train is here."])
        self.cutter.reset()
        self.assertEqual(self.settle("Yes. No."), ["Yes.", "No."])
