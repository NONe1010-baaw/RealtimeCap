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
import re
import time
import unicodedata
from collections import deque
from dataclasses import dataclass, field, replace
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
    # HV-34：解码证据 + 声学语音证据（voiced_ms<0 / speech_probability<0 表示旧后端未知）
    decode_id: int = 0
    stable_text: str = ""
    voiced_ms: int = 0
    speech_probability: float = 0.0
    tail_complete: bool = True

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
            "decode_id": self.decode_id,
            "stable_text": self.stable_text,
            "voiced_ms": self.voiced_ms,
            "speech_probability": self.speech_probability,
            "tail_complete": bool(self.tail_complete),
        }


def normalize_text(s):
    """归一化：NFKC、小写、只保留字母/数字/CJK（匹配/诊断用）。"""
    s = unicodedata.normalize("NFKC", s or "").lower()
    return "".join(ch for ch in s if ch.isalnum())


def _canon_stable(s):
    """稳定前缀比对口径：NFKC + 小写 + 去空白，保留标点（标点在 unstable tail 不得定稿）。"""
    t = unicodedata.normalize("NFKC", s or "").lower()
    return "".join(ch for ch in t if not ch.isspace())


def _lcp_chars(a, b):
    n = min(len(a or ""), len(b or ""))
    i = 0
    while i < n and a[i] == b[i]:
        i += 1
    return i


def _raw_prefix_len_for_canon(text, canon_need):
    """返回 raw text 中恰好覆盖前 canon_need 个规范字符的前缀长度（不切断多字符 NFKC 扩展）。"""
    if canon_need <= 0:
        return 0
    acc = 0
    for i, ch in enumerate(text or ""):
        part = _canon_stable(ch)
        if not part:
            continue
        if acc + len(part) > canon_need:
            return i
        acc += len(part)
        if acc == canon_need:
            return i + 1
    return len(text or "")


def has_valid_text(s):
    """有效文本 = 至少含一个字母/数字/CJK；孤立标点 . / 。 不算有效文本。"""
    return bool(normalize_text(s))


# Qwen3-ASR 在笑声/掌声/纯音乐上会把非语音声学事件当成字幕文本（"Laughter." / "[APPLAUSE]"）。
# 这些不是说话内容，必须按声学事件标注过滤，而不是当成译文上屏；只匹配“整条都是声学事件标签”或
# 独立成句的标签，不能误伤真实对白（"I heard laughter." / "Laughter is good." 保留）。
_NON_SPEECH_EN_WORDS = {
    "laughter", "laughs", "laughing", "laugh", "applause", "applause", "clapping",
    "claps", "cheering", "cheers", "music", "playing", "background", "silence",
    "inaudible", "coughing", "cough", "sighing", "sigh", "gasping", "gasp",
    "crosstalk", "indistinct", "chatter", "noise", "static", "instrumental",
    "humming", "whistling", "sound", "sounds", "and", "with", "of", "loud",
}
_NON_SPEECH_ZH = {"笑声", "掌声", "音乐", "静音", "咳嗽", "叹气", "嘘声", "背景音乐", "欢呼声", "欢呼", "掌声和笑声", "笑声和掌声"}
_NS_BRACKET_RE = re.compile(r"[\[\]\(\)（）【】]")
_NS_PUNCT_RE = re.compile(r"[\[\]\(\)（）【】\s。.!！?？,，、;；:：\"'“”‘’]")
_NS_TAG_WORDS = r"(?:laughter|laughs|laughing|laugh|applause|clapping|claps|cheering|cheers|music\s+playing|background\s+music|silence|inaudible|coughing|cough|sighing|sigh|gasping|gasp|crosstalk|indistinct|chatter|noise|static|instrumental|humming|whistling|people\s+laughing|people\s+cheering)"
_NS_PLAIN_RE = re.compile(
    r"(^|[.!?。！？]\s+)(?:\[\s*)?(?:" + _NS_TAG_WORDS + r")(?:\s*\])?\s*(?:[.!?。！？]+(?=\s|$)|$)",
    re.IGNORECASE)
_NS_BRACKET_TAG_RE = re.compile(
    r"\[[^\[\]]{1,40}\]|\([^\(\)]{1,40}\)|（[^（）]{1,40}）|【[^【】]{1,40}】")


def is_non_speech_annotation(text):
    """整条文本是否只是非语音声学事件标签（如 Laughter. / [APPLAUSE] / （笑声））。"""
    t = (text or "").strip()
    if not t:
        return False
    # 括号内标签或纯英文标签
    bare = _NS_BRACKET_RE.sub(" ", t)
    words = re.findall(r"[a-z]+", unicodedata.normalize("NFKC", bare).lower())
    cjk = re.findall(r"[\u4e00-\u9fff]+", bare)
    if words and not cjk:
        if all(w in _NON_SPEECH_EN_WORDS for w in words):
            return True
    stripped = _NS_PUNCT_RE.sub("", unicodedata.normalize("NFKC", t))
    if stripped in _NON_SPEECH_ZH:
        return True
    # 组合标签：括号内全是已知事件词（如 [Laughter and applause]）
    if _NS_BRACKET_TAG_RE.fullmatch(t):
        inner = _NS_BRACKET_RE.sub(" ", t)
        iw = re.findall(r"[a-z]+", unicodedata.normalize("NFKC", inner).lower())
        ic = re.findall(r"[\u4e00-\u9fff]+", inner)
        if iw and not ic and all(w in _NON_SPEECH_EN_WORDS for w in iw):
            return True
        if ic and not iw and all(x in _NON_SPEECH_ZH for x in ic):
            return True
    return False


def strip_non_speech_annotations(text):
    """删除独立成句/括号包裹的非语音事件标签，保留真实对白句子。"""
    t = text or ""
    def _bracket_repl(m):
        return " " if is_non_speech_annotation(m.group(0)) else m.group(0)
    t = _NS_BRACKET_TAG_RE.sub(_bracket_repl, t)
    # 独立成句的纯文本标签（位于开头或句末标点后，且标签后是句末/字符串末尾）
    prev = None
    while t != prev:
        prev = t
        def _plain_repl(m):
            return m.group(1)
        t = _NS_PLAIN_RE.sub(_plain_repl, t)
        # 中文无空格标签（如 "你好。笑声。" 里的「笑声。」）
        t = re.sub(r"(^|[.!?。！？]\s*)(?:" + "|".join(sorted(_NON_SPEECH_ZH, key=len, reverse=True)) + r")\s*(?:[.!?。！？]+(?=\s|$)|$)",
                   r"\1", t)
    return re.sub(r"\s+", " ", t).strip()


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


def _revised_sentence_end(committed, full, pos_map, cursor):
    """累计解码在原位置仅改写已定稿长句的末词，返回该句的归一化终点。

    不在全文搜索相似句。必须有同一位置的连续完整词锚点和明确句界，
    不能用短共同前缀跳过新话语，也不能跨句吃掉已在增长的下一槽。
    """
    if cursor >= len(pos_map) or not ends_sentence(committed):
        return None
    old = [normalize_text(w) for w in committed.split()]
    if len(old) < 8 or len("".join(old[:-1])) < 24 or not all(old):
        return None
    spans = parse_sentence_spans(full[pos_map[cursor]:])
    if not spans or not spans[0]["complete"]:
        return None
    new = [normalize_text(w) for w in spans[0]["text"].split()]
    if old[:-1] != new[:-1] or not new[-1].isalpha() or not old[-1].isalpha():
        return None
    return cursor + len("".join(new))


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
    first_audio_ms: int = 0
    stable_since_decode: int = -1
    stable_since_ms: int = 0
    stable_seen_decode: int = -1
    stable_confirm_count: int = 0
    stable_ok: bool = False
    voiced_ms: int = 0
    voiced_known: bool = False
    speech_probability: float = 0.0
    prob_known: bool = False
    decode_id: int = 0
    stable_text: str = ""
    text_first_decode: int = -1
    same_text_count: int = 0
    stable_prefix_chars: int = 0


class SentenceCutter:
    """句子槽状态机（HV-33）：唯一负责分句、稳定确认、句子实例 seq/revision 与真实音频区间。"""

    def __init__(self, confirm_wait=0.0, max_segment_chars=300,
                 max_segment_sentences=None, max_finals_per_call=3,
                 max_emitted_memory=64, log=None, clock=None,
                 endpoint_silence_ms=1000, max_sentence_ms=14000,
                 required_stable_blocks=2, clause_stable_ms=7000,
                 acoustic_utterance=True):
        _ = max_segment_sentences, max_finals_per_call  # 旧参数兼容，不再决定边界
        # 断句契约（阶段2根因修复）：标点只是流式候选，不是句子边界权威。
        # 一个连续发声片段（声学端点之间）就是一个句子槽；标点/逗号改写只增加 revision，
        # 不再拆槽、不再触发 punctuation_stable/clause_stable 提前定稿。
        # 仅由真实声学端点(silence)/最大时长安全切分(max_duration)/EOF/audio_gap 定稿。
        self.acoustic_utterance = bool(acoustic_utterance)
        # HV-34：保留 confirm_wait（秒）；有解码契约时由 decode_id/stable_text 确认，
        # 旧调用方无 decode_id/stable_text 时作为最短稳定等待。
        self.confirm_wait = max(0.0, float(confirm_wait or 0.0))
        self.max_segment_chars = max(1, int(max_segment_chars))
        self.endpoint_silence_ms = int(endpoint_silence_ms)
        self.max_sentence_ms = int(max_sentence_ms)
        # P2-1：长句在 max_sentence_ms 之前，稳定从句边界超过 clause_stable_ms 可先 clause_stable 定稿
        self.clause_stable_ms = max(1000, int(clause_stable_ms))
        self.required_stable_blocks = max(1, int(required_stable_blocks))
        self.min_final_voiced_ms = 150
        self.min_provisional_voiced_ms = 40
        # P0-3：声学语音概率下限（旧后端/旧夹具无概率证据 prob_known=False 时兼容放行）
        self.min_final_speech_probability = 0.3
        self.min_provisional_speech_probability = 0.2
        self.decode_index = 0
        self.last_decode_id = None
        self._stable_contract = False
        self._last_voiced_ms = 0
        self._last_speech_probability = 0.0
        self._has_voice_evidence = False
        self.rejected_count = 0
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
        # R2-9 重复幻觉护栏：同一 epoch 内连续同文 final 需要独立的新增语音证据，否则丢弃。
        self._last_final_text_norm = ""
        self._last_final_audio_end_ms = 0
        self._consecutive_same_final = 0
        self.repeat_final_streak = 0
        self.repeat_guard_dropped = 0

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
        self.decode_index = 0
        self.last_decode_id = None
        self._stable_contract = False
        self._last_voiced_ms = 0
        self._last_speech_probability = 0.0
        self._has_voice_evidence = False
        self._last_final_text_norm = ""
        self._last_final_audio_end_ms = 0
        self._consecutive_same_final = 0
        if clear_emitted:
            self.emitted_sentences.clear()

    def _extract_tail(self, full):
        """跳过已定稿句（不可变、不回扫），返回未定稿尾段原文。

        先按已定稿句的精确归一化文本锚定。仅允许原位置上长句末词的局部改写。
        模糊改写（如早期误定稿 Let's. 后模型给出 Let the first day.）没有精确旧句可对齐时，
        整段作为新槽输出，绝不静默吞掉。
        """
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
        aligned = True
        for sent in self.finalized:
            target = normalize_text(sent)
            if not target:
                continue
            if aligned and not norm.startswith(target, cursor):
                revised_end = _revised_sentence_end(sent, full, pos_map, cursor)
                if revised_end is not None:
                    cursor = revised_end
                    continue
            idx = norm.find(target, cursor)
            aligned = aligned and idx == cursor
            if idx < 0:
                continue
            cursor = idx + len(target)
            # 已定稿句被模型补写了尾词（Alpha. → Alpha revised.）：推进到该句真实句末，避免重发旧句。
            # P2-1：从句/长句切分的前缀不以句末标点结尾，不得把余部一直吞到下一个句末。
            if ends_sentence(sent) and cursor > 0 and cursor - 1 < len(pos_map):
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
                    new_cursor = len(pos_map)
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

    def _slot_voice_ok(self, slot, final=True):
        """声学证据校验：旧调用方无证据(None)兼容放行；
        显式 voiced_ms 必须达到有效语音时长，显式 speech_probability 必须高于噪声下限。"""
        if slot.voiced_known:
            limit = self.min_final_voiced_ms if final else self.min_provisional_voiced_ms
            if slot.voiced_ms < limit:
                return False
        if getattr(slot, "prob_known", False):
            limit_p = (self.min_final_speech_probability if final
                       else self.min_provisional_speech_probability)
            if float(slot.speech_probability or 0.0) < limit_p:
                return False
        return True

    def _slot_valid_text(self, slot):
        return bool(slot.text and slot.text.strip()
                    and has_valid_text(slot.text)
                    and not is_non_speech_annotation(slot.text))

    def _tail_complete(self, slot):
        """R2-4：英文词尾完整性合同。末词被截断（如 'kidding m'）不得进入 stable_final。"""
        t = (slot.text or "").strip()
        if not t:
            return False
        if ends_sentence(t):
            return True
        if t.endswith(("'", "’", "-", "—")):
            return False
        # 找到最后一个字母/数字 token（允许词内撇号）
        i = len(t) - 1
        while i >= 0 and not t[i].isalnum():
            i -= 1
        if i < 0:
            return True
        j = i
        while j >= 0 and (t[j].isalpha() or t[j] in ("'", "’")):
            j -= 1
        last = t[j + 1:i + 1]
        if (len(last) == 1 and last.isascii() and last.isalpha()
                and last.lower() not in ("a", "i") and not last.isupper()):
            return False
        return True

    def _can_finalize(self, slot, boundary="punctuation_stable"):
        """P0-3 统一 final 出口不变量：punctuation_stable / clause_stable / silence /
        max_duration / eof 全部必须满足同一稳定解码确认与声学证据约束。"""
        _ = boundary
        if not self._slot_valid_text(slot):
            return False
        if not self._tail_complete(slot):
            return False
        if not self._slot_voice_ok(slot, final=True):
            return False
        # EOF 强制收尾：没有后续音频再做稳定确认，单次解码的有效文本也必须定稿，
        # 否则短句/较慢模型（如 1.7B，1.86s 音频只够一次解码）会在停止时整句丢失。
        if boundary == "eof":
            return True
        if self.acoustic_utterance and boundary == "silence":
            # 声学端点本身是独立证据：只要槽跨过至少一次后续新解码（同文确认≥2，
            # 或收尾解码修正尾词后仍来自后续解码），有效文本+词尾完整+语音证据即可定稿。
            # 单次解码 + 静音仍被拒绝（P0-3 幻觉护栏不放松）。
            if slot.same_text_count >= 2 or slot.stable_confirm_count >= 2:
                return True
            return bool(slot.stable_ok and slot.stable_confirm_count >= 1
                        and self.chunk_index > slot.first_chunk and self.decode_index > 1)
        if not slot.stable_ok or slot.stable_since_decode < 0:
            return False
        if slot.stable_confirm_count < 2:
            return False
        # 至少经历一次后续新解码确认（同一解码的 200ms 重复回调不计数）
        if self._stable_contract:
            if self.decode_index - slot.stable_since_decode < 1:
                return False
        else:
            # 旧调用方（无解码契约）保持跨 required_stable_blocks 个新块确认的兼容语义
            if self.decode_index - slot.stable_since_decode < self.required_stable_blocks:
                return False
        return True

    def _slot_ready_for_punctuation(self, slot):
        if not slot.complete or not self._slot_valid_text(slot):
            return False
        if not self._can_finalize(slot, "punctuation_stable"):
            return False
        if self.confirm_wait > 0 and (self.last_audio_ms - slot.first_audio_ms) < int(round(self.confirm_wait * 1000)):
            return False
        return True

    def _finalize_slots(self, count, audio_ms, boundary_reason, replay_candidate=False):
        """按真实音频时钟定稿前 count 个槽：P0-3 所有出口统一过 _can_finalize；过滤不合格片段。"""
        count = min(count, len(self.slots))
        if count <= 0:
            return []
        batch = self.slots[:count]
        del self.slots[:count]
        batch = [s for s in batch if self._can_finalize(s, boundary_reason)]
        return self._emit_batch(batch, audio_ms, boundary_reason, replay_candidate)

    def _emit_batch(self, batch, audio_ms, boundary_reason, replay_candidate=False):
        if not batch:
            return []
        # R2-9：同文连续 final 必须有独立新增语音区间/语音时长证据；否则视为模型循环/回声丢弃。
        # 同一批解析出的两个真实重复句（"Wait! Wait!"）允许 2 次；跨批无新语音证据的重复丢弃。
        filtered = []
        prev_batch_norm = ""
        prev_batch_count = 0
        for slot in batch:
            if is_non_speech_annotation(slot.text):
                self.rejected_count += 1
                continue
            norm = normalize_text(slot.text)
            same_in_batch = bool(norm) and norm == prev_batch_norm
            same_as_last_final = bool(norm) and norm == self._last_final_text_norm
            if same_in_batch:
                prev_batch_count += 1
                # 同一批文本里连续解析出的重复句（"Okay. Okay. Okay."）是真实重复，保留。
            else:
                prev_batch_norm = norm
                prev_batch_count = 0
            if same_as_last_final and not same_in_batch:
                novel_ms = max(0, int(slot.audio_end_ms) - max(int(slot.audio_start_ms), int(self._last_final_audio_end_ms)))
                voiced_ok = (not slot.voiced_known) or int(slot.voiced_ms or 0) >= 300
                enough_speech = novel_ms >= 600 and voiced_ok
                if (bool(replay_candidate) or not enough_speech
                        or self._consecutive_same_final >= 2):
                    self.repeat_final_streak += 1
                    self.repeat_guard_dropped += 1
                    self.rejected_count += 1
                    continue
                self._consecutive_same_final += 1
            elif not same_in_batch:
                self._consecutive_same_final = 0
            filtered.append(slot)
        batch = filtered
        if not batch:
            return []
        last_norm = normalize_text(batch[-1].text)
        if last_norm:
            self._last_final_text_norm = last_norm
        start_base = max(self.last_final_audio_ms, batch[0].audio_start_ms)
        start_base = min(start_base, audio_ms) if audio_ms >= self.last_final_audio_ms else self.last_final_audio_ms
        total_end = max(audio_ms, start_base + len(batch))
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
                               is_replay_candidate=bool(replay_candidate),
                               decode_id=slot.decode_id or self.decode_index,
                               stable_text=slot.stable_text,
                               voiced_ms=int(slot.voiced_ms),
                               speech_probability=float(slot.speech_probability),
                               tail_complete=self._tail_complete(slot))
            events.append(ev)
            if normalize_text(slot.text):
                self._last_final_audio_end_ms = end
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
        if not self._slot_valid_text(s) or not self._slot_voice_ok(s, final=False):
            return None
        # 单个带句号的英文猜测可能完全落在解码器的非稳定尾部。
        # 仅暂缓预览，保留槽位、语音证据和后续正常定稿，不按单词黑名单丢句。
        if not s.stable_ok and s.complete and len(s.text.split()) == 1:
            token = normalize_text(s.text)
            if token.isascii() and token.isalpha():
                return None
        start = max(self.last_final_audio_ms, s.audio_start_ms)
        start = min(start, audio_ms) if audio_ms >= self.last_final_audio_ms else s.audio_start_ms
        end = max(start, audio_ms)
        return SentenceEvent(seq=s.seq, revision=s.revision, state="provisional",
                             text=s.text, audio_start_ms=start, audio_end_ms=end,
                             boundary_reason="", stream_epoch=self.epoch,
                             is_replay_candidate=bool(replay_candidate),
                             decode_id=s.decode_id or self.decode_index,
                             stable_text=s.stable_text,
                             voiced_ms=int(s.voiced_ms),
                             speech_probability=float(s.speech_probability),
                             tail_complete=self._tail_complete(s))

    def _consume_voice_delta(self, new_slots, voiced_ms, speech_probability, decode_id):
        delta = 0
        if voiced_ms is not None:
            try:
                v = max(0, int(voiced_ms))
            except (TypeError, ValueError):
                v = 0
            delta = max(0, v - self._last_voiced_ms)
            self._last_voiced_ms = max(self._last_voiced_ms, v)
            self._has_voice_evidence = True
        prob = None
        if speech_probability is not None:
            try:
                prob = max(0.0, min(1.0, float(speech_probability)))
            except (TypeError, ValueError):
                prob = 0.0
            self._last_speech_probability = prob
            self._has_voice_evidence = True
        if not new_slots:
            return
        n = len(new_slots)
        if delta > 0:
            share = max(1, delta // n)
            for idx, sl in enumerate(new_slots):
                sl.voiced_ms += share if idx < n - 1 else max(share, delta - share * (n - 1))
        if voiced_ms is not None:
            for sl in new_slots:
                sl.voiced_known = True
        if prob is not None:
            for sl in new_slots:
                if getattr(sl, "prob_known", False):
                    # P0-3：取整槽最差（最小）语音概率，噪声/音乐混入时不被单个高概率块掩盖
                    sl.speech_probability = min(float(sl.speech_probability or 0.0), prob)
                else:
                    sl.prob_known = True
                    sl.speech_probability = prob
        for sl in new_slots:
            sl.decode_id = int(decode_id) if decode_id is not None else self.decode_index

    # ------------------------------------------------------------------ P2-1 长句从句/词边界切分

    CLAUSE_MARKS = ",，、;；:：—–"

    def _clause_break_indexes(self, text):
        """返回可切分的从句边界下标（标点跟前句，连接词跟后句）。"""
        if not text:
            return []
        out = []
        last = len(text) - 1
        for i, ch in enumerate(text):
            if i >= last:
                break
            if ch in self.CLAUSE_MARKS:
                if ch in ",，:：" and i and text[i - 1].isdigit() and text[i + 1].isdigit():
                    continue
                out.append(i + 1)
        # 英文从句连接词：只在词边界切，避免从单词中间切断
        lower = text.lower()
        for word in (" and ", " but ", " because ", " so ", " when ", " if ",
                     " which ", " that ", " while ", " although ", " though ",
                     " since ", " after ", " before ", " until ", " unless "):
            start = 0
            while True:
                idx = lower.find(word, start)
                if idx < 0:
                    break
                cut = idx  # 连接词引导下一分句
                if 0 < cut < len(text):
                    out.append(cut)
                start = idx + 1
        return sorted(set(i for i in out if 0 < i < len(text)))

    def _choose_split_index(self, text, target_ratio=0.5):
        """P2-1：优先标点/逗号/分号从句边界 → 词边界 → hard limit；返回切分下标，绝不从单词中间切。"""
        n = len(text)
        if n <= 1:
            return 0
        target = n * target_ratio
        if self.acoustic_utterance:
            # 被迫超长切分时，优先在完整句末切开（标点只用于“被迫切分点”选择，不用于提前定稿）。
            spans = parse_sentence_spans(text)
            sent_cuts = [sp["end"] for sp in spans[:-1]
                         if 0 < sp["end"] < n and sp["complete"]]
            if sent_cuts:
                best = min(sent_cuts, key=lambda i: abs(i - target))
                if self._has_clause_text(text[:best]) and self._has_clause_text(text[best:]):
                    return best
        clause = self._clause_break_indexes(text)
        if clause:
            best = min(clause, key=lambda i: abs(i - target))
            # 避免切出空/纯标点的余部
            if self._has_clause_text(text[:best]) and self._has_clause_text(text[best:]):
                return best
        # 词边界：英文按空格切，保留完整单词
        words = text.split()
        if len(words) > 1:
            acc = 0
            best_cut = 0
            best_dist = 1e9
            for w in words:
                idx = text.find(w, acc)
                if idx < 0:
                    break
                end = idx + len(w)
                acc = end
                if end >= n:
                    break
                if self._has_clause_text(text[:end]) and self._has_clause_text(text[end:]):
                    dist = abs(end - target)
                    if dist < best_dist:
                        best_dist = dist
                        best_cut = end
            if best_cut > 0:
                return best_cut
        # hard limit：中文等无空格长句按字符中点切，仍保证两侧有有效文本
        cut = max(1, min(n - 1, int(round(target))))
        while cut < n - 1 and not self._has_clause_text(text[cut:]):
            cut += 1
        return cut if 0 < cut < n else 0

    def _has_clause_text(self, text):
        return bool(text and text.strip() and has_valid_text(text))

    def _split_front_slot(self, cut, audio_ms, boundary_reason, replay_candidate=False):
        """把队首槽按 cut 切成前缀 final（_emit_batch 产出）与余部新槽；无文本丢失。"""
        slot = self.slots[0]
        full_text = slot.text
        prefix_text = full_text[:cut].strip()
        rest_text = full_text[cut:].strip()
        if not prefix_text or not rest_text:
            return []
        total_chars = max(1, len(full_text))
        ratio = max(0.02, min(0.98, len(prefix_text) / float(total_chars)))
        span = max(1, audio_ms - slot.audio_start_ms)
        split_ms = slot.audio_start_ms + int(round(span * ratio))
        split_ms = max(slot.audio_start_ms + 1, min(audio_ms - 1, split_ms)) if audio_ms > slot.audio_start_ms + 1 else max(slot.audio_start_ms + 1, audio_ms)
        # 前缀保持稳定确认证据；余部是新 seq，必须由后续新解码重新确认稳定
        prefix_slot = replace(slot, text=prefix_text, audio_end_ms=split_ms,
                              stable_ok=True, stable_since_decode=slot.stable_since_decode if slot.stable_since_decode >= 0 else self.decode_index,
                              stable_confirm_count=max(2, slot.stable_confirm_count),
                              stable_seen_decode=self.decode_index)
        events = self._emit_batch([prefix_slot], split_ms, boundary_reason, replay_candidate)
        rest_slot = _Slot(
            seq=self._next_seq(), text=rest_text, revision=0,
            complete=ends_sentence(rest_text), first_chunk=self.chunk_index,
            changed_chunk=self.chunk_index, stable_since=-1,
            audio_start_ms=split_ms, audio_end_ms=audio_ms,
            first_audio_ms=slot.first_audio_ms,
            stable_since_decode=-1, stable_since_ms=0, stable_seen_decode=-1,
            stable_confirm_count=0, stable_ok=False,
            voiced_ms=slot.voiced_ms, voiced_known=slot.voiced_known,
            speech_probability=slot.speech_probability, prob_known=slot.prob_known,
            decode_id=self.decode_index, stable_text="",
            text_first_decode=self.decode_index, same_text_count=1)
        self.slots = [rest_slot] + self.slots[1:]
        self._last_partial_sig = None
        return events

    def feed(self, full, audio_ms=None, block_start_ms=None, replay_candidate=False,
             decode_id=None, is_new_decode=None, stable_text=None, voiced_ms=None,
             speech_probability=None):
        """喂入累计全文/当前解码更新；返回 (finals, provisional)。

        HV-34：
        - 只在新的解码提交（decode_id 变化 / is_new_decode=True）时更新文本与稳定性；
          同一解码在多个 200ms 回调重复返回只推进音频/声学时钟，不增加稳定确认次数。
        - stable_text 可用时：句子标点必须完整落进稳定前缀，且至少经过一次后续新解码确认才
          punctuation_stable 定稿；标点在 unstable tail 绝不定稿。
        - 声学证据 voiced_ms/speech_probability 可校验有效语音时长；纯静音/噪声/标点串不出 final。
        旧调用方（不传 decode_id/stable_text/is_new_decode/voiced_ms）保持原调用次数的兼容语义。
        """
        full = full or ""
        self._full = full
        audio_ms = self._current_audio_ms(audio_ms)
        self.last_audio_ms = audio_ms

        # 解码契约
        if stable_text is not None or decode_id is not None or is_new_decode is not None:
            self._stable_contract = True
        if is_new_decode is None:
            if decode_id is not None:
                new_decode = (self.last_decode_id != int(decode_id))
            else:
                new_decode = True
        else:
            new_decode = bool(is_new_decode)
        if decode_id is not None and new_decode:
            self.last_decode_id = int(decode_id)

        # 非新解码（同一模型解码被 200ms 回调重复调用）：只更新音频/声学时钟与 provisional 音频终点
        if not new_decode:
            for sl in self.slots:
                sl.audio_end_ms = max(sl.audio_end_ms, audio_ms)
            self._consume_voice_delta(self.slots, voiced_ms, speech_probability, decode_id)
            self.cut = len(full)
            self.committed_prefix = full
            prov = self._make_provisional(audio_ms, replay_candidate)
            self.last_result = ReconcileResult(action=ReconcileAction.NOOP, cut=self.cut, epoch=self.epoch,
                                               finals=[], partial=prov.text if prov else "", reason="audio_tick")
            return [], prov

        self.decode_index += 1
        self.chunk_index += 1
        # 兼容旧观测字段（不再作为边界判断依据）
        self.cut = len(full)
        self.committed_prefix = full
        tail = self._extract_tail(full)
        if self.acoustic_utterance:
            tail_text = strip_non_speech_annotations(tail.strip())
            frags = ([{"text": tail_text, "complete": ends_sentence(tail_text)}]
                     if has_valid_text(tail_text) and not is_non_speech_annotation(tail_text) else [])
        else:
            frags = parse_sentence_spans(tail)

        stable_canon = None
        stable_cursor = 0
        if stable_text is not None:
            stable_tail = self._extract_tail(stable_text)
            stable_canon = _canon_stable(stable_tail)

        old_slots = self.slots
        new_slots = []
        for idx, frag in enumerate(frags):
            text = frag["text"]
            if not has_valid_text(text):
                continue  # 孤立标点 . / 。 不建立句子槽
            complete = bool(frag["complete"])
            stable_ok = True
            covered_chars = len(_canon_stable(text))
            if stable_canon is not None:
                fc = _canon_stable(text)
                if self.acoustic_utterance:
                    # 声学整句槽：稳定前缀按与槽文本的公共前缀计，
                    # 支持长独白超过 14s 时只切“已被 stable_text 覆盖”的稳定前缀。
                    covered_chars = _lcp_chars(fc, stable_canon[stable_cursor:])
                    pos = stable_canon.find(fc, stable_cursor) if fc else -1
                    stable_ok = pos >= 0
                    if stable_ok:
                        stable_cursor = pos + len(fc)
                else:
                    pos = stable_canon.find(fc, stable_cursor) if fc else -1
                    stable_ok = pos >= 0
                    if stable_ok:
                        stable_cursor = pos + len(fc)
            if idx < len(old_slots):
                sl = old_slots[idx]
                if sl.text != text:
                    sl.text = text
                    sl.revision += 1
                    sl.complete = complete
                    sl.changed_chunk = self.chunk_index
                    sl.stable_since = self.chunk_index if complete else -1
                    sl.audio_end_ms = audio_ms
                    sl.stable_ok = bool(stable_ok)
                    sl.stable_since_decode = self.decode_index if sl.stable_ok else -1
                    sl.stable_since_ms = audio_ms if sl.stable_ok else 0
                    sl.stable_seen_decode = self.decode_index if sl.stable_ok else -1
                    sl.stable_confirm_count = 1 if sl.stable_ok else 0
                    sl.stable_text = text if sl.stable_ok else ""
                    sl.stable_prefix_chars = covered_chars
                    sl.text_first_decode = self.decode_index
                    sl.same_text_count = 1
                else:
                    # 同一全文跨新解码原样重复：独立于 stable_text 前缀计入「同文确认」，
                    # 供 ultra-conservative streaming 的 stable_text 滞后到句末/静音收尾时使用
                    sl.same_text_count = max(1, sl.same_text_count) + 1
                    if complete and not sl.complete:
                        sl.complete = True
                        sl.stable_since = self.chunk_index
                    sl.audio_end_ms = max(sl.audio_end_ms, audio_ms)
                    now_stable = bool(stable_ok)
                    if now_stable:
                        sl.stable_text = text
                        if sl.stable_seen_decode != self.decode_index:
                            if sl.stable_since_decode < 0 or sl.stable_confirm_count <= 0:
                                first_dec = sl.text_first_decode if sl.text_first_decode >= 0 else self.decode_index
                                sl.stable_since_decode = first_dec
                                sl.stable_since_ms = audio_ms
                                sl.stable_confirm_count = max(1, sl.same_text_count)
                            else:
                                sl.stable_confirm_count = max(sl.stable_confirm_count + 1, sl.same_text_count)
                            sl.stable_seen_decode = self.decode_index
                        sl.stable_ok = True
                    else:
                        sl.stable_ok = False
                        sl.stable_text = ""
                        sl.stable_since_decode = -1
                        sl.stable_since_ms = 0
                        sl.stable_seen_decode = -1
                        sl.stable_confirm_count = 0
                    sl.stable_prefix_chars = max(0, min(len(_canon_stable(sl.text)), covered_chars))
                if complete and sl.stable_since < 0 and not sl.stable_ok:
                    sl.stable_since = self.chunk_index
            else:
                start_ms = block_start_ms if block_start_ms is not None else self.last_final_audio_ms
                start_ms = max(self.last_final_audio_ms, min(int(start_ms), audio_ms))
                sl = _Slot(seq=self._next_seq(), text=text, revision=0,
                           complete=complete, first_chunk=self.chunk_index,
                           changed_chunk=self.chunk_index,
                           stable_since=self.chunk_index if complete else -1,
                           audio_start_ms=start_ms, audio_end_ms=audio_ms,
                           first_audio_ms=audio_ms,
                           stable_since_decode=self.decode_index if stable_ok else -1,
                           stable_since_ms=audio_ms if stable_ok else 0,
                           stable_seen_decode=self.decode_index if stable_ok else -1,
                           stable_confirm_count=1 if stable_ok else 0,
                           stable_ok=bool(stable_ok),
                           stable_text=text if stable_ok else "",
                           text_first_decode=self.decode_index, same_text_count=1,
                           stable_prefix_chars=covered_chars)
            new_slots.append(sl)
        if not new_slots and old_slots and not has_valid_text(full):
            # HV-34：同一音频窗口内模型瞬时返回空/纯标点，不得让未确认尾部文本永久消失；
            # 保留原槽等待后续解码/静音端点/EOF（有静音端点时仍按语音证据定稿）。
            for sl in old_slots:
                sl.audio_end_ms = max(sl.audio_end_ms, audio_ms)
            self.slots = old_slots
            self._consume_voice_delta(self.slots, voiced_ms, speech_probability, decode_id)
            prov = self._make_provisional(audio_ms, replay_candidate)
            self.last_result = ReconcileResult(action=ReconcileAction.NOOP, cut=self.cut, epoch=self.epoch,
                                               finals=[], partial=prov.text if prov else "", reason="retain_tail")
            return [], prov
        self.slots = new_slots
        self._consume_voice_delta(self.slots, voiced_ms, speech_probability, decode_id)

        finals = []
        # 1) 稳定标点句：仅在旧词法模式启用；声学整句契约下标点只作候选，不提前定稿。
        eligible = 0
        while (not self.acoustic_utterance) and eligible < len(self.slots):
            front = self.slots[eligible]
            if not self._slot_valid_text(front) or not self._slot_voice_ok(front):
                # 无有效文本/语音证据的碎片不产出 final；保留等待更多语音或静音时丢弃
                break
            if self._slot_ready_for_punctuation(front):
                eligible += 1
                continue
            break
        if eligible > 0:
            finals.extend(self._finalize_slots(eligible, audio_ms, "punctuation_stable", replay_candidate))
        # 2) P2-1：长对白超过 clause_stable_ms 且从句边界稳定 → 先 clause_stable 定稿前缀，余部继续
        if (not self.acoustic_utterance and self.slots and not finals
                and (audio_ms - self.slots[0].audio_start_ms) >= self.clause_stable_ms
                and self._clause_break_indexes(self.slots[0].text)
                and self._can_finalize(self.slots[0], "clause_stable")):
            cut = self._choose_split_index(self.slots[0].text, target_ratio=0.55)
            if 0 < cut < len(self.slots[0].text):
                clause_finals = self._split_front_slot(cut, audio_ms, "clause_stable", replay_candidate)
                if clause_finals:
                    finals.extend(clause_finals)
        # 3) 安全上限：真实音频持续时间超过 max_sentence_ms（14s）→ 切分不吞尾
        if (self.slots and not finals
                and (audio_ms - self.slots[0].audio_start_ms) >= self.max_sentence_ms):
            slot0 = self.slots[0]
            if self.acoustic_utterance:
                # 长独白：全槽文本仍在增长时 stable_ok 可能为 False，但 stable_text 已覆盖前半段。
                # 只切“已被稳定解码覆盖 + 跨至少一次后续解码 + 语音证据合格”的前缀，余部留待后续。
                if (self._slot_valid_text(slot0) and self._tail_complete(slot0)
                        and self._slot_voice_ok(slot0, final=True)
                        and slot0.decode_id and self.chunk_index > slot0.first_chunk):
                    covered = slot0.stable_prefix_chars
                    if covered > 0:
                        raw_lim = _raw_prefix_len_for_canon(slot0.text, covered) if self._stable_contract and stable_text is not None else len(slot0.text)
                        if raw_lim >= len(slot0.text) and not slot0.stable_ok:
                            raw_lim = max(1, len(slot0.text) - 1)
                        prefix_view = slot0.text[:raw_lim].rstrip()
                        cut = self._choose_split_index(prefix_view, target_ratio=0.65)
                        if 0 < cut < len(slot0.text):
                            cut_limit = min(len(prefix_view), cut)
                            # 不切在半个单词/截断词尾：若下一字符仍为字母数字则回退到词边界
                            while cut_limit > 1 and cut_limit < len(slot0.text) and (
                                    slot0.text[cut_limit - 1].isalnum() and slot0.text[cut_limit].isalnum()):
                                cut_limit -= 1
                            if cut_limit > 0 and cut_limit < len(slot0.text):
                                max_finals = self._split_front_slot(cut_limit, audio_ms, "max_duration", replay_candidate)
                                if max_finals:
                                    finals.extend(max_finals)
            elif self._can_finalize(slot0, "max_duration"):
                cut = self._choose_split_index(slot0.text, target_ratio=0.5)
                if 0 < cut < len(slot0.text):
                    max_finals = self._split_front_slot(cut, audio_ms, "max_duration", replay_candidate)
                    if max_finals:
                        finals.extend(max_finals)
                    else:
                        finals.extend(self._finalize_slots(1, audio_ms, "max_duration", replay_candidate))
                else:
                    finals.extend(self._finalize_slots(1, audio_ms, "max_duration", replay_candidate))
        # 4) 尾部无标点/待稳定内容仍作为 provisional 实时上屏（无有效语音证据的幻觉碎片不上屏）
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
        # 静音前积压的有效槽按顺序以 silence 定稿；无效/无有效语音证据的幻觉碎片在 _finalize_slots 中丢弃
        events = self._finalize_slots(len(self.slots), audio_ms, "silence", replay_candidate)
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

    def finish(self, full=None, audio_ms=None, replay_candidate=False,
               decode_id=None, is_new_decode=None, stable_text=None,
               voiced_ms=None, speech_probability=None):
        """EOF：先把 full 作为最后一块喂入，再将剩余槽全部以 eof 原因定稿。"""
        events = []
        if full is not None:
            f, _prov = self.feed(full, audio_ms=audio_ms, replay_candidate=replay_candidate,
                                 decode_id=decode_id, is_new_decode=is_new_decode,
                                 stable_text=stable_text, voiced_ms=voiced_ms,
                                 speech_probability=speech_probability)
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
