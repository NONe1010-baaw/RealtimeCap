"""Bounded, on-device speaker-change cues for single-channel live captions.

Compare short runs of voiced frames, not volume or transcript similarity.
A change is only a hint for the reader. It never commits an ASR slot, changes
its audio interval or assigns a person's identity.
"""
from collections import deque

import numpy as np


class SpeakerTurns:
    sample_rate = 16000
    frame = 640
    window = np.hanning(frame).astype(np.float32)
    # Compare broad spectral envelopes, suppressing individual harmonics.
    bands = np.geomspace(6, 408, 14).astype(int)

    def __init__(self):
        self.voices = deque(maxlen=12)
        self.quiet_ms = 0
        self.energy = deque(maxlen=120)
        self.onset = None
        self.decodes = deque(maxlen=8)
        self.change_ms = None
        self.hint = None

    @classmethod
    def _features(cls, pcm):
        n = len(pcm) // cls.frame
        if not n:
            return None
        frames = pcm[:n * cls.frame].reshape(n, cls.frame)
        centered = frames - frames.mean(axis=1, keepdims=True)
        active = centered[np.mean(centered ** 2, axis=1) > 1.e-6]
        if len(active) < 2:
            return None
        power = abs(np.fft.rfft(active * cls.window, 1024)) ** 2
        correlation = np.fft.irfft(power)[:, :201]
        correlation /= np.maximum(correlation[:, :1], 1.e-9)
        # The earliest strong peak is less susceptible to octave errors.
        peaks = ((correlation[:, 48:200] > correlation[:, 47:199])
                 & (correlation[:, 48:200] >= correlation[:, 49:201]))
        scores = correlation[:, 48:200] * peaks
        best = scores.max(axis=1)
        voiced = best > 0.37
        if voiced.sum() < 2:
            return None
        lags = 48 + np.argmax(scores[voiced] >= 0.9 * best[voiced, None], axis=1)
        pitch = np.median(np.log2(cls.sample_rate / lags))
        energy = np.add.reduceat(power[voiced], cls.bands, axis=1)[:, :-1]
        envelope = np.log(energy + np.maximum(1.e-9, energy.max(axis=1, keepdims=True) * 1.e-5))
        envelope -= envelope.mean(axis=1, keepdims=True)
        return pitch, envelope.mean(axis=0)

    def observe(self, pcm, start_ms):
        """Each input block is visited once, before any ASR preroll or silence replay."""
        # VAD hangover can span a short gap between speakers. Locate the
        # gap at 10 ms resolution, independently of the recognizer's VAD.
        n = len(pcm) // 160
        if not n:
            return
        power = np.mean(pcm[:n * 160].reshape(n, 160) ** 2, axis=1)
        for i, value in enumerate(power):
            self.energy.append((start_ms + i * 10, value))
            if value < 3.e-5:
                self.quiet_ms += 10
                continue
            if self.quiet_ms >= 60:
                self.onset = start_ms + i * 10
            self.quiet_ms = 0
        if self.voices and start_ms - self.voices[-1][0] > 1000:
            self.voices.clear()
        feat = self._features(pcm)
        if feat is None:
            return
        self.voices.append((start_ms, *feat))
        if len(self.voices) < 7:
            return
        # Place both windows around the onset if one is present. Otherwise
        # allow the first 200 ms block to straddle a change of speaker.
        if self.onset is not None and start_ms - self.onset < 400:
            return
        gap = self.onset is not None and 400 <= start_ms - self.onset < 1000
        boundary = self.onset if gap else start_ms - 500
        old = [f for f in self.voices if boundary - 1800 <= f[0] <= boundary - 300]
        new = [f for f in self.voices if f[0] >= boundary - 60]
        if len(new) < 3 or len(old) < 4:
            return
        a, b = np.array([f[1] for f in old]), np.array([f[1] for f in new])
        center_a, center_b = np.median(a), np.median(b)
        shift = abs(center_a - center_b)
        spread = np.median(np.abs(a - center_a)) + np.median(np.abs(b - center_b))
        if shift < max(0.34 if gap else 0.43, 1.6 * spread):
            return
        # A rise at the start of a sentence seldom survives the whole
        # following stretch. Require at least three changed blocks.
        if np.count_nonzero((b - center_a) * np.sign(center_b - center_a) > 0.22) < 3:
            return
        left, right = np.mean([f[2] for f in old], axis=0), np.mean([f[2] for f in new], axis=0)
        distance = np.sqrt(np.mean((left - right) ** 2))
        variability = np.median([np.sqrt(np.mean((left - f[2]) ** 2)) for f in old])
        if distance < max(0.75, variability * (0.8 if gap else 1.0)):
            return
        if not gap:
            # Estimate the acoustic boundary near the transition, where
            # energy between phonemes is lower than at either side.
            candidates = [(t, p) for t, p in self.energy if boundary - 50 <= t <= boundary + 400]
            if len(candidates) >= 4:
                power = np.convolve([p for _, p in candidates], np.ones(4), mode="valid")
                boundary = candidates[int(np.argmin(power)) + 2][0]
        self.change_ms = boundary
        self.onset = None
        self.voices.clear()
        self.voices.extend(new)

    @staticmethod
    def _align(before, text):
        # Match observed characters through case/punctuation changes. Never
        # convert an audio fraction into a guessed character offset.
        letters = ''.join(c.lower() for c in before if c.isalnum())
        if not letters:
            return None
        i = 0
        for j, ch in enumerate(text):
            if not ch.isalnum():
                continue
            if ch.lower() != letters[i]:
                return None
            i += 1
            if i != len(letters):
                continue
            k = j + 1
            if k < len(text) and ch.isascii() and text[k].isascii() and text[k].isalnum():
                return None
            while k < len(text) and text[k] in " ,.!?。！？；，、;:：”’」":
                k += 1
            return text[:k].strip() if k < len(text) else None
        return None

    def prefix(self, seq, text, start_ms, end_ms):
        """Anchor a change on the nearest earlier decode of this same slot."""
        if self.change_ms is not None and self.change_ms <= end_ms:
            change = self.change_ms
            if start_ms < change:
                candidates = [(abs(t - change), value) for key, t, value in self.decodes
                              if key == seq and change - 650 <= t <= change + 400]
                if candidates:
                    # If the closest decode still ends at the turn, wait for
                    # new words. Backing up a decode would split off its last word.
                    _, value = min(candidates, key=lambda x: x[0])
                    prefix = self._align(value, text)
                    if prefix:
                        self.hint = (seq, prefix)
                        self.change_ms = None
            if change <= start_ms or end_ms - change > 1400:
                self.change_ms = None
        # The bridge may poll a single decode several times. Keep its
        # original timestamp instead of shifting it forward on each poll.
        if not self.decodes or self.decodes[-1][0] != seq or self.decodes[-1][2] != text:
            self.decodes.append((seq, end_ms, text))
        if self.hint and self.hint[0] == seq:
            return self._align(self.hint[1], text)
        return None
