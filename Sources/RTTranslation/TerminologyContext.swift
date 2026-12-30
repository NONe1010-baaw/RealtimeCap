import Foundation

/// P2-7 术语/人名一致性：从最近已定稿的源句与当前源句提取专有名词，生成有界的「专有名词参考」上下文。
///
/// 根因修复：此前只有最近 2 条原文+译文整段塞进 prompt，专有名词没有独立强调，
/// 0.8B 初译与 4B 复核容易各自换译名（如 Maddie 在草稿/复核间变来变去）。
/// 现在把专名表放在上下文最前（避免被 360 字截断），翻译与复核共用同一份参考。
public enum TerminologyContext {

    /// 上下文总预算与 `LocalLLMTranslator.systemPromptWithContext` / `reviewUserMessage` 的截断上限一致。
    public static let defaultLimit = 360
    public static let maxGlossaryNames = 8

    private static let stopwords: Set<String> = [
        // 句首常见词（不是专名）
        "the", "this", "that", "these", "those", "there", "here", "what", "when", "where", "why", "how",
        "who", "whom", "whose", "which", "i", "you", "he", "she", "it", "we", "they", "me", "him", "her",
        "us", "them", "my", "your", "his", "its", "our", "their", "a", "an", "and", "but", "or", "so",
        "if", "then", "than", "because", "as", "of", "to", "in", "on", "at", "for", "from", "with",
        "by", "about", "into", "over", "after", "before", "now", "recently", "today", "tomorrow",
        "yesterday", "some", "any", "all", "every", "each", "many", "most", "more", "much", "few",
        "no", "not", "yes", "well", "oh", "ok", "okay", "just", "also", "even", "still", "only",
        "have", "has", "had", "do", "does", "did", "can", "could", "would", "should", "will", "shall",
        "may", "might", "must", "be", "is", "are", "was", "were", "been", "being", "let", "lets",
        "check", "look", "see", "take", "make", "get", "go", "come", "think", "know", "say", "said",
        "all", "right", "alright", "explosion", "laughs", "clang", "music", "applause",
    ]

    private static let acronymStopwords: Set<String> = ["OK", "TV", "US", "UK", "IT", "AM", "PM", "I", "A"]

    private static func cleanToken(_ raw: String) -> String {
        var t = raw
        // 去掉英文所有格后缀：Maddie's → Maddie
        for suffix in ["'s", "’s", "'S", "’S"] where t.hasSuffix(suffix) {
            t = String(t.dropLast(suffix.count))
        }
        // 去掉尾部连字符（如 "well-known" 不在此拆分，保留原 token）
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "'’"))
    }

    /// 提取候选专有名词（人名、地名、机构名、缩写等），按出现顺序去重，最多 8 个。
    /// 规则保持保守：句首普通词只在该词有所有格 `'s` 或全大写时保留；
    /// 句中大写词（非句首）保留；全大写缩写保留（排除 OK/TV 等高频普通缩写）。
    public static func properNouns(in text: String) -> [String] {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return [] }
        let ns = s as NSString
        guard let re = try? NSRegularExpression(pattern: #"[A-Za-z][A-Za-z0-9'’\-]*"#) else { return [] }
        let matches = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
        struct Token { let raw: String; let clean: String; let start: Bool }
        var tokens: [Token] = []
        let punctuation = CharacterSet(charactersIn: ".!?\n")
        let openers = CharacterSet(charactersIn: "\"'“”‘’([{（【")
        for m in matches {
            let raw = ns.substring(with: m.range)
            let clean = cleanToken(raw)
            guard clean.count >= 2 else { continue }
            var idx = m.range.location - 1
            var sentenceStart = true
            while idx >= 0 {
                let ch = ns.substring(with: NSRange(location: idx, length: 1))
                if ch.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) || openers.contains($0) }) {
                    idx -= 1
                    continue
                }
                if let scalar = ch.unicodeScalars.first, punctuation.contains(scalar) { sentenceStart = true }
                else { sentenceStart = false }
                break
            }
            tokens.append(Token(raw: raw, clean: clean, start: sentenceStart))
        }
        // 先收集句中大写词 / 全大写缩写 / 句首所有格或全大写词，作为“确定专名”；
        // 其他句首大写词仅当在别处以句中大写形式出现时才加入（避免 Recently/Explosion 这类普通句首词）。
        var midSentenceNames = Set<String>()
        for t in tokens where !t.start {
            let low = t.clean.lowercased()
            guard !stopwords.contains(low) else { continue }
            if let first = t.clean.unicodeScalars.first, CharacterSet.uppercaseLetters.contains(first) {
                midSentenceNames.insert(low)
            }
        }
        var out: [String] = []
        var seen = Set<String>()
        for t in tokens {
            let low = t.clean.lowercased()
            guard !seen.contains(low) else { continue }
            guard !stopwords.contains(low) else { continue }
            // 纯小写词不是专名（除非是缩写，如 "iPhone" 这种中间大写另行处理）
            guard let first = t.clean.unicodeScalars.first, CharacterSet.uppercaseLetters.contains(first) else { continue }
            let allCaps = t.clean.uppercased() == t.clean && t.clean.count >= 2
            let hasPossessive = t.raw.hasSuffix("'s") || t.raw.hasSuffix("’s") || t.raw.hasSuffix("'S") || t.raw.hasSuffix("’S")
            if allCaps {
                guard !acronymStopwords.contains(t.clean) else { continue }
            } else if t.start {
                guard hasPossessive || midSentenceNames.contains(low) else { continue }
            }
            seen.insert(low)
            out.append(t.clean)
            if out.count >= maxGlossaryNames { break }
        }
        return out
    }

    /// 生成带专名表的上下文：专名表放最前，保证 360 字截断不会把专名表截掉。
    /// 没有任何专名时保持原始上下文，兼容已有提示词格式与旧测试。
    private static func glossaryLine(names: [String]) -> String {
        "专有名词参考（这些名字要译成纯中文，例如人名 Maddie 写成 麦迪、Tom 写成 汤姆，不能保留英文原词或括注英文；同一专名前后译法一致；上下文已有译法必须沿用）：" + names.joined(separator: "、")
    }

    /// 仅生成专名参考（不含前句原文/译文）：供复核使用，避免 4B 复核把上下文里的旧译文当成当前句输出。
    /// 没有专名时返回空串（复核不需要上下文）。
    public static func glossaryContext(recentSources: [String], currentSource: String,
                                       limit: Int = defaultLimit) -> String {
        let bound = max(80, limit)
        let names = properNouns(in: (recentSources + [currentSource]).joined(separator: " "))
        guard !names.isEmpty else { return "" }
        return String(glossaryLine(names: names).prefix(bound))
    }

    public static func context(base: String, recentSources: [String], currentSource: String,
                               limit: Int = defaultLimit) -> String {
        let bound = max(80, limit)
        let baseTrim = String(base.prefix(bound))
        let names = properNouns(in: (recentSources + [currentSource]).joined(separator: " "))
        guard !names.isEmpty else { return baseTrim }
        let glossary = glossaryLine(names: names)
        if baseTrim.isEmpty { return String(glossary.prefix(bound)) }
        let sep = "\n"
        let remaining = bound - glossary.count - sep.count
        if remaining > 0 {
            return glossary + sep + String(baseTrim.prefix(remaining))
        }
        return String(glossary.prefix(bound))
    }
}
