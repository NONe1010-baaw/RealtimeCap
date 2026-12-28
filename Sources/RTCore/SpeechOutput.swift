import AVFoundation
import Foundation

/// 译文朗读。
///
/// 设计取舍:**接续朗读,不做「一句一响」**。
///
/// 最初是「定稿才念、新句打断旧句」。但定稿要等 1.2 秒静音判据,
/// 而字幕在识别出第一段文字时就显示出来了 —— 结果是画面早就在说话,
/// 声音却要等一秒多才开口,连续对白甚至要等到 7 秒上限才响一次,
/// 听感上就是一大段一大段的空白。
///
/// 现在改成:识别每推进一段译文就**追加**一段到播放队列,声音跟着字幕走;
/// 句子定稿时只补念尾部,不重念已经念过的部分。
/// `speak()` 保留打断语义,给试听和「严重积压后重新对齐」用。
@MainActor
public final class SpeechOutput: NSObject, ObservableObject {

    public struct VoiceOption: Identifiable, Hashable {
        public let id: String
        public let name: String
        public let language: String
        public let quality: Int          // 0 默认 / 1 增强 / 2 高级

        public var qualityLabel: String {
            switch quality {
            case 2: return "高级"
            case 1: return "增强"
            default: return "标准"
            }
        }
    }

    /// 供外部采集抗干扰 L4 读取的朗读窗口（线程安全）。
    public let activity = TTSActivityLight()
    /// C：历史标记闸门（由 PipelineCoordinator 注入共享 HistoryMarkStore 查询闭包）；
    /// 带标/同指纹已入历史的文本一律不朗读。
    public var markedTextFilter: ((String) -> Bool)?
    /// C：被历史闸门拒收未朗读的累计次数（验收/单测用）
    public private(set) var historyRejectedCount = 0
    @Published public private(set) var speaking = false {
        didSet { activity.setSpeaking(speaking) }
    }
    /// speak() 调用到真正出声的间隔。TTS 冷启动会有一次明显的初始化开销,
    /// 这个数字要落到 UI 上,用户才知道那 2 秒预算花在哪。
    @Published public private(set) var startLatencyMs: Double = 0
    @Published public private(set) var spokenCount = 0
    /// 队列里还有多少字没念出来。字幕跑得比声音快时这个数字会涨,
    /// 涨到上限说明朗读已经追不上了,继续排队只会越拖越远。
    @Published public private(set) var backlogChars = 0

    @Published public var enabled: Bool = (UserDefaults.standard.object(forKey: "speechEnabled") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "speechEnabled")
            if !enabled { stop() }
        }
    }
    @Published public var rate: Double = (UserDefaults.standard.object(forKey: "speechRate") as? Double) ?? 0.5 {
        didSet { UserDefaults.standard.set(rate, forKey: "speechRate") }
    }
    @Published public var volume: Double = (UserDefaults.standard.object(forKey: "speechVolume") as? Double) ?? 0.9 {
        didSet { UserDefaults.standard.set(volume, forKey: "speechVolume") }
    }
    /// 空字符串 = 按目标语言自动挑质量最高的音色
    @Published public var voiceID: String = UserDefaults.standard.string(forKey: "speechVoice") ?? "" {
        didSet { UserDefaults.standard.set(voiceID, forKey: "speechVoice") }
    }

    /// 积压上限(字符)。念得比说得慢时,队列一旦超过这个长度,
    /// 内容已经落后画面十万八千里,再补也是过时信息 —— 直接丢掉新来的片段。
    /// 48 字约合 10 秒语音,这是「还跟得上画面」的上限。
    private static let maxBacklogChars = 48

    private let synth = AVSpeechSynthesizer()
    private var speakAt: Date?
    private var lastText = ""
    private var lastSpokeAt = Date.distantPast

    /// 每条 utterance 的归属世代。`stop()` 之后旧条目的取消回调会迟到,
    /// 若只按身份判断会把新一代的播放状态一起清掉。
    private struct Inflight {
        let gen: Int
        let chars: Int
    }
    private var inflight: [ObjectIdentifier: Inflight] = [:]
    private var started: Set<ObjectIdentifier> = []
    private var gen = 0

    public override init() {
        super.init()
        synth.delegate = self
        // 预热:第一次 speak() 会加载语音包,几十到几百毫秒。
        // 用一句极短的空内容提前把引擎叫醒,避免第一句字幕明显迟到。
        synth.speak(AVSpeechUtterance(string: " "))
    }

    // MARK: 播报

    /// 打断式朗读:清空队列,从这句重新开始。试听、重新对齐时用。
    public func speak(_ text: String, targetLocale: String, force: Bool = false,
                      historyMarked: Bool = false) {
        guard enabled || force else { return }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if historyMarked || markedTextFilter?(t) == true {
            historyRejectedCount += 1
            Log.write("history-gate: 拒收已标记句 [SpeechOutput.speak] [\(String(t.prefix(24)))]")
            return
        }

        // 识别器偶尔会把同一句重复提交,2 秒内的完全相同内容不重复念
        if t == lastText && Date().timeIntervalSince(lastSpokeAt) < 2.0 { return }

        flush()
        speakAt = Date()
        lastText = t
        lastSpokeAt = Date()
        spokenCount += 1
        enqueue(t, targetLocale: targetLocale, trackStartLatency: true)
    }

    /// 接续朗读:把这段词接到正在念的句子后面,不打断。
    ///
    /// 这是「边说边念」的主通道 —— 字幕每往前推一段就调一次,
    /// 声音因此能和字幕基本同步,而不是攒到整句定稿才响。
    public func append(_ text: String, targetLocale: String, historyMarked: Bool = false) {
        guard enabled else { return }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if historyMarked || markedTextFilter?(t) == true {
            historyRejectedCount += 1
            Log.write("history-gate: 拒收已标记句 [SpeechOutput.append] [\(String(t.prefix(24)))]")
            return
        }

        if backlogChars + t.count > Self.maxBacklogChars {
            Log.write("speech: 积压 \(backlogChars) 字,丢弃 \(t.count) 字片段")
            return
        }

        lastText = t
        lastSpokeAt = Date()
        spokenCount += 1
        enqueue(t, targetLocale: targetLocale, trackStartLatency: false)
    }

    public func preview(targetLocale: String) {
        lastText = ""
        speak("你好,这是当前音色的试听。", targetLocale: targetLocale, force: true)
    }

    public func stop() {
        flush()
    }

    // MARK: 内部

    private func enqueue(_ t: String, targetLocale: String, trackStartLatency: Bool) {
        let u = AVSpeechUtterance(string: t)
        u.voice = resolvedVoice(targetLocale: targetLocale)
        u.rate = Float(rate)
        u.volume = Float(volume)
        u.pitchMultiplier = 1.0
        u.preUtteranceDelay = 0
        u.postUtteranceDelay = 0

        let key = ObjectIdentifier(u)
        inflight[key] = Inflight(gen: gen, chars: t.count)
        backlogChars += t.count
        if trackStartLatency { speakAt = Date() }
        synth.speak(u)
    }

    /// 清空队列并换代。迟到的 didCancel 会因为世代号不同而被忽略。
    private func flush() {
        if synth.isSpeaking || !inflight.isEmpty {
            synth.stopSpeaking(at: .immediate)
        }
        gen += 1
        inflight.removeAll()
        started.removeAll()
        backlogChars = 0
        speaking = false
    }
}

// MARK: - 音色

extension SpeechOutput {

    public static func bcp47(for targetLocale: String) -> String {
        switch targetLocale {
        case "zh-Hans": return "zh-CN"
        case "zh-Hant": return "zh-TW"
        case "en": return "en-US"
        case "ja": return "ja-JP"
        case "ko": return "ko-KR"
        case "es": return "es-ES"
        case "fr": return "fr-FR"
        case "de": return "de-DE"
        case "it": return "it-IT"
        case "pt": return "pt-BR"
        case "ru": return "ru-RU"
        case "nl": return "nl-NL"
        case "pl": return "pl-PL"
        case "tr": return "tr-TR"
        case "uk": return "uk-UA"
        case "vi": return "vi-VN"
        case "th": return "th-TH"
        case "id": return "id-ID"
        case "hi": return "hi-IN"
        case "ar": return "ar-SA"
        default: return targetLocale
        }
    }

    public static func voices(for targetLocale: String) -> [VoiceOption] {
        let lang = bcp47(for: targetLocale)
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == lang }
            .map { VoiceOption(id: $0.identifier, name: $0.name,
                               language: $0.language, quality: $0.quality.rawValue) }
            .sorted { ($0.quality, $0.name) > ($1.quality, $1.name) }
    }

    private func resolvedVoice(targetLocale: String) -> AVSpeechSynthesisVoice? {
        if !voiceID.isEmpty, let v = AVSpeechSynthesisVoice(identifier: voiceID) {
            return v
        }
        let lang = Self.bcp47(for: targetLocale)
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == lang }
        if let best = candidates.max(by: { $0.quality.rawValue < $1.quality.rawValue }) {
            return best
        }
        return AVSpeechSynthesisVoice(language: lang)
    }
}

// MARK: - 播放状态回调

extension SpeechOutput: AVSpeechSynthesizerDelegate {

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in
            let key = ObjectIdentifier(utterance)
            guard let info = self.inflight[key], info.gen == self.gen else { return }
            // `speaking` 只能由「真的开始出声」来点亮:
            // 入队时 inflight 就已经有值,但那时还一个字都没念出来。
            self.started.insert(key)
            self.speaking = true
            if let t0 = self.speakAt {
                self.startLatencyMs = Date().timeIntervalSince(t0) * 1000
                self.speakAt = nil
            }
        }
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.done(utterance)
        }
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.done(utterance)
        }
    }

    private func done(_ utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        guard let info = inflight[key], info.gen == gen else { return }
        inflight[key] = nil
        started.remove(key)
        backlogChars = max(0, backlogChars - info.chars)
        if started.isEmpty { speaking = false }
    }
}
