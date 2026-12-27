#!/usr/bin/env python3
"""实时字幕「断句」模块（纯逻辑、无 IO、无第三方依赖）。

2026-12-27 从 asr_bridge.py 拆出：断句规则单独成文件（被 asr_bridge.py 同目录 import），
和子进程/音频/模型那套传输逻辑分开，方便单独审阅、单独改、单独测试。

- SENT_ENDS / CLOSERS：句末标点集 与 结尾引号/括号
- ends_sentence(s)：文本是否以句末标点结尾
- SentenceCutter：把「整段累计文本」切成一句一句；支持 confirm_wait（等一块再确认）
"""
import time

SENT_ENDS = "。！？!?….；;"
CLOSERS = "”’」』）)]\"'"


def ends_sentence(s):
    t = s.rstrip()
    while t and t[-1] in CLOSERS:
        t = t[:-1].rstrip()
    return bool(t) and t[-1] in SENT_ENDS


class SentenceCutter:
    """把「整段累计文本」切成一句一句。

    Qwen3 流式和 zipformer 流式给的都是从开播到现在的全文；App 的字幕逻辑要的是
    「当前这一句」（文本变短/换句才顶行）。这里按句末标点切，切出去的部分定稿。
    """

    def __init__(self, confirm_wait=0.0):
        self.cut = 0
        self.last_text = ""
        # 句末标点候选 (cpos, cseg, 候选时间) 与确认等待时长（秒）
        # confirm_wait=0 → 旧行为：看到句末标点立即定稿（zipformer 走这条）
        self.cand = None
        self.confirm_wait = confirm_wait

    def reset(self):
        self.cut = 0
        self.last_text = ""
        self.cand = None

    def cut_sentence(self, full):
        """返回 (partial_text, final_text)；两个都非空时 main 里先发 final 再发 partial。

        2026-12-27 块改小（0.5s）后加「等一块再确认」：小块下模型常在句子还没说完时
        先猜一个句号（实测「下午。」下一块会变成「下午三点。」「今天。」→「今天是十二月二十七日。」），
        看到句末标点立刻切就会切出「下午。」这种碎句。所以先记为候选（仍作为 partial 显示），
        过了 confirm_wait（= 一个 chunk_sec）后文本仍以候选句开头（前缀没被改写）才定稿；
        被改写就作废按新文本走。2s 块时同一逻辑只是把定稿推迟一块（2s），且不再有误切。
        """
        if len(full) < self.cut:
            self.cut = 0  # 被回滚改写了，从头再来
            self.cand = None
        seg = full[self.cut:].strip()
        if not seg:
            self.last_text = full
            return "", ""

        now = time.monotonic()
        if self.cand is not None:
            cpos, cseg, cat = self.cand
            same = len(full) >= cpos and full[self.cut:cpos].strip() == cseg
            if not same:
                self.cand = None          # 候选被改写 → 作废，按新文本走
            elif now - cat >= self.confirm_wait:
                self.cand = None          # 过了等一块的时间、前缀没变 → 定稿
                self.cut = cpos
                self.last_text = full
                rest = full[self.cut:].strip()
                if rest and ends_sentence(rest):
                    self.cand = (len(full), rest, now)
                return "", cseg
            else:
                if seg != self.last_text:  # 还在等确认，文本有变就继续当 partial 显示
                    self.last_text = full
                    return seg, ""
                return "", ""

        if ends_sentence(seg):
            if self.confirm_wait > 0:
                self.cand = (len(full), seg, now)
                if seg != self.last_text:
                    self.last_text = full
                    return seg, ""
                return "", ""
            self.cut = len(full)          # 旧行为（zipformer）：立即定稿
            self.last_text = full
            return "", seg
        if seg == self.last_text:
            return "", ""
        self.last_text = full
        return seg, ""
