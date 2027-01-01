#!/usr/bin/env python3
"""阶段2 新契约：声学整句句子槽状态机 + 统一词法单测。

契约核心：
- 标点/逗号只是流式候选，不拆分句子槽，也不触发提前定稿；
- 一个连续发声片段（两次声学端点之间）= 一个句子槽；
- 只在真实静音端点(silence)、14s 最大时长安全切分(max_duration)、EOF、audio_gap 定稿；
- 已定稿句不可变；重复语音每次新 seq。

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


def feed_decode(c, text, ms, did, stable=None, start_ms=None, voiced=None, prob=0.95, **_kw):
    return c.feed(text, audio_ms=ms,
                  block_start_ms=ms - 250 if start_ms is None else start_ms,
                  decode_id=did,
                  stable_text=text if stable is None else stable,
                  voiced_ms=ms if voiced is None else voiced,
                  speech_probability=prob, **_kw)


def speak_and_settle(c, text, ms, did0, blocks=2, silence_ms=1200, stable=None):
    """以 blocks 次新解码稳定一句，再走静音端点定稿；返回 (events, next_did, next_ms)。"""
    events = []
    did = did0
    for _ in range(blocks):
        ms += 250
        did += 1
        f, _p = feed_decode(c, text, ms, did, stable=stable)
        events.extend(f)
    ms += silence_ms
    events.extend(c.on_silence(silence_ms, audio_ms=ms))
    return events, did, ms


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


class AcousticUtteranceContractTests(unittest.TestCase):
    def test_punctuation_guess_never_finalizes_and_revision_merges_let(self):
        """根因复现：`Let's.` 先被流式猜出句号，随后改写为 `Let the first day.` 不得先定稿。"""
        c = SentenceCutter()
        f1, p1 = feed_decode(c, "Let's.", 200, 1)
        f2, p2 = feed_decode(c, "Let's.", 400, 2)
        self.assertEqual(f1, [])
        self.assertEqual(f2, [])
        self.assertEqual((p2.seq, p2.revision, p2.text), (1, 0, "Let's."))
        f3, p3 = feed_decode(c, "Let the first day.", 600, 3)
        self.assertEqual(f3, [])
        self.assertEqual((p3.seq, p3.revision, p3.text), (1, 1, "Let the first day."))
        f4, _ = feed_decode(c, "Let the first day.", 800, 4)
        self.assertEqual(f4, [], "即使 stable_text 已含句号、跨多次解码，声学端点前也不得提前定稿")
        evs = c.on_silence(1200, audio_ms=2000)
        self.assertEqual([e.text for e in evs], ["Let the first day."])
        self.assertEqual(evs[0].boundary_reason, "silence")
        self.assertEqual((evs[0].seq, evs[0].revision), (1, 1))
        self.assertEqual(c.finalized, ["Let the first day."])
        self.assertNotIn("Let's.", c.finalized)

    def test_comma_period_rewrite_stays_one_slot_and_one_final(self):
        """评测 drama-02/03 根因：`We were on a break.` 被猜成句号后改写为逗号句，只出一条。"""
        c = SentenceCutter()
        f1, p1 = feed_decode(c, "We were on a break.", 250, 1)
        self.assertEqual(f1, [])
        full = "We were on a break, remember?"
        for i, ms in [(2, 500), (3, 750), (4, 1000)]:
            f, p = feed_decode(c, full, ms, i)
            self.assertEqual(f, [], "逗号/句号候选改写不得拆槽定稿")
            self.assertEqual(p.seq, 1)
            self.assertGreaterEqual(p.revision, 1)
        self.assertEqual(p.text, full)
        evs = c.on_silence(1200, audio_ms=2200)
        self.assertEqual([e.text for e in evs], [full])
        self.assertEqual(evs[0].boundary_reason, "silence")
        self.assertEqual(c.finalized, [full])

    def test_fragment_just_merges_into_full_sentence(self):
        """评测碎片根因：`Just.` 不得先出条，必须并回 `Just count in our heads as good.`。"""
        c = SentenceCutter()
        self.assertEqual(feed_decode(c, "Just.", 200, 1)[0], [])
        self.assertEqual(feed_decode(c, "Just.", 400, 2)[0], [])
        full = "Just count in our heads as good."
        f, p = feed_decode(c, full, 600, 3)
        self.assertEqual(f, [])
        self.assertEqual((p.seq, p.text), (1, full))
        self.assertEqual(feed_decode(c, full, 800, 4)[0], [])
        evs = c.on_silence(1200, audio_ms=2000)
        self.assertEqual([e.text for e in evs], [full])
        self.assertEqual(len(evs), 1)

    def test_same_sentence_revision_in_place_until_silence(self):
        c = SentenceCutter()
        _, p1 = feed_decode(c, "Our song is.", 250, 1)
        self.assertEqual((p1.seq, p1.revision), (1, 0))
        f2, p2 = feed_decode(c, "Our song is a win.", 500, 2)
        self.assertEqual(f2, [])
        self.assertEqual((p2.seq, p2.revision, p2.text), (1, 1, "Our song is a win."))
        f3, _ = feed_decode(c, "Our song is a win.", 750, 3)
        self.assertEqual(f3, [])
        evs = c.on_silence(1200, audio_ms=2000)
        self.assertEqual([(e.seq, e.revision, e.text) for e in evs],
                         [(1, 1, "Our song is a win.")])
        self.assertEqual(len(c.finalized), 1)

    def test_dot_letter_c_not_finalized_alone(self):
        c = SentenceCutter()
        self.assertEqual(feed_decode(c, "C.", 200, 1)[0], [])
        self.assertEqual(feed_decode(c, "C.", 400, 2)[0], [])
        f3, p3 = feed_decode(c, "C. Let's go.", 600, 3)
        self.assertEqual(f3, [])
        self.assertEqual(p3.text, "C. Let's go.")
        self.assertEqual(c.finalized, [])
        self.assertEqual(feed_decode(c, "C. Let's go.", 800, 4)[0], [])
        evs = c.on_silence(1200, audio_ms=1800)
        self.assertEqual([e.text for e in evs], ["C. Let's go."])

    def test_chinese_without_punctuation_silence_endpoint(self):
        c = SentenceCutter()
        _, p = feed_decode(c, "今天天气不错", 500, 1, start_ms=200, prob=0.9)
        self.assertEqual((p.text, p.state), ("今天天气不错", "provisional"))
        # P0-3：单次解码 + 静音不得定稿
        self.assertEqual(c.on_silence(500, audio_ms=900), [])
        # 第二次新解码确认后，静音端点才允许定稿
        f2, _ = feed_decode(c, "今天天气不错", 1000, 2, prob=0.9)
        self.assertEqual(f2, [])
        evs = c.on_silence(1200, audio_ms=1700)
        self.assertEqual(len(evs), 1)
        self.assertEqual((evs[0].text, evs[0].boundary_reason, evs[0].state),
                         ("今天天气不错", "silence", "stable_final"))
        self.assertEqual(evs[0].audio_end_ms, 1700)
        self.assertGreaterEqual(evs[0].audio_start_ms, 200)

    def test_multi_sentence_continuous_speech_is_one_cue(self):
        """评测 meeting-01 根因：连续说话里的逗号被猜成句号，标点不拆条。"""
        c = SentenceCutter()
        full = "One. Two. Three."
        for did, ms in [(1, 250), (2, 500), (3, 750)]:
            f, _ = feed_decode(c, full, ms, did)
            self.assertEqual(f, [])
        evs = c.on_silence(1200, audio_ms=2000)
        self.assertEqual(len(evs), 1)
        self.assertEqual(evs[0].text, full)
        self.assertEqual(evs[0].seq, 1)
        self.assertEqual(evs[0].boundary_reason, "silence")

    def test_short_pause_separates_sentences_by_silence(self):
        c = SentenceCutter()
        events, did, ms = speak_and_settle(c, "Close the door.", 0, 0)
        self.assertEqual([e.text for e in events], ["Close the door."])
        # 同一流式上下文继续下一句（全量 full 仍含已定稿前缀）
        full = "Close the door. The neighbors are listening."
        for _ in range(2):
            ms += 250
            did += 1
            f, _p = feed_decode(c, full, ms, did)
            self.assertEqual(f, [])
        ms += 1200
        ev2 = c.on_silence(1200, audio_ms=ms)
        self.assertEqual([e.text for e in ev2], ["The neighbors are listening."])
        self.assertEqual([e.seq for e in ev2], [2])
        self.assertEqual(c.finalized, ["Close the door.", "The neighbors are listening."])

    def test_silence_does_not_finalize_single_decode_hallucination(self):
        for token in ["The.", "You.", "And.", "Um."]:
            with self.subTest(token=token):
                c = SentenceCutter()
                f, _ = feed_decode(c, token, 300, 1, voiced=300)
                self.assertEqual(f, [])
                self.assertEqual(c.on_silence(1200, audio_ms=1300), [],
                                 f"单次解码 {token} + 1s 静音不得 final")
                self.assertEqual(c.finalized, [])

    def test_real_short_reply_survives_via_silence_endpoint(self):
        for token in ["Okay", "Yes.", "No.", "好的。"]:
            with self.subTest(token=token):
                c = SentenceCutter()
                f1, _ = feed_decode(c, token, 300, 1, voiced=300)
                self.assertEqual(f1, [])
                f2, _ = feed_decode(c, token, 600, 2, voiced=400)
                self.assertEqual(f2, [], "声学端点前不提前定稿")
                evs = c.on_silence(1200, audio_ms=1800)
                self.assertEqual([e.text for e in evs], [token], f"真实短句 {token} 不得误杀")
                self.assertEqual(evs[0].boundary_reason, "silence")

    def test_low_speech_probability_noise_is_rejected(self):
        c = SentenceCutter()
        for i, ms in enumerate([300, 600, 900], start=1):
            f, p = feed_decode(c, "The.", ms, i, voiced=400, prob=0.05)
            self.assertEqual(f, [], "低 speech_probability 噪声不得定稿")
            self.assertIsNone(p)
        self.assertEqual(c.on_silence(1200, audio_ms=1500), [])
        self.assertEqual(c.finish(audio_ms=1600), [])
        self.assertEqual(c.finalized, [])

    def test_repeated_chorus_across_silences_each_new_seq(self):
        c = SentenceCutter()
        events = []
        did = 0
        ms = 0
        full = ""
        for _ in range(3):
            full = (full + " You found me.").strip()
            for _ in range(2):
                ms += 400
                did += 1
                f, _p = feed_decode(c, full, ms, did, voiced=ms)
                events.extend(f)
            ms += 1200
            events.extend(c.on_silence(1200, audio_ms=ms))
        self.assertEqual([e.text for e in events], ["You found me."] * 3)
        self.assertEqual(len({e.seq for e in events}), 3)
        self.assertTrue(all(e.state == "stable_final" and e.boundary_reason for e in events))
        prev = 0
        for e in events:
            self.assertGreaterEqual(e.audio_start_ms, prev)
            prev = e.audio_end_ms

    def test_finalized_immutable_under_prefix_rewrite_and_truncation(self):
        c = SentenceCutter()
        events, did, ms = speak_and_settle(c, "Alpha. Beta.", 0, 0, blocks=3)
        self.assertEqual([e.text for e in events], ["Alpha. Beta."])
        # 模型继续追加 Gamma：只出新句，不回改已定稿
        for _ in range(2):
            ms += 250
            did += 1
            f, _p = feed_decode(c, "Alpha. Beta. Gamma.", ms, did)
            self.assertEqual(f, [])
        ms += 1200
        evs = c.on_silence(1200, audio_ms=ms)
        self.assertEqual([e.text for e in evs], ["Gamma."])
        self.assertEqual(evs[0].seq, 2)
        # 截断/回退到旧全文：不重发旧句、不崩溃
        self.assertEqual(feed_decode(c, "Alpha.", ms + 200, did + 1)[0], [])
        self.assertEqual(c.finalized, ["Alpha. Beta.", "Gamma."])

    def test_prefix_rewrite_after_final_not_silently_swallowed(self):
        # 已定稿 Let's. 后模型改写为 Let the first day.：新修正必须作为新槽输出，不得被游标吞掉
        c = SentenceCutter()
        ev1, did, ms = speak_and_settle(c, "Let's.", 0, 0, blocks=2)
        self.assertEqual([e.text for e in ev1], ["Let's."])
        new_f = []
        for _ in range(3):
            ms += 250
            did += 1
            new_f.extend(feed_decode(c, "Let the first day.", ms, did)[0])
        self.assertEqual(new_f, [])
        evs = c.finish(audio_ms=ms + 50)
        self.assertEqual([e.text for e in evs], ["Let the first day."], "模糊前缀改写被吞（RC-5 回归）")
        self.assertNotEqual(evs[0].seq, ev1[0].seq)

    def test_finish_eof_covers_all_text_as_single_utterance(self):
        c = SentenceCutter()
        full = " ".join("Sentence number {}.".format(i) for i in range(1, 9))
        f, _ = feed_decode(c, full, 3000, 1, start_ms=0, voiced=2500, prob=0.9)
        self.assertEqual(f, [])
        evs = c.finish(full=full, audio_ms=3200, decode_id=2,
                       stable_text=full, voiced_ms=2600, speech_probability=0.9)
        self.assertEqual([e.text for e in evs], [full])
        self.assertEqual(evs[0].boundary_reason, "eof")

    def test_finish_eof_finalizes_single_decode_valid_slot_without_stability_confirmation(self):
        c = SentenceCutter()
        text = "Train leaves in five minutes."
        f, _ = feed_decode(c, text, 1860, 1, start_ms=0, voiced=1600)
        self.assertEqual(f, [])
        evs = c.finish(full=text, audio_ms=1860, decode_id=1,
                       stable_text=text, voiced_ms=1600, speech_probability=0.94)
        self.assertEqual([e.text for e in evs], [text])
        self.assertEqual(evs[0].boundary_reason, "eof")

    def test_eof_no_voice_evidence_no_final(self):
        c = SentenceCutter()
        feed_decode(c, "The.", 500, 1, voiced=0, prob=0.0)
        self.assertEqual(c.finish("The.", audio_ms=1000, decode_id=2, stable_text="The.",
                                  voiced_ms=0, speech_probability=0.0), [])

    def test_reset_epoch_and_seq_monotonic(self):
        c = SentenceCutter()
        def drive_once():
            ev, _, _ = speak_and_settle(c, "Hello.", 0, 0)
            return ev
        ev1 = drive_once()
        self.assertEqual(ev1[0].seq, 1)
        c.reset()
        ev2 = drive_once()
        self.assertGreater(ev2[0].seq, ev1[0].seq)
        self.assertEqual(ev2[0].stream_epoch, ev1[0].stream_epoch + 1)
        self.assertEqual(ev2[0].text, "Hello.")

    def test_transient_empty_decode_does_not_drop_pending_tail(self):
        c = SentenceCutter()
        text = "Hello world"
        _, prov = feed_decode(c, text, 700, 1, stable="Hello", voiced=500)
        self.assertIsNotNone(prov)
        self.assertEqual(prov.text, text)
        f, prov2 = feed_decode(c, "", 900, 2, stable="", voiced=600)
        self.assertEqual(f, [])
        self.assertIsNotNone(prov2)
        self.assertEqual(prov2.text, text)
        feed_decode(c, text, 1100, 3, voiced=700)
        feed_decode(c, text, 1300, 4, voiced=800)
        evs = c.on_silence(1200, audio_ms=1800)
        self.assertEqual([e.text for e in evs], [text])
        self.assertEqual(evs[0].boundary_reason, "silence")


class LongUtteranceSafetyTests(unittest.TestCase):
    def test_clause_stable_no_longer_triggers_early_split(self):
        c = SentenceCutter(max_sentence_ms=14000, clause_stable_ms=6000)
        text = "When I was young, I used to think that life was easy, but now I know better."
        f1, _ = feed_decode(c, text, 500, 1, start_ms=0, voiced=500)
        f2, _ = feed_decode(c, text, 1000, 2, voiced=1000)
        f3, _ = feed_decode(c, text, 7000, 3, voiced=6500)
        self.assertEqual(f1 + f2 + f3, [], "6s 从句稳定不再提前切句，等待声学端点")
        evs = c.on_silence(1200, audio_ms=8200)
        self.assertEqual([e.text for e in evs], [text])
        self.assertEqual(evs[0].boundary_reason, "silence")

    def test_max_duration_requires_two_decodes(self):
        text = "这是单次解码的幻觉长句，它没有经过二次确认，不能仅因超过十四秒就定稿"
        c = SentenceCutter(max_sentence_ms=14000)
        f, _ = feed_decode(c, text, 15000, 1, start_ms=0, voiced=14000)
        self.assertEqual(f, [], "单次解码 + 超过 14s 不得 max_duration 定稿")
        f2, _ = feed_decode(c, text, 15200, 2, voiced=14200)
        self.assertTrue(f2, "两次稳定确认后应正常定稿")
        self.assertEqual(f2[0].boundary_reason, "max_duration")
        self.assertTrue(text.startswith(f2[0].text))
        rest = c.finish(audio_ms=15400)
        emitted = normalize_text(f2[0].text + "".join(e.text for e in rest))
        self.assertEqual(emitted, normalize_text(text), "安全切分不得丢字/重复")

    def test_max_duration_split_prefers_sentence_boundary_without_loss(self):
        text = ("This is the first complete sentence. "
                "Here comes a second sentence with more words. "
                "And a third one keeps the speaker talking. "
                "Finally the fourth sentence closes the monologue.")
        c = SentenceCutter(max_sentence_ms=14000)
        events = []
        for i, ms in enumerate([1000, 3000, 6000, 10000, 14000, 14500], start=1):
            f, _ = feed_decode(c, text, ms, i, start_ms=0)
            events.extend(f)
        self.assertTrue(events, "超过 14s 必须安全切分而不是无限增长")
        self.assertEqual(events[0].boundary_reason, "max_duration")
        self.assertTrue(events[0].text.endswith("."), "被迫切分优先落在完整句末")
        self.assertTrue(text.startswith(events[0].text))
        events.extend(c.finish(audio_ms=15000))
        self.assertEqual(" ".join(e.text for e in events).split(), text.split())

    def test_long_monologue_lagging_stable_text_never_emits_unstable_tail(self):
        """长独白：stable_text 滞后于 raw_text 时，14s 只切已被稳定覆盖的前缀，不输出不稳定尾句。"""
        c = SentenceCutter(max_sentence_ms=14000)
        sents = [f"When I was young I learned lesson number {i} from my family."
                 for i in range(1, 16)]
        ms = 0
        did = 0
        prev = ""
        events = []
        for i, _s in enumerate(sents):
            stable_at_decode = prev
            ms += 1000
            did += 1
            full = " ".join(sents[:i + 1])
            f, _p = feed_decode(c, full, ms, did, stable=stable_at_decode,
                                start_ms=ms - 1000, voiced=ms)
            if f:
                self.assertEqual(f[0].boundary_reason, "max_duration")
                # 输出前缀必须落在该次解码已稳定覆盖的范围内
                self.assertTrue(stable_at_decode.startswith(f[0].text.rstrip()),
                                "不得把仍在 unstable tail 的猜测提前定稿")
            events.extend(f)
            prev = full
        events.extend(c.finish(audio_ms=ms + 100))
        self.assertEqual(" ".join(e.text for e in events).split(),
                         " ".join(sents).split(), "超长独白必须无损收尾")
        self.assertGreaterEqual(len(events), 1)

    def test_max_duration_split_words_and_cjk_without_loss(self):
        text_c = "This is a very long clause, and here is another part of the sentence that continues"
        c = SentenceCutter(max_sentence_ms=14000, clause_stable_ms=15000)
        events = []
        for i, ms in enumerate([500, 5500, 10000, 14500, 15000], start=1):
            f, _ = feed_decode(c, text_c, ms, i, start_ms=0, voiced=ms)
            events.extend(f)
        self.assertTrue(events)
        self.assertEqual(events[0].boundary_reason, "max_duration")
        self.assertIn(",", events[0].text)
        self.assertTrue(text_c.startswith(events[0].text))
        for i, ms in enumerate([15500, 16000, 16500], start=6):
            out, _ = feed_decode(c, text_c, ms, i, voiced=14000)
            events.extend(out)
        events.extend(c.finish(audio_ms=16600))
        self.assertEqual(" ".join(e.text for e in events), text_c)

        # 无标点英文从词边界切，不切单词
        text_w = " ".join(["word"] * 20)
        c2 = SentenceCutter(max_sentence_ms=14000)
        f = []
        for i, ms in enumerate([500, 5500, 10000, 14500, 15000], start=1):
            out, _ = feed_decode(c2, text_w, ms, i, start_ms=0, voiced=ms)
            f.extend(out)
        self.assertTrue(f)
        for i, ms in enumerate([15500, 16000], start=6):
            out, _ = feed_decode(c2, text_w, ms, i, voiced=15000)
            f.extend(out)
        f.extend(c2.finish(audio_ms=16500))
        pieces = [e.text for e in f]
        self.assertEqual(" ".join(pieces).split(), text_w.split())
        self.assertTrue(all(all(w == "word" for w in piece.split()) for piece in pieces))

        # 无标点中文按 hard limit 中点切，拼接无丢失
        text_h = "这是一段没有任何标点的中文长句用来验证硬上限切分不会丢失任何文本内容"
        c3 = SentenceCutter(max_sentence_ms=14000)
        got = []
        for i in range(1, 90):
            ms = 500 + (i - 1) * 1000
            out, _ = feed_decode(c3, text_h, ms, i, start_ms=0, voiced=ms)
            got.extend(out)
        got.extend(c3.finish(audio_ms=90500))
        self.assertEqual("".join(e.text for e in got), text_h)

    def test_fuzz_prefix_rewrite_truncation_repeat_invariants(self):
        rng = random.Random(20261231)
        for _trial in range(12):
            c = SentenceCutter(required_stable_blocks=2)
            pool = ["Line {}.".format(i) for i in range(1, 7)]
            full = ""
            seen_final_texts = []
            seen_final_seqs = {}
            ms = 0
            for _step in range(18):
                ms += 250
                action = rng.random()
                if action < 0.25 and full:
                    cut = rng.randint(0, len(full))
                    fed = full[:cut]
                elif action < 0.55:
                    tokens = full.split()
                    fed = (" ".join(tokens[:-1] + [rng.choice(pool)]) if tokens else "")
                else:
                    nxt = rng.choice(pool)
                    full = " ".join((full + " " + nxt).split()[-4:])
                    fed = full
                finals, prov = c.feed(fed, audio_ms=ms)
                for e in finals:
                    self.assertEqual(e.state, "stable_final")
                    self.assertIn(e.boundary_reason, ("silence", "max_duration", "eof", "audio_gap"))
                    self.assertTrue(e.text.strip())
                    self.assertNotIn(e.seq, seen_final_seqs, "同一 seq 不得重复定稿")
                    seen_final_seqs[e.seq] = e.text
                    seen_final_texts.append(e.text)
                if prov is not None:
                    self.assertEqual(prov.state, "provisional")
                    self.assertTrue(prov.text.strip())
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
