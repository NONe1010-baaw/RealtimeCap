#!/usr/bin/env python3
"""Compare local speaker change cues on synthetic, non-overlapping dialogue.

Use the app's Python with NumPy on macOS. Speech is rendered to temporary
files, never played. Run with --alternate for unseen sentences. A cue must
be within 350 ms of one true change and cannot count twice.
"""
import argparse
from pathlib import Path
import subprocess
import sys
import tempfile
import wave

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Resources"))
from asr_turns import SpeakerTurns

SCRIPTS = [
    ["Could you send me the updated report today", "I can do that after lunch",
     "Please send a copy to Alex", "I will get it ready before the meeting"],
    ["Which entrance should we use for the station", "Look for the clock by the west doors",
     "I'll see you there at seven", "I'll bring the tickets and a map"],
]


def render(path, voice, text):
    subprocess.run(["say", "-v", voice, "-o", path, "--data-format=LEI16@16000", text], check=True)
    with wave.open(str(path)) as wav:
        if (wav.getnchannels(), wav.getframerate(), wav.getsampwidth()) != (1, 16000, 2):
            raise ValueError("Expected mono 16 kHz 16-bit speech")
        samples = np.frombuffer(wav.readframes(wav.getnframes()), "<i2").astype(np.float32) / 32768
    voiced = np.flatnonzero(abs(samples) > .02)
    return samples[voiced[0]:voiced[-1] + 1]


def observe(parts, gap_ms):
    audio = [np.zeros(3200, dtype=np.float32)]
    boundaries = []
    for i, part in enumerate(parts):
        if i:
            audio.append(np.zeros(gap_ms * 16, dtype=np.float32))
            boundaries.append(round(sum(map(len, audio)) / 16))
        audio.append(part)
    samples = np.concatenate(audio)
    turns = SpeakerTurns()
    cues = []
    for start in range(0, len(samples), 3200):
        turns.observe(samples[start:start + 3200], round(start / 16))
        if turns.change_ms is not None:
            cues.append(turns.change_ms)
            turns.change_ms = None
    return boundaries, cues


def compare(voices, sentences):
    with tempfile.TemporaryDirectory() as tmp:
        phrases = {v: [render(Path(tmp) / f"{index}-{i}.wav", v, s) for i, s in enumerate(sentences)]
                   for index, v in enumerate(voices)}
    for gap in (0, 100, 200):
        hits = expected = unmatched = same_cues = same_boundaries = 0
        for a in voices:
            for b in voices:
                parts = [phrases[b if i % 2 else a][i] for i in range(len(sentences))]
                boundaries, cues = observe(parts, gap)
                if a == b:
                    same_cues += len(cues)
                    same_boundaries += len(boundaries)
                    continue
                expected += len(boundaries)
                for boundary in boundaries:
                    best = min(cues, key=lambda t: abs(t - boundary), default=None)
                    if best is not None and abs(best - boundary) <= 350:
                        cues.remove(best)
                        hits += 1
                unmatched += len(cues)
        print(f"gap={gap}ms matches={hits}/{expected} unmatched={unmatched} "
              f"same_speaker_cues={same_cues} same_speaker_boundaries={same_boundaries}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--alternate", action="store_true")
    parser.add_argument("--voices", nargs="+", default=["Samantha", "Daniel", "Karen", "Rishi"])
    args = parser.parse_args()
    compare(args.voices, SCRIPTS[int(args.alternate)])
