#!/usr/bin/env python3
"""用 macOS say 生成 L3 金标准集音频（不入 git）。"""
import json, subprocess, sys, tempfile, wave, os
from pathlib import Path
ROOT=Path(__file__).resolve().parent
def run(cmd): subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def silence(ms, sr=16000):
    import struct
    return b"\x00\x00"*(int(sr*ms/1000))
def render_case(c):
    out=ROOT/c["audio"]; out.parent.mkdir(parents=True, exist_ok=True)
    segs=c.get("segments") or [{"voice":c.get("voice","Samantha"),"text":c["text"],"rate":c.get("rate",180)}]
    wavs=[]; tmp=Path(tempfile.mkdtemp())
    # 纯静音样本
    if not c["text"].strip():
        with wave.open(str(out),"wb") as w:
            w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
            w.writeframes(silence(c.get("lead_ms",1000)+c.get("trail_ms",1000)))
        return
    for i,s in enumerate(segs):
        aiff=tmp/f"s{i}.aiff"; wav=tmp/f"s{i}.wav"
        run(["say","-v",s.get("voice","Samantha"),"-r",str(s.get("rate",180)),"-o",str(aiff),s["text"]])
        run(["ffmpeg","-y","-v","error","-i",str(aiff),"-ar","16000","-ac","1","-c:a","pcm_s16le",str(wav)])
        wavs.append(wav)
    frames=b""
    for w in wavs:
        with wave.open(str(w),"rb") as wf: frames+=wf.readframes(wf.getnframes())
    with wave.open(str(out),"wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
        w.writeframes(silence(c.get("lead_ms",300))+frames+silence(c.get("trail_ms",1800)))
def main():
    files=sorted((ROOT/"cases").glob("*.jsonl"))
    if len(sys.argv)>1 and sys.argv[1] in ("--force",): pass
    want=set(sys.argv[1:]) if len(sys.argv)>1 else set()
    n=0
    for f in files:
        for line in f.read_text().splitlines():
            if not line.strip(): continue
            c=json.loads(line)
            if want and c["id"] not in want: continue
            render_case(c); n+=1
    print(f"generated {n} audio files -> {ROOT/'audio'}")
if __name__=="__main__": main()
