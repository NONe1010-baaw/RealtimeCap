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
                                 is_sentence_boundary, parse_sentence_spans, normalize_text)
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
        _, p = c.feed("今天天气不错", audio_ms=500, block_start_ms=200, decode_id=1,
                      stable_text="今天天气不错", voiced_ms=300, speech_probability=0.9)
        self.assertEqual((p.text, p.state), ("今天天气不错", "provisional"))
        # P0-3：单次解码 + 静音不得定稿
        self.assertEqual(c.on_silence(500, audio_ms=900), [])
        # 两次新解码确认后，静音端点才允许定稿
        f2, _ = c.feed("今天天气不错", audio_ms=1000, decode_id=2,
                       stable_text="今天天气不错", voiced_ms=500, speech_probability=0.9)
        self.assertEqual(f2, [])
        evs = c.on_silence(1200, audio_ms=1700)
        self.assertEqual(len(evs), 1)
        self.assertEqual((evs[0].text, evs[0].boundary_reason, evs[0].state),
                         ("今天天气不错", "silence", "stable_final"))
        self.assertEqual(evs[0].audio_end_ms, 1700)
        self.assertGreaterEqual(evs[0].audio_start_ms, 200)

    def test_max_duration_no_text_loss(self):
        c = SentenceCutter(max_sentence_ms=14000)
        long_text = "这是一段没有标点而且一直在持续说下去的独白内容"
        events = []
        f1, p1 = c.feed(long_text, audio_ms=1000, block_start_ms=1000)
        self.assertEqual(f1, [])
        self.assertEqual(p1.text, long_text)
        for ms in (5000, 10000, 14999):
            f, _ = c.feed(long_text, audio_ms=ms)
            self.assertEqual(f, [])
        # 14s 时不再整段硬切：先稳定切出前缀，余部保留继续，不丢任何文本
        for ms in range(15100, 36001, 1000):
            f, _ = c.feed(long_text, audio_ms=ms)
            events.extend(f)
            if c.finish(audio_ms=ms + 10) if False else False:
                pass
        # 用 EOF 收尾余部（已稳定确认的部分）
        events.extend(c.finish(audio_ms=36050))
        self.assertTrue(events, "超长无标点长句必须定稿而不是静默丢弃")
        self.assertTrue(all(e.boundary_reason in ("max_duration", "clause_stable", "eof") for e in events))
        self.assertEqual("".join(e.text for e in events), long_text)  # 无文本丢失/无重复
        self.assertEqual(events[0].boundary_reason, "max_duration")
        self.assertGreaterEqual(events[0].audio_start_ms, 1000)
        self.assertLessEqual(events[0].audio_end_ms, events[-1].audio_end_ms)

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
        c.feed(full, audio_ms=3000, block_start_ms=0, decode_id=1,
               stable_text=full, voiced_ms=2500, speech_probability=0.9)
        evs = c.finish(full=full, audio_ms=3200, decode_id=2,
                       stable_text=full, voiced_ms=2600, speech_probability=0.9)
        texts = [e.text for e in evs]
        for i in range(1, 9):
            self.assertIn("Sentence number {}.".format(i), texts)
        self.assertTrue(all(e.boundary_reason in ("eof", "punctuation_stable") for e in evs))
        self.assertEqual(len({e.seq for e in evs}), len(evs))

    def test_finish_eof_finalizes_single_decode_valid_slot_without_stability_confirmation(self):
        # 回归：1.7B 在 1.86s 固定测速音频上只完成一次有效解码（无后续块做稳定确认）；
        # 停止/EOF 时必须把这条有效文本定稿，不能整句丢弃。
        c = SentenceCutter()
        text = "Train leaves in five minutes."
        f, _ = c.feed(text, audio_ms=1860, block_start_ms=0, decode_id=1,
                      stable_text=text, voiced_ms=1600, speech_probability=0.94)
        self.assertEqual(f, [])
        evs = c.finish(full=text, audio_ms=1860, decode_id=1,
                       stable_text=text, voiced_ms=1600, speech_probability=0.94)
        self.assertEqual([e.text for e in evs], [text])
        self.assertEqual(evs[0].boundary_reason, "eof")

    def test_reset_epoch_and_seq_monotonic(self):
        c = SentenceCutter()
        def drive_once():
            c.feed("Hello.", audio_ms=300, decode_id=1, stable_text="Hello.",
                   voiced_ms=300, speech_probability=0.9)
            return c.feed("Hello.", audio_ms=500, decode_id=2, stable_text="Hello.",
                          voiced_ms=400, speech_probability=0.9)[0]
        ev1 = drive_once()
        self.assertEqual(ev1[0].seq, 1)
        c.reset()
        ev2 = drive_once()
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

    # ---------------- P0-3 / P2-1 必补测试 ----------------

    def test_silence_does_not_finalize_single_decode_hallucination(self):
        for token in ["The.", "You.", "And.", "Um."]:
            c = SentenceCutter()
            f, _ = c.feed(token, audio_ms=300, decode_id=1, stable_text=token,
                          voiced_ms=300, speech_probability=0.95)
            self.assertEqual(f, [])
            self.assertEqual(c.on_silence(1200, audio_ms=1300), [],
                             f"单次解码 {token} + 1s 静音不得 final")
            self.assertEqual(c.finalized, [])

    def test_max_duration_requires_stable_confirmation(self):
        text = "这是单次解码的幻觉长句，它没有经过二次确认，不能仅因超过十四秒就定稿"
        c = SentenceCutter(max_sentence_ms=14000)
        # 单次新解码 + 超过 14s：没有第二次稳定确认，不得 max_duration 定稿
        f, _ = c.feed(text, audio_ms=15000, block_start_ms=0, decode_id=1,
                      stable_text=text, voiced_ms=14000, speech_probability=0.95)
        self.assertEqual(f, [])
        # 第二次新解码确认后，才允许按从句边界/上限切分定稿
        f2, _ = c.feed(text, audio_ms=15200, decode_id=2, stable_text=text,
                       voiced_ms=14200, speech_probability=0.95)
        self.assertTrue(f2, "两次稳定确认后应正常定稿")
        self.assertEqual(f2[0].boundary_reason, "clause_stable")
        self.assertTrue(text.startswith(f2[0].text.rstrip("，,")[:4]))

    def test_real_short_reply_still_finalizes_after_two_decodes(self):
        # 无标点短应答：两次新解码 + 足够语音证据 + 静音 → 正常 final
        c = SentenceCutter()
        for i, ms in enumerate([300, 600], start=1):
            f, _ = c.feed("Okay", audio_ms=ms, decode_id=i, stable_text="Okay",
                          voiced_ms=300, speech_probability=0.9)
            self.assertEqual(f, [])
        evs = c.on_silence(1200, audio_ms=1800)
        self.assertEqual([e.text for e in evs], ["Okay"])
        self.assertEqual(evs[0].boundary_reason, "silence")
        # 带标点短应答：两次新解码直接 punctuation_stable
        c2 = SentenceCutter()
        for i, ms in enumerate([300, 600], start=1):
            f, _ = c2.feed("Okay.", audio_ms=ms, decode_id=i, stable_text="Okay.",
                           voiced_ms=300, speech_probability=0.9)
        self.assertEqual([e.text for e in f], ["Okay."])
        self.assertEqual(f[0].boundary_reason, "punctuation_stable")

    def test_low_speech_probability_noise_is_rejected(self):
        c = SentenceCutter()
        for i, ms in enumerate([300, 600, 900], start=1):
            f, p = c.feed("The.", audio_ms=ms, decode_id=i, stable_text="The.",
                          voiced_ms=400, speech_probability=0.05)
            self.assertEqual(f, [], "低 speech_probability 噪声不得定稿")
            self.assertIsNone(p)
        self.assertEqual(c.on_silence(1200, audio_ms=1500), [])
        self.assertEqual(c.finish(audio_ms=1600), [])
        self.assertEqual(c.finalized, [])

    def test_long_sentence_clause_stable_before_max_duration(self):
        c = SentenceCutter(max_sentence_ms=14000, clause_stable_ms=6000)
        text = "When I was young, I used to think that life was easy, but now I know better"
        # 第一次新解码
        f1, _ = c.feed(text, audio_ms=500, block_start_ms=0, decode_id=1,
                       stable_text=text, voiced_ms=500, speech_probability=0.95)
        self.assertEqual(f1, [])
        # 第二次新解码确认稳定（时长仍 < clause_stable_ms）
        f2, _ = c.feed(text, audio_ms=1000, decode_id=2, stable_text=text,
                       voiced_ms=1000, speech_probability=0.95)
        self.assertEqual(f2, [])
        # 超过 clause_stable_ms（6s）但远不到 max_sentence_ms（14s）：从句边界先定稿
        f3, _ = c.feed(text, audio_ms=7000, decode_id=3, stable_text=text,
                       voiced_ms=6500, speech_probability=0.95)
        self.assertEqual(len(f3), 1)
        self.assertEqual(f3[0].boundary_reason, "clause_stable")
        self.assertLess(f3[0].audio_end_ms, 14000)
        prefix = f3[0].text
        self.assertTrue(prefix and text.startswith(prefix))
        self.assertTrue(prefix.endswith(",") or prefix.endswith("but") or " " in prefix)
        # 余部继续保留，后续确认后完整定稿，无半句吞尾/重复
        rest_events = []
        full = text
        for i, ms in enumerate([7500, 8000, 8500, 9000, 9500], start=4):
            f, _ = c.feed(full, audio_ms=ms, decode_id=i, stable_text=full,
                          voiced_ms=6500, speech_probability=0.95)
            rest_events.extend(f)
        rest_events.extend(c.finish(audio_ms=9800))
        emitted = prefix + "".join(e.text for e in rest_events)
        self.assertEqual(normalize_text(emitted), normalize_text(text))
        self.assertEqual(c.finalized[0], prefix)

    def test_max_duration_split_prefers_clause_word_hard_without_loss(self):
        # 从句边界优先（无句末标点，避免走 punctuation_stable）
        text_c = "This is a very long clause, and here is another part of the sentence that continues"
        c = SentenceCutter(max_sentence_ms=14000, clause_stable_ms=15000)
        events = []
        for i, ms in enumerate([500, 5500, 10000, 14500, 15000], start=1):
            f, _ = c.feed(text_c, audio_ms=ms, block_start_ms=0, decode_id=i,
                          stable_text=text_c, voiced_ms=ms, speech_probability=0.95)
            events.extend(f)
        self.assertTrue(events)
        self.assertEqual(events[0].boundary_reason, "max_duration")
        self.assertIn(",", events[0].text)
        self.assertTrue(text_c.startswith(events[0].text))
        for i, ms in enumerate([15500, 16000, 16500], start=6):
            out, _ = c.feed(text_c, audio_ms=ms, decode_id=i, stable_text=text_c,
                            voiced_ms=14000, speech_probability=0.95)
            events.extend(out)
        events.extend(c.finish(audio_ms=16600))
        self.assertEqual(" ".join(e.text for e in events), text_c)
        self.assertEqual(events[0].text, text_c[:len(events[0].text)])

        # 无标点英文从词边界切，不切单词
        text_w = "word " * 20
        c2 = SentenceCutter(max_sentence_ms=14000)
        f = []
        for i, ms in enumerate([500, 5500, 10000, 14500, 15000], start=1):
            out, _ = c2.feed(text_w.strip(), audio_ms=ms, block_start_ms=0, decode_id=i,
                             stable_text=text_w.strip(), voiced_ms=ms, speech_probability=0.95)
            f.extend(out)
        self.assertTrue(f)
        for i, ms in enumerate([15500, 16000], start=6):
            out, _ = c2.feed(text_w.strip(), audio_ms=ms, decode_id=i,
                             stable_text=text_w.strip(), voiced_ms=15000, speech_probability=0.95)
            f.extend(out)
        f.extend(c2.finish(audio_ms=16500))
        pieces = [e.text for e in f]
        self.assertEqual(" ".join(pieces).split(), text_w.split())
        # 每段都是完整单词（不出现半截 "wor" / "wo"）
        self.assertTrue(all(all(w == "word" for w in piece.split()) for piece in pieces))
        self.assertEqual(all(piece.endswith("word") or piece.endswith(",") for piece in pieces), True)

        # 无标点中文按 hard limit 中点切，拼接无丢失
        text_h = "这是一段没有任何标点的中文长句用来验证硬上限切分不会丢失任何文本内容"
        c3 = SentenceCutter(max_sentence_ms=14000)
        got = []
        for i in range(1, 90):
            ms = 500 + (i - 1) * 1000
            out, _ = c3.feed(text_h, audio_ms=ms, block_start_ms=0, decode_id=i,
                             stable_text=text_h, voiced_ms=ms, speech_probability=0.95)
            got.extend(out)
        got.extend(c3.finish(audio_ms=90500))
        self.assertEqual("".join(e.text for e in got), text_h)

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
