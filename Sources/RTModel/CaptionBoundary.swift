import Foundation

/// Shared word and punctuation boundaries for live rows and long translation requests.
/// The recognizer is still the sole owner of audio ranges and history commits.
public enum CaptionBoundary {
    private static let titles: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "rev", "gen", "capt", "vs", "fig"
    ]
    private static let connectors: Set<String> = [
        "and", "but", "because", "so", "when", "while", "although", "unless", "which", "whereas"
    ]
    private static let closers = "\"'”’」』】）》)]"
    private static let ends = ".!?。！？；;"

    private static func internalPeriod(_ text: String, at i: String.Index) -> Bool {
        let left = text[..<i]
        if left.last == "." { return true }
        let word = left.reversed().prefix { $0.isLetter || $0 == "." }.reversed()
        let token = String(word)
        if titles.contains(token.lowercased()) { return true }
        if token.contains("."), token.split(separator: ".").allSatisfy({ $0.count == 1 }) { return true }
        let next = text[text.index(after: i)...].first(where: { !$0.isWhitespace })
        if token.lowercased() == "no", next?.isNumber == true { return true }
        return token.count == 1 && token.first?.isUppercase == true && next?.isUppercase == true
    }

    /// Return the first confirmed reading break, or the best boundary within
    /// a hard model budget. Short questions and answers may be separate turns.
    public static func cut(_ text: String, limit: Int, confirmed: Int? = nil,
                           turn: String.Index? = nil) -> String.Index? {
        let reading = confirmed != nil
        var width = 0, offset = 0
        var word: String.Index?, clause: String.Index?, sentence: String.Index?
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            let after = text.index(after: i)
            if i == turn, i > text.startIndex { return i }
            let cost = reading && !ch.isASCII ? 2 : 1
            if width + cost > max(1, limit) {
                if ch.isWhitespace, sentence == nil, clause == nil,
                   i > text.startIndex, text[text.index(before: i)] != "." { return i }
                return sentence ?? clause ?? word ?? (i == text.startIndex ? after : i)
            }
            width += cost
            offset += 1
            let eligible = confirmed.map { offset - 1 <= $0 } ?? true
            if ch.isWhitespace, i > text.startIndex {
                let next = text[after...]
                let token = next.prefix(while: \.isLetter).lowercased()
                if reading && (ch.isNewline || next.hasPrefix("— ") || next.hasPrefix("- ")) { return i }
                if width >= limit / 2, connectors.contains(token) { clause = i }
                // Prefer to keep a title or initial attached to its name.
                let prev = text.index(before: i)
                if text[prev] != "." || !internalPeriod(text, at: prev) { word = i }
            }
            if ends.contains(ch) && !(ch == "." && internalPeriod(text, at: i)) {
                var end = after
                while end < text.endIndex && (closers.contains(text[end]) || "?!？！".contains(text[end])) {
                    end = text.index(after: end)
                }
                let hasNext = end < text.endIndex && (!ch.isASCII || text[end].isWhitespace)
                    && !text[end...].allSatisfy(\.isWhitespace)
                // Interior stops already followed by a new sentence are stronger
                // evidence than a provisional period at the end of a decode.
                let startsSentence = !ch.isASCII || ch == "?" || ch == "!"
                    || text[end...].first(where: { !$0.isWhitespace })?.isUppercase == true
                if hasNext, eligible || startsSentence, width + text.distance(from: after, to: end) <= limit {
                    if reading { return end }
                    if width >= limit / 3 { sentence = end }
                }
            } else if ",，、:：".contains(ch), after < text.endIndex,
                      !ch.isASCII || text[after].isWhitespace {
                if width >= limit / 2 { clause = after }
                if reading && eligible && width >= min(32, limit * 2 / 3) { return after }
            }
            i = after
        }
        return nil
    }
}
