import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

// 识别侧实际支持的 locale(macOS 27 SpeechTranscriber 上限,共 45 个)
public let asrLocales: [(id: String, name: String)] = [
    ("en-US", "英语(美国)"), ("en-GB", "英语(英国)"), ("en-AU", "英语(澳洲)"),
    ("ja-JP", "日语"), ("ko-KR", "韩语"),
    ("zh-CN", "中文(简体)"), ("zh-TW", "中文(繁体)"), ("yue-CN", "粤语"),
    ("es-ES", "西班牙语"), ("fr-FR", "法语"), ("de-DE", "德语"), ("it-IT", "意大利语"),
    ("pt-BR", "葡萄牙语"), ("hi-IN", "印地语")
]

// 翻译侧支持的 21 种语言,比识别侧更宽
public let mtLanguages: [(id: String, name: String)] = [
    ("zh-Hans", "中文(简体)"), ("zh-Hant", "中文(繁体)"),
    ("en", "英语"), ("ja", "日语"), ("ko", "韩语"),
    ("es", "西班牙语"), ("fr", "法语"), ("de", "德语"), ("it", "意大利语"),
    ("pt", "葡萄牙语"), ("ru", "俄语"), ("nl", "荷兰语"), ("pl", "波兰语"),
    ("tr", "土耳其语"), ("uk", "乌克兰语"), ("vi", "越南语"), ("th", "泰语"),
    ("id", "印尼语"), ("hi", "印地语"), ("ar", "阿拉伯语")
]

public func asrLocaleName(_ id: String) -> String {
    asrLocales.first { $0.id == id }?.name ?? id
}

public func mtLocaleName(_ id: String) -> String {
    mtLanguages.first { $0.id == id }?.name ?? id
}
