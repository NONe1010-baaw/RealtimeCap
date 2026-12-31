import Foundation

// MARK: - 翻译文本契约（纯值函数：不依赖 UI/模型）
//
// 根因修复（2026-12-29）：
//  - “译文==原文”不能一律判失败：纯数字/符号/货币等语言无关文本（如 "92." / "3:30"）译成同样字符串是合法的；
//  - 只有“包含需要翻译的自然语言文本”却原样返回，才是照抄原文。
//  - 新增“译文不得出现原文语言”契约：按目标语言校验必须使用目标文字，禁止夹杂原文文字/短语；
//    所有输出链路（草稿、定稿、历史回填、复核采纳）共用同一判定，避免各层各写一套。

public enum TranslationText {

    /// 文字类别（按 Unicode 码位粗分；仅用于语言/文字契约，不做语种识别）。
    public enum Script: Hashable {
        case han, latin, kana, hangul, cyrillic, arabic, thai, devanagari, greek, hebrew, other
    }

    private enum TargetFamily {
        case chinese, japanese, korean, latin, cyrillic, arabic, thai, devanagari, greek, hebrew, unknown
    }

    /// 去标点/空白/大小写（与 CueText.normalizedForCompare 兼容的同口径；RTModel 不依赖 RTPipeline）。
    public static func normalized(_ s: String) -> String {
        s.lowercased().unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.whitespacesAndNewlines.contains($0)
        }.map(String.init).joined()
    }

    /// 语言无关文本：不含任何 Unicode 字母（无汉字/拉丁/假名/谚文/西里尔等），只剩数字、标点、符号、空白。
    /// 这类文本翻译成任何目标语言都可以保持原样（如 "92."、"3:30"、"$5"）。
    public static func isLanguageNeutral(_ s: String) -> Bool {
        s.unicodeScalars.contains { CharacterSet.letters.contains($0) } == false
    }

    // MARK: - 文字分类

    public static func script(of u: UnicodeScalar) -> Script? {
        guard CharacterSet.letters.contains(u) else { return nil }
        switch u.value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0x20000...0x2A6DF, 0xF900...0xFAFF:
            return .han
        case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D:
            return .kana
        case 0xAC00...0xD7AF, 0x1100...0x11FF, 0x3130...0x318F:
            return .hangul
        case 0x0400...0x052F, 0x2DE0...0x2DFF, 0xA640...0xA69F:
            return .cyrillic
        case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F, 0x1E00...0x1EFF:
            return .latin
        case 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF:
            return .arabic
        case 0x0E00...0x0E7F:
            return .thai
        case 0x0900...0x097F:
            return .devanagari
        case 0x0370...0x03FF, 0x1F00...0x1FFF:
            return .greek
        case 0x0590...0x05FF:
            return .hebrew
        default:
            return .other
        }
    }

    public static func count(of script: Script, in text: String) -> Int {
        text.unicodeScalars.reduce(0) { $0 + (Self.script(of: $1) == script ? 1 : 0) }
    }

    public static func runs(of script: Script, in text: String) -> [String] {
        var out: [String] = []
        var cur: [UnicodeScalar] = []
        for u in text.unicodeScalars {
            if Self.script(of: u) == script {
                cur.append(u)
            } else if !cur.isEmpty {
                out.append(String(String.UnicodeScalarView(cur)))
                cur.removeAll(keepingCapacity: true)
            }
        }
        if !cur.isEmpty { out.append(String(String.UnicodeScalarView(cur))) }
        return out
    }

    private static func targetFamily(_ locale: String) -> TargetFamily {
        let l = locale.lowercased().replacingOccurrences(of: "_", with: "-")
        if l.hasPrefix("zh") || l == "cmn" || l == "yue" { return .chinese }
        if l.hasPrefix("ja") { return .japanese }
        if l.hasPrefix("ko") { return .korean }
        if ["ru", "uk", "bg", "sr", "be", "mk", "kk"].contains(where: { l == $0 || l.hasPrefix($0 + "-") }) { return .cyrillic }
        if ["ar", "fa", "ur", "ps", "sd"].contains(where: { l == $0 || l.hasPrefix($0 + "-") }) { return .arabic }
        if l.hasPrefix("th") { return .thai }
        if ["hi", "mr", "ne"].contains(where: { l == $0 || l.hasPrefix($0 + "-") }) { return .devanagari }
        if l.hasPrefix("el") { return .greek }
        if l.hasPrefix("he") || l.hasPrefix("iw") { return .hebrew }
        if ["en", "fr", "de", "es", "it", "pt", "nl", "pl", "tr", "vi", "id", "ro", "cs", "sk", "hu", "sv", "da", "fi", "no", "hr", "sl", "et", "lv", "lt"].contains(where: { l == $0 || l.hasPrefix($0 + "-") }) { return .latin }
        return .unknown
    }

    // MARK: - 目标语言文字契约

    /// 目标语言文字校验（不依赖原文）：目标文字必须出现，且不得夹杂非目标文字。
    /// 纯数字/符号返回 nil（由调用方结合原文决定是否算“有效译文”）。
    public static func languageMismatchForTarget(targetLocale: String, text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let han = count(of: .han, in: t)
        let latin = count(of: .latin, in: t)
        let digits = t.unicodeScalars.filter { (0x30...0x39).contains($0.value) }.count
        let letters = t.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count

        switch targetFamily(targetLocale) {
        case .chinese:
            // 目标中文：必须含汉字；不允许整段非中文；不允许夹杂成词的外语（保留单个拉丁字母如“维生素C”）。
            if han == 0 {
                if letters > 0 || digits == 0 { return "语言不对（目标是中文，结果不是中文）" }
                return nil
            }
            if let bad = firstUnexpectedScript(in: t, allowed: [.han], allowSingleLatin: true) {
                return "译文夹杂原文语言（\(bad)）"
            }
            return nil
        case .japanese:
            let kana = count(of: .kana, in: t)
            if han + kana == 0 {
                return "语言不对（目标是日语，结果不是日语）"
            }
            // 日语句子必须含假名（短专名如「東京」除外），防止中文原文/汉字串冒充日语译文。
            if kana == 0, t.count >= 3 {
                return "语言不对（目标是日语，结果没有假名）"
            }
            if let bad = firstUnexpectedScript(in: t, allowed: [.han, .kana], allowSingleLatin: true) {
                return "译文夹杂原文语言（\(bad)）"
            }
            return nil
        case .korean:
            let hangul = count(of: .hangul, in: t)
            if hangul == 0 { return "语言不对（目标是韩语，结果不是韩语）" }
            if let bad = firstUnexpectedScript(in: t, allowed: [.hangul], allowSingleLatin: true) {
                return "译文夹杂原文语言（\(bad)）"
            }
            return nil
        case .cyrillic:
            if count(of: .cyrillic, in: t) == 0 { return "语言不对（目标是西里尔语系，结果不是该语言）" }
            if let bad = firstUnexpectedScript(in: t, allowed: [.cyrillic], allowSingleLatin: true) {
                return "译文夹杂原文语言（\(bad)）"
            }
            return nil
        case .arabic:
            if count(of: .arabic, in: t) == 0 { return "语言不对（目标是阿拉伯语系，结果不是该语言）" }
            if let bad = firstUnexpectedScript(in: t, allowed: [.arabic], allowSingleLatin: true) {
                return "译文夹杂原文语言（\(bad)）"
            }
            return nil
        case .thai:
            if count(of: .thai, in: t) == 0 { return "语言不对（目标是泰语，结果不是泰语）" }
            if let bad = firstUnexpectedScript(in: t, allowed: [.thai], allowSingleLatin: true) {
                return "译文夹杂原文语言（\(bad)）"
            }
            return nil
        case .devanagari:
            if count(of: .devanagari, in: t) == 0 { return "语言不对（目标是印地语系，结果不是该语言）" }
            if let bad = firstUnexpectedScript(in: t, allowed: [.devanagari], allowSingleLatin: true) {
                return "译文夹杂原文语言（\(bad)）"
            }
            return nil
        case .greek:
            if count(of: .greek, in: t) == 0 { return "语言不对（目标是希腊语，结果不是希腊语）" }
            if let bad = firstUnexpectedScript(in: t, allowed: [.greek], allowSingleLatin: true) {
                return "译文夹杂原文语言（\(bad)）"
            }
            return nil
        case .hebrew:
            if count(of: .hebrew, in: t) == 0 { return "语言不对（目标是希伯来语，结果不是希伯来语）" }
            if let bad = firstUnexpectedScript(in: t, allowed: [.hebrew], allowSingleLatin: true) {
                return "译文夹杂原文语言（\(bad)）"
            }
            return nil
        case .latin:
            // 拉丁语系目标：不能出现汉字/假名/谚文/西里尔/阿拉伯等非拉丁文字；且必须真的含拉丁字母。
            if let bad = firstUnexpectedScript(in: t, allowed: [.latin], allowSingleLatin: false) {
                return "语言不对（目标是拉丁语系，结果夹杂其他文字：\(bad)）"
            }
            if latin == 0, !isLanguageNeutral(t) {
                return "语言不对（目标是拉丁语系，结果不是该语言）"
            }
            return nil
        case .unknown:
            // 未知目标语言不强行限定文字，但仍禁止把整段原文照抄当成译文（由调用方先判同文）。
            return nil
        }
    }

    private static func firstUnexpectedScript(in text: String, allowed: Set<Script>, allowSingleLatin: Bool) -> String? {
        if allowed.contains(.latin) {
            if let bad = firstRun(of: [.han, .kana, .hangul, .cyrillic, .arabic, .thai, .devanagari, .greek, .hebrew, .other], in: text) {
                return bad
            }
            return nil
        }
        for run in runs(of: .latin, in: text) {
            // 单个字母仅允许编号/型号（A 座、维生素 C、X 光）；英文一词字母 a / I 不是编号，属于原文残留
            // （2026-12-30 真实《老友记》实测 "I." 被译成 "I 是。" 曾漏过）。
            if run.count >= 2 { return run }
            if !allowSingleLatin { return run }
            let low = run.lowercased()
            // A 保留（A 座/型号），但小写 a 与 i/I 是英文实词，禁止放行。
            if low == "i" || run == "a" { return run }
        }
        if let bad = firstRun(of: [.han, .kana, .hangul, .cyrillic, .arabic, .thai, .devanagari, .greek, .hebrew, .other].filter { !allowed.contains($0) }, in: text) {
            return bad
        }
        return nil
    }

    private static func firstRun(of scripts: [Script], in text: String) -> String? {
        for sc in scripts {
            if let run = runs(of: sc, in: text).first { return run }
        }
        return nil
    }

    // MARK: - 原文语言残留校验

    private static func latinWords(in text: String) -> [String] {
        runs(of: .latin, in: text).map { $0.lowercased() }
    }

    /// 同属拉丁字母的原文→译文（如 en→fr/de/es）：检测是否把原文的成词/短语原样留在译文里。
    /// 允许 1 个专名/同源词保留，但 >=2 个原文词且占原文实词较高比例，或连续保留原文词组，判为残留。
    private static func sourceLatinLeak(source: String, target: String) -> String? {
        let srcWords = latinWords(in: source).filter { $0.count >= 3 }
        guard !srcWords.isEmpty else { return nil }
        var seen = Set<String>()
        let srcUnique = srcWords.filter { seen.insert($0).inserted }
        let tgtWords = latinWords(in: target)
        let tgtSet = Set(tgtWords)
        let preserved = srcUnique.filter { tgtSet.contains($0) }
        if !preserved.isEmpty {
            let ratio = Double(preserved.count) / Double(srcUnique.count)
            if preserved.count >= 2, ratio >= 0.4 {
                return "保留了原文词「\(preserved.prefix(2).joined(separator: " "))」"
            }
            if preserved.count == 1, srcUnique.count == 1 {
                return "保留了原文词「\(preserved[0])」"
            }
        }
        // 连续保留原文词组（bigram），即使原文词总数较多也能抓到“半句没翻”。
        let tgtContent = tgtWords.filter { $0.count >= 3 }
        if tgtContent.count >= 2 {
            let srcSet = Set(srcUnique)
            for i in 0..<(tgtContent.count - 1) {
                if srcSet.contains(tgtContent[i]), srcSet.contains(tgtContent[i + 1]) {
                    return "保留了原文词组「\(tgtContent[i]) \(tgtContent[i + 1])」"
                }
            }
        }
        return nil
    }

    // MARK: - 统一可用性契约（所有输出/回填/复核采纳共用）

    /// 返回译文语言/照抄问题说明；nil 表示通过。
    /// - 纯数字/符号且原文也为语言无关文本：合法；
    /// - 原文是自然语言而译文只有数字/符号：非法（没翻译）；
    /// - 目标语言文字不符或夹杂原文语言：非法（如英文原文的中文译文里出现英文单词/短语）。
    public static func languageViolation(source: String, target: String, targetLocale: String) -> String? {
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "译文为空" }
        if subtitleContent(t) != t { return "译文包含模型说明或识别标注" }
        if isUnsupportedTranslatorIntroduction(source: s, target: t) { return "译文包含原文没有的翻译器自述" }
        let srcNeutral = isLanguageNeutral(s)
        let tgtNeutral = isLanguageNeutral(t)
        if !s.isEmpty, normalized(t) == normalized(s) {
            if !srcNeutral { return "照抄原文" }
            return nil
        }
        if tgtNeutral {
            if srcNeutral { return nil }
            return "译文只有数字/符号，没有翻译原文"
        }
        if let why = languageMismatchForTarget(targetLocale: targetLocale, text: t) {
            return why
        }
        if targetFamily(targetLocale) == .latin,
           let leak = sourceLatinLeak(source: s, target: t) {
            return "译文夹杂原文语言（\(leak)）"
        }
        return nil
    }

    /// 译文是否可作为“不是照抄原文、且目标语言正确、不夹杂原文语言”的可用翻译。
    public static func isUsableTranslation(source: String, target: String, targetLocale: String) -> Bool {
        languageViolation(source: source, target: target, targetLocale: targetLocale) == nil
    }

    /// 退化重复检测（P0-2）：小模型在长预览/长定稿上可能陷入复读循环，或输出异常膨胀。
    /// 只拦明确的机械重复，不误杀正常短句（如 "I love you"、单独的“哈哈哈”）。
    /// 返回原因；nil 表示正常。
    public static func degenerateRepetition(source: String, target: String) -> String? {
        let norm = normalized(target)
        guard !norm.isEmpty else { return nil }
        let chars = Array(norm)
        // 1) 整句由同一片段重复 >=2 次（如“我喜欢你我喜欢你我喜欢你”）
        if chars.count >= 6 {
            for unit in 2...(chars.count / 2) where chars.count % unit == 0 {
                let repeats = chars.count / unit
                guard repeats >= 2, unit * repeats >= 6 else { continue }
                let base = Array(chars[0..<unit])
                var same = true
                for k in 1..<repeats where same {
                    if Array(chars[(k * unit)..<((k + 1) * unit)]) != base { same = false }
                }
                if same { return "整句机械重复（片段重复 \(repeats) 次）" }
            }
        }
        // 2) 连续 n-gram 重复 >=3 次：
        //    n>=2 时只要连续 3 次即拦；n==1 时要求连续 >=5 次，避免误杀“不不不”“好好好”。
        let maxN = min(12, chars.count / 3)
        if maxN >= 1 {
            for n in 1...maxN {
                let need = n == 1 ? 5 : 3
                guard chars.count >= n * need else { continue }
                var i = 0
                while i + n * need <= chars.count {
                    let unit = Array(chars[i..<(i + n)])
                    var reps = 1
                    while i + (reps + 1) * n <= chars.count,
                          Array(chars[(i + reps * n)..<(i + (reps + 1) * n)]) == unit {
                        reps += 1
                    }
                    if reps >= need {
                        return "连续片段重复（\(String(unit).prefix(16)) ×\(reps)）"
                    }
                    i += 1
                }
            }
        }
        // 3) 长度比异常：译文相对原文无理由膨胀。
        let srcN = normalized(source).count
        if srcN >= 8, chars.count > max(160, srcN * 8 + 80) {
            return "译文异常膨胀（源 \(srcN) 字，译 \(chars.count) 字）"
        }
        if chars.count > 600 { return "译文过长（\(chars.count) 字）" }
        return nil
    }
}
