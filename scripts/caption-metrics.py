#!/usr/bin/env python3
"""Measure timed RTCAP_SCREENPROBE events (elapsed seconds prepended to each line).

Never infer screen presentation from an ASR/job event. First source visibility
includes the pending strip. Primary visibility only includes the two main blocks.
Use --capture-clock for logs timed from capture start with a continuous audio epoch.
"""
import argparse
from collections import defaultdict
import json
from pathlib import Path
import re
from statistics import median


def summarize(lines, capture_clock=False):
    start, primary, source, target, origin, audio_end = {}, {}, {}, {}, {}, {}
    clears, skipped = set(), set()
    retirements = defaultdict(list)
    previews = gaps = 0
    for line in lines:
        fields = line.split(None, 1)
        if len(fields) != 2 or not re.fullmatch(r"\d+(?:\.\d+)?", fields[0]):
            continue
        ms, event = round(float(fields[0]) * 1000), fields[1]
        data = dict(re.findall(r"(\w+)=([^\s]*)", event))
        row = int(data.get("id", "0")) if re.fullmatch(r"-?\d+", data.get("id", "")) else 0
        if "reading: accepted " in event:
            start[row] = ms
            origin[row] = data["origin"]
            audio_end[row] = int(data["endMs"])
        elif "reading: retire " in event:
            retirements[origin.get(row)].append(float(data["readable"]))
        elif "reading: overload " in event or "reading: missing translation " in event:
            skipped.add(row)
        elif "screenupd:" in event:
            for i, src, tgt in [(row, "src", "tgt"), (int(data.get("prev", 0)), "prevSrc", "prevTgt")]:
                if i not in start:
                    continue
                if int(data.get(src, 0)):
                    primary.setdefault(i, ms)
                    source.setdefault(i, ms)
                if int(data.get(tgt, 0)):
                    target.setdefault(i, ms)
                elif i in target:
                    clears.add(i)
            if int(data.get("src", 0)):
                for value in data.get("queued", "").split(","):
                    if value and int(value) in start:
                        source.setdefault(int(value), ms)
        elif "llm: preview request" in event or ("llm: preview sourcePrefix=" in event and start):
            previews += 1
        elif "audio_gap:" in event and "queue_drop" in event:
            gaps += 1

    def stats(values):
        if not values:
            return None
        return dict(n=len(values), median_ms=median(values), max_ms=max(values),
                    within_150=sum(v <= 150 for v in values))

    result = {"llm_preview_log_count": previews, "queue_drop_log_count": gaps}
    for lane in sorted(set(origin.values())):
        ids = {i for i, label in origin.items() if label == lane}
        report = dict(accepted=len(ids), skipped=len(ids & skipped), target_cleared=len(ids & clears),
                      min_readable_s=min(retirements[lane], default=None))
        for key, table in [("source", source), ("primary", primary), ("target", target)]:
            report[key] = stats([table[i] - start[i] for i in ids & table.keys()])
            if capture_clock:
                report["audio_end_to_" + key] = stats([table[i] - audio_end[i] for i in ids & table.keys()])
        result[lane] = report
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--capture-clock", action="store_true")
    parser.add_argument("paths", nargs="+", type=Path)
    args = parser.parse_args()
    for path in args.paths:
        with path.open() as f:
            print(path, json.dumps(summarize(f, args.capture_clock), ensure_ascii=False))
