#!/usr/bin/env python3
"""HV-33 句子槽状态机 + 统一词法 + 桥端回放判据的纯逻辑单测。

运行：PYTHONPATH=Resources python3 -m unittest Tests/Python/test_asr_sentence_cutter.py -v
"""
import os
import random
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "Resources"))

from asr_sentence_cutter import (SentenceCutter, SentenceEvent, ends_sentence,  # noqa: E402
                                 is_sentence_boundary, parse_sentence_spans)
from asr_bridge import is_replay_candidate_full  # noqa: E402


class LexiconTests(unittest.TestCase):
    def test_unified_lexicon_vectors(self):
        vectors = {
            "Mr. Smith will see you at 3:30.": 1,
            "The U.S. government said no. Next sentence.": 2,
            "3.14 is pi.": 1,
            "Hello... world.": 1,
            "He said, wait; I left.": 1,
            "Dr. Lee met Mrs. Brown in the U.S. yesterday. They talked.": 2,
            "No. 5 is ready. Go.": 2,
            "你好。世界！": 2,
        }
        for text, count in vectors.items():
            with self.subTest(text=text):
                spans = parse_sentence_spans(text)
                self.assertEqual(len(spans), count)
                self.assertEqual("".join(s["text"] for s in spans).replace(" ", ""),
                                 text.replace(" ", ""))

    def test_period_rules(self):
        self.assertTrue(is_sentence_boundary("Hello. There", 5))
        self.assertFalse(is_sentence_boundary("Mr. Smith", 2))
        self.assertFalse(is_sentence_boundary("U.S. government", 2))
        self.assertFalse(is_sentence_boundary("3.14", 1))
        self.assertFalse(is_sentence_boundary("Hello... world", 5))
        self.assertTrue(is_sentence_boundary("said no. Next", 7))
        self.assertFalse(is_sentence_boundary("No. 5", 2))
        self.assertFalse(ends_sentence("Wait…"))
        self.assertFalse(ends_sentence("Mr."))
        self.assertTrue(ends_sentence("Mr. Smith."))
        self.assertFalse(ends_sentence("Hello..."))
        self.assertTrue(ends_sentence("Hello."))
        self.assertTrue(ends_sentence("完了。"))


class SlotStabilityTests(unittest.TestCase):
    def test_lets_not_finalized_before_rewrite(self):
        """原始复现：0.5s 块 `Let's.` → `Let the first day.` 不得先把 Let's. 定稿覆盖。"""
        c = SentenceCutter()
        f1, p1 = c.feed("Let's.", audio_ms=200, block_start_ms=0)
        self.assertEqual(f1, [])
        self.assertEqual((p1.seq, p1.revision, p1.text, p1.state), (1, 0, "Let's.", "provisional"))
        f2, p2 = c.feed("Let's.", audio_ms=400)
        self.assertEqual(f2, [])  # 同块重复不足 2 个新块稳定，不得定稿
        self.assertEqual(p2.text, "Let's.")
        f3, p3 = c.feed("Let the first day.", audio_ms=600)
        self.assertEqual(f3, [])
        self.assertEqual((p3.seq, p3.revision, p3.text), (1, 1, "Let the first day."))
        f4, _ = c.feed("Let the first day.", audio_ms=800)
        self.assertEqual(f4, [])
        f5, p5 = c.feed("Let the first day.", audio_ms=1000)
        self.assertEqual(len(f5), 1)
        ev = f5[0]
        self.assertEqual((ev.seq, ev.revision, ev.text, ev.state), (1, 1, "Let the first day.", "stable_final"))
        self.assertEqual(ev.boundary_reason, "punctuation_stable")
        self.assertIsNone(p5)
        self.assertNotIn("Let's.", c.finalized)

    def test_same_sentence_revision_in_place(self):
        """Our song is. → Our song is a win. 同 seq revision 递增原位更新，不换句。"""
        c = SentenceCutter()
        _, p1 = c.feed("Our song is.", audio_ms=200, block_start_ms=0)
        self.assertEqual((p1.seq, p1.revision), (1, 0))
        f2, p2 = c.feed("Our song is a win.", audio_ms=400)
        self.assertEqual(f2, [])
        self.assertEqual((p2.seq, p2.revision, p2.text), (1, 1, "Our song is a win."))
        f3, _ = c.feed("Our song is a win.", audio_ms=600)
        self.assertEqual(f3, [])
        f4, _ = c.feed("Our song is a win.", audio_ms=800)
        self.assertEqual(len(f4), 1)
        self.assertEqual((f4[0].seq, f4[0].revision, f4[0].text), (1, 1, "Our song is a win."))
        self.assertEqual(len(c.finalized), 1)

    def test_dot_letter_c_not_finalized_alone(self):
        c = SentenceCutter()
        self.assertEqual(c.feed("C.", audio_ms=200)[0], [])
        self.assertEqual(c.feed("C.", audio_ms=400)[0], [])
        f3, p3 = c.feed("C. Let's go.", audio_ms=600)
        self.assertEqual(f3, [])
        self.assertEqual(p3.text, "C. Let's go.")
        self.assertEqual(c.finalized, [])

    def test_chinese_without_punctuation_silence_endpoint(self):
        c = SentenceCutter()
        _, p = c.feed("今天天气不错", audio_ms=500, block_start_ms=200)
        self.assertEqual((p.text, p.state), ("今天天气不错", "provisional"))
        self.assertEqual(c.on_silence(500, audio_ms=900), [])
        evs = c.on_silence(1200, audio_ms=1700)
        self.assertEqual(len(evs), 1)
        self.assertEqual((evs[0].text, evs[0].boundary_reason, evs[0].state),
                         ("今天天气不错", "silence", "stable_final"))
        self.assertEqual(evs[0].audio_end_ms, 1700)
        self.assertGreaterEqual(evs[0].audio_start_ms, 200)

    def test_max_duration_no_text_loss(self):
        c = SentenceCutter(max_sentence_ms=14000)
        long_text = "这是一段没有标点而且一直在持续说下去的独白内容"
        f1, p1 = c.feed(long_text, audio_ms=1000, block_start_ms=1000)
        self.assertEqual(f1, [])
        self.assertEqual(p1.text, long_text)
        for ms in (5000, 10000, 14999):
            f, _ = c.feed(long_text, audio_ms=ms)
            self.assertEqual(f, [])
        f, _ = c.feed(long_text, audio_ms=15100)
        self.assertEqual(len(f), 1)
        self.assertEqual(f[0].text, long_text)  # 超长无标点不得静默丢弃/截断
        self.assertEqual(f[0].boundary_reason, "max_duration")
        self.assertEqual(f[0].audio_start_ms, 1000)
        self.assertEqual(f[0].audio_end_ms, 15100)

    def test_multi_sentence_same_full_independent_ranges(self):
        c = SentenceCutter()
        full = "One. Two. Three."
        for ms in (1000, 1500, 2000):
            finals, _ = c.feed(full, audio_ms=ms, block_start_ms=0)
        self.assertEqual(len(finals), 3)
        self.assertEqual([e.text for e in finals], ["One.", "Two.", "Three."])
        self.assertEqual([e.seq for e in finals], [1, 2, 3])
        # 同一 full 多句各自独立、非重叠真实音频区间，不共用 audio_t/区间
        prev_end = -1
        for e in finals:
            self.assertGreater(e.audio_end_ms, e.audio_start_ms)
            self.assertGreaterEqual(e.audio_start_ms, prev_end)
            prev_end = e.audio_end_ms
        self.assertEqual(len({(e.audio_start_ms, e.audio_end_ms) for e in finals}), 3)
        self.assertEqual([e.boundary_reason for e in finals], ["punctuation_stable"] * 3)

    def test_repeated_chorus_each_new_seq_and_final(self):
        c = SentenceCutter()
        finals = []
        full = ""
        for i in range(3):
            full = (full + " You found me.").strip()
            finals.extend(c.feed(full, audio_ms=200 * (i * 3 + 1), block_start_ms=0)[0])
            finals.extend(c.feed(full, audio_ms=200 * (i * 3 + 2))[0])
            finals.extend(c.feed(full, audio_ms=200 * (i * 3 + 3))[0])
        self.assertEqual([e.text for e in finals], ["You found me."] * 3)
        self.assertEqual(len({e.seq for e in finals}), 3)
        self.assertTrue(all(e.state == "stable_final" and e.boundary_reason for e in finals))
        prev = 0
        for e in finals:
            self.assertGreaterEqual(e.audio_start_ms, prev)
            prev = e.audio_end_ms

    def test_finalized_immutable_under_prefix_rewrite_and_truncation(self):
        c = SentenceCutter()
        # 先稳定定稿 Alpha. Beta.
        for ms in (600, 1200, 1800):
            c.feed("Alpha. Beta.", audio_ms=ms, block_start_ms=0)
        self.assertEqual(c.finalized, ["Alpha.", "Beta."])
        # 模型改写已定稿前缀（不可回扫、不重发）
        f, _ = c.feed("Alpha revised. Beta revised.", audio_ms=2400)
        self.assertEqual(f, [])
        # 继续追加新句 Gamma：只出新句
        finals = []
        for ms in (3000, 3600, 4200):
            finals.extend(c.feed("Alpha revised. Beta revised. Gamma.", audio_ms=ms)[0])
        self.assertEqual([e.text for e in finals], ["Gamma."])
        self.assertEqual(finals[0].seq, 3)
        # 截断/回退到旧全文：不重发旧句、不崩溃
        self.assertEqual(c.feed("Alpha.", audio_ms=4800)[0], [])
        self.assertEqual(c.finalized, ["Alpha.", "Beta.", "Gamma."])

    def test_finish_eof_covers_all_nonempty_sentences(self):
        c = SentenceCutter()
        full = " ".join("Sentence number {}.".format(i) for i in range(1, 9))
        c.feed(full, audio_ms=3000, block_start_ms=0)
        evs = c.finish(full=full, audio_ms=3200)
        texts = [e.text for e in evs]
        for i in range(1, 9):
            self.assertIn("Sentence number {}.".format(i), texts)
        self.assertTrue(all(e.boundary_reason in ("eof", "punctuation_stable") for e in evs))
        self.assertEqual(len({e.seq for e in evs}), len(evs))

    def test_reset_epoch_and_seq_monotonic(self):
        c = SentenceCutter()
        ev1 = c.finish(full="Hello.", audio_ms=500)
        self.assertEqual(ev1[0].seq, 1)
        c.reset()
        ev2 = c.finish(full="Hello.", audio_ms=500)
        self.assertGreater(ev2[0].seq, ev1[0].seq)
        self.assertEqual(ev2[0].stream_epoch, 1)
        self.assertEqual(ev2[0].text, "Hello.")

    def test_fuzz_prefix_rewrite_truncation_repeat_invariants(self):
        rng = random.Random(20261228)
        for trial in range(12):
            c = SentenceCutter(required_stable_blocks=2)
            pool = ["Line {}.".format(i) for i in range(1, 7)]
            full = ""
            seen_final_texts = []
            seen_final_seqs = {}
            ms = 0
            for step in range(18):
                ms += 250
                action = rng.random()
                if action < 0.25 and full:
                    # 截断/回退到前缀
                    cut = rng.randint(0, len(full))
                    fed = full[:cut]
                elif action < 0.55:
                    # 前缀改写/重复
                    tokens = full.split()
                    fed = (" ".join(tokens[:-1] + [rng.choice(pool)]) if tokens else "")
                else:
                    nxt = rng.choice(pool)
                    full = (full + " " + nxt).strip(maxsplit=0) if False else " ".join((full + " " + nxt).split()[-4:])
                    fed = full
                finals, prov = c.feed(fed, audio_ms=ms)
                for e in finals:
                    self.assertEqual(e.state, "stable_final")
                    self.assertIn(e.boundary_reason, ("punctuation_stable", "silence", "max_duration", "eof"))
                    self.assertTrue(e.text.strip())
                    self.assertNotIn(e.seq, seen_final_seqs, "同一 seq 不得重复定稿")
                    seen_final_seqs[e.seq] = e.text
                    seen_final_texts.append(e.text)
                if prov is not None:
                    self.assertEqual(prov.state, "provisional")
                    self.assertTrue(prov.text.strip())
            # 收尾 EOF：每个非空输出都有合法 boundary_reason；已定稿句不再改写
            tail = c.finish(audio_ms=ms + 400)
            for e in tail:
                self.assertTrue(e.boundary_reason)
                self.assertNotIn(e.seq, seen_final_seqs)
                seen_final_seqs[e.seq] = e.text
            self.assertEqual(len(c.finalized), len(seen_final_seqs))
            self.assertEqual(set(c.finalized), set(seen_final_seqs.values()))

    def test_bridge_replay_candidate_flag(self):
        old = "Old history sentence one. Old history sentence two."
        self.assertTrue(is_replay_candidate_full(1, old, old, 200))
        self.assertTrue(is_replay_candidate_full(2, old, "Old history sentence one.", 100))
        self.assertFalse(is_replay_candidate_full(1, old, old, 1500))
        self.assertFalse(is_replay_candidate_full(1, old, "You found me. You found me.", 100))
        self.assertFalse(is_replay_candidate_full(0, old, old, 100))
        self.assertFalse(is_replay_candidate_full(1, "", old, 100))

    def test_event_dict_contract(self):
        ev = SentenceEvent(seq=3, revision=2, state="stable_final", text="Hi.",
                           audio_start_ms=100, audio_end_ms=400, boundary_reason="silence",
                           stream_epoch=1, is_replay_candidate=True)
        d = ev.as_dict()
        for k in ("seq", "revision", "state", "text", "audio_start_ms", "audio_end_ms",
                  "boundary_reason", "stream_epoch", "is_replay_candidate"):
            self.assertIn(k, d)
        self.assertEqual(d["state"], "stable_final")


if __name__ == "__main__":
    unittest.main()
