#!/usr/bin/env python3
"""实时字幕「句子槽状态机」——唯一分句权威（HV-33 B-2）。

设计（2026-12-28 根治版）：
- 不再使用累计全文 + 字符游标 cut + 前缀完全相等 + 文本锚点重同步 + confirm_wait 墙钟定稿；
- 维护一个不可变已定稿句序列 + 当前开放句子槽（sentenceKey=(streamEpoch, seq)）；
  每个新解码块用统一标点词法解析 full 的未定稿尾段，映射到开放槽：
  · 同一槽文本改写只增加 revision，原位更新；
  · 词法完整句需跨至少 2 个新的解码块保持不变（stable）才 final；
  · 真实静音端点由桥调用 on_silence() 定稿，标 boundary_reason=silence；
  · 持续超过最大句长（默认 14s）按 max_duration 定稿；EOF 由 finish() 定稿；
  · 已定稿句不可变、不回扫：模型改写已定稿前缀时用规范化/模糊对齐跳过，不重新发出；
  · 重复句（副歌/复读）每次分配新 seq，不再按文本去重；
- 音频起止使用真实 epoch 音频块时钟（由桥喂入采样换算），禁止按字数估算。
"""
import time
import unicodedata
from collections import deque
from dataclasses import dataclass, field
from difflib import SequenceMatcher
from enum import Enum

# 统一词法：句末 = 。！？!? 与英文句点（排除缩写/首字母/小数/省略号）；
# 分号 ;； 与省略号 …/... 不单独切句。App 端 ProcessVerifier 使用同一词法向量表。
SENT_ENDS = "。！？!?"
CLOSERS = "”’」』）)]}\"'"
COMMA_SPACE = ",，、;；:： \t\n"
ABBREVIATIONS = {
    "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "e.g", "i.e",
    "u.s", "u.k", "a.m", "p.m", "no", "fig", "inc", "ltd", "co", "gen", "gov",
    "sen", "rep", "lt", "col", "capt", "sgt", "mt", "jan", "feb", "mar", "apr",
    "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
}


class ReconcileAction(str, Enum):
    """兼容旧探针/测试的返回动作枚举（新状态机始终有确定输出/等待）。"""
    APPEND = "append"
    RESET_EPOCH = "reset_epoch"
    NOOP = "noop"


@dataclass
class CursorState:
    cut: int = 0
    epoch: int = 0
    committed_prefix: str = ""
    last_full: str = ""
    pending_partial: str = ""


@dataclass
class ReconcileResult:
    action: ReconcileAction
    cut: int
    epoch: int
    finals: list = field(default_factory=list)
    partial: str = ""
    reason: str = ""


@dataclass
class SentenceEvent:
    seq: int
    revision: int
    state: str          # provisional | stable_final
    text: str
    audio_start_ms: int
    audio_end_ms: int
    boundary_reason: str = ""   # punctuation_stable | silence | max_duration | eof | backend_final
    stream_epoch: int = 0
    is_replay_candidate: bool = False

    def as_dict(self):
        return {
            "seq": self.seq,
            "revision": self.revision,
            "state": self.state,
            "text": self.text,
            "audio_start_ms": self.audio_start_ms,
            "audio_end_ms": self.audio_end_ms,
            "boundary_reason": self.boundary_reason,
            "stream_epoch": self.stream_epoch,
            "is_replay_candidate": bool(self.is_replay_candidate),
        }


def normalize_text(s):
    """归一化：NFKC、小写、只保留字母/数字/CJK（匹配/诊断用）。"""
    s = unicodedata.normalize("NFKC", s or "").lower()
    return "".join(ch for ch in s if ch.isalnum())


def _char_norm(ch):
    n = unicodedata.normalize("NFKC", ch).lower()
    return n if n.isalnum() else ""


def _is_abbreviation_period(s, i):
    """判断 s[i]=='.' 是否属于缩写/姓名首字母/小数/省略号/域名等非句末。"""
    n = len(s)
    if i > 0 and i + 1 < n and s[i - 1].isdigit() and s[i + 1].isdigit():
        return True  # 3.14 / v1.2
    # 省略号 ... / … 不单独切句
    if (i > 0 and s[i - 1] == ".") or (i + 1 < n and s[i + 1] == "."):
        return True
    if i > 0 and s[i - 1] == "…":
        return True
    # 提取点前的字母/点 token
    start = i - 1
    while start >= 0 and (s[start].isalpha() or s[start] == "."):
        start -= 1
    token = s[start + 1:i]
    if not token:
        return False
    parts = token.split(".")
    last = parts[-1]
    if last.lower() == "no":
        # "No. 5" 是编号缩写；普通句末 "said no." 必须切句
        j = i + 1
        while j < n and s[j].isspace():
            j += 1
        if token == "No" and j < n and s[j].isdigit():
            return True
    elif last.lower() in ABBREVIATIONS:
        return True
    # 多段单字母缩写：U.S / e.g / a.m / i.e
    nonempty = [p for p in parts if p]
    if len(nonempty) >= 2 and all(len(p) == 1 for p in nonempty):
        return True
    # 姓名首字母：J. Smith / A. B. Jones
    if len(token) == 1 and token.isupper():
        j = i + 1
        while j < n and s[j].isspace():
            j += 1
        if j < n and (s[j].isupper() or s[j].isdigit()):
            return True
    return False


def is_sentence_boundary(s, i):
    ch = s[i]
    if ch in SENT_ENDS:
        return True
    if ch == ".":
        return not _is_abbreviation_period(s, i)
    return False


def parse_sentence_spans(full):
    """统一词法解析 full 为片段列表 [{text, complete, start, end}]；不修改/不丢弃文本。"""
    s = full or ""
    n = len(s)
    spans = []
    i = 0
    start = 0

    def push(a, b, complete):
        raw = s[a:b].strip()
        if raw:
            lead = len(s[a:b]) - len(s[a:b].lstrip())
            spans.append({"text": raw, "complete": complete, "start": a + lead, "end": b})

    while i < n:
        if s[i].isspace() and not s[start:i].strip():
            start = i + 1
            i += 1
            continue
        if is_sentence_boundary(s, i):
            j = i + 1
            # 连续句末标点（?! / ！！！ / ... 由 is_sentence_boundary 保护省略号）
            while j < n and s[j] in SENT_ENDS:
                j += 1
            while j < n and s[j] in CLOSERS:
                j += 1
            push(start, j, True)
            start = j
            i = j
            continue
        i += 1
    if start < n:
        push(start, n, False)
    return spans


def ends_sentence(s):
    """统一词法端点判断（供桥/测试用）：以合法句末标点结尾。"""
    t = (s or "").rstrip()
    while t and t[-1] in CLOSERS:
        t = t[:-1].rstrip()
    if not t:
        return False
    if t[-1] in SENT_ENDS:
        return True
    if t.endswith("."):
        # 省略号结尾不算稳定句末；缩写结尾（Mr.）不算
        if t.endswith("..") or t.endswith("…"):
            return False
        dot = len(t) - 1
        return not _is_abbreviation_period(t, dot)
    return False


@dataclass
class _Slot:
    seq: int
    text: str
    revision: int
    complete: bool
    first_chunk: int
    changed_chunk: int
    stable_since: int
    audio_start_ms: int
    audio_end_ms: int


class SentenceCutter:
    """句子槽状态机（HV-33）：唯一负责分句、稳定确认、句子实例 seq/revision 与真实音频区间。"""

    def __init__(self, confirm_wait=0.0, max_segment_chars=300,
                 max_segment_sentences=None, max_finals_per_call=3,
                 max_emitted_memory=64, log=None, clock=None,
                 endpoint_silence_ms=1000, max_sentence_ms=14000,
                 required_stable_blocks=2):
        _ = confirm_wait, max_segment_sentences, max_finals_per_call  # 旧参数兼容，不再决定边界
        self.max_segment_chars = max(1, int(max_segment_chars))
        self.endpoint_silence_ms = int(endpoint_silence_ms)
        self.max_sentence_ms = int(max_sentence_ms)
        self.required_stable_blocks = max(1, int(required_stable_blocks))
        self._log = log
        self._clock = clock or time.monotonic
        self.emitted_sentences = deque(maxlen=max(1, int(max_emitted_memory)))
        self.epoch = 0
        self.chunk_index = 0
        self.slots = []
        self.finalized = []
        self._full = ""
        self.cut = 0
        self.committed_prefix = ""
        self._wait_frames = 0
        self.max_wait_frames = 1
        self.last_audio_ms = 0
        self.last_final_audio_ms = 0
        self.last_resync_note = ""
        self.last_result = None
        self._last_final_end_ms = 0
        self._seq_by_epoch = {}
        self._global_seq = 0
        self.slot_machine = True
        self._last_partial_sig = None

    # ------------------------------------------------------------------ 兼容旧属性/方法
    @property
    def last_text(self):
        return self._full

    @property
    def last_partial(self):
        if self.slots:
            return self.slots[0].text
        return ""

    def clear_history(self):
        self.emitted_sentences.clear()

    def _log_once(self, message):
        if self._log is not None:
            self._log(message)

    def _remember(self, raw):
        norm = normalize_text(raw)
        if norm:
            self.emitted_sentences.append((raw, norm, self.epoch))

    def _is_emitted(self, raw):
        # HV-32：文本指纹不再做任何跳过/上屏否决；保留兼容只读接口恒 False。
        _ = raw
        return False

    def cursor_state(self):
        return CursorState(cut=self.cut, epoch=self.epoch,
                           committed_prefix=self.committed_prefix,
                           last_full=self._full, pending_partial=self.last_partial)

    # ------------------------------------------------------------------ 核心状态机

    def reset(self, clear_emitted=False):
        """静音/重开：推进 epoch、清开放槽与已定稿序列；seq 全局单调不重置。"""
        self.epoch += 1
        self.chunk_index = 0
        self.slots = []
        self.finalized = []
        self._full = ""
        self.cut = 0
        self.committed_prefix = ""
        self._wait_frames = 0
        self.last_audio_ms = 0
        self.last_final_audio_ms = 0
        self.last_resync_note = ""
        self._last_partial_sig = None
        if clear_emitted:
            self.emitted_sentences.clear()

    def _extract_tail(self, full):
        """跳过已定稿句（不可变、不回扫），返回未定稿尾段原文。"""
        if not self.finalized:
            return full or ""
        norm_chars = []
        pos_map = []
        for idx, ch in enumerate(full):
            n = _char_norm(ch)
            if n:
                norm_chars.append(n)
                pos_map.append(idx)
        norm = "".join(norm_chars)
        cursor = 0
        for sent in self.finalized:
            target = normalize_text(sent)
            if not target:
                continue
            idx = norm.find(target, cursor)
            if idx >= 0:
                cursor = idx + len(target)
                # 已定稿句被模型补写了尾词（Alpha. → Alpha revised.）：整句仍属于已定稿句，
                # 推进到该句真实句末，避免把 "revised." 当成新句重发；若紧跟下一句则只跳过本句。
                if cursor > 0 and cursor - 1 < len(pos_map):
                    end_raw = pos_map[cursor - 1]
                    j = end_raw + 1
                    while j < len(full) and full[j].isspace():
                        j += 1
                    if j < len(full) and not is_sentence_boundary(full, j):
                        while j < len(full) and not is_sentence_boundary(full, j):
                            j += 1
                        while j < len(full) and is_sentence_boundary(full, j):
                            j += 1
                        while j < len(full) and full[j] in CLOSERS:
                            j += 1
                        new_cursor = len(norm_chars)
                        for k, p in enumerate(pos_map):
                            if p >= j:
                                new_cursor = k
                                break
                        cursor = max(cursor, new_cursor)
                continue
            # 模型改写已定稿前缀：在有限窗口做模糊对齐跳过，不重新发出旧句
            window_len = min(len(norm) - cursor, max(64, len(target) * 4))
            if window_len <= 0:
                continue
            seg = norm[cursor:cursor + window_len]
            m = SequenceMatcher(None, seg, target).find_longest_match(0, len(seg), 0, len(target))
            if m.size >= max(2, int(len(target) * 0.4)):
                end_norm = cursor + m.a + m.size
                raw_end = pos_map[end_norm] if end_norm < len(pos_map) else len(full)
                # 推进到该改写句的句末（避免把改写后的半句当新句）
                j = raw_end
                while j < len(full) and not is_sentence_boundary(full, j):
                    j += 1
                while j < len(full) and is_sentence_boundary(full, j):
                    j += 1
                while j < len(full) and full[j] in CLOSERS:
                    j += 1
                # 把 raw 位置换算回 norm 游标
                new_cursor = len(norm_chars)
                for k, p in enumerate(pos_map):
                    if p >= j:
                        new_cursor = k
                        break
                cursor = max(cursor, new_cursor)
        if cursor >= len(pos_map):
            return ""
        return full[pos_map[cursor]:]

    def _next_seq(self):
        self._global_seq += 1
        return self._global_seq

    def _current_audio_ms(self, audio_ms):
        if audio_ms is None:
            audio_ms = self.last_audio_ms + (200 if self.last_audio_ms > 0 else 200)
        try:
            audio_ms = int(audio_ms)
        except (TypeError, ValueError):
            audio_ms = self.last_audio_ms
        return max(self.last_audio_ms, max(0, audio_ms))

    def _finalize_slots(self, count, audio_ms, boundary_reason, replay_candidate=False):
        """按真实音频时钟定稿前 count 个槽：同批多句分配独立非重叠音频区间。"""
        count = min(count, len(self.slots))
        if count <= 0:
            return []
        batch = self.slots[:count]
        del self.slots[:count]
        # 起点从上一句结束/本批首槽首次出现音频时间取较大者；终点为当前 epoch 音频时钟。
        start_base = max(self.last_final_audio_ms, batch[0].audio_start_ms)
        start_base = min(start_base, audio_ms) if audio_ms >= self.last_final_audio_ms else self.last_final_audio_ms
        total_end = max(audio_ms, start_base + len(batch))
        # 同批多句不得共用一个 audio_t / 区间：按块音频跨度均分（基于真实时钟跨度，不按字数）。
        span = total_end - start_base
        events = []
        cursor = start_base
        for i, slot in enumerate(batch):
            if i == len(batch) - 1:
                end = total_end
            else:
                end = cursor + max(1, span // len(batch))
                end = min(end, total_end - (len(batch) - 1 - i))
            end = max(cursor + 1, end)
            start = max(cursor, min(slot.audio_start_ms, end - 1))
            if start < cursor:
                start = cursor
            if end <= start:
                end = start + 1
            ev = SentenceEvent(seq=slot.seq, revision=slot.revision, state="stable_final",
                               text=slot.text, audio_start_ms=start, audio_end_ms=end,
                               boundary_reason=boundary_reason, stream_epoch=self.epoch,
                               is_replay_candidate=bool(replay_candidate))
            events.append(ev)
            self.finalized.append(slot.text)
            self._remember(slot.text)
            cursor = end
            self.last_final_audio_ms = end
        self._last_final_end_ms = self.last_final_audio_ms
        self._last_partial_sig = None
        return events

    def _make_provisional(self, audio_ms, replay_candidate=False):
        if not self.slots:
            return None
        s = self.slots[0]
        start = max(self.last_final_audio_ms, s.audio_start_ms)
        start = min(start, audio_ms) if audio_ms >= self.last_final_audio_ms else s.audio_start_ms
        end = max(start, audio_ms)
        return SentenceEvent(seq=s.seq, revision=s.revision, state="provisional",
                             text=s.text, audio_start_ms=start, audio_end_ms=end,
                             boundary_reason="", stream_epoch=self.epoch,
                             is_replay_candidate=bool(replay_candidate))

    def feed(self, full, audio_ms=None, block_start_ms=None, replay_candidate=False):
        """喂入一块解码后的累计全文；返回 (finals: list[SentenceEvent], provisional: SentenceEvent|None)。

        每个调用代表一个新的解码块。句末标点必须在至少 required_stable_blocks 个新块中
        保持不变才定稿；等待期间只作为 provisional 发出。已定稿句永不重发/不改写。
        """
        full = full or ""
        self._full = full
        self.chunk_index += 1
        audio_ms = self._current_audio_ms(audio_ms)
        self.last_audio_ms = audio_ms
        # 兼容旧观测字段（不再作为边界判断依据）
        self.cut = len(full)
        self.committed_prefix = full
        tail = self._extract_tail(full)
        frags = parse_sentence_spans(tail)
        old_slots = self.slots
        new_slots = []
        for idx, frag in enumerate(frags):
            text = frag["text"]
            complete = bool(frag["complete"])
            if idx < len(old_slots):
                s = old_slots[idx]
                if s.text != text:
                    s.text = text
                    s.revision += 1
                    s.complete = complete
                    s.changed_chunk = self.chunk_index
                    s.stable_since = self.chunk_index if complete else -1
                    s.audio_end_ms = audio_ms
                else:
                    if complete and not s.complete:
                        s.complete = True
                        s.stable_since = self.chunk_index
                    s.audio_end_ms = max(s.audio_end_ms, audio_ms)
                if complete and s.stable_since < 0:
                    s.stable_since = self.chunk_index
            else:
                start_ms = block_start_ms if block_start_ms is not None else self.last_final_audio_ms
                start_ms = max(self.last_final_audio_ms, min(int(start_ms), audio_ms))
                s = _Slot(seq=self._next_seq(), text=text, revision=0,
                          complete=complete, first_chunk=self.chunk_index,
                          changed_chunk=self.chunk_index,
                          stable_since=self.chunk_index if complete else -1,
                          audio_start_ms=start_ms, audio_end_ms=audio_ms)
            new_slots.append(s)
        self.slots = new_slots

        finals = []
        # 1) 稳定标点句：连续 required_stable_blocks 个新块保持不变（chunk 差 >= required）
        eligible = 0
        while eligible < len(self.slots):
            front = self.slots[eligible]
            if front.complete and front.stable_since >= 0 and (self.chunk_index - front.stable_since) >= self.required_stable_blocks:
                eligible += 1
                continue
            break
        if eligible > 0:
            finals.extend(self._finalize_slots(eligible, audio_ms, "punctuation_stable", replay_candidate))
        # 2) 安全上限：真实音频持续时间超过 max_sentence_ms（14s）→ 桥端按 max_duration 切
        if self.slots and (audio_ms - self.slots[0].audio_start_ms) >= self.max_sentence_ms and self.slots[0].text.strip():
            finals.extend(self._finalize_slots(1, audio_ms, "max_duration", replay_candidate))
        # 3) 尾部无标点/待稳定内容仍作为 provisional 实时上屏
        prov = self._make_provisional(audio_ms, replay_candidate)
        self.last_result = ReconcileResult(action=ReconcileAction.APPEND if (finals or prov) else ReconcileAction.NOOP,
                                           cut=self.cut, epoch=self.epoch,
                                           finals=[e.text for e in finals],
                                           partial=prov.text if prov else "", reason="slot_feed")
        return finals, prov

    def on_silence(self, silence_ms, audio_ms=None, replay_candidate=False):
        """真实音频静音端点：连续静音达到阈值 → 将开放槽以 silence 原因定稿。"""
        audio_ms = self._current_audio_ms(audio_ms)
        self.last_audio_ms = audio_ms
        if silence_ms < self.endpoint_silence_ms or not self.slots:
            return []
        # 静音前积压的所有非空槽按顺序定稿；不丢任何文本
        count = sum(1 for s in self.slots if s.text.strip())
        events = self._finalize_slots(len(self.slots), audio_ms, "silence", replay_candidate)
        _ = count
        if self.slots:
            events.extend(self._finalize_slots(len(self.slots), audio_ms, "silence", replay_candidate))
        self.last_result = ReconcileResult(action=ReconcileAction.APPEND, cut=self.cut, epoch=self.epoch,
                                           finals=[e.text for e in events], partial="", reason="silence")
        return events

    def finalize_open(self, boundary_reason="silence", audio_ms=None, replay_candidate=False):
        """手动定稿当前所有开放槽（zipformer 静音端点等旧后端用）。"""
        audio_ms = self._current_audio_ms(audio_ms)
        self.last_audio_ms = audio_ms
        if not self.slots:
            return []
        return self._finalize_slots(len(self.slots), audio_ms, boundary_reason, replay_candidate)

    def finish(self, full=None, audio_ms=None, replay_candidate=False):
        """EOF：先把 full 作为最后一块喂入，再将剩余槽全部以 eof 原因定稿。"""
        events = []
        if full is not None:
            f, _prov = self.feed(full, audio_ms=audio_ms, replay_candidate=replay_candidate)
            events.extend(f)
        audio_ms = self._current_audio_ms(audio_ms)
        self.last_audio_ms = audio_ms
        if self.slots:
            events.extend(self._finalize_slots(len(self.slots), audio_ms, "eof", replay_candidate))
        return events

    # ------------------------------------------------------------------ 兼容旧 API（桥/测试/探针）
    def cut_sentences(self, full, max_finals=None, audio_ms=None):
        finals, prov = self.feed(full, audio_ms=audio_ms)
        if max_finals is not None:
            finals = finals[:max(1, int(max_finals))]
        return (prov.text if prov else ""), [e.text for e in finals]

    def cut_sentence(self, full):
        partial, finals = self.cut_sentences(full, max_finals=1)
        return partial, (finals[0] if finals else "")

    def flush_sentences(self, full, max_finals=64, audio_ms=None):
        events = self.finish(full=full, audio_ms=audio_ms)
        return [e.text for e in events][:max(1, int(max_finals))]

    def flush(self, full):
        return " ".join(self.flush_sentences(full))

    def force_resync(self, full):
        """兼容旧入口：新状态机无卡死/重同步回退；只需按新块 feed 一次即可。"""
        self.last_resync_note = "句子槽状态机（无重同步回退）"
        finals, _ = self.feed(full or "", audio_ms=None)
        return True

    def reconcile(self, full, max_finals=None, audio_ms=None):
        finals, prov = self.feed(full or "", audio_ms=audio_ms)
        if max_finals is not None:
            finals = finals[:max(1, int(max_finals))]
        self.last_result = ReconcileResult(
            action=ReconcileAction.APPEND if (finals or prov) else ReconcileAction.NOOP,
            cut=self.cut, epoch=self.epoch,
            finals=[e.text for e in finals], partial=prov.text if prov else "", reason="slot_reconcile")
        return self.last_result
