#!/usr/bin/env python3
"""阶段 3（P2-7）真实 TED 语料盲测：
- 复用 eval.py 的 ASR bridge 与模型路径，对 eval/cases/ted.jsonl（25 句真实 TED 音频）逐句识别；
- 用 App 当前翻译提示词 + 专有名词参考上下文翻译（顺序传入最近 2 句终稿，模拟 App）；
- 再用默认复核模型 Qwen3.5 4B 官方 + 同版复核提示词逐句复核，解析 OK/FIX/UNSURE；
- 统计：识别率、译文可用率（语言合同：纯目标语言/非照抄/非空）、复核改动率、延迟。
用法：python3 eval/stage3_blind.py [--limit N] [--no-review] [--note 说明]
"""
import argparse, datetime, json, os, re, subprocess, sys, time, urllib.request
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import eval as E

ROOT = E.ROOT
EVAL = E.EVAL
PROMPTS = E.PROMPTS
REVIEW_GGUF = Path(os.path.expanduser(
    "~/Library/Application Support/RealtimeCap/Models/realtimecap-high-precision/1.0.0/models/mt/qwen3.5-4b-official/Qwen3.5-4B-Q4_K_M.gguf"))
REVIEW_PORT = 18200
REVIEW_MODEL_ID = "qwen3.5-4b"

# ---- 与 Sources/RTTranslation/TerminologyContext.swift 同口径的专名提取 ----
STOPWORDS = {
    "the","this","that","these","those","there","here","what","when","where","why","how",
    "who","whom","whose","which","i","you","he","she","it","we","they","me","him","her",
    "us","them","my","your","his","its","our","their","a","an","and","but","or","so",
    "if","then","than","because","as","of","to","in","on","at","for","from","with",
    "by","about","into","over","after","before","now","recently","today","tomorrow",
    "yesterday","some","any","all","every","each","many","most","more","much","few",
    "no","not","yes","well","oh","ok","okay","just","also","even","still","only",
    "have","has","had","do","does","did","can","could","would","should","will","shall",
    "may","might","must","be","is","are","was","were","been","being","let","lets",
    "check","look","see","take","make","get","go","come","think","know","say","said",
    "all","right","alright","explosion","laughs","clang","music","applause",
}
ACRONYM_STOP = {"OK","TV","US","UK","IT","AM","PM","I","A"}

def proper_nouns(text):
    s = text.strip()
    if not s: return []
    toks = []
    for m in re.finditer(r"[A-Za-z][A-Za-z0-9'’\-]*", s):
        raw = m.group(0)
        clean = raw
        for suf in ("'s", "’s", "'S", "’S"):
            if clean.endswith(suf): clean = clean[:-len(suf)]
        clean = clean.strip("'’")
        if len(clean) < 2: continue
        idx = m.start() - 1
        start = True
        while idx >= 0:
            ch = s[idx]
            if ch.isspace() or ch in "\"'“”‘’([{（【": idx -= 1; continue
            start = ch in ".!?\n"
            break
        toks.append((raw, clean, start))
    mid = set()
    for raw, clean, start in toks:
        low = clean.lower()
        if not start and low not in STOPWORDS and clean[:1].isupper():
            mid.add(low)
    out, seen = [], set()
    for raw, clean, start in toks:
        low = clean.lower()
        if low in seen or low in STOPWORDS: continue
        if not clean[:1].isupper(): continue
        allcaps = clean.upper() == clean and len(clean) >= 2
        possessive = raw.endswith(("'s", "’s", "'S", "’S"))
        if allcaps:
            if clean in ACRONYM_STOP: continue
        elif start and not (possessive or low in mid):
            continue
        seen.add(low); out.append(clean)
        if len(out) >= 8: break
    return out

def build_context(base, recent_sources, current_source, limit=360):
    base = base[:limit]
    names = proper_nouns(" ".join(recent_sources + [current_source]))
    if not names: return base
    gloss = "专有名词参考（这些名字要译成纯中文，例如人名 Maddie 写成 麦迪、Tom 写成 汤姆，不能保留英文原词或括注英文；同一专名前后译法一致；上下文已有译法必须沿用）：" + "、".join(names)
    if not base: return gloss[:limit]
    remain = limit - len(gloss) - 1
    if remain > 0: return gloss + "\n" + base[:remain]
    return gloss[:limit]

def build_review_context(recent_sources, current_source, limit=360):
    names = proper_nouns(" ".join(recent_sources + [current_source]))
    if not names: return ""
    gloss = "专有名词参考（这些名字要译成纯中文，例如人名 Maddie 写成 麦迪、Tom 写成 汤姆，不能保留英文原词或括注英文；同一专名前后译法一致；上下文已有译法必须沿用）：" + "、".join(names)
    return gloss[:limit]

# ---- 严格语言合同：中文译文不得夹杂原文语言（>=2 拉丁字母的连续词） ----
def strict_usable(src, trans):
    if not trans or trans.startswith("[translate error]"): return False, "空/错误"
    t = trans.strip()
    if t == src.strip(): return False, "照抄原文"
    if not re.search(r"[\u4e00-\u9fff]", t): return False, "无中文"
    # 2026-12-30 与 Swift TranslationText 同口径：连续 2+ 拉丁字母是残留；单字母仅 A 等编号放行，
    # 英文单词 I/i、a 必须拒绝（真实《老友记》曾产出「I 是。」）。
    bad = [w for w in re.findall(r"[A-Za-z]+", t) if len(w) >= 2 or w.lower() == "i" or w == "a"]
    if bad: return False, "夹杂原文语言:" + ",".join(bad[:3])
    return True, ""

class Stage3Translator(E.Translator):
    def translate_ctx(self, text, context, strict=False):
        t0 = time.monotonic()
        base = "translate-strict-zh" if strict else "translate-zh"
        pname = f"{base}-{E.PROMPT_VERSION}.txt"
        system = (PROMPTS / pname).read_text().strip()
        if context:
            # 与 App LocalLLMTranslator.systemPromptWithContext 同口径（2026-12-30 防止复读前句译文）
            system += "\n\n参考上下文（仅用于理解代词/称呼/专名；不要翻译或复述上下文，绝不可把上下文中的句子或译文当作本句答案输出，只翻译用户输入的本句）：\n" + context[:360]
        budget = min(320, max(96, len(text) * 2 + 32))
        body = {"model": E.MODEL_ID,
                "messages": [{"role": "system", "content": system}, {"role": "user", "content": text}],
                "temperature": 0.0 if strict else 0.2, "max_tokens": budget, "stream": False,
                "chat_template_kwargs": {"enable_thinking": False}}
        req = urllib.request.Request(f"http://127.0.0.1:{E.PORT}/v1/chat/completions",
            data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=45) as r:
            obj = json.loads(r.read().decode())
        raw = str(obj["choices"][0]["message"]["content"]).strip()
        out = " ".join([ln.strip() for ln in raw.splitlines() if ln.strip()]).strip().strip('"“”')
        return out, (time.monotonic() - t0) * 1000.0

class Reviewer:
    def __init__(self):
        self.proc = None
    def start(self):
        if not REVIEW_GGUF.exists():
            print(f"[blind] 缺少 4B 复核模型：{REVIEW_GGUF}", file=sys.stderr); return False
        log = open("/tmp/rtcap-stage3-review-llama.log", "wb")
        self.proc = subprocess.Popen([
            str(E.LLAMA), "-m", str(REVIEW_GGUF), "-c", "8192", "-t", "6", "-ngl", "99",
            "--host", "127.0.0.1", "--port", str(REVIEW_PORT), "--alias", REVIEW_MODEL_ID,
            "--reasoning", "off", "--no-webui"], stdout=log, stderr=log)
        for _ in range(360):
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{REVIEW_PORT}/health", timeout=1) as r:
                    if r.status == 200: return True
            except Exception: pass
            if self.proc.poll() is not None: return False
            time.sleep(0.25)
        return False
    def review(self, source, translation, context):
        prompt = (PROMPTS / f"review-zh-{E.PROMPT_VERSION}.txt").read_text().replace("{{language}}", "简体中文").strip()
        msg = f"原文：{source}\n译文：{translation}"
        if context:
            msg += "\n对话上下文（仅参考理解代词/专名，不要复述或翻译）：\n" + context[:360]
        t0 = time.monotonic()
        body = {"model": REVIEW_MODEL_ID, "messages": [{"role": "system", "content": prompt},
                {"role": "user", "content": msg}], "temperature": 0.0,
                "max_tokens": min(320, max(120, len(translation) * 2 + 64)), "stream": False,
                "chat_template_kwargs": {"enable_thinking": False}}
        req = urllib.request.Request(f"http://127.0.0.1:{REVIEW_PORT}/v1/chat/completions",
            data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=60) as r:
            obj = json.loads(r.read().decode())
        raw = str(obj["choices"][0]["message"]["content"]).strip()
        return raw, (time.monotonic() - t0) * 1000.0
    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try: self.proc.wait(timeout=5)
            except Exception: self.proc.kill()

def parse_review(raw):
    t = raw.strip()
    if not t: return ("unusable", "")
    if re.findall(r"(?i)\bfix\s*[:：]", t).__len__() > 1: return ("fix_rejected", "")
    if t.lower() == "unsure" or t == "不确定": return ("unsure", "")
    m = re.match(r"(?i)^FIX\s*[:：]\s*(.+)$", t, re.S)
    if m:
        body = " ".join(x.strip() for x in m.group(1).splitlines() if x.strip())
        return ("fix", body.strip('"“”'))
    letters = "".join(ch.lower() for ch in t if ch.isalpha())
    if letters in ("ok", "pass", "passed"): return ("ok", "")
    if len(t) <= 6 and t.lower().startswith("ok"): return ("ok", "")
    if letters in ("unsure", "不确定"): return ("unsure", "")
    # 旧式直接给修正译文
    body = " ".join(x.strip() for x in t.splitlines() if x.strip())
    if re.search(r"[\u4e00-\u9fff]", body) and not any(k in body for k in ["译文：", "原文：", "建议"]):
        return ("fix", body.strip('"“”'))
    return ("unusable", "")

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--selectors", nargs="*", default=["ted"])
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--no-review", action="store_true")
    ap.add_argument("--note", default="stage3-blind")
    args = ap.parse_args()
    cases = E.read_cases(args.selectors)
    if args.limit > 0: cases = cases[:args.limit]
    if not cases:
        print("没有匹配的 case", file=sys.stderr); return 2
    tr = Stage3Translator()
    if not tr.start(): print("[blind] 翻译服务启动失败", file=sys.stderr); return 2
    rv = None
    if not args.no_review:
        rv = Reviewer()
        if not rv.start():
            print("[blind] 4B 复核服务启动失败", file=sys.stderr); tr.stop(); return 2
    rows, case_rows, recent = [], [], []
    try:
        for c in cases:
            r = E.run_asr(c)
            hyp = " ".join(r["final_texts"]).strip()
            ref = c["expect_text"]
            raw_acc = 1.0 - E.edit_distance(E.norm(hyp), E.norm(ref)) / max(1, len(E.norm(ref)))
            if not E.norm(ref) and not E.norm(hyp): raw_acc = 1.0
            has_final = r["final_count"] >= 1
            acc = raw_acc if has_final else 0.0
            case_rows.append(dict(case_id=c["id"], ref=ref, hyp=hyp, asr_acc=round(acc, 4),
                                  raw_acc=round(raw_acc, 4), has_final=has_final,
                                  first_char_ms=r["first_char_ms"], final_ms=r["final_ms"]))
            # 把整段识别结果按句末标点拆成句子，逐句走 App 同款翻译+复核（保持最近 2 句终稿作为上下文）
            hyp_sents = [x.strip() for x in re.split(r'(?<=[.!?])\s+', hyp) if x.strip()] if hyp else []
            if not hyp_sents: hyp_sents = [""]
            for si, sent in enumerate(hyp_sents, 1):
                # 与 App TranslationDispatcher.contextString 同口径：只给上一句原文，不给前句译文。
                base = "\n".join(f"上一句原文：{s}" for s, _ in recent[-2:])
                base = base[-360:] if len(base) > 360 else base
                ctx = build_context(base, [s for s, _ in recent[-2:]], sent)
                trans, trans_ms = tr.translate_ctx(sent, ctx) if sent else ("", 0.0)
                usable, why = strict_usable(sent, trans)
                strict_retried = False
                if sent and not usable:
                    # 与 App 同口径：语言合同失败先 strict+无上下文重试 1 次（performNetwork），
                    # 仍不过再由定稿出口 strict 重译 1 次（ProcessGateAdapter）。
                    strict_retried = True
                    st, ms2 = tr.translate_ctx(sent, "", strict=True)
                    trans_ms += ms2
                    trans = st
                    usable, why = strict_usable(sent, trans)
                if sent and not usable and not strict_usable(sent, trans)[0]:
                    st, ms2 = tr.translate_ctx(sent, "", strict=True)
                    trans_ms += ms2
                    trans = st
                    usable, why = strict_usable(sent, trans)
                rv_raw, rv_ms, decision, fixed, changed, final_trans = "", 0.0, "skipped", "", False, trans
                if rv is not None:
                    rctx = build_review_context([x for x, _ in recent[-2:]], sent)
                    rv_raw, rv_ms = rv.review(sent, trans, rctx)
                    decision, fixed = parse_review(rv_raw)
                    if decision == "fix":
                        ok, why_fix = strict_usable(sent, fixed)
                        same = E.norm(fixed) == E.norm(trans)
                        ratio_ok = 0.5 <= len(fixed) / max(1, len(trans)) <= 2.0
                        if ok and not same and ratio_ok:
                            changed = True; final_trans = fixed
                        else:
                            decision = "fix_rejected"
                            why = (why + "; " if why else "") + "fix拒绝:" + (why_fix or ("同文" if same else "长度比"))
                rows.append(dict(id=f"{c['id']}#{si}", case_id=c["id"], ref=ref, src=sent, hyp=hyp,
                                 asr_acc=round(acc, 4), trans=trans, usable=usable, unusable_reason=why,
                                 context=ctx, review_raw=rv_raw, review_ms=round(rv_ms, 1),
                                 review_decision=decision, review_changed=changed,
                                 final_trans=final_trans, trans_ms=round(trans_ms, 1),
                                 strict_retried=strict_retried))
                if usable:
                    recent.append((sent, trans))
                print(f"{c['id']}#{si} usable={usable} review={decision} changed={changed} | {sent[:50]!r} -> {final_trans[:40]!r}", flush=True)
    finally:
        tr.stop()
        if rv: rv.stop()
    nc = len(case_rows); n = len(rows)
    avg_acc = sum(r["asr_acc"] for r in case_rows) / max(1, nc)
    usable_rate = sum(1 for r in rows if r["usable"]) / max(1, n)
    final_rate = sum(1 for r in case_rows if r["has_final"]) / max(1, nc)
    reviewed = [r for r in rows if r["review_decision"] != "skipped"]
    changed = sum(1 for r in rows if r["review_changed"])
    review_change_rate = changed / max(1, len(reviewed))
    ref_sent_total = sum(int(c.get("ref_sentences", 0)) for c in cases)
    metrics = {
        "音频片段数": nc,
        "参考句子数": ref_sent_total,
        "识别句子数": n,
        "识别率": round(avg_acc * 100, 1),
        "出句率": round(final_rate * 100, 1),
        "译文可用率": round(usable_rate * 100, 1),
        "复核句数": len(reviewed),
        "复核改动句数": changed,
        "复核改动率": round(review_change_rate * 100, 1),
        "复核OK数": sum(1 for r in reviewed if r["review_decision"] == "ok"),
        "复核UNSURE数": sum(1 for r in reviewed if r["review_decision"] == "unsure"),
        "复核拒绝数": sum(1 for r in reviewed if r["review_decision"] == "fix_rejected"),
        "严格重译句数": sum(1 for r in rows if r.get("strict_retried")),
        "翻译墙钟P50ms": round(E.percentile([r["trans_ms"] for r in rows], 50), 1),
        "翻译墙钟P95ms": round(E.percentile([r["trans_ms"] for r in rows], 95), 1),
        "复核墙钟P50ms": round(E.percentile([r["review_ms"] for r in rows if r["review_ms"] > 0], 50), 1),
        "复核墙钟P95ms": round(E.percentile([r["review_ms"] for r in rows if r["review_ms"] > 0], 95), 1),
    }
    now = datetime.datetime.now()
    stamp = now.strftime("%Y-%m-%d-%H%M%S")
    note = args.note.replace(" ", "-")
    base = EVAL / "results" / f"{stamp}-{note}"
    lock_path = ROOT / "releases/models.lock.json"
    app_ver = json.loads(lock_path.read_text()).get("appVersion", "?") if lock_path.exists() else "?"
    out = dict(time=now.isoformat(timespec="seconds"), appVersion=app_ver, promptVersion=E.PROMPT_VERSION,
               mode=f"qwen3-asr-0.6b-8bit + qwen3.5-0.8b(translate-zh-{E.PROMPT_VERSION} + 专名上下文) + qwen3.5-4b-official(review-zh-{E.PROMPT_VERSION})",
               clips=nc, sentences=n, metrics=metrics, cases=case_rows, rows=rows)
    Path(str(base) + ".json").write_text(json.dumps(out, ensure_ascii=False, indent=2))
    lines = [f"# 阶段 3 TED 真实语料盲测 {stamp}（{args.note}）", "",
        f"- App {app_ver} / prompt {E.PROMPT_VERSION} / 模型：Qwen3-ASR 0.6B + Qwen3.5 0.8B 翻译 + Qwen3.5 4B 官方复核",
        f"- 用例：{nc} 段真实 TED 音频 / {ref_sent_total} 句参考句子（Ramsey Musallam《3 rules to spark learning》，含交接文档指出的 Maddie/爆炸/Recently 原句）；按 ASR 句末标点切分为 {n} 句送翻译与复核",
        f"- 口径：识别率含分句边界系数；译文可用率=语言合同（非空、非照抄、纯中文无英文残留）；复核改动率=4B 复核返回 FIX 且通过二次校验的句数 / 复核句数", "",
        "| 指标 | 数值 |", "|---|---|"]
    for k, v in metrics.items(): lines.append(f"| {k} | {v} |")
    lines += ["", "## 明细", "", "| id | 识别/译文 | 可用 | 复核 | 终稿 |", "|---|---|---|---|---|"]
    for r in rows:
        esc = lambda x: (x or "").replace("|", "\\|").replace("\n", " ")
        lines.append(f"| {r['id']} | {esc(r['src'])[:70]} → {esc(r['trans'])[:70]} | {'Y' if r['usable'] else 'N:'+esc(r['unusable_reason'])} | {r['review_decision']} | {esc(r['final_trans'])[:70]} |")
    md = base.with_suffix(".md"); md.write_text("\n".join(lines) + "\n")
    print("\n== 汇总 ==")
    for k, v in metrics.items(): print(f"  {k}: {v}")
    print(f"结果已存档：{md.relative_to(ROOT)}")
    return 0

if __name__ == "__main__":
    sys.exit(main())
