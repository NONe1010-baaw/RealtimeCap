import Foundation
import NaturalLanguage

/// One reversible map per source revision. Neither translation engines nor
/// reviewers get to guess the source spelling of a detected personal name.
public struct PersonalNames: Sendable {
    public let input: String
    public let names: [String]
    public let remainder: String
    private let prefix: String
    private static let chineseTokens = Array("甲乙丙丁戊己庚辛壬癸").map { "某" + String($0) }

    /// Use neutral target-language aliases for the local Chinese model.
    /// A numbered code can be misunderstood as a number or product model.
    public func encoded(for target: String) -> String {
        guard canUseAliases(for: target) else { return input }
        return names.indices.reversed().reduce(input) { text, i in
            text.replacingOccurrences(of: prefix + String(i), with: Self.chineseTokens[i])
        }
    }
    private func canUseAliases(for target: String) -> Bool {
        !names.isEmpty && target.hasPrefix("zh") && names.count <= Self.chineseTokens.count
            && !Self.chineseTokens.contains(where: { input.contains($0) })
    }
    public var onlyNames: Bool { !names.isEmpty && TranslationText.isLanguageNeutral(remainder) }

    private final class Entry: NSObject {
        let value: PersonalNames
        init(_ value: PersonalNames) { self.value = value }
    }
    // Avoid re-running the tagger for each screen projection, verification and fallback.
    private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 128
        return cache
    }()

    public static func inSource(_ source: String) -> Self {
        if let hit = cache.object(forKey: source as NSString) { return hit.value }
        let result = Self(source: source)
        cache.setObject(Entry(result), forKey: source as NSString)
        return result
    }

    private static let titles: Set<String> = ["mr", "mrs", "ms", "miss", "dr", "prof", "sir"]
    private static let conjunction = try! NSRegularExpression(
        pattern: #"\s+(?:and|or|&)\s+"#, options: [.caseInsensitive])
    private static let introduction = try! NSRegularExpression(
        pattern: #"(?i:\b(?:my|his|her|their)\s+(?:(?:first|last|full)\s+)?name\s+is|(?:mr|mrs|ms|dr|prof)\.)\s+(\p{Lu}[\p{Ll}\p{M}]+(?:['’-]\p{Lu}[\p{Ll}\p{M}]+)?)\b"#)
    private static let addressed = try! NSRegularExpression(
        pattern: #"(?<!\p{L})(?:(?i:meet|call|ask|tell|named|called|name is|this is|it['’]s|hi|hello|hey|thanks)[, ]+|(?i:dr|mr|ms|mrs|prof)\.\s+)(\p{Lu}[\p{Ll}\p{M}]+(?:[-’']\p{Lu}[\p{Ll}\p{M}]+)?)\b"#)

    private init(source: String) {
        let ranges = Self.detect(in: source)
        // A short marker reduces local decoding time. Extend it only when
        // the source already contains that sequence, including product codes.
        var marker = "ZX"
        while source.localizedCaseInsensitiveContains(marker) { marker += "Z" }
        prefix = marker
        names = ranges.map { String(source[$0]) }
        var cursor = source.startIndex
        var masked = "", rest = ""
        for (i, range) in ranges.enumerated() {
            let before = source[cursor..<range.lowerBound]
            masked += before
            rest += before
            masked += marker + String(i)
            rest += " "
            cursor = range.upperBound
        }
        input = masked + source[cursor...]
        remainder = rest + source[cursor...]
    }

    private static func detect(in text: String) -> [Range<String.Index>] {
        let hasHan = TranslationText.count(of: .han, in: text) > 0
        let hasCapital = text.contains(where: \.isUppercase)
        guard hasHan || hasCapital || TranslationText.count(of: .kana, in: text) > 0 else { return [] }
        let tagger = NLTagger(tagSchemes: [.nameType, .lexicalClass])
        let all = text.startIndex..<text.endIndex
        tagger.string = text
        let language = NLLanguageRecognizer.dominantLanguage(for: text)
        if hasHan && TranslationText.count(of: .kana, in: text) == 0 {
            tagger.setLanguage(.simplifiedChinese, range: all)
        } else if hasCapital && (language == nil || text.count < 24) {
            // Very short Latin utterances otherwise often have no inferred language.
            tagger.setLanguage(.english, range: all)
        }
        let single = text.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        if single.first?.isUppercase == true && single.allSatisfy(\.isLetter) {
            // A bare token has no sentence context. Check it as a complete
            // utterance. An imperative can also be a surname in other contexts.
            let probe = single + "."
            tagger.string = probe
            tagger.setLanguage(.english, range: probe.startIndex..<probe.endIndex)
            guard tagger.tag(at: probe.startIndex, unit: .word, scheme: .lexicalClass).0 == .noun,
                  let r = text.range(of: single) else { return [] }
            let scores = tagger.tagHypotheses(at: probe.startIndex, unit: .word, scheme: .nameType, maximumCount: 1).0
            guard let confidence = scores[NLTag.personalName.rawValue] else { return [] }
            if single.count <= 3 && confidence < 0.67 {
                // Require independent evidence for a short ambiguous label.
                let context = "Tell " + single + " the time."
                tagger.string = context
                tagger.setLanguage(.english, range: context.startIndex..<context.endIndex)
                let start = context.index(context.startIndex, offsetBy: 5)
                guard tagger.tag(at: start, unit: .word, scheme: .nameType).0 == .personalName else { return [] }
            }
            return [r]
        }
        var ranges: [Range<String.Index>] = []
        func include(_ range: Range<String.Index>) {
            let name = String(text[range])
            guard name.count >= 2, !titles.contains(name.lowercased()),
                  !ranges.contains(where: { $0.overlaps(range) }) else { return }
            // NLTagger can join an entire coordinated list as a single person.
            // Keep the conjunction in the input so it gets translated normally.
            let separators = conjunction.matches(in: text, range: NSRange(range, in: text))
            if !separators.isEmpty {
                var cursor = range.lowerBound
                for item in separators {
                    guard let gap = Range(item.range, in: text) else { continue }
                    include(cursor..<gap.lowerBound)
                    cursor = gap.upperBound
                }
                include(cursor..<range.upperBound)
                return
            }
            ranges.append(range)
        }
        tagger.enumerateTags(in: all, unit: .word, scheme: .nameType,
                             options: [.omitPunctuation, .omitWhitespace, .joinNames]) { tag, range in
            if tag == .personalName { include(range) }
            return true
        }
        if hasCapital {
            // A title or explicit introduction disambiguates a name that
            // would be a modal verb or ordinary noun in isolation.
            for m in introduction.matches(in: text, range: NSRange(all, in: text)) {
                if let r = Range(m.range(at: 1), in: text) { include(r) }
            }
            // Re-evaluate only ambiguous calls/introductions in a short name context.
            // The grammar by itself is not a name list or permission to copy arbitrary nouns.
            let candidates = addressed.matches(in: text, range: NSRange(all, in: text))
                .compactMap { Range($0.range(at: 1), in: text) }
            for r in candidates where !ranges.contains(where: { $0.overlaps(r) }) {
                let word = String(text[r])
                let probe = word + "."
                tagger.string = probe
                tagger.setLanguage(.english, range: probe.startIndex..<probe.endIndex)
                if tagger.tag(at: probe.startIndex, unit: .word, scheme: .nameType).0 == .personalName {
                    include(r)
                }
            }
        }
        return ranges.sorted { $0.lowerBound < $1.lowerBound }
    }

    /// Reject a lost, duplicated or fabricated marker. Never guess its position.
    public func restore(_ translated: String, for target: String = "") -> String? {
        if names.isEmpty { return translated }
        var text = translated
        let aliases = canUseAliases(for: target)
        for i in names.indices.reversed() {
            let token = aliases ? Self.chineseTokens[i] : prefix + String(i)
            guard let range = text.range(of: token, options: .caseInsensitive),
                  aliases || text[range.upperBound...].first?.isNumber != true else { return nil }
            text.replaceSubrange(range, with: names[i])
        }
        if aliases, Self.chineseTokens.contains(where: { text.contains($0) }) { return nil }
        return text.localizedCaseInsensitiveContains(prefix) ? nil : text
    }

    /// Remove only the exact source names before checking the remaining language.
    /// A Latin name inside a longer word is not an occurrence.
    public func excludingNames(from target: String) -> String? {
        var text = target
        for name in names.sorted(by: { $0.count > $1.count }) {
            let latin = name.unicodeScalars.first.map { TranslationText.script(of: $0) == .latin } == true
            var start = text.startIndex
            var found = false
            while let r = text.range(of: name, range: start..<text.endIndex) {
                if !latin || (text[..<r.lowerBound].unicodeScalars.last.flatMap(TranslationText.script) != .latin
                    && text[r.upperBound...].unicodeScalars.first.flatMap(TranslationText.script) != .latin) {
                    text.replaceSubrange(r, with: " ")
                    found = true
                    break
                }
                start = r.upperBound
            }
            if !found { return nil }
        }
        return text
    }
}
