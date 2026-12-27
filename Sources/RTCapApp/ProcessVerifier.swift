import Foundation
import Combine

// MARK: - 过程验证（Process Verification）
//
// 用户原话：「验证应该是去检查识别、断句、端点、递进翻译、定稿翻译的正确，保证体验效果，而不是作为一个
// 验收/开发用的工具」「我实际上是说的是在整个翻译过程中进行过程验证……中间翻译的时候有什么小瑕疵，
// 经过验证之后搞翻译的结果就是最完美的状态」。
//
// 定位：翻译管线每个环节都过一道轻量质量校验；命中瑕疵当场修（去重 / 暂不定稿 / 压回草稿 / 重试 / 兜底机翻），
// 保证最终定稿是当前条件下最完整、准确的状态。正常结果原样直出，不拖慢主链路；只有命中瑕疵才动手。
// 纯文本规则，开销 < 几十 ms。
//
// 约束：
//  · 总开关 `processVerificationEnabled`（UserDefaults，默认 true）。关掉 = AppModel 完全不调用本文件，
//    行为与改造前逐字一致（方便回归）。
//  · 不改 RTCore；不改变既有 hold / 端点语义（端点只是「没标点刚过阈值时多等一小段」，超长强切照旧只标记）。
//  · 每次修正都写日志（前缀 `procverify:`）并在设置「验证」页的「最近修正」里显示（最多 10 条）。

/// 单个环节的校验结论。
struct ProcessVerdict: Equatable {
    enum Action: Equatable {
        /// 通过：原样直出
        case ok
        /// 已修正：String 是修正说明（如「重复循环「哈哈哈哈…」」「数字 3:30 漏了」）
        case fixed(String)
        /// 暂缓：这一块先不出（String 是原因）。调用方把它并到下一块 / 多等一小段
        case deferUntilNextBlock(String)
        /// 丢弃 / 拦截：String 是原因。调用方不能把坏结果放行
        case reject(String)
    }

    var action: Action
    /// 修正后的文本（仅 `fixed` 时可能携带；nil = 沿用原文本）
    var output: String? = nil

    static let ok = ProcessVerdict(action: .ok)

    var isOK: Bool {
        if case .ok = action { return true }
        return false
    }

    /// 修正 / 拦截说明（日志与「最近修正」用）；ok 时为 nil
    var note: String? {
        switch action {
        case .ok: return nil
        case .fixed(let s), .deferUntilNextBlock(let s), .reject(let s): return s
        }
    }
}

/// 一条「最近修正」记录（设置「验证」页显示）。
struct CorrectionRecord: Identifiable, Equatable {
    let id = UUID()
    let time: Date
    /// 环节名：识别 / 断句 / 端点 / 递进翻译 / 定稿翻译
    let stage: String
    /// 一句人话，例：「数字 3:30 漏了 → 已重译补全」「2 字碎句「好的」→ 已并到下一句」
    let text: String
}

/// 过程验证的统计与最近修正（设置「验证」页唯一的数据源）。
@MainActor
final class ProcessVerificationLog: ObservableObject {
    static let enabledKey = "processVerificationEnabled"
    /// 二级开关「Transformer 复核」（2026-12-28，过程验证第二层）：默认开；只停第二层，总开关关掉时两层都停。
    static let reviewKey = "processReviewEnabled"
    static let maxRecent = 10

    /// 总开关（默认开）。关掉 = 完全按原流程直出，不做任何拦截修正。
    @Published var enabled: Bool {
        didSet {
            guard oldValue != enabled else { return }
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            TranslationEngine.writeLog("procverify: 总开关 → \(enabled ? "开" : "关")")
            if !enabled {
                // 关掉后统计与记录保留到最后一次监听结束；这里不动数据，方便用户对比。
            }
        }
    }

    /// 二级开关「Transformer 复核」（默认开）：复用当前 Transformer 模型在翻译空闲空档复核疑点句。
    /// 关掉只停第二层（第一层规则照常）；总开关关掉时两层都停。
    @Published var reviewEnabled: Bool {
        didSet {
            guard oldValue != reviewEnabled else { return }
            UserDefaults.standard.set(reviewEnabled, forKey: Self.reviewKey)
            TranslationEngine.writeLog("procverify: Transformer 复核开关 → \(reviewEnabled ? "开" : "关")")
        }
    }

    /// 已校验句数（每走完一次定稿校验 +1，监听使用中实时累加）
    @Published private(set) var checkedCount = 0
    /// 自动修正处数（命中瑕疵并动手修正的次数）
    @Published private(set) var fixedCount = 0
    /// Transformer 复核句数（通过 + 采纳 + 未采纳；跳过 / 超时不算）
    @Published private(set) var reviewedCount = 0
    /// 采纳修正处数（复核给出修正译文并通过二次校验、已原位换字）
    @Published private(set) var adoptedCount = 0
    /// 最近修正（最新在前，最多 10 条）
    @Published private(set) var recent: [CorrectionRecord] = []

    /// 旧探针（非过程验证类）实例里临时挂起：不改写 `enabled`、不落盘，保证老探针断言「原流程逐字一致」。
    var suspendedForProbe = false

    /// 当前是否真的在拦截 / 修正（第一层规则 + 复核总闸）
    var isActive: Bool { enabled && !suspendedForProbe }

    /// 第二层「Transformer 复核」当前是否允许（总开关 + 二级开关 + 非旧探针挂起）
    var isReviewActive: Bool { enabled && reviewEnabled && !suspendedForProbe }

    init() {
        if let v = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool {
            enabled = v
        } else {
            enabled = true
        }
        if let v = UserDefaults.standard.object(forKey: Self.reviewKey) as? Bool {
            reviewEnabled = v
        } else {
            reviewEnabled = true
        }
    }

    /// 记一次「已校验句」。
    func countChecked(_ n: Int = 1) {
        checkedCount += n
    }

    /// 记一次「Transformer 复核」。
    func countReviewed(_ n: Int = 1) {
        reviewedCount += n
    }

    /// 记一次「采纳修正」。
    func countAdopted(_ n: Int = 1) {
        adoptedCount += n
    }

    /// 记一条修正（`fixed: false` 只进「最近修正」不计入自动修正数，比如超过 14s 的强切标记）。
    func record(stage: String, text: String, fixed: Bool = true) {
        if fixed { fixedCount += 1 }
        recent.insert(CorrectionRecord(time: Date(), stage: stage, text: text), at: 0)
        if recent.count > Self.maxRecent {
            recent.removeLast(recent.count - Self.maxRecent)
        }
        TranslationEngine.writeLog("procverify: 修正记录 [\(stage)] \(text)")
    }

    /// 探针用：清空统计与记录。
    func resetForProbe() {
        checkedCount = 0
        fixedCount = 0
        reviewedCount = 0
        adoptedCount = 0
        recent = []
    }
}

// MARK: - 纯文本校验规则（阈值集中在这里，便于调）

enum ProcessVerifier {
    // ---- 阈值（集中常量） ----
    /// 碎句阈值：有效字数不足 4 且没有句末标点 → 暂不定稿、并到下一块
    static let minSentenceChars = 4
    /// 同一字符连续出现 ≥ 6 次视为重复循环
    static let repeatRunLimit = 6
    /// 短片段连续重复 ≥ 3 次视为循环
    static let repeatUnitRepeats = 3
    /// 端点：没标点刚过静音阈值（2.2s）时多等这么久（0.4–0.8s 区间，默认 0.6s）
    static let endpointSilence = 2.2
    static let endpointWaitExtra = 0.6
    /// 端点：单句最长 14s（与 AppModel.maxCueAge 一致）
    static let maxCueAge = 14.0
    /// 递进译文长度比（译文/原文）：低于 0.15 或高于 4.0 视为长度失调
    static let progressiveMinLengthRatio = 0.15
    static let progressiveMaxLengthRatio = 4.0
    /// 定稿译文长度比下限（超过 12 字原文却翻得比 12% 还短 → 疑似漏译）
    static let finalMinLengthRatio = 0.12
    /// 小于这个长度的文本不做语言粗判（太短不可靠）
    static let languageCheckMinChars = 8

    // MARK: 1) 识别

    /// 验：非空、非乱码、无重复循环、语言与当前识别语言一致。
    /// 修：重复尾段去掉；空 / 乱码 / 语言不符 → 丢弃（不进后续）。
    static func verifyRecognition(_ text: String, locale: String) -> ProcessVerdict {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return ProcessVerdict(action: .reject("空文本")) }

        // 乱码：异常符号（非常见标点、非文字、非数字、非空白）占比过高
        let chars = Array(s)
        if chars.count >= 4 {
            let allowedPunct = Set(".,!?;:'\"-–—()[]{}，。！？；：、“”‘’（）【】《》…·～~%&@#/\\+*=<>_")
            let odd = chars.filter { ch in
                if ch.isLetter || ch.isNumber || ch.isWhitespace { return false }
                return !allowedPunct.contains(ch)
            }.count
            let ratio = Double(odd) / Double(chars.count)
            if ratio > 0.4 {
                return ProcessVerdict(action: .reject("乱码（异常符号占比 \(Int(ratio * 100))%）"))
            }
        }

        // 重复循环：「哈哈哈哈……」/「好的好的好的好的」
        if let (out, note) = collapseRepetition(s) {
            return ProcessVerdict(action: .fixed(note), output: out)
        }

        // 语言一致粗判
        if let why = languageMismatchForSource(locale: locale, text: s) {
            return ProcessVerdict(action: .reject(why))
        }
        return .ok
    }

    // MARK: 2) 断句

    /// 验：句子是否完整：防碎句、不粘两句。
    /// 修：碎句（< 4 字且无句末标点）→ 暂不定稿、并到下一块；粘连两句 → 按标点拆开（output 用 \n 分隔）。
    static func verifySegmentation(_ seg: String, hasTerminalPunct: Bool) -> ProcessVerdict {
        let s = seg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return .ok }

        let core = coreText(s)
        if core.count < minSentenceChars, !hasTerminalPunct {
            return ProcessVerdict(action: .deferUntilNextBlock("\(core.count) 字碎句「\(core)」"))
        }

        let pieces = splitSentences(s)
        if pieces.count >= 2 {
            return ProcessVerdict(action: .fixed("两句粘连"), output: pieces.joined(separator: "\n"))
        }
        return .ok
    }

    // MARK: 3) 端点

    /// 验：判停是否过早（没标点刚过静音阈值）/ 超长强切。
    /// 修：过早 → 多等 `endpointWaitExtra`（只拦一次，之后照旧判停）；超长 → 强切照旧，只标记。
    static func verifyEndpoint(tailSilence: Double, hasTerminalPunct: Bool, duration: Double) -> ProcessVerdict {
        if duration > maxCueAge {
            return ProcessVerdict(action: .fixed("说话超过 \(Int(maxCueAge)) 秒被强切（话可能没说完）"))
        }
        if !hasTerminalPunct, tailSilence >= endpointSilence, tailSilence < endpointSilence + endpointWaitExtra {
            return ProcessVerdict(action: .deferUntilNextBlock("没标点刚过静音阈值（\(String(format: "%.2f", tailSilence))s）"))
        }
        return .ok
    }

    // MARK: 4) 递进翻译（灰字渐进译文）

    /// 验：灰字渐进译文像不像样：语言对、数字一致、长度不失调、不照抄原文。
    /// 修：不合格 → 该帧不上屏（保留上一帧 / 原文占位），等下一版渐进或定稿。
    static func verifyProgressive(source: String, draft: String, targetLocale: String) -> ProcessVerdict {
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let d = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !d.isEmpty else { return ProcessVerdict(action: .reject("渐进译文为空")) }
        if normalized(d) == normalized(src) { return ProcessVerdict(action: .reject("照抄原文")) }
        if let why = languageMismatchForTarget(targetLocale: targetLocale, text: d) {
            return ProcessVerdict(action: .reject("渐进译文\(why)"))
        }
        if src.count >= 8, containsDigit(src), !containsDigit(d) {
            return ProcessVerdict(action: .reject("数字缺失"))
        }
        if src.count >= 8 {
            let ratio = Double(d.count) / Double(max(1, src.count))
            if ratio < progressiveMinLengthRatio || ratio > progressiveMaxLengthRatio {
                return ProcessVerdict(action: .reject("长度失调"))
            }
        }
        return .ok
    }

    // MARK: 5) 定稿翻译

    /// 验：非空、非照抄原文、目标语言正确、时间/数字没丢（中文目标）、无明显漏译、无重复。
    /// 修：返回 `fixed` / `reject` 说明原因；真正的修复（重试 → 兜底机翻 → 取最好结果 / 原文+降级）
    /// 由 AppModel 的 `processVerifiedFinal` 执行。
    static func verifyFinalTranslation(source: String, translation: String, targetLocale: String) -> ProcessVerdict {
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return ProcessVerdict(action: .reject("译文为空")) }
        if !src.isEmpty, normalized(t) == normalized(src) { return ProcessVerdict(action: .reject("照抄原文")) }
        if let why = languageMismatchForTarget(targetLocale: targetLocale, text: t) {
            return ProcessVerdict(action: .reject("译文\(why)"))
        }
        if targetLocale.hasPrefix("zh"), let problem = numberProblem(source: src, translation: t) {
            return ProcessVerdict(action: .fixed(problem))
        }
        if src.count >= 12, Double(t.count) < Double(src.count) * finalMinLengthRatio {
            return ProcessVerdict(action: .reject("疑似漏译（译文过短）"))
        }
        if let (out, note) = collapseRepetition(t), normalized(out) != normalized(t) {
            return ProcessVerdict(action: .fixed("译文\(note)"), output: out)
        }
        return .ok
    }

    /// 把 `LocalLLMTranslator.numberMismatch` 的说明压成「数字 3:30 漏了」这种人话。
    static func numberProblem(source: String, translation: String) -> String? {
        guard let raw = LocalLLMTranslator.numberMismatch(source: source, translation: translation) else { return nil }
        let parts = raw.split(separator: " ")
        if parts.count >= 2 { return "数字 \(parts[1]) 漏了" }
        return "数字丢失"
    }

    // MARK: - 工具

    static func hasTerminalPunct(_ s: String) -> Bool {
        guard let last = s.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
        return "。！？!?；;.".contains(last)
    }

    /// 去掉首尾空白与标点 / 引号后的有效文字。
    static func coreText(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let junk = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: ".,;:!?\"'“”‘’()（）【】[]{}。，；：！？…"))
        while let f = t.unicodeScalars.first, junk.contains(f) { t.removeFirst() }
        while let l = t.unicodeScalars.last, junk.contains(l) { t.removeLast() }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalized(_ s: String) -> String {
        s.lowercased().unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.whitespacesAndNewlines.contains($0)
        }.map(String.init).joined()
    }

    static func containsDigit(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x30...0x39).contains($0.value) }
    }

    /// 目标语言粗判：zh → 要含汉字；英语/法语/德语等拉丁语系 → 不能整段是汉字；其它语种不判。
    static func languageMismatchForTarget(targetLocale: String, text: String) -> String? {
        let lower = targetLocale.lowercased()
        let han = hanCount(text)
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) && !isHan($0) }.count
        if lower.hasPrefix("zh") {
            if text.count >= languageCheckMinChars, han == 0, letters >= 4 { return "语言不对（目标是中文，结果不是中文）" }
            return nil
        }
        if ["en", "fr", "de", "es", "it", "pt"].contains(where: { lower == $0 || lower.hasPrefix($0 + "-") }) {
            if text.count >= languageCheckMinChars, han > 0, Double(han) / Double(text.count) > 0.5 {
                return "语言不对（目标是拉丁语系，结果是中文）"
            }
            return nil
        }
        return nil
    }

    /// 识别语言粗判：zh 识别却整段没有汉字 → 不对；en 识别却整段汉字 → 不对。
    static func languageMismatchForSource(locale: String, text: String) -> String? {
        let lower = locale.lowercased()
        let han = hanCount(text)
        let latinLetters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) && !isHan($0) }.count
        if lower.hasPrefix("zh") {
            if text.count >= languageCheckMinChars, han == 0, latinLetters >= 6 {
                return "语言不符（识别语言是中文，结果是英文）"
            }
            return nil
        }
        if lower.hasPrefix("en") {
            if han >= languageCheckMinChars, Double(han) / Double(max(1, text.count)) > 0.6 {
                return "语言不符（识别语言是英文，结果是中文）"
            }
            return nil
        }
        return nil
    }

    static func isHan(_ u: UnicodeScalar) -> Bool {
        (0x4E00...0x9FFF).contains(u.value) || (0x3400...0x4DBF).contains(u.value)
    }

    static func hanCount(_ s: String) -> Int {
        s.unicodeScalars.filter { isHan($0) }.count
    }

    /// 重复循环检测：同一字符连续 ≥ repeatRunLimit 或 短片段连续重复 ≥ repeatUnitRepeats 次 → 折叠成一份。
    /// 返回（修正后的文本, 「重复循环「…」」说明）；没命中返回 nil。
    static func collapseRepetition(_ s: String) -> (String, String)? {
        var arr = Array(s)
        var changed = false
        var sample = ""

        // (a) 同一字符连续 ≥ repeatRunLimit（只对文字/数字，不碰标点空格）
        var out: [Character] = []
        var i = 0
        while i < arr.count {
            var j = i
            while j < arr.count, arr[j] == arr[i] { j += 1 }
            let run = j - i
            let ch = arr[i]
            if (ch.isLetter || ch.isNumber) && run >= repeatRunLimit {
                out.append(ch)
                out.append(ch)
                if sample.isEmpty {
                    sample = "「" + String(repeating: ch, count: min(run, 6)) + "…」"
                }
                changed = true
            } else {
                out.append(contentsOf: arr[i..<j])
            }
            i = j
        }
        arr = out

        // (b) 短片段连续重复 ≥ repeatUnitRepeats 次
        if arr.count >= repeatUnitRepeats {
            var found: (String, Int, Int)?
            var p = 1
            while p <= arr.count / repeatUnitRepeats, found == nil {
                var k = 0
                while k + p <= arr.count {
                    let seg = arr[k..<(k + p)]
                    let hasContent = seg.contains { $0.isLetter || $0.isNumber }
                    if hasContent {
                        var reps = 1
                        while k + (reps + 1) * p <= arr.count,
                              arr[(k + reps * p)..<(k + (reps + 1) * p)] == seg {
                            reps += 1
                        }
                        if reps >= repeatUnitRepeats {
                            found = (String(seg), k, k + reps * p)
                            break
                        }
                    }
                    k += 1
                }
                p += 1
            }
            if let (unit, a, b) = found {
                let head = String(arr[0..<a])
                let tail = b < arr.count ? String(arr[b...]) : ""
                arr = Array(head + unit + tail)
                if sample.isEmpty {
                    sample = "「" + String((unit + unit + unit).prefix(8)) + "…」"
                }
                changed = true
            }
        }

        guard changed else { return nil }
        return (String(arr), "重复循环\(sample)")
    }

    /// 按句末标点粗切句子（用于「两句粘连」检测 / 拆开）。
    static func splitSentences(_ text: String) -> [String] {
        var out: [String] = []
        var cur = ""
        let chars = Array(text)
        let enders: Set<Character> = ["。", "！", "？", "!", "?", "；", ";"]
        func periodEnds(_ i: Int) -> Bool {
            let next = i + 1
            if next >= chars.count { return true }
            let c = chars[next]
            if c == " " || c == "\n" || c == "\t" { return true }
            if c == "\"" || c == "”" || c == "’" || c == ")" {
                let nn = i + 2
                return nn >= chars.count || chars[nn] == " " || chars[nn] == "\n"
            }
            return false
        }
        for (i, ch) in chars.enumerated() {
            cur.append(ch)
            var ends = enders.contains(ch)
            if !ends && ch == "." { ends = periodEnds(i) }
            if ends {
                appendSentence(&out, cur)
                cur = ""
            }
        }
        appendSentence(&out, cur)
        return out
    }

    private static func appendSentence(_ out: inout [String], _ raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let junk = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: ".,;:!?\"'“”‘’()（）。，；：！？"))
        while let f = s.unicodeScalars.first, junk.contains(f) { s.removeFirst() }
        while let l = s.unicodeScalars.last, junk.contains(l) { s.removeLast() }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        guard s.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) || isHan($0) }) else { return }
        out.append(s)
    }
}

// MARK: - 验收探针（RTCAP_PROCPROBE=YES，2026-12-27 第四版）

extension AppModel {
    /// 过程验证验收探针：走同一套 `ProcessVerifier` + `AppModel` 闸门（不另写假实现）：
    ///   1) 识别重复循环 → 去掉重复尾段
    ///   2) 断句 2 字碎句 → 并到下一句（deferred、不定稿、记一条修正）
    ///   3) 递进翻译语言不对 → 压回（闸门返回非 nil、记一条修正）
    ///   4) 定稿翻译数字 3:30 漏了 → 重译补全 / 兜底机翻补全 / 无法修正保留原文标降级
    ///   5) 关掉总开关 → 同样输入原样放行（行为回原样、不记修正）
    /// 日志前缀 `procprobe:`。
    @MainActor
    func runProcProbe() {
        Task { @MainActor in
            let pv = self.processVerification
            func log(_ s: String) { TranslationEngine.writeLog(s) }
            func vtext(_ v: ProcessVerdict) -> String {
                switch v.action {
                case .ok: return "ok"
                case .fixed(let s): return "fixed(\(s))"
                case .deferUntilNextBlock(let s): return "defer(\(s))"
                case .reject(let s): return "reject(\(s))"
                }
            }
            pv.enabled = true
            pv.suspendedForProbe = false
            pv.resetForProbe()
            log("procprobe: locale src=\(self.sourceLocale) tgt=\(self.targetLocale) enabled=\(pv.enabled ? 1 : 0)")

            // 1) 识别 · 重复循环
            let repIn = "哈哈哈哈哈哈哈哈"
            let rv = ProcessVerifier.verifyRecognition(repIn, locale: self.sourceLocale)
            let rOut = self.applyProcessRecognition(repIn) ?? "<nil>"
            log("procprobe: recognition unit=\(vtext(rv)) modelOut=\(rOut) outLen=\(rOut.count) inLen=\(repIn.count) recent=\(pv.recent.first?.text ?? "-")")
            log("procprobe: recognition normal=\(self.applyProcessRecognition("Hello everyone.") ?? "<nil>")")

            // 2) 断句 · 2 字碎句
            pv.resetForProbe()
            let shortSeg = "好的"
            let sv = ProcessVerifier.verifySegmentation(shortSeg, hasTerminalPunct: false)
            let gate = self.processSegGate(shortSeg)
            var deferred = false
            if case .deferred = gate { deferred = true }
            log("procprobe: segmentation unit=\(vtext(sv)) deferred=\(deferred ? 1 : 0) recent=\(pv.recent.first?.text ?? "-")")
            let gate2 = self.processSegGate("我们开始吧。")
            var pass2 = false
            if case .pass = gate2 { pass2 = true }
            log("procprobe: segmentation complete=\(pass2 ? 1 : 0)")

            // 3) 递进翻译 · 语言不对 → 压回
            pv.resetForProbe()
            let psrc = "Hello everyone, welcome to today's technology news."
            let pvBad = ProcessVerifier.verifyProgressive(source: psrc, draft: "Bonjour à tous", targetLocale: "zh-Hans")
            let pvGood = ProcessVerifier.verifyProgressive(source: psrc, draft: "大家好，欢迎收看今天的科技新闻。", targetLocale: "zh-Hans")
            let blocked = self.processProgressiveGate(source: psrc, draft: "Bonjour à tous", sentenceID: 9001)
            log("procprobe: progressive bad=\(vtext(pvBad)) good=\(vtext(pvGood)) gateBlocked=\(blocked == nil ? 0 : 1) recent=\(pv.recent.first?.text ?? "-")")
            let passGate = self.processProgressiveGate(source: psrc, draft: "大家好，欢迎收看今天的科技新闻。", sentenceID: 9002)
            log("procprobe: progressive goodGateBlocked=\(passGate == nil ? 0 : 1)")

            // 4) 定稿翻译 · 数字 3:30 漏了
            let fsrc = "The meeting starts at 3:30 tomorrow afternoon."
            let fbad = "会议明天下午开始。"
            pv.resetForProbe()
            let fv = ProcessVerifier.verifyFinalTranslation(source: fsrc, translation: fbad, targetLocale: "zh-Hans")
            log("procprobe: final unit=\(vtext(fv))")
            let fOkSrc = ProcessVerifier.verifyFinalTranslation(source: "Thank you.", translation: "谢谢。", targetLocale: "zh-Hans")
            let same = await self.processVerifiedFinal(source: "Thank you.", translation: "谢谢。", elapsed: 0.01,
                                                       retranslate: { _ in nil }, fallback: { _ in nil })
            log("procprobe: final normal unit=\(vtext(fOkSrc)) out=\(same.text) checked=\(pv.checkedCount)")

            pv.resetForProbe()
            let retried = await self.processVerifiedFinal(source: fsrc, translation: fbad, elapsed: 0.30,
                                                          retranslate: { _ in ("会议明天下午 3:30 开始。", 0.06) },
                                                          fallback: { _ in nil })
            log("procprobe: final retry ok=\(retried.text.contains("3:30") ? 1 : 0) out=\(retried.text) recent=\(pv.recent.first?.text ?? "-") fixed=\(pv.fixedCount)")

            pv.resetForProbe()
            let fell = await self.processVerifiedFinal(source: fsrc, translation: fbad, elapsed: 0.30,
                                                       retranslate: { _ in (fbad, 0.05) },
                                                       fallback: { _ in "会议明天下午 3:30 开始。" })
            log("procprobe: final fallback ok=\(fell.text.contains("3:30") ? 1 : 0) out=\(fell.text) recent=\(pv.recent.first?.text ?? "-")")

            pv.resetForProbe()
            let empty = await self.processVerifiedFinal(source: fsrc, translation: "", elapsed: 0.30,
                                                        retranslate: { _ in nil }, fallback: { _ in nil })
            let degradedToSource = (empty.text == fsrc)
            log("procprobe: final degrade toSource=\(degradedToSource ? 1 : 0) out=\(empty.text) recent=\(pv.recent.first?.text ?? "-")")

            // 5) 关掉总开关 → 原样直出（行为回原样）
            pv.enabled = false
            pv.resetForProbe()
            let offRecog = self.applyProcessRecognition(repIn) ?? "<nil>"
            let offGate = self.processSegGate(shortSeg)
            var offDeferred = false
            if case .deferred = offGate { offDeferred = true }
            let offBad = self.processProgressiveGate(source: psrc, draft: "Bonjour à tous", sentenceID: 9003)
            let offFinal = await self.processVerifiedFinal(source: fsrc, translation: fbad, elapsed: 0.30,
                                                           retranslate: { _ in ("should-not-run", 0.01) },
                                                           fallback: { _ in "should-not-run" })
            log("procprobe: disabled recogSame=\(offRecog == repIn ? 1 : 0) segDeferred=\(offDeferred ? 1 : 0) progBlocked=\(offBad == nil ? 0 : 1) finalSame=\(offFinal.text == fbad ? 1 : 0) fixed=\(pv.fixedCount) checked=\(pv.checkedCount)")
            pv.enabled = true
            // 末尾重放一遍 4 种修正：让设置页「验证」能看到真实统计与最近修正（探针进程内，便于截图验收）
            pv.resetForProbe()
            _ = self.applyProcessRecognition(repIn)
            _ = self.processSegGate(shortSeg)
            _ = self.processProgressiveGate(source: psrc, draft: "Bonjour à tous", sentenceID: 9100)
            _ = await self.processVerifiedFinal(source: fsrc, translation: fbad, elapsed: 0.30,
                                                retranslate: { _ in ("会议明天下午 3:30 开始。", 0.06) },
                                                fallback: { _ in nil })
            _ = await self.processVerifiedFinal(source: "Thank you.", translation: "谢谢。", elapsed: 0.01,
                                                retranslate: { _ in nil }, fallback: { _ in nil })
            log("procprobe: stats checked=\(pv.checkedCount) fixed=\(pv.fixedCount) recent=\(pv.recent.count)")
            log("procprobe: recent=\(pv.recent.map { "[\($0.stage)] \($0.text)" }.joined(separator: " | "))")
            log("procprobe: done")
        }
    }
}
