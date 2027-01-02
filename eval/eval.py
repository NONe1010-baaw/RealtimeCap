#!/usr/bin/env python3
"""L3 质量评测：真实 ASR bridge（Qwen3-ASR 0.6B）+ 本机 llama-server（Qwen3.5 0.8B 官方）跑金标准集。

用法：
  eval/run.sh [case|scene ...] [--no-translate] [--note 说明]
指标：识别率（归一化字符编辑距离 × 分句边界系数；多切/漏切不再按拼接后整句算满分）、
分句准确率、译文可用率（非空/非照抄/要点命中）、漏句率、重复率、
首字延迟 P50/P95、定稿延迟 P50/P95、内存峰值、模型加载时长。
说明：本脚本只测 ASR bridge + 本地 0.8B 翻译，不执行 App 内 ProcessVerifier/ProcessReviewer；
不能把“译文可用率 100%”当作翻译正确率或复核正确率。
"""
import argparse, datetime, json, math, os, plistlib, re, shutil, signal, subprocess, sys, threading, time, urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
EVAL = ROOT / "eval"
MODELS = Path(os.path.expanduser("~/Library/Application Support/RealtimeCap/Models"))
ASR_DIR = MODELS / "realtimecap-standard/1.0.0/models/asr/qwen3-asr-mlx-8bit"
VAD = MODELS / "realtimecap-asr-fallback/1.0.0/models/asr/silero_vad.onnx"
GGUF = MODELS / "realtimecap-standard/1.0.0/models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf"
PROMPTS = ROOT / "Resources/prompts"
PROMPT_VERSION = re.search(r'version\s*=\s*"(v\d+)"',
                           (ROOT / "Sources/RTTranslation/PromptLibrary.swift").read_text()).group(1)
PROMPT_PARAMS = json.loads((PROMPTS / f"params-{PROMPT_VERSION}.json").read_text())
if PROMPT_PARAMS["version"] != PROMPT_VERSION:
    raise ValueError("提示词与参数版本不一致")
VENV_PY = Path.home() / "LocalEngines/asr-test/venv/bin/python"
LLAMA = Path.home() / "LocalEngines/llama-b13171/llama-server"
if not VENV_PY.exists():
    VENV_PY = MODELS.parent / "Runtime/python-3.12/python/bin/python3"
if not LLAMA.exists():
    LLAMA = MODELS.parent / "Runtime/llama-b13171/llama-server"
if not LLAMA.exists():
    LLAMA = Path("/opt/homebrew/bin/llama-server")
PORT = 18199
MODEL_ID = "qwen3.5-0.8b"

def norm(s: str) -> str:
    s = s.lower()
    s = re.sub(r"[\s\u3000]+", "", s)
    s = re.sub(r"[.,!?;:\"'“”‘’()\[\]{}，。！？；：、（）【】《》…—\-]", "", s)
    return s

def edit_distance(a: str, b: str) -> int:
    if len(a) < len(b): a, b = b, a
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i] + [0] * len(b)
        for j, cb in enumerate(b, 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb))
        prev = cur
    return prev[-1]

def percentile(xs, p):
    if not xs: return 0.0
    xs = sorted(xs)
    k = max(1, math.ceil(p / 100.0 * len(xs)))
    return float(xs[k - 1])

def read_cases(selectors):
    cases = []
    for f in sorted((EVAL / "cases").glob("*.jsonl")):
        for line in f.read_text().splitlines():
            if line.strip():
                cases.append(json.loads(line))
    if not selectors:
        return cases
    out = []
    for c in cases:
        if c["id"] in selectors or c["scene"] in selectors:
            out.append(c)
        elif any(c["id"].startswith(s) for s in selectors):
            out.append(c)
    return out

def ensure_audio(cases):
    missing = [c for c in cases if not (EVAL / c["audio"]).is_file()]
    if missing:
        subprocess.run([sys.executable, str(EVAL / "make_audio.py")] + [c["id"] for c in missing], check=True)

def pcm_from_wav(path: Path) -> bytes:
    import wave
    with wave.open(str(path), "rb") as w:
        assert w.getframerate() == 16000 and w.getnchannels() == 1 and w.getsampwidth() == 2, path
        raw = w.readframes(w.getnframes())
    import array
    a = array.array("h"); a.frombytes(raw)
    return array.array("f", (x / 32768.0 for x in a)).tobytes()

def source_lang(case):
    """与 App LocalASR 相同的语言契约：按源文语言显式传 --lang，不再让 mixed 场景落到 auto。"""
    if case.get("source_lang"): return case["source_lang"]
    t = case.get("text", "")
    return "zh" if any("\u4e00" <= c <= "\u9fff" for c in t) else "en"

def is_usable_translation(src, trans, target):
    if not trans or trans.startswith("[translate error]"): return False
    ns, nt = norm(src), norm(trans)
    src_has_letters = any(ch.isalpha() for ch in src)
    if ns == nt and src_has_letters: return False
    if target == "zh" and src_has_letters:
        if not any("\u4e00" <= c <= "\u9fff" for c in trans): return False
    if target == "en" and src_has_letters:
        if not any(c.isascii() and c.isalpha() for c in trans): return False
    return True

def run_asr(case):
    py = VENV_PY if VENV_PY.exists() else Path(sys.executable)
    lang = source_lang(case)
    cmd = [str(py), str(ROOT / "Resources/asr_bridge.py"), "--backend", "qwen3",
           "--model-dir", str(ASR_DIR), "--vad", str(VAD), "--chunk-sec", "0.5", "--threads", "4", "--batch-input"]
    if lang: cmd += ["--lang", lang]
    pcm = pcm_from_wav(EVAL / case["audio"])
    t0 = time.monotonic()
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    peak_rss_kb = [0]
    def sample():
        while proc.poll() is None:
            try:
                out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(proc.pid)], text=True).strip()
                if out: peak_rss_kb[0] = max(peak_rss_kb[0], int(out))
            except Exception:
                pass
            time.sleep(0.03)
    def writer():
        try:
            proc.stdin.write(pcm)
            proc.stdin.close()
        except Exception:
            pass
    th = threading.Thread(target=sample, daemon=True); th.start()
    wth = threading.Thread(target=writer, daemon=True); wth.start()
    events, arrivals = [], []
    try:
        for raw_line in iter(proc.stdout.readline, b""):
            wall_ms = (time.monotonic() - t0) * 1000.0
            try: d = json.loads(raw_line.decode("utf-8", "ignore"))
            except Exception: continue
            events.append(d); arrivals.append(wall_ms)
        proc.wait(timeout=90)
    except subprocess.TimeoutExpired:
        proc.kill(); proc.wait()
    ready_ms = 0.0
    for d in events:
        if d.get("type") == "ready":
            ready_ms = float(d.get("load_ms", 0) or 0)
    partials = [(d, a) for d, a in zip(events, arrivals)
                if d.get("type") in ("partial", "final") and d.get("state") in ("provisional", "final")]
    finals = [(d, a) for d, a in zip(events, arrivals) if d.get("type") == "final" or d.get("state") == "final"]
    seen = []
    for e, a in finals:
        key = (e.get("stream_epoch"), e.get("slot_id", e.get("audio_start_ms")))
        if any(k == key for k, _, _ in seen):
            for i, (k, _, _) in enumerate(seen):
                if k == key: seen[i] = (k, e, a)
        else:
            seen.append((key, e, a))
    final_texts = [str(e.get("text", "")).strip() for _, e, _ in seen if str(e.get("text", "")).strip()]
    first_char = min([float(e.get("audio_end_ms") or e.get("audio_t", 0) * 1000) for e, _ in partials] or [0.0])
    first_final = min([float(e.get("audio_end_ms") or e.get("audio_t", 0) * 1000) for _, e, _ in seen] or [0.0])
    first_char_wall = min([a for _, a in partials] or [0.0])
    first_final_wall = min([a for _, _, a in seen] or [0.0])
    return dict(final_texts=final_texts, partial_count=len(partials), final_count=len(final_texts),
                first_char_ms=first_char, final_ms=first_final, load_ms=ready_ms,
                first_char_wall_ms=first_char_wall, final_wall_ms=first_final_wall,
                total_wall_ms=(time.monotonic() - t0) * 1000.0,
                peak_rss_mb=round(peak_rss_kb[0] / 1024.0, 1), events=len(events))

class Translator:
    def __init__(self):
        self.proc = None
    def start(self):
        if not (ASR_DIR.exists() and VAD.exists() and GGUF.exists()):
            print(f"[eval] 缺少模型：ASR={ASR_DIR.exists()} VAD={VAD.exists()} GGUF={GGUF.exists()}", file=sys.stderr)
            return False
        if not LLAMA.exists():
            print(f"[eval] 找不到 llama-server：{LLAMA}", file=sys.stderr)
            return False
        log = open("/tmp/rtcap-eval-llama.log", "wb")
        self.proc = subprocess.Popen([str(LLAMA), "-m", str(GGUF), "-c", "8192", "-t", "6", "-ngl", "99",
            "--host", "127.0.0.1", "--port", str(PORT), "--alias", MODEL_ID, "--reasoning", "off",
            "--no-webui"], stdout=log, stderr=log)
        for _ in range(240):
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{PORT}/health", timeout=1) as r:
                    if r.status == 200: return True
            except Exception: pass
            if self.proc.poll() is not None: return False
            time.sleep(0.25)
        return False
    def translate(self, text, target):
        t0 = time.monotonic()
        if target == "zh":
            system = (PROMPTS / f"translate-zh-{PROMPT_VERSION}.txt").read_text().strip()
        else:
            t = (PROMPTS / f"translate-other-{PROMPT_VERSION}.txt").read_text()
            t = t.replace("{{language}}", "English").replace("{{numberRule}}", "")
            system = t.strip()
        # 动态 token 预算与 App performNetwork 一致（长句不因固定 96 被截断）；多行不静默截首行。
        budget = min(320, max(96, len(text) * 2 + 32))
        body = {"model": MODEL_ID, "messages": [{"role": "system", "content": system}, {"role": "user", "content": text}],
                "temperature": PROMPT_PARAMS["translation"]["temperature"], "max_tokens": budget, "stream": False,
                "chat_template_kwargs": {"enable_thinking": False}}
        req = urllib.request.Request(f"http://127.0.0.1:{PORT}/v1/chat/completions",
            data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=30) as r:
            obj = json.loads(r.read().decode())
        raw_out = str(obj["choices"][0]["message"]["content"]).strip()
        lines = [ln.strip() for ln in raw_out.splitlines() if ln.strip()]
        out = " ".join(lines).strip().strip('"“”')
        return out, (time.monotonic() - t0) * 1000.0
    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try: self.proc.wait(timeout=5)
            except Exception: self.proc.kill()

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("selectors", nargs="*")
    ap.add_argument("--no-translate", action="store_true")
    ap.add_argument("--note", default="baseline")
    args = ap.parse_args()
    cases = read_cases(args.selectors)
    if not cases:
        print("没有匹配的 case", file=sys.stderr); return 2
    ensure_audio(cases)
    tr = None
    translate_ok = False
    if not args.no_translate:
        tr = Translator(); translate_ok = tr.start()
        if not translate_ok:
            print("[eval] 翻译服务未就绪，本次译文可用率记 0（仍继续 ASR 评测）", file=sys.stderr)
    asr_rows = []
    try:
        for c in cases:
            r = run_asr(c)
            hyp = " ".join(r["final_texts"]) if c["target"] == "en" else "".join(r["final_texts"])
            ref = c["expect_text"]
            raw_acc = 1.0 - edit_distance(norm(hyp), norm(ref)) / max(1, len(norm(ref)))
            if not norm(ref) and not norm(hyp):
                raw_acc = 1.0
            expected = int(c.get("expect_finals", 0))
            actual = r["final_count"]
            boundary_ok = (actual == expected)
            # 根因修复（RC-6）：分句边界计入识别率，不能把多切的两句 join 回整句拿满分。
            acc = raw_acc if boundary_ok else raw_acc * 0.5
            trans, trans_ms, usable, src = "", 0.0, None, ""
            if c["expect_translation"]:
                if translate_ok and r["final_texts"]:
                    try:
                        src = " ".join(r["final_texts"]) if c["target"] == "zh" else "".join(r["final_texts"])
                        trans, trans_ms = tr.translate(src, c["target"])
                    except Exception as e:
                        trans = f"[translate error] {e}"
                keys = [k for k in c["expect_translation"].split("|") if k]
                usable = is_usable_translation(src, trans, c["target"])
                if usable and keys:
                    usable = any(norm(k) in norm(trans) for k in keys)
            missing = max(0, expected - actual)
            extra = max(0, actual - expected)
            dup = sum(1 for a, b in zip(r["final_texts"], r["final_texts"][1:]) if norm(a) == norm(b))
            row = dict(id=c["id"], scene=c["scene"], acc=round(acc, 4), raw_acc=round(raw_acc, 4),
                       boundary_ok=boundary_ok, hyp=hyp, trans=trans, usable=usable,
                       expected=expected, actual=actual, missing=missing, extra=extra, dup=dup,
                       first_char_ms=r["first_char_ms"], final_ms=r["final_ms"],
                       first_char_wall_ms=r["first_char_wall_ms"], final_wall_ms=r["final_wall_ms"],
                       total_wall_ms=r["total_wall_ms"], trans_ms=trans_ms, load_ms=r["load_ms"],
                       peak_rss_mb=r["peak_rss_mb"], final_texts=r["final_texts"])
            asr_rows.append(row)
            print(f"{c['id']:<11} acc={acc*100:5.1f}% finals={actual}/{expected} first={r['first_char_ms']:.0f}ms final={r['final_ms']:.0f}ms usable={usable}  {hyp[:60]!r}", flush=True)
    finally:
        if tr: tr.stop()
    # 汇总
    n = len(asr_rows)
    avg_acc = sum(r["acc"] for r in asr_rows) / n
    usable_rows = [r for r in asr_rows if r["usable"] is not None]
    usable_rate = sum(1 for r in usable_rows if r["usable"]) / max(1, len(usable_rows))
    total_expected = sum(r["expected"] for r in asr_rows)
    total_missing = sum(r["missing"] for r in asr_rows)
    total_actual = sum(r["actual"] for r in asr_rows)
    total_extra = sum(r["extra"] for r in asr_rows)
    total_dup = sum(r["dup"] for r in asr_rows)
    missing_rate = total_missing / max(1, total_expected)
    dup_rate = total_dup / max(1, total_actual)
    # 延迟统计排除 silence 场景的长前导静音（测的是模型响应，不是静音时长）
    lat_rows = [r for r in asr_rows if r["scene"] != "silence"]
    first_p50 = percentile([r["first_char_ms"] for r in lat_rows if r["first_char_ms"] > 0], 50)
    first_p95 = percentile([r["first_char_ms"] for r in lat_rows if r["first_char_ms"] > 0], 95)
    final_p50 = percentile([r["final_ms"] for r in lat_rows if r["final_ms"] > 0], 50)
    final_p95 = percentile([r["final_ms"] for r in lat_rows if r["final_ms"] > 0], 95)
    first_wall_p50 = percentile([r["first_char_wall_ms"] for r in lat_rows if r["first_char_wall_ms"] > 0], 50)
    first_wall_p95 = percentile([r["first_char_wall_ms"] for r in lat_rows if r["first_char_wall_ms"] > 0], 95)
    final_wall_p50 = percentile([r["final_wall_ms"] for r in lat_rows if r["final_wall_ms"] > 0], 50)
    final_wall_p95 = percentile([r["final_wall_ms"] for r in lat_rows if r["final_wall_ms"] > 0], 95)
    trans_vals = [r["trans_ms"] for r in lat_rows if r["trans_ms"] > 0]
    trans_p50 = percentile(trans_vals, 50)
    trans_p95 = percentile(trans_vals, 95)
    peak_mb = max(r["peak_rss_mb"] for r in asr_rows)
    load_ms = max(r["load_ms"] for r in asr_rows)
    # 场景分组
    scenes = {}
    for r in asr_rows:
        scenes.setdefault(r["scene"], []).append(r)
    prompt_ver = PROMPT_VERSION
    # 模型锁记录打包模型时的版本。当前应用的版本由 Info.plist 决定。
    with (ROOT / "Resources/Info.plist").open("rb") as plist:
        app_ver = plistlib.load(plist)["CFBundleShortVersionString"]
    boundary_rate = sum(1 for r in asr_rows if r["boundary_ok"]) / max(1, n)
    extra_cases = sum(1 for r in asr_rows if r["extra"] > 0)
    missing_cases = sum(1 for r in asr_rows if r["missing"] > 0)
    mode = "bridge(qwen3-asr-0.6b-8bit) + local(qwen3.5-0.8b official); no ProcessVerifier/ProcessReviewer" + ("" if translate_ok else " [翻译未启用]")
    metrics = {
        "识别率": round(avg_acc * 100, 1), "分句准确率": round(boundary_rate * 100, 1),
        "分句多余用例数": extra_cases, "分句漏句用例数": missing_cases,
        "译文可用率": round(usable_rate * 100, 1) if usable_rows else None,
        "漏句率": round(missing_rate * 100, 1), "重复率": round(dup_rate * 100, 1),
        "首字延迟P50ms": round(first_p50, 0), "首字延迟P95ms": round(first_p95, 0),
        "定稿延迟P50ms": round(final_p50, 0), "定稿延迟P95ms": round(final_p95, 0),
        "ASR墙钟首字P50ms": round(first_wall_p50, 0), "ASR墙钟首字P95ms": round(first_wall_p95, 0),
        "ASR墙钟定稿P50ms": round(final_wall_p50, 0), "ASR墙钟定稿P95ms": round(final_wall_p95, 0),
        "翻译墙钟P50ms": round(trans_p50, 0), "翻译墙钟P95ms": round(trans_p95, 0),
        "内存峰值MB": peak_mb, "模型加载ms": round(load_ms, 0),
        "期望句数": total_expected, "实际出屏句数": total_actual, "多余句数": total_extra,
    }
    # 上一份基线对比
    results = sorted((EVAL / "results").glob("*.json"))
    prev = json.loads(results[-1].read_text()) if results else None
    now = datetime.datetime.now()
    stamp = now.strftime("%Y-%m-%d-%H%M%S")
    note = args.note.replace(" ", "-")
    base = EVAL / "results" / f"{stamp}-{note}"
    out = dict(time=now.isoformat(timespec="seconds"), appVersion=app_ver, promptVersion=prompt_ver,
               mode=mode, cases=n, metrics=metrics, rows=asr_rows,
               previous=str(results[-1].name) if prev else None)
    base.parent.mkdir(parents=True, exist_ok=True)
    Path(str(base) + ".json").write_text(json.dumps(out, ensure_ascii=False, indent=2))
    def diff_line(key, fmt="{:.1f}", unit=""):
        cur = metrics.get(key); old = (prev or {}).get("metrics", {}).get(key)
        if cur is None: return f"| {key} | - | - |"
        if old is None:
            d = "—（首份基线）"
        else:
            delta = cur - old
            d = (f"{delta:+.1f}" if ".1f" in fmt else f"{delta:+.0f}") + unit
        return f"| {key} | {fmt.format(cur)}{unit} | {d} |"
    lines = [
        f"# L3 评测结果 {stamp}（{args.note}）", "",
        f"- 模型版本：Qwen3-ASR 0.6B MLX 8bit（标准包 1.0.0）；Qwen3.5 0.8B 官方 Q4_K_M（标准包 1.0.0）；App {app_ver}",
        f"- prompt 版本：{prompt_ver}",
        f"- 模式：{mode}",
        f"- 用例数：{n}（场景：{', '.join(f'{k} {len(v)}' for k,v in scenes.items())}）",
        f"- 对比基线：{results[-1].name if prev else '无（首份基线）'}", "",
        "| 指标 | 本次 | 与上次差异 |", "|---|---|---|",
    ]
    for k, fmt in [("识别率", "{:.1f}"), ("分句准确率", "{:.1f}"), ("分句多余用例数", "{:.0f}"),
                   ("分句漏句用例数", "{:.0f}"), ("译文可用率", "{:.1f}"), ("漏句率", "{:.1f}"), ("重复率", "{:.1f}"),
                   ("首字延迟P50ms", "{:.0f}"), ("首字延迟P95ms", "{:.0f}"), ("定稿延迟P50ms", "{:.0f}"),
                   ("定稿延迟P95ms", "{:.0f}"),
                   ("ASR墙钟首字P50ms", "{:.0f}"), ("ASR墙钟首字P95ms", "{:.0f}"),
                   ("ASR墙钟定稿P50ms", "{:.0f}"), ("ASR墙钟定稿P95ms", "{:.0f}"),
                   ("翻译墙钟P50ms", "{:.0f}"), ("翻译墙钟P95ms", "{:.0f}"),
                   ("内存峰值MB", "{:.1f}"), ("模型加载ms", "{:.0f}")]:
        lines.append(diff_line(k, fmt, "%" if "率" in k else ("ms" if "ms" in k else ("MB" if "MB" in k else ""))))
    lines += ["", "门槛（总纲 §6）：识别率（已含分句边界系数）不低于基线；分句准确率 100%；漏句率 0；重复 0；首字延迟 P95 ≤ 基线+10%；内存峰值 ≤ 8GB。", "",
              "## 分场景", "", "| 场景 | 用例 | 识别率 | 分句准确率 | 漏句/期望 | 多余 | 重复 |", "|---|---|---|---|---|---|---|"]
    for sc, rows in scenes.items():
        b_rate = sum(1 for r in rows if r.get("boundary_ok")) / len(rows) * 100
        lines.append(f"| {sc} | {len(rows)} | {sum(r['acc'] for r in rows)/len(rows)*100:.1f}% | {b_rate:.1f}% | {sum(r['missing'] for r in rows)}/{sum(r['expected'] for r in rows)} | {sum(r['extra'] for r in rows)} | {sum(r['dup'] for r in rows)} |")
    lines += ["", "## 明细", "", "| id | 识别率 | 分句 | 期望/实际句 | 首字ms | 定稿ms | 内存MB | 识别文本 | 译文 | 可用 |", "|---|---|---|---|---|---|---|---|---|---|"]
    for r in asr_rows:
        hyp = r["hyp"].replace("|", "\\|").replace("\n", " ")
        trans = (r["trans"] or "").replace("|", "\\|").replace("\n", " ")
        lines.append(f"| {r['id']} | {r['acc']*100:.1f}% | {'OK' if r.get('boundary_ok') else 'BAD'} | {r['expected']}/{r['actual']} | {r['first_char_ms']:.0f} | {r['final_ms']:.0f} | {r['peak_rss_mb']} | {hyp[:90]} | {trans[:80]} | {r['usable']} |")
    md = Path(str(base) + ".md")
    md.write_text("\n".join(lines) + "\n")
    print("\n== 汇总 ==")
    for k, v in metrics.items(): print(f"  {k}: {v}")
    print(f"结果已存档：{md.relative_to(ROOT)}")
    return 0

if __name__ == "__main__":
    sys.exit(main())
