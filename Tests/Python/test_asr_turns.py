"""Streaming audio boundaries without external models, files, or a microphone."""
from collections import deque
from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Resources"))
from asr_bridge import resume_audio
from asr_sentence_cutter import SentenceCutter
from asr_turns import SpeakerTurns


class StreamingBoundaryTests(unittest.TestCase):
    def test_resume_only_recovers_contiguous_unfed_samples_once(self):
        block = np.array([3, 4], dtype=np.float32)
        ring = deque([(np.array([1, 2], dtype=np.float32), 200, 400)])
        audio, start = resume_audio(ring, block, 400)
        self.assertEqual(start, 200)
        self.assertEqual(audio.tolist(), [1, 2, 3, 4])
        self.assertFalse(ring)
        self.assertIs(resume_audio(ring, block, 600)[0], block)
        ring.append((block, 200, 400))
        audio, start = resume_audio(ring, block, 800)
        self.assertEqual(start, 800)
        self.assertIs(audio, block)
        self.assertFalse(ring)

    def test_two_sustained_voices_are_distinct_but_gain_and_pauses_are_not(self):
        t = np.arange(3200, dtype=np.float32) / 16000
        def tone(hz):
            return 0.1 * np.sin(2 * np.pi * hz * t)
        for after, expected in [(tone(240), True), (tone(125) * .5, False), (t * 0, False)]:
            turns = SpeakerTurns()
            for i, block in enumerate([tone(125)] * 8 + [t * 0] + [after] * 5):
                turns.observe(block, i * 200)
            self.assertEqual(turns.change_ms is not None, expected)
            if expected:
                self.assertAlmostEqual(turns.change_ms, 1800, delta=10)

    def test_turn_requires_a_decode_anchor_from_this_slot(self):
        turns = SpeakerTurns()
        turns.prefix(1, "I agree", 0, 1200)
        turns.prefix(1, "I agree", 0, 1400)
        self.assertEqual(len(turns.decodes), 1)
        turns.change_ms = 1250
        self.assertEqual(turns.prefix(1, "I agree. Let's go", 0, 1800), "I agree.")
        self.assertEqual(turns.prefix(1, "I agree let's go home", 0, 2200), "I agree")
        self.assertIsNone(turns.prefix(2, "I agree let's go home", 0, 2400))
        self.assertIsNone(turns._align("She", "Shells on the beach"))
        self.assertIsNone(turns._align("Yes", "Yes."))
        self.assertEqual(turns._align("好", "好，我们出发"), "好，")

    def test_no_pause_needs_sustained_change_not_one_pitch_jump(self):
        t = np.arange(3200, dtype=np.float32) / 16000
        low = 0.1 * np.sin(2 * np.pi * 125 * t)
        high = 0.1 * np.sin(2 * np.pi * 240 * t)
        for sequence, changed in [([high] + [low] * 4, False), ([high] * 5, True)]:
            turns = SpeakerTurns()
            for i, block in enumerate([low] * 9 + sequence):
                turns.observe(block, i * 200)
            self.assertEqual(turns.change_ms is not None, changed)
            if changed:
                self.assertAlmostEqual(turns.change_ms, 1800, delta=350)

    def test_connector_belongs_to_next_clause_and_numbers_stay_intact(self):
        cutter = SentenceCutter()
        text = "Budget 2,000 by 10:30 because we travel"
        cuts = cutter._clause_break_indexes(text)
        self.assertEqual([text[i:].strip() for i in cuts], ["because we travel"])
