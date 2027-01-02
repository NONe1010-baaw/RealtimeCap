#!/usr/bin/env python3
"""Replay a local spoken WAV in an isolated copy of the built app. No live audio capture.

The output contains timing, row identifiers and counts only. Measure it with
python3 scripts/caption-metrics.py /path/to/timing.txt
"""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import time
import uuid
import wave

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "build/RealtimeCap.app"


def run(args, folder):
    dialog = folder / "dialog.wav"
    with wave.open(str(args.wav)) as src, wave.open(str(dialog), "wb") as dst:
        dst.setparams(src.getparams())
        seconds = src.getnframes() / src.getframerate()
        dst.writeframes(src.readframes(src.getnframes()))
        dst.writeframes(bytes(src.getframerate() * src.getnchannels() * src.getsampwidth() * 4))

    app = folder / "Replay.app"
    shutil.copytree(APP, app, symlinks=True)
    domain = "com.realtimecap.desktop.replay." + uuid.uuid4().hex
    plist = app / "Contents/Info.plist"
    info = plistlib.loads(plist.read_bytes())
    info.update(CFBundleIdentifier=domain, CFBundleName="字幕回放", CFBundleDisplayName="字幕回放")
    plist.write_bytes(plistlib.dumps(info))
    subprocess.run(["codesign", "--force", "--deep", "--sign", "-", app], check=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith("RTCAP_")}
    for key, name in {"LOG_PATH": "live.log", "STYLE_PATH": "style.json", "HISTORY_PATH": "history.jsonl",
                      "KEYS_DIR": "keys", "LLAMA_LEDGER_PATH": "ledger.json", "LLAMA_LOG_DIR": "llama",
                      "MEETING_ROOT": "meetings"}.items():
        env["RTCAP_" + key] = str(folder / name)
    style = json.loads((ROOT / "eval/replay_style.json").read_text())
    style["style"].update(showSource=args.display != "target", showTarget=args.display != "source")
    (folder / "style.json").write_text(json.dumps(style))
    prefs = dict(sourceLocale="en-US", targetLocale="zh-Hans", translationMode="local", runMode=args.mode,
                 asrTransformerModel="qwen3-asr-0.6b", mtTransformerModel="qwen3.5-0.8b",
                 asrFallbackModel="sense-voice", fallbackThresholdMs=1500, fallbackFailStreak=2,
                 fallbackTrialIntervalSec=15, fallbackRecoverStreak=3, overlayOn=True, captureMicOn=False,
                 captureSystemOn=True, processVerificationEnabled=True, processReviewEnabled=False,
                 speechEnabled=False, autoInstallModels=False, meetingModeOn=False)
    command = [app / "Contents/MacOS/RealtimeCap", "-RTCAP_SCREENPROBE", "YES", "-RTCAP_AUTOSTART", "YES",
               "-RTCAP_FEEDWAV", dialog, "-RTCAP_REVIEWLIVE", "YES", "-RTCAP_ASRDEBUG", "YES"]
    proc = None
    try:
        subprocess.run(["defaults", "import", domain, "-"], input=plistlib.dumps(prefs), check=True)
        with args.out.open("x") as report:
            proc = subprocess.Popen(command, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            t0 = time.monotonic()
            started = done = None
            log = folder / "live.log"
            while not log.exists() and proc.poll() is None and time.monotonic() - t0 < 20:
                time.sleep(.01)
            with log.open() as f:
                while proc.poll() is None:
                    now = time.monotonic() - t0
                    if done is not None and now - done > 4:
                        return
                    if started is None and now > 45 or now > seconds + 65:
                        break
                    line = f.readline()
                    if not line:
                        time.sleep(.01)
                        continue
                    if "feedwav: 开始" in line:
                        started = now
                        event = "feedwav: start"
                    elif "feedwav: 读完" in line:
                        done = now
                        event = "feedwav: done"
                    elif "capture: 会话开始" in line:
                        raise RuntimeError("Expected file playback only")
                    elif started is None:
                        continue
                    elif "llm: preview sourcePrefix=" in line:
                        event = "llm: preview request"
                    elif "audio_gap:" in line and "queue_drop" in line:
                        event = "audio_gap: queue_drop"
                    elif "sentence-final:" in line or "cue: 历史行 #" in line:
                        event = "sentence-final:" if "sentence-final:" in line else "cue: history"
                    else:
                        match = re.search(r"(reading: (?:accepted|translation|overload|missing translation|retire)|screenupd:) ", line)
                        if not match:
                            continue
                        values = re.findall(r"\b(?:id|seq|part|origin|endMs|src|tgt|prov|prev|prevTgt|prevSrc|queued|readable|translated|total)=(?:[-.\d,]+|mic|system|single)\b", line)
                        event = match[1] + " " + " ".join(values)
                    print(f"{now:.3f} {event}", file=report, flush=True)
            raise RuntimeError("Incomplete replay. Check the local runtime and installed models.")
    finally:
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        subprocess.run(["defaults", "delete", domain], capture_output=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path, help="New metrics file (will not overwrite)")
    parser.add_argument("--wav", type=Path, default=ROOT / "eval/audio/friends-06.wav")
    parser.add_argument("--mode", choices=["transformer", "auto_fallback", "fallback_only"], default="transformer")
    parser.add_argument("--display", choices=["bilingual", "source", "target"], default="bilingual")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="rtcap-replay-") as tmp:
        run(args, Path(tmp))
