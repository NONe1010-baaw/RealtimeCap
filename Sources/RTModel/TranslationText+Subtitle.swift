import Foundation

extension TranslationText {
    // 某些模型会回答「你是谁」并复述系统角色。仅检查译文里的自我介绍，
    // 结合原文判断，不能在无原文的 clean 阶段删除真实对白或单独留下「你好」。
    private static let translatorIntroduction = try! NSRegularExpression(
        pattern: #"(?i)(?:^|[。！？.!?，,、：:\n])\s*(?:(?:你们好|大家好|您好|你好|嗨|hello|hi)[\s,，!！.。]*)?(?:我\s*是\s*(?:一个|一個|一款|一名|您的|你的)?\s*(?:(?:实时|實時|即時|即时|智能|AI)\s*)?(?:字幕\s*)?翻[译譯](?:器|机|機|机器人|機器人)(?=$|[\s\p{P}])|I(?:\s+am|['’]m)\s+(?:(?:a|an|the|your)\s+)?(?:real[- ]?time\s+)?(?:subtitle\s+)?translator\b)"#)
    // 原文只提到「翻译器」（如 Are you a translator?）不足以支持第一人称自述。
    private static let translatorInSource = try! NSRegularExpression(
        pattern: #"(?ix)我\s*(?:就)?是[^。！？，\n]{0,16}(?:翻[译譯]|口[译譯]|[译譯][员員])|\bI(?:\s+am|['’]m|\s+work\s+as)\s+(?!(?:not|no)\b)(?:[\p{L}-]+\s+){0,6}(?:translator|interpreter)\b|翻訳|通訳|\b(?:traducteur|traductrice|traductor[a]?|traduttore|traduttrice|tradutor[a]?|übersetzer(?:in)?)\b|번역|통역|переводчик"#)

    static func isUnsupportedTranslatorIntroduction(source: String, target: String) -> Bool {
        guard translatorIntroduction.firstMatch(in: target, range: NSRange(target.startIndex..., in: target)) != nil else {
            return false
        }
        return translatorInSource.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) == nil
    }

    // 识别故障由 ASR 事件上报。旧模型附加的推测性标签不能作为故障证据。
    private static let diagnostic = try! NSRegularExpression(
        pattern: #"(?i)[（(\[【]\s*(?:疑似(?:语音)?识别(?:有误|错(?:误)?)|(?:possible|suspected)\s+(?:ASR|recognition)\s+error)\s*[）)\]】]"#)

    // 只匹配句首的模型回复格式，普通对白里的“我不知道”“我建议你”等不触发。
    private static let commentary = try! NSRegularExpression(pattern:
        #"(?:^|(?<=[。！？.!?\n]))\s*(?:"# + [
            #"我是(?:一个)?(?:提示词|翻译)助手|作为(?:一个|一名)?\s*(?:AI|人工智能|语言模型|翻译助手)"#,
            #"as an? (?:AI|language model)\b|I(?: am|'m) (?:a|an) (?:prompt assistant|AI assistant)\b"#,
            #"根据(?:您|你)(?:所)?提供的(?:规则|指令|提示词)|(?:翻译结果|译文)如下|以下是.{0,24}的翻译"#,
            #"(?:这句话|这个句子|这段话|该句|原文|这段文字).{0,36}(?:是英[语文]的开头|没有完整的(?:句子|中文翻译)|无法.{0,8}翻译|在原文中是断开的|开头，通常表示)"#,
            #"请(?:您)?(?:提供|补充)(?:更完整的|更多的?|完整的)(?:上下文|原文|句子|文本)|由于没有提供完整的对话上下文"#,
            #"我(?:无法|不能)(?:为您|为你)?提供.{0,8}翻译|(?:the translation is|here(?:'s| is) the translation)\b|please provide (?:more context|the (?:full|complete) sentence)"#,
        ].joined(separator: "|") + ")", options: .caseInsensitive)

    /// 只交付对白。能分离说明时保留前面的译文，没有正文时沿用已有待译/重试流程。
    public static func subtitleContent(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        let range = NSRange(text.startIndex..., in: text)
        if let match = commentary.firstMatch(in: text, range: range), let tail = Range(match.range, in: text) {
            text = String(text[..<tail.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard text.contains(where: { "（([【".contains($0) }) else { return text }
        return diagnostic.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
