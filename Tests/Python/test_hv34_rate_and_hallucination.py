import unittest

from asr_sentence_cutter import SentenceCutter, has_valid_text


class HV34DecoderContractAndHallucinationTests(unittest.TestCase):
    """阶段2后契约：解码确认+声学端点(silence/eof/max_duration)才定稿；标点只作候选。"""

    def test_real_05s_decode_rhythm_lets_not_finalized_at_900ms(self):
        c = SentenceCutter(confirm_wait=0.5)
        # 同一个 decode_id 在 500/700/900 三个 200ms 回调重复返回“Let's.”：只是同一猜测
        for ms, did in [(500, 1), (700, 1), (900, 1)]:
            finals, _ = c.feed("Let's.", audio_ms=ms, decode_id=did,
                               stable_text="", voiced_ms=ms, speech_probability=1.0)
            self.assertEqual(finals, [], f"{ms}ms 不得把不稳定 Let's. 定稿")
        # 1100ms 新解码改写为完整句；1300ms 同 decode 回调只是音频推进
        finals, prov = c.feed("Let the first day.", audio_ms=1100, decode_id=2,
                              stable_text="Let the first day.", voiced_ms=1100,
                              speech_probability=1.0)
        self.assertEqual(finals, [])
        self.assertEqual(prov.text, "Let the first day.")
        finals, _ = c.feed("Let the first day.", audio_ms=1300, decode_id=2,
                           stable_text="Let the first day.", voiced_ms=1300,
                           speech_probability=1.0)
        self.assertEqual(finals, [])
        # 1500ms 新解码确认：声学端点前仍不得提前定稿
        finals, _ = c.feed("Let the first day.", audio_ms=1500, decode_id=3,
                           stable_text="Let the first day.", voiced_ms=1500,
                           speech_probability=1.0)
        self.assertEqual(finals, [])
        # 静音端点到达后整句一次定稿
        evs = c.on_silence(1200, audio_ms=2700)
        self.assertEqual([e.text for e in evs], ["Let the first day."])
        self.assertEqual(evs[0].seq, 1)
        self.assertEqual(evs[0].revision, 1)
        self.assertEqual(evs[0].boundary_reason, "silence")
        self.assertTrue(evs[0].text != "Let's.")
        self.assertLess(evs[0].audio_start_ms, evs[0].audio_end_ms)

    def test_doc_minimal_repro_without_decode_contract(self):
        c = SentenceCutter(confirm_wait=0.5)
        all_finals = []
        for ms, text in [(500, "Let's."), (700, "Let's."), (900, "Let's."),
                         (1100, "Let the first day."), (1300, "Let the first day."),
                         (1500, "Let the first day.")]:
            f, _ = c.feed(text, audio_ms=ms)
            all_finals += f
            self.assertEqual(f, [], f"{ms}ms 声学端点前不得定稿")
        evs = c.on_silence(1200, audio_ms=2700)
        self.assertEqual([e.text for e in evs], ["Let the first day."])
        self.assertEqual(evs[0].boundary_reason, "silence")

    def test_rewrites_our_song_and_the_with_alternating_decode_intervals(self):
        for confirm_wait, interval in [(0.4, 400), (0.6, 600)]:
            for first, full, bad in [("Our song is.", "Our song is a win.", "Our song is."),
                                     ("The.", "The first day.", "The.")]:
                c = SentenceCutter(confirm_wait=confirm_wait)
                t = 0
                t += 200
                f, _ = c.feed(first, audio_ms=t, decode_id=1, stable_text="", voiced_ms=t,
                              speech_probability=1.0)
                self.assertEqual(f, [])
                for _ in range(max(1, interval // 200 - 1)):
                    t += 200
                    f, _ = c.feed(first, audio_ms=t, decode_id=1, stable_text="", voiced_ms=t,
                                  speech_probability=1.0)
                    self.assertEqual(f, [], f"{first} 同解码重复回调不得定稿")
                t += interval
                f, _ = c.feed(full, audio_ms=t, decode_id=2, stable_text=full,
                              voiced_ms=t, speech_probability=1.0)
                self.assertEqual(f, [])
                t += 200
                f, _ = c.feed(full, audio_ms=t, decode_id=2, stable_text=full,
                              voiced_ms=t, speech_probability=1.0)
                self.assertEqual(f, [])
                t += interval
                f, _ = c.feed(full, audio_ms=t, decode_id=3, stable_text=full,
                              voiced_ms=t, speech_probability=1.0)
                self.assertEqual(f, [], "新契约下即使多次解码确认也等声学端点")
                evs = c.on_silence(1200, audio_ms=t + 1200)
                self.assertEqual([e.text for e in evs], [full])
                self.assertNotEqual(evs[0].text, bad)
                self.assertEqual(evs[0].boundary_reason, "silence")
                self.assertGreaterEqual(evs[0].voiced_ms, 150)

    def test_punctuation_only_music_silence_and_low_voice_no_final(self):
        for token in [".", "。", "...", "！", "?"]:
            c = SentenceCutter()
            for i, ms in enumerate([500, 700, 900, 1100], start=1):
                f, p = c.feed(token, audio_ms=ms, decode_id=i, stable_text=token,
                              voiced_ms=ms, speech_probability=1.0)
                self.assertEqual(f, [])
                self.assertIsNone(p, f"纯标点 {token!r} 不得成为 provisional/final")
            self.assertEqual(c.on_silence(1500, audio_ms=1600), [])
            self.assertEqual(c.finish(audio_ms=1700), [])

        # 噪声/BGM 误触发但无有效语音（voiced_ms=0）：即便解码稳定也不得 final
        c = SentenceCutter()
        for i, ms in enumerate([500, 1100, 1700], start=1):
            f, p = c.feed("The.", audio_ms=ms, decode_id=i, stable_text="The.",
                          voiced_ms=0, speech_probability=0.0)
            self.assertEqual(f, [])
            self.assertIsNone(p)
        self.assertEqual(c.on_silence(1500, audio_ms=1800), [])
        self.assertEqual(c.finish("The.", audio_ms=1900, decode_id=4, stable_text="The.",
                                  voiced_ms=0, speech_probability=0.0), [])

    def test_real_short_yes_no_survives(self):
        for token in ["Yes.", "No.", "好的。"]:
            c = SentenceCutter(confirm_wait=0.3)
            f1, _ = c.feed(token, audio_ms=500, decode_id=1, stable_text=token,
                           voiced_ms=500, speech_probability=1.0)
            self.assertEqual(f1, [])
            f2, _ = c.feed(token, audio_ms=900, decode_id=2, stable_text=token,
                           voiced_ms=900, speech_probability=1.0)
            self.assertEqual(f2, [])
            evs = c.on_silence(1200, audio_ms=2100)
            self.assertEqual([e.text for e in evs], [token], f"真实短句 {token} 不得误杀")
            self.assertEqual(evs[0].boundary_reason, "silence")
            self.assertTrue(has_valid_text(token))

    def test_stable_text_punctuation_in_unstable_tail_never_finalizes(self):
        c = SentenceCutter(confirm_wait=0.2)
        seq = [(500, 1, "Let the first day.", "Let the first"),
               (900, 2, "Let the first day.", "Let the first"),
               (1300, 3, "Let the first day.", "Let the first"),
               (1700, 4, "Let the first day.", "Let the first day."),
               (2100, 5, "Let the first day.", "Let the first day.")]
        finals = []
        for ms, did, full, stable in seq:
            f, _ = c.feed(full, audio_ms=ms, decode_id=did, stable_text=stable,
                          voiced_ms=ms, speech_probability=1.0)
            finals += f
            self.assertEqual(f, [], "声学端点前不得定稿（含 stable_text 未覆盖句末时）")
        evs = c.on_silence(1200, audio_ms=3300)
        self.assertEqual([e.text for e in evs], ["Let the first day."])
        self.assertEqual(evs[0].boundary_reason, "silence")

    def test_finalized_text_cannot_be_silently_swallowed_by_prefix_rewrite(self):
        # 已定稿 Let's. 后模型改写为 Let the first day.：新修正必须作为新槽输出，不得被游标吞掉
        c = SentenceCutter()
        old_f = []
        for ms, did in [(200, 1), (400, 2)]:
            f, _ = c.feed("Let's.", audio_ms=ms, decode_id=did, stable_text="Let's.",
                          voiced_ms=ms, speech_probability=0.9)
            old_f += f
        self.assertEqual(old_f, [])
        old_f = c.on_silence(1200, audio_ms=1600)
        self.assertEqual([e.text for e in old_f], ["Let's."])
        new_f = []
        for i, (ms, text) in enumerate([(1800, "Let the first day."), (2000, "Let the first day."),
                                        (2200, "Let the first day.")], start=3):
            f, _ = c.feed(text, audio_ms=ms, decode_id=i, stable_text=text,
                          voiced_ms=ms, speech_probability=0.9)
            new_f += f
            self.assertEqual(f, [])
        evs = c.finish(audio_ms=2300)
        new_f += evs
        self.assertEqual([e.text for e in new_f], ["Let the first day."],
                         "模糊前缀改写文本被 _extract_tail 吞掉（RC-5 回归）")
        self.assertNotEqual(new_f[0].seq, old_f[0].seq)
        self.assertTrue(new_f[0].audio_start_ms >= old_f[0].audio_end_ms)

    def test_silence_endpoint_requires_voice_and_marks_silence(self):
        c = SentenceCutter(confirm_wait=0.2)
        text = "This is a test"
        f, _ = c.feed(text, audio_ms=900, decode_id=1,
                      stable_text=text, voiced_ms=700,
                      speech_probability=1.0)
        self.assertEqual(f, [])
        f2, _ = c.feed(text, audio_ms=1500, decode_id=2,
                       stable_text=text, voiced_ms=700,
                       speech_probability=1.0)
        self.assertEqual(f2, [])
        evs = c.on_silence(1200, audio_ms=2100)
        self.assertEqual([e.text for e in evs], [text])
        self.assertEqual(evs[0].boundary_reason, "silence")
        self.assertEqual(evs[0].voiced_ms, 700)
        self.assertGreaterEqual(evs[0].audio_start_ms, 0)
        self.assertGreater(evs[0].audio_end_ms, evs[0].audio_start_ms)

    def test_eof_no_voice_evidence_no_final_and_invariants(self):
        c = SentenceCutter()
        c.feed("The.", audio_ms=500, decode_id=1, stable_text="The.", voiced_ms=0,
               speech_probability=0.0)
        self.assertEqual(c.finish("The.", audio_ms=1000, decode_id=2, stable_text="The.",
                                  voiced_ms=0, speech_probability=0.0), [])

        c2 = SentenceCutter(confirm_wait=0.2)
        c2.feed("Hello world.", audio_ms=900, decode_id=1, stable_text="Hello world.",
                voiced_ms=700, speech_probability=1.0)
        evs = c2.finish("Hello world.", audio_ms=1200, decode_id=2,
                        stable_text="Hello world.", voiced_ms=800, speech_probability=1.0)
        self.assertEqual(len(evs), 1)
        e = evs[0]
        self.assertTrue(has_valid_text(e.text))
        self.assertTrue(e.state == "stable_final")
        self.assertTrue(e.boundary_reason in {"silence", "eof", "max_duration", "audio_gap"})
        self.assertGreaterEqual(e.voiced_ms, 150)
        self.assertGreater(e.audio_end_ms, e.audio_start_ms)

    def test_transient_empty_decode_does_not_drop_pending_tail(self):
        c = SentenceCutter(confirm_wait=0.2)
        text = "Hello world"
        _, prov = c.feed(text, audio_ms=700, decode_id=1,
                         stable_text="Hello", voiced_ms=500, speech_probability=1.0)
        self.assertIsNotNone(prov)
        self.assertEqual(prov.text, text)
        # 后续解码瞬时返回空/纯标点：同一音频窗口未确认尾部文本不得永久消失
        f, prov2 = c.feed("", audio_ms=900, decode_id=2, stable_text="",
                          voiced_ms=600, speech_probability=1.0)
        self.assertEqual(f, [])
        self.assertIsNotNone(prov2)
        self.assertEqual(prov2.text, text)
        # 静音前必须完成两次稳定解码确认，再由 silence 定稿
        c.feed(text, audio_ms=1100, decode_id=3, stable_text=text,
               voiced_ms=700, speech_probability=1.0)
        c.feed(text, audio_ms=1300, decode_id=4, stable_text=text,
               voiced_ms=800, speech_probability=1.0)
        evs = c.on_silence(1200, audio_ms=1800)
        self.assertEqual([e.text for e in evs], [text])
        self.assertEqual(evs[0].boundary_reason, "silence")


if __name__ == "__main__":
    unittest.main()
