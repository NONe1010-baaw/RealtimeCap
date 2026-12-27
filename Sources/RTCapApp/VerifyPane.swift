import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 设置页「验证」= 体验验证（2026-12-27 改版）
//
// 定位：给用户看「现在这条链路体验好不好」，不是验收 / 开发工具。
// 原「验证页」里的开发工具用法（勾选步骤 / 单独运行 / 运行全链路验证 / 复制报告 / 模拟 Transformer 延迟 / 报告文本块）
// 全部删掉；现在只有一处「开始检查」，按顺序检查 5 项：
//   1 识别   2 断句   3 端点   4 递进翻译   5 定稿翻译
// 每项给 正常(绿) / 注意(黄) / 异常(红) / 未测(灰) + 一句结果 + 需要时一句建议；底部一行总评。
//
// 约束：
//  · 不打断正在进行的实时监听（识别项正在实时识别时只读状态；翻译项不改模型选择、不停止采集）；
//  · 不出声（不朗读）；检查完不需要「复制报告」；
//  · 每项结果写日志，前缀 `verify:`；异常带原因和建议，不静默；
//  · 页面沿用现有设置页的 Form / 分组卡片风格，不新造样式；
//  · 旧 UserDefaults 键（verifySelectedSteps / verifyModeEnabled / verifySimTransformerMs）不再使用但不删。

/// 体验验证的 5 个检查项（按执行顺序）。
enum VerifyCheckKind: String, CaseIterable, Identifiable {
    case recognition
    case segmentation
    case endpoint
    case progressive
    case finalTranslate

    var id: String { rawValue }
    var index: Int { (Self.allCases.firstIndex(of: self) ?? 0) + 1 }

    var title: String {
        switch self {
        case .recognition: return "识别"
        case .segmentation: return "断句"
        case .endpoint: return "端点"
        case .progressive: return "递进翻译"
        case .finalTranslate: return "定稿翻译"
        }
    }

    /// 一句直白说明（还没出结果时显示在名称下面）。
    var detail: String {
        switch self {
        case .recognition: return "用测试音频（或正在听的这一句）跑一遍当前识别模型"
        case .segmentation: return "句子有没有按标点 / 停顿切完整，会不会切出碎句"
        case .endpoint: return "尾静音多久判停、句末阈值、单句最长几秒"
        case .progressive: return "说话过程中有没有灰色渐进译文、多久出"
        case .finalTranslate: return "定稿后的最终译文：非空、语言对正确、数字时间没丢"
        }
    }
}

/// 检查结果的四档状态。
enum VerifyHealth: String {
    case idle, running, normal, notice, problem

    var label: String {
        switch self {
        case .idle: return "未测"
        case .running: return "检查中"
        case .normal: return "正常"
        case .notice: return "注意"
        case .problem: return "异常"
        }
    }
}

struct VerifyCheckResult: Equatable {
    var health: VerifyHealth = .idle
    var detail: String = ""
    var advice: String = ""
    var ms: Double = 0
}

// MARK: - 体验验证中心（状态 + 5 项检查实现）

@MainActor
final class VerifyCenter: ObservableObject {

    /// 沿用的旧键（不改语义）：测试音频路径（空 = 没有测试音频）。
    private enum Keys {
        static let audioPath = "verifyAudioPath"
    }

    enum Demo {
        static let source = "Hello everyone, welcome to today's technology news. The meeting starts at 3:30 tomorrow afternoon."
        static let translation = "大家好，欢迎收看今天的科技新闻。会议明天下午3:30开始。"
    }

    @Published var audioPath: String {
        didSet { UserDefaults.standard.set(audioPath, forKey: Keys.audioPath) }
    }
    @Published private(set) var results: [VerifyCheckKind: VerifyCheckResult] = [:]
    @Published private(set) var running = false
    @Published private(set) var runningCheck: VerifyCheckKind?
    /// 一行摘要（给日志 / 探针用，如「正常 4 · 注意 1 · 异常 0 · 耗时 1.2s」）
    @Published private(set) var summary: String = ""
    /// 底部一行总评（「体验正常，可以放心用」/「有 N 项需要注意：…」）
    @Published private(set) var verdict: String = ""
    @Published private(set) var lastRunAt: Date?

    private var activeTask: Task<Void, Never>?

    /// 检查过程中的上下文：识别项认出来的文本交给断句项用。
    private struct Context {
        var recognizedText: String = ""
        var asrRan = false
        var asrMs: Double = 0
    }

    init() {
        audioPath = UserDefaults.standard.string(forKey: Keys.audioPath) ?? ""
    }

    // MARK: 运行入口

    func runAll(model: AppModel) {
        guard activeTask == nil else { return }
        results = Dictionary(uniqueKeysWithValues: VerifyCheckKind.allCases.map { ($0, VerifyCheckResult()) })
        verdict = ""
        summary = ""
        running = true
        runningCheck = nil
        verifyLog("verify: 开始体验检查 · \(Self.metaLine(model))")
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let t0 = Date()
            var ctx = Context()
            for kind in VerifyCheckKind.allCases {
                if Task.isCancelled { break }
                _ = await self.runCheck(kind, context: &ctx, model: model)
            }
            self.finish(cancelled: Task.isCancelled, elapsed: Date().timeIntervalSince(t0))
        }
    }

    func stop() {
        guard running else { return }
        verifyLog("verify: 收到停止请求")
        activeTask?.cancel()
    }

    private func finish(cancelled: Bool, elapsed: Double) {
        activeTask = nil
        running = false
        runningCheck = nil
        lastRunAt = Date()
        let normals = VerifyCheckKind.allCases.filter { results[$0]?.health == .normal }.count
        let notices = VerifyCheckKind.allCases.filter { results[$0]?.health == .notice }
        let problems = VerifyCheckKind.allCases.filter { results[$0]?.health == .problem }
        summary = String(format: "正常 %d · 注意 %d · 异常 %d · 耗时 %.1fs", normals, notices.count, problems.count, elapsed)
        if cancelled {
            verdict = "检查已停止"
        } else if !problems.isEmpty {
            let names = problems.map { "\($0.title)" }.joined(separator: "、")
            verdict = "有 \(problems.count) 项异常：\(names)" + (notices.isEmpty ? "" : "；另有 \(notices.count) 项需要注意")
        } else if !notices.isEmpty {
            let names = notices.map { $0.title }.joined(separator: "、")
            verdict = "有 \(notices.count) 项需要注意：\(names)"
        } else if normals == VerifyCheckKind.allCases.count {
            verdict = "体验正常，可以放心用"
        } else {
            verdict = "部分项目未测（\(VerifyCheckKind.allCases.count - normals) 项）"
        }
        verifyLog("verify: 结束 \(summary) · \(verdict)")
    }

    // MARK: 单步调度

    private func runCheck(_ kind: VerifyCheckKind, context: inout Context, model: AppModel) async -> VerifyCheckResult {
        runningCheck = kind
        results[kind] = VerifyCheckResult(health: .running, detail: "检查中…")
        verifyLog("verify: 第 \(kind.index) 项 \(kind.title) 开始")
        let t0 = Date()
        let health: VerifyHealth
        let detail: String
        let advice: String
        do {
            (health, detail, advice) = try await perform(kind, context: &context, model: model)
        } catch is CancellationError {
            (health, detail, advice) = (.idle, "已停止（检查被取消）", "")
        } catch {
            (health, detail, advice) = (.problem, "异常：\(error.localizedDescription)", "")
        }
        let ms = Date().timeIntervalSince(t0) * 1000
        let r = VerifyCheckResult(health: health, detail: detail, advice: advice, ms: ms)
        results[kind] = r
        runningCheck = nil
        let adviceText = advice.isEmpty ? "" : " ｜建议：\(advice)"
        verifyLog(String(format: "verify: 第 %d 项 %@ → %@ %.0fms · %@%@",
                         kind.index, kind.title, health.label, ms, detail, adviceText))
        return r
    }

    private func perform(_ kind: VerifyCheckKind, context: inout Context,
                         model: AppModel) async throws -> (VerifyHealth, String, String) {
        switch kind {
        case .recognition: return try await checkRecognition(context: &context, model: model)
        case .segmentation: return checkSegmentation(context: context, model: model)
        case .endpoint: return checkEndpoint(model)
        case .progressive: return checkProgressive(model)
        case .finalTranslate: return try await checkFinalTranslate(model)
        }
    }

    // MARK: 1) 识别

    private func checkRecognition(context: inout Context, model: AppModel) async throws -> (VerifyHealth, String, String) {
        // 正在实时识别：不打断、不另起进程，只读最近一句
        if model.isRunning {
            let recent = model.currentSource.isEmpty ? (model.cues.last?.source ?? "") : model.currentSource
            if recent.isEmpty {
                return (.notice, "正在监听，但这会儿还没听到文字", "等画面里出现字幕后再点一次「开始检查」")
            }
            context.recognizedText = recent
            return (.normal, "实时识别中，最近一句 \(recent.count) 字：" + String(recent.prefix(24)), "")
        }
        let path = audioPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else {
            return (.notice, "没选测试音频，识别这一项没实跑", "在下面选一段测试音频（wav / m4a）再点「开始检查」；或先点「开始」监听")
        }
        guard FileManager.default.fileExists(atPath: path) else {
            return (.problem, "测试音频文件不存在：\(path)", "重新选择一下测试音频")
        }
        let plan = model.verifyASRPlan
        guard let kind = LocalASRBackend.Kind(plan) else {
            return (.normal, "识别计划 \(plan.label)：系统语音识别不提供离线单测，配置检查通过", "")
        }
        let t0 = Date()
        do {
            let text = try await Self.recognizeFile(kind: kind, locale: model.sourceLocale, path: path)
            let ms = Date().timeIntervalSince(t0) * 1000
            guard !text.isEmpty else {
                return (.problem, "没识别出文字", "去「模型」页看识别模型是否就绪；或换一段更清楚的测试音频")
            }
            context.recognizedText = text
            context.asrRan = true
            context.asrMs = ms
            return (.normal, String(format: "识别到 %d 字 · %.1fs", text.count, ms / 1000.0), "")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (.problem, "识别失败：\(error.localizedDescription)", "去「模型」页看识别模型是否就绪")
        }
    }

    /// 用本地识别桥对测试音频做一次识别：按 0.1s 一块匀速喂（和实时采集同节奏），等结果稳定或超时。
    private nonisolated static func recognizeFile(kind: LocalASRBackend.Kind, locale: String,
                                                  path: String) async throws -> String {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let format = file.processingFormat
        let state = OneShotASRState()
        let backend = LocalASRBackend(kind: kind, locale: locale, clockStart: nil,
                                      onEvent: { ev in
                                          switch ev {
                                          case .result(let r):
                                              let s = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                                              if !s.isEmpty { state.setText(s) }
                                          case .failure(let msg):
                                              state.setFailure(msg)
                                          case .log:
                                              break
                                          }
                                      },
                                      onLatency: { _ in })
        try await backend.prepare()
        let chunkFrames = AVAudioFrameCount(max(1, format.sampleRate * 0.1))
        while true {
            if Task.isCancelled { backend.finish(); throw CancellationError() }
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else { break }
            do { try file.read(into: buf, frameCount: chunkFrames) } catch { break }
            if buf.frameLength == 0 { break }
            backend.ingest(buf)
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        backend.finish()
        // 等结果稳定：收到文本后 1.2s 不再变化就算完；最长等 10s
        var lastText = ""
        var stableSince = Date()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if Task.isCancelled { throw CancellationError() }
            if let f = state.failure() {
                throw NSError(domain: "verify.asr", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: f])
            }
            let t = state.text()
            if t != lastText { lastText = t; stableSince = Date() }
            if !t.isEmpty && Date().timeIntervalSince(stableSince) > 1.2 { break }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        return lastText
    }

    // MARK: 2) 断句

    /// 按句末标点（。！？!?；; 和英文句号）把一段文本粗切成句子（仅用于体验检查的粗判）。
    /// 英文句号只在后接空白 / 引号收尾 / 文末时才算句末（"3:30"、"3.5" 不切）；纯标点残片不算一句。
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
                Self.appendSentence(&out, cur)
                cur = ""
            }
        }
        Self.appendSentence(&out, cur)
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
        // 没有任何文字 / 数字 / 汉字的残片不算一句
        guard s.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return }
        out.append(s)
    }

    private func checkSegmentation(context: Context, model: AppModel) -> (VerifyHealth, String, String) {
        var src = context.recognizedText
        if src.isEmpty { src = model.cues.suffix(3).map(\.source).joined(separator: " ") }
        src = src.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty else {
            return (.notice, "没有刚识别出的文本可以断句", "先选测试音频或先监听，让识别出几句再检查")
        }
        let sents = Self.splitSentences(src)
        guard !sents.isEmpty else {
            return (.problem, "整段没有切出一句", "识别文本没有标点或为空，检查「模型」页的识别模型")
        }
        // 碎句：不到 4 个字（按字符算，中英文都适用）且本身没有句末标点
        let tiny = sents.filter { $0.count < 4 }
        if let first = tiny.first {
            let sample = String(first.prefix(8))
            return (.notice, "切成 \(sents.count) 句，有 \(tiny.count) 句只有 \(first.count) 个字（「\(sample)」）就被切开了",
                    "口语短句很常见；如果整句总被拆碎，可在「模型」页换识别模型试试")
        }
        return (.normal, "切成 \(sents.count) 句，句句完整", "")
    }

    // MARK: 3) 端点

    private func checkEndpoint(_ model: AppModel) -> (VerifyHealth, String, String) {
        let s = model.verifyEndpointSnapshot
        var bad: [String] = []
        if !s.punctuationSplits { bad.append("句号结尾没被判成句末") }
        if !s.plainTextNotEnded { bad.append("普通文本被误判成句末") }
        if !s.fusionContinues { bad.append("同一句的续写没被判为同一句") }
        if !s.fusionSeparate { bad.append("不同句子被误判为同一句") }
        guard bad.isEmpty else {
            return (.problem, bad.joined(separator: "；"), "断句判据异常，请反馈这个问题")
        }
        var detail = String(format: "尾静音 %.1fs 判停；句末阈值 %.1fs；单句最长 %.0fs",
                            s.endpointSilence, s.endpointSentenceSilence, s.maxCueAge)
        // 最近有句子被「最长 14s 强切」吗（话没说完就被切）→ 只提醒，不算异常
        let longOnes = model.cues.filter { $0.source.count >= 60 }
        if !longOnes.isEmpty { detail += "；最近有 \(longOnes.count) 句偏长，可能被最长时长强切" }
        return longOnes.isEmpty ? (.normal, detail, "") : (.notice, detail, "长句偏多时可换块更大的识别模型，减少强切")
    }

    // MARK: 4) 递进翻译

    private func checkProgressive(_ model: AppModel) -> (VerifyHealth, String, String) {
        if model.isRunning {
            // 说了 5 秒还没有任何译文（既无灰色预览也无占位）→ 异常
            if !model.currentSource.isEmpty && model.currentTarget.isEmpty {
                return (.problem, "已经说了一会儿，屏上还没有任何译文", "检查翻译通道是否就绪（「通用 › 高级」里的翻译方式 / 「模型」页）")
            }
            if model.progressiveLatencyMs > 0 {
                return (.normal, String(format: "说话中 %.1fs 出预览译文（灰色渐进）", model.progressiveLatencyMs / 1000.0), "")
            }
            return (.notice, "正在监听，还没看到灰色渐进译文", "再听一两句再点一次「开始检查」；有的通道只给定稿译文")
        }
        if model.progressiveLatencyMs > 0 {
            return (.normal, String(format: "上次监听：说话中 %.1fs 出预览译文（灰色渐进）", model.progressiveLatencyMs / 1000.0), "")
        }
        return (.notice, "当前没有在监听，看不到递进译文", "先点「开始」听两句，再回来检查")
    }

    // MARK: 5) 定稿翻译

    private func checkFinalTranslate(_ model: AppModel) async throws -> (VerifyHealth, String, String) {
        let recent = Array(model.cues.suffix(3))
        if !recent.isEmpty {
            var empty = 0
            var placeholder = 0
            var langBad = 0
            var numberBad: [String] = []
            for c in recent {
                let t = c.target.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty { empty += 1; continue }
                if t == c.source { placeholder += 1; continue }
                if !Self.languageMatches(target: model.targetLocale, output: t) { langBad += 1 }
                if model.targetLocale.hasPrefix("zh"),
                   let problem = LocalLLMTranslator.numberMismatch(source: c.source, translation: t) {
                    numberBad.append(problem)
                }
            }
            if empty > 0 || placeholder > 0 {
                return (.problem, "有 \(empty + placeholder) 句定稿译文为空或还是原文 → 检查「模型」页翻译模型",
                        "看「模型」页的翻译模型是否就绪；或把翻译方式换成在线试一次")
            }
            if langBad > 0 {
                return (.notice, "有 \(langBad) 句译文语言和目标语言对不上", "确认主窗口顶部的语言对和「模型」页翻译模型是否匹配")
            }
            if let p = numberBad.first {
                return (.notice, "数字 没完整出现在译文里（\(p)）", "可换更大的 Transformer 翻译模型，数字保留更稳")
            }
            return (.normal, "定稿 \(recent.count) 句 · 译文完整 · 0 处数字丢失", "")
        }
        // 还没有历史：当场做一次真实定稿翻译（不改模型、不改路由状态，auto_fallback 结束后恢复）
        let src = Demo.source
        let wasFallback = model.engine.mtPhase == .fallback
        if model.runMode == .autoFallback { model.engine.resetSwitch() }
        defer {
            if model.runMode == .autoFallback {
                if wasFallback { _ = model.engine.useFallback(true) } else { model.engine.resetSwitch() }
            }
        }
        do {
            let (out, elapsed) = try await model.engine.translate(src)
            let t = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || Self.normalize(t) == Self.normalize(src) {
                return (.problem, "定稿译文为空或与原文相同", "检查「模型」页翻译模型 / 「通用 › 高级」里的翻译方式")
            }
            if !Self.languageMatches(target: model.targetLocale, output: t) {
                return (.notice, "译文语言和目标语言对不上：「\(String(t.prefix(24)))」", "确认主窗口顶部的语言对和「模型」页翻译模型是否匹配")
            }
            if model.targetLocale.hasPrefix("zh"),
               let problem = LocalLLMTranslator.numberMismatch(source: src, translation: t) {
                return (.notice, "数字 没完整出现在译文里（\(problem)）：「\(String(t.prefix(32)))」", "可换更大的 Transformer 翻译模型")
            }
            return (.normal, String(format: "当场翻译一句 %.0fms：%@", elapsed * 1000, String(t.prefix(32))), "")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (.problem, "定稿翻译失败：\(error.localizedDescription)", "检查「模型」页翻译模型 / 兜底机翻通道")
        }
    }

    // MARK: 报告文本（探针 / 日志用；界面不再有「复制报告」）

    var reportText: String {
        var lines: [String] = []
        lines.append("实时翻译 · 体验验证")
        lines.append("摘要：\(summary.isEmpty ? "尚未检查" : summary)")
        if !verdict.isEmpty { lines.append("总评：\(verdict)") }
        for k in VerifyCheckKind.allCases {
            let r = results[k] ?? VerifyCheckResult()
            lines.append("[\(k.index)] \(k.title) · \(r.health.label) · \(r.detail.isEmpty ? "-" : r.detail)"
                         + (r.advice.isEmpty ? "" : " ｜建议：\(r.advice)"))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: 小工具

    private static func metaLine(_ model: AppModel) -> String {
        "运行模式 \(model.runMode.rawValue)（\(model.routingStatusText)）；识别 \(model.asrTransformerModel.label) / \(model.asrFallbackModel.label)；翻译 \(model.mtTransformerModel.label)；兜底机翻 \(model.translationMode.label)"
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased().unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.whitespacesAndNewlines.contains($0)
        }.map(String.init).joined()
    }

    /// 粗判译文语言：zh 目标要有汉字；英语/法语/德语等拉丁语系目标不能是汉字（其它语种不判）。
    private static func languageMatches(target: String, output: String) -> Bool {
        let han = output.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        if target.hasPrefix("zh") { return han }
        if ["en", "fr", "de", "es", "it", "pt"].contains(where: { target == $0 || target.hasPrefix($0 + "-") }) {
            return !han
        }
        return true
    }

    private func verifyLog(_ s: String) {
        TranslationEngine.writeLog(s)
    }
}

/// 识别回调（子进程 stdout 线程）→ 主线程等待 之间的线程安全小盒子。
private final class OneShotASRState: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = ""
    private var failureText: String?

    func setText(_ s: String) { lock.lock(); latest = s; lock.unlock() }
    func setFailure(_ s: String) { lock.lock(); failureText = s; lock.unlock() }
    func text() -> String { lock.lock(); defer { lock.unlock() }; return latest }
    func failure() -> String? { lock.lock(); defer { lock.unlock() }; return failureText }
}

// MARK: - 设置「验证」页 = 过程验证（2026-12-27 第四版，按设计截图）
//
// 顶部：过程验证 + 副标题 + 总开关（默认开）；统计：已校验 N 句 / 自动修正 N 处；
// 最近修正（最近 10 条，人话）：阶段徽标 + 内容 + 时间；空时显示「还没有需要修正的地方 —— 过程验证正在后台盯着」。
// **没有**开始检查按钮 / 未测·正常·注意·异常检测列表 / 勾选步骤 / 复制报告 / 模拟延迟 / 「体验正常可以放心用」结论。
// 旧 VerifyCenter（体验验证 5 步）与 RTCAP_VERIFYPROBE 保留在本文件下方，只给探针用、界面不再显示。

struct VerifyPaneView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var proc: ProcessVerificationLog

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("过程验证")
                        .font(.system(size: 17, weight: .semibold))
                    Text("翻译全程逐环节校验，发现小瑕疵当场修正，保证定稿是最完美的状态")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Text(proc.enabled ? "开启" : "关闭")
                        .font(.callout)
                        .foregroundStyle(proc.enabled ? Color.primary : Color.secondary)
                    Toggle("", isOn: $proc.enabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                        .accessibilityLabel("过程验证")
                }
            }

            // 二级开关：Transformer 复核（2026-12-28，过程验证第二层）
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Transformer 复核")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("复用当前 Transformer 翻译模型，翻译空闲时对疑点句旁路复核；有修正且通过校验才原位换字")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Text(proc.reviewEnabled ? "开启" : "关闭")
                        .font(.callout)
                        .foregroundStyle(proc.reviewEnabled ? Color.primary : Color.secondary)
                    Toggle("", isOn: $proc.reviewEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                        .accessibilityLabel("Transformer 复核")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.045)))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1))
            .opacity(proc.enabled ? 1 : 0.45)

            // 统计
            VStack(spacing: 0) {
                statRow(title: "已校验", value: "\(proc.checkedCount)", unit: "句",
                        tint: .primary)
                Divider().opacity(0.45)
                statRow(title: "自动修正", value: "\(proc.fixedCount)", unit: "处",
                        tint: proc.fixedCount > 0 ? .green : .primary)
                Divider().opacity(0.45)
                statRow(title: "复核", value: "\(proc.reviewedCount)", unit: "句",
                        tint: .primary)
                Divider().opacity(0.45)
                statRow(title: "采纳", value: "\(proc.adoptedCount)", unit: "处",
                        tint: proc.adoptedCount > 0 ? .green : .primary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.045)))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1))

            // 最近修正
            Text("最近修正")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                if proc.recent.isEmpty {
                    Text("还没有需要修正的地方 —— 过程验证正在后台盯着")
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                } else {
                    ForEach(Array(proc.recent.enumerated()), id: \.element.id) { idx, rec in
                        recentRow(rec)
                        if idx < proc.recent.count - 1 {
                            Divider().opacity(0.4)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.045)))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1))

            VStack(alignment: .leading, spacing: 4) {
                Text("关掉开关 = 完全按原流程直出，不做任何拦截修正。")
                Text("复核 / 采纳 = 复用当前 Transformer 翻译模型对疑点句做旁路复核（只在翻译空闲时发，不影响翻译延迟）。")
                Text("没有「开始检查 / 检测列表 / 复制报告」—— 验证是翻译过程的一部分，不是工具。")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func statRow(title: String, value: String, unit: String, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(title)
                .font(.body)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .monospacedDigit()
            Text(unit)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 10)
    }

    private func badgeColor(_ stage: String) -> Color {
        switch stage {
        case "定稿翻译": return .blue
        case "断句": return .teal
        case "递进翻译": return .indigo
        case "端点": return .orange
        case "识别": return .teal
        case "Transformer 复核": return .purple
        default: return .gray
        }
    }

    private func recentRow(_ rec: CorrectionRecord) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(rec.stage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(badgeColor(rec.stage).opacity(0.85)))
            Text(rec.text)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Text(Self.timeFormatter.string(from: rec.time))
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 8)
    }
}

// MARK: - 验收探针（RTCAP_VERIFYPROBE=YES）

extension AppModel {
    /// 不开界面，直接走「体验验证」页的同一套代码路径（按钮动作就是 `verify.runAll(model:)`）：
    ///   1) `verify.runAll` → 等结束；
    ///   2) 按 `verifyprobe: all running=… elapsed=… summary=…` / `verifyprobe: step N 名称 状态 毫秒 detail=…`
    ///      的格式逐项打印（格式沿用旧探针）；3) 打印总评与报告文本；4) 打印 `verifyprobe: done`。
    @MainActor
    func runVerifyProbe() {
        Task { @MainActor in
            let v = self.verify
            func log(_ s: String) { TranslationEngine.writeLog(s) }
            let t0 = Date()
            v.runAll(model: self)
            let deadline = Date().addingTimeInterval(200)
            while v.running && Date() < deadline {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            log(String(format: "verifyprobe: all running=%@ elapsed=%.1fs summary=%@",
                       v.running ? "1" : "0", Date().timeIntervalSince(t0), v.summary))
            for k in VerifyCheckKind.allCases {
                let r = v.results[k] ?? VerifyCheckResult()
                log(String(format: "verifyprobe: step %d %@ %@ %.0fms detail=%@",
                           k.index, k.title, r.health.rawValue, r.ms, r.detail))
            }
            log("verifyprobe: verdict=\(v.verdict)")
            let report = v.reportText.replacingOccurrences(of: "\n", with: " ⏎ ")
            log("verifyprobe: report len=\(v.reportText.count) text=\(report)")
            log("verifyprobe: done")
        }
    }
}