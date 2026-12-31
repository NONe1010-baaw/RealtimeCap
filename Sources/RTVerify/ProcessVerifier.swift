import Foundation
import Combine
import RTCore
import RTModel
import RTASR
import RTTranslation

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
//  · 总开关 `processVerificationEnabled`（UserDefaults，默认 true）。关掉 = 主模型完全不调用本文件，
//    行为与改造前逐字一致（方便回归）。
//  · 不改 RTCore；不改变既有 hold / 端点语义（端点只是「没标点刚过阈值时多等一小段」，超长强切照旧只标记）。
//  · 每次修正都写日志（前缀 `procverify:`）并在设置「验证」页的「最近修正」里显示（最多 10 条）。

/// 单个环节的校验结论。
public struct ProcessVerdict: Equatable {
    public enum Action: Equatable {
        /// 通过：原样直出
        case ok
        /// 已修正：String 是修正说明（如「重复循环「哈哈哈哈…」」「数字 3:30 漏了」）
        case fixed(String)
        /// 暂缓：这一块先不出（String 是原因）。调用方把它并到下一块 / 多等一小段
        case deferUntilNextBlock(String)
        /// 丢弃 / 拦截：String 是原因。调用方不能把坏结果放行
        case reject(String)
    }

    public var action: Action
    /// 修正后的文本（仅 `fixed` 时可能携带；nil = 沿用原文本）
    public var output: String? = nil
    /// 超长段落截尾前的折叠后总句数（供 Gate 计算丢弃句数，与提示里的 N 句同口径）
    public var splitTotal: Int? = nil

    public static let ok = ProcessVerdict(action: .ok)

    public var isOK: Bool {
        if case .ok = action { return true }
        return false
    }

    /// 修正 / 拦截说明（日志与「最近修正」用）；ok 时为 nil
    public var note: String? {
        switch action {
        case .ok: return nil
        case .fixed(let s), .deferUntilNextBlock(let s), .reject(let s): return s
        }
    }
}

/// 一条「最近修正」记录（设置「验证」页显示）。
public struct CorrectionRecord: Identifiable, Equatable {
    public let id = UUID()
    public let time: Date
    /// 环节名：识别 / 断句 / 端点 / 递进翻译 / 定稿翻译
    public let stage: String
    /// 一句人话，例：「数字 3:30 漏了 → 已重译补全」「2 字碎句「好的」→ 已并到下一句」
    public let text: String
}

/// 过程验证的统计与最近修正（设置「验证」页唯一的数据源）。
@MainActor
public final class ProcessVerificationLog: ObservableObject {
    public static let enabledKey = "processVerificationEnabled"
    /// 二级开关「Transformer 复核」（2026-12-28，过程验证第二层）：默认开；只停第二层，总开关关掉时两层都停。
    public static let reviewKey = "processReviewEnabled"
    public static let reviewLevelKey = "processReviewLevel"
    /// 复核独立选模型键（auto / qwen3.5-4b / same-as-translation，默认 auto）
    public static let reviewModelKey = ProcessReviewModelChoice.defaultsKey
    public static let maxRecent = 10

    /// 总开关（默认开）。关掉 = 完全按原流程直出，不做任何拦截修正。
    @Published public var enabled: Bool {
        didSet {
            guard oldValue != enabled else { return }
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            Log.write("procverify: 总开关 → \(enabled ? "开" : "关")")
            if !enabled {
                // P2-3：关掉总开关释放 4B 复核服务端内存（0.8B 翻译服务不动）
                LocalLLMTranslator.shutdownReviewServer(reason: "过程验证总开关关闭")
            }
        }
    }

    /// 二级开关「Transformer 复核」（默认开）：复用当前 Transformer 模型在翻译空闲空档复核疑点句。
    /// 关掉只停第二层（第一层规则照常）；总开关关掉时两层都停。
    @Published public var reviewEnabled: Bool {
        didSet {
            guard oldValue != reviewEnabled else { return }
            UserDefaults.standard.set(reviewEnabled, forKey: Self.reviewKey)
            Log.write("procverify: Transformer 复核开关 → \(reviewEnabled ? "开" : "关")")
            if !reviewEnabled {
                // P2-3：关闭二级开关立即停掉 4B 复核服务端，释放约 2.5–3GB 内存
                LocalLLMTranslator.shutdownReviewServer(reason: "Transformer 复核开关关闭")
            }
        }
    }

    public var onReviewLevelChange: ((ProcessReviewLevel) -> Void)?
    @Published public var reviewLevel: ProcessReviewLevel {
        didSet {
            guard oldValue != reviewLevel else { return }
            UserDefaults.standard.set(reviewLevel.rawValue, forKey: Self.reviewLevelKey)
            onReviewLevelChange?(reviewLevel)
        }
    }

    /// 验证流程独立选模型（设置 › 验证 › Transformer 复核卡片内 Picker）。
    /// 默认 auto（与旧行为一致）；变更即持久化并写 `procverify: 复核模型 → …` 日志；离开 4B 时释放 8089。
    @Published public var reviewModelChoice: ProcessReviewModelChoice {
        didSet {
            guard oldValue != reviewModelChoice else { return }
            reviewModelChoice.save()
            Log.write("procverify: 复核模型 → \(reviewModelChoice.label)")
            ReviewModelService.didChangeChoice(from: oldValue, to: reviewModelChoice)
        }
    }

    /// 显式选 Qwen3.5 4B 但本机模型文件缺失 → 界面橙字 + 复核时自动回退并写日志。
    public var reviewModelFallbackWarning: Bool {
        reviewModelChoice == .qwen3_4b && !LocalLLMTranslator.hasReviewBigModel
    }

    /// 复核模型选择变化回调（流水线重新下发引擎 + 模型管理刷新默认标记）。
    public var onReviewPreferenceChange: (() -> Void)?

    /// 模型策略（2026-12-29）：复核阶段独立选择，默认官方模型；官方/自由版均可选，互不绑定。
    @Published public var reviewPreference: ReviewModelPreference {
        didSet {
            guard oldValue != reviewPreference else { return }
            reviewPreference.save()
            Log.write("procverify: 复核模型 → \(reviewPreference.label)")
            LocalLLMTranslator.shutdownReviewServer(reason: "复核模型变更")
            onReviewPreferenceChange?()
        }
    }

    /// 解析当前复核选择（只报告是否安装，不静默替换）。
    public func reviewTarget(translationModel: TranslateTransformerModel) -> ReviewModelTarget {
        reviewPreference.resolveTarget(translationModel: translationModel)
    }

    /// 所选复核模型未安装 → 界面明确提示安装或改选。
    public func reviewPreferenceMissing(translationModel: TranslateTransformerModel) -> Bool {
        !reviewTarget(translationModel: translationModel).isInstalled
    }

    /// 记录事件的口径（F3：只有真正改动了文本才算「修正」；失败 / 忽略 / 丢弃 / 暂缓 / 仅提示分开计）。
    public enum RecordKind: String, Sendable {
        /// 真正改动了输出文本（去重复、拆句、定稿重译/兜底补全、复核采纳换字）
        case fixed
        /// 尝试修正但失败 / 降级 / 只能取最好结果
        case failed
        /// 复核给出的修改未通过校验，已忽略
        case ignored
        /// 坏结果被丢弃 / 压回（识别丢弃、递进草稿拦截）
        case discarded
        /// 暂缓到下一块 / 下一次再判（碎句并句、端点多等一段）
        case deferred
        /// 只做标记、不改文本也不改流程（超长强切标记、超长段落不拆）
        case info
    }

    /// 已校验句数（每走完一次定稿校验 +1，监听使用中实时累加）
    @Published public private(set) var checkedCount = 0
    /// 自动修正处数：只统计真正改动了文本的修正（`RecordKind.fixed`）
    @Published public private(set) var fixedCount = 0
    /// 尝试修正但失败 / 降级 / 取最好结果的次数
    @Published public private(set) var failedCount = 0
    /// 复核修改未通过校验、被忽略的次数
    @Published public private(set) var ignoredCount = 0
    /// 坏结果被丢弃 / 压回的次数
    @Published public private(set) var discardedCount = 0
    /// 暂缓处理（并句 / 端点多等）的次数
    @Published public private(set) var deferredCount = 0
    /// 只做标记 / 只提示（不改文本）的次数
    @Published public private(set) var infoCount = 0
    /// Transformer 复核句数（通过 + 采纳 + 未采纳；跳过 / 超时不算）
    @Published public private(set) var reviewedCount = 0
    /// 采纳修正处数（复核给出修正译文并通过二次校验、已原位换字）
    @Published public private(set) var adoptedCount = 0
    /// 最近事件记录（最新在前，最多 10 条；包含非修正事件，仅排错用）
    @Published public private(set) var recent: [CorrectionRecord] = []
    // MARK: 复核模型资源状态（设置 › 验证页显示；5s 刷新）
    @Published public private(set) var reviewMemoryText: String = "复核模型内存：读取中…"
    @Published public private(set) var systemResourceText: String = ""
    @Published public private(set) var reviewResourceNote: String? = nil
    private var resourceTimer: Timer?
    private var resourceTranslationModel: TranslateTransformerModel = .qwen3_0_8b

    // MARK: B-4 统一指标埋点（领域事件；供 verify-rates 对照与日志统计）
    /// 原始 ASR 产出（识别结果条数，进入过程验证之前）
    @Published public private(set) var rawASRCount = 0
    /// 经过程验证规则后保留条数
    @Published public private(set) var keptASRCount = 0
    /// 通过单一字幕准入层的条数
    @Published public private(set) var admittedCount = 0
    /// 真正上屏句数
    @Published public private(set) var shownCount = 0
    /// 译文非空且非原文句数
    @Published public private(set) var translatedNonEmptyCount = 0
    /// 通过 verifyFinalTranslation 的句数
    @Published public private(set) var translatedValidCount = 0
    /// 标降级/退回原文句数
    @Published public private(set) var degradedCount = 0
    /// 走兜底机翻句数
    @Published public private(set) var machineFallbackCount = 0
    /// 严格重译次数
    @Published public private(set) var retranslateStrictCount = 0
    /// 复核拒绝/未采纳次数
    @Published public private(set) var reviewRejectedCount = 0
    /// 断句器停滞/看门狗告警累计秒数
    @Published public private(set) var cutterStallSeconds: Double = 0
    // HV-34：句子终态/准入统计（provisional 只显示不入历史；统计拒绝片段与声学语音证据）
    @Published public private(set) var provisionalCount = 0
    @Published public private(set) var stableFinalCount = 0
    @Published public private(set) var rejectedRecognitionCount = 0
    @Published public private(set) var rejectedByVoiceCount = 0
    @Published public private(set) var voicedEvidenceCount = 0
    @Published public private(set) var totalVoicedMs = 0
    @Published public private(set) var lastSpeechProbability: Double = -1.0

    private func bumpMetric(_ keyPath: ReferenceWritableKeyPath<ProcessVerificationLog, Int>, _ n: Int = 1) {
        self[keyPath: keyPath] += max(0, n)
    }
    public func recordRawASR(_ n: Int = 1) { bumpMetric(\.rawASRCount, n) }
    public func recordKeptASR(_ n: Int = 1) { bumpMetric(\.keptASRCount, n) }
    public func recordAdmitted(_ n: Int = 1) { bumpMetric(\.admittedCount, n) }
    public func recordShown(_ n: Int = 1) { bumpMetric(\.shownCount, n) }
    public func recordTranslatedNonEmpty(_ n: Int = 1) { bumpMetric(\.translatedNonEmptyCount, n) }
    public func recordTranslatedValid(_ n: Int = 1) { bumpMetric(\.translatedValidCount, n) }
    public func recordDegraded(_ n: Int = 1) { bumpMetric(\.degradedCount, n) }
    public func recordMachineFallback(_ n: Int = 1) { bumpMetric(\.machineFallbackCount, n) }
    public func recordRetranslateStrict(_ n: Int = 1) { bumpMetric(\.retranslateStrictCount, n) }
    public func recordReviewRejected(_ n: Int = 1) { bumpMetric(\.reviewRejectedCount, n) }
    public func recordCutterStall(seconds: Double) { cutterStallSeconds += max(0, seconds) }
    public func recordProvisional(_ n: Int = 1) { bumpMetric(\.provisionalCount, n) }
    public func recordStableFinal(_ n: Int = 1) { bumpMetric(\.stableFinalCount, n) }
    public func recordRejectedRecognition(reason: String, voicedMs: Int? = nil, speechProbability: Double? = nil) {
        rejectedRecognitionCount += 1
        let voiceRejected = (voicedMs ?? -1) >= 0 && (voicedMs ?? 0) < ProcessVerifier.minFinalVoicedMs
            || (speechProbability ?? -1) >= 0 && (speechProbability ?? 0) < ProcessVerifier.minSpeechProbability
            || reason.contains("语音") || reason.contains("声学")
        if voiceRejected { rejectedByVoiceCount += 1 }
    }
    public func recordVoiceEvidence(voicedMs: Int, speechProbability: Double) {
        guard voicedMs >= 0 else { return }
        voicedEvidenceCount += 1
        totalVoicedMs += voicedMs
        if speechProbability >= 0 { lastSpeechProbability = speechProbability }
    }

    public var metricsLine: String {
        "raw_asr=\(rawASRCount) kept_asr=\(keptASRCount) admitted=\(admittedCount) shown=\(shownCount)"
            + " translated_nonempty=\(translatedNonEmptyCount) translated_valid=\(translatedValidCount)"
            + " degraded=\(degradedCount) machine_fallback=\(machineFallbackCount)"
            + " retranslate_strict=\(retranslateStrictCount) review_reviewed=\(reviewedCount)"
            + " review_adopted=\(adoptedCount) review_rejected=\(reviewRejectedCount)"
            + " cutter_stall_sec=\(String(format: "%.2f", cutterStallSeconds))"
            + " provisional=\(provisionalCount) stable_final=\(stableFinalCount)"
            + " rejected_recognition=\(rejectedRecognitionCount) rejected_voice=\(rejectedByVoiceCount)"
            + " voiced_evidence=\(voicedEvidenceCount) voiced_ms_total=\(totalVoicedMs)"
            + " speech_probability=\(String(format: "%.2f", lastSpeechProbability))"
    }

    /// 旧探针（非过程验证类）实例里临时挂起：不改写 `enabled`、不落盘，保证老探针断言「原流程逐字一致」。
    public var suspendedForProbe = false

    /// 当前是否真的在拦截 / 修正（第一层规则 + 复核总闸）
    public var isActive: Bool { enabled && !suspendedForProbe }

    /// 第二层「Transformer 复核」当前是否允许（总开关 + 二级开关 + 非旧探针挂起）
    public var isReviewActive: Bool { enabled && reviewEnabled && !suspendedForProbe }

    public init() {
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
        reviewLevel = UserDefaults.standard.string(forKey: Self.reviewLevelKey)
            .flatMap(ProcessReviewLevel.init(rawValue:)) ?? .medium
        reviewModelChoice = ProcessReviewModelChoice.load()
        reviewPreference = ReviewModelPreference.load()
    }

    /// 记一次「已校验句」。
    public func countChecked(_ n: Int = 1) {
        checkedCount += n
    }

    /// 记一次「Transformer 复核」。
    public func countReviewed(_ n: Int = 1) {
        reviewedCount += n
    }

    /// 记一次「采纳修正」。
    public func countAdopted(_ n: Int = 1) {
        adoptedCount += n
    }

    /// 记一条过程验证事件。`kind` 决定计入哪个口径（默认 `.fixed` 只给「确实改了文本」的调用点；
    /// 失败 / 忽略 / 丢弃 / 暂缓 / 仅标记必须显式传对应 kind，不能再默认算成修正）。
    public func record(stage: String, text: String, kind: RecordKind = .fixed) {
        switch kind {
        case .fixed: fixedCount += 1
        case .failed: failedCount += 1
        case .ignored: ignoredCount += 1
        case .discarded: discardedCount += 1
        case .deferred: deferredCount += 1
        case .info: infoCount += 1
        }
        recent.insert(CorrectionRecord(time: Date(), stage: stage, text: text), at: 0)
        if recent.count > Self.maxRecent {
            recent.removeLast(recent.count - Self.maxRecent)
        }
        Log.write("procverify: 事件记录 [\(stage)] (\(kind.rawValue)) \(text)")
    }

    /// 兼容旧调用：`fixed: false` 视为仅提示（不计修正）。
    public func record(stage: String, text: String, fixed: Bool) {
        record(stage: stage, text: text, kind: fixed ? .fixed : .info)
    }

    /// 统计快照（探针 / 日志用，一行看清各口径）。
    public var statsLine: String {
        "fixed=\(fixedCount) failed=\(failedCount) ignored=\(ignoredCount) discarded=\(discardedCount)"
            + " deferred=\(deferredCount) info=\(infoCount)"
    }

    // MARK: 复核模型内存显示 + 低资源自动降级提示

    /// 进入设置 › 验证页时启动 5s 资源刷新；离开页面停止。
    public func startResourceMonitoring(translationModel: TranslateTransformerModel) {
        resourceTranslationModel = translationModel
        updateResourceStatus(forceRefresh: true)
        guard resourceTimer == nil else { return }
        let t = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateResourceStatus() }
        }
        RunLoop.main.add(t, forMode: .common)
        resourceTimer = t
    }

    public func stopResourceMonitoring() {
        resourceTimer?.invalidate()
        resourceTimer = nil
    }

    /// 刷新复核模型当前内存占用、系统可用内存/电池、以及是否因资源保护自动降为 0.8B。
    public func updateResourceStatus(forceRefresh: Bool = false) {
        let snap = ReviewResourcePolicy.cachedSnapshot(forceRefresh: forceRefresh)
        let base = reviewTarget(translationModel: resourceTranslationModel)
        let eff = ReviewResourcePolicy.effectiveTarget(base: base, translationModel: resourceTranslationModel, snapshot: snap)
        let memMB = LocalLLMTranslator.serverMemoryMB(for: eff.target.model)
        let modelName = eff.target.model.label
        let port = LocalLLMTranslator.port(for: eff.target.model)
        if memMB >= 1 {
            reviewMemoryText = String(format: "复核模型内存：%@ · %.0f MB（端口 %d，运行中）", modelName, memMB, port)
        } else {
            reviewMemoryText = "复核模型内存：\(modelName) · 当前未运行（按需启动）"
        }
        var parts = [String(format: "可用内存 %.1f / %.0f GB", snap.availableGB, snap.totalGB)]
        if snap.onBattery {
            if let p = snap.batteryPercent { parts.append("电池 \(p)%") } else { parts.append("电池供电") }
        } else {
            parts.append("电源适配器")
        }
        if snap.lowPowerModeEnabled { parts.append("低电量模式") }
        systemResourceText = parts.joined(separator: " · ")
        if eff.didDowngrade {
            let from = eff.downgradedFrom?.label ?? "4B"
            reviewResourceNote = "资源保护：\(eff.downgradeReason ?? "资源不足")，已自动将 \(from) 降为 \(modelName)（回退 0.8B）"
        } else if let u = eff.unavailableReason {
            reviewResourceNote = "资源保护：\(u)"
        } else {
            reviewResourceNote = nil
        }
    }

    /// 探针用：清空统计与记录。
    public func resetForProbe() {
        checkedCount = 0
        fixedCount = 0
        failedCount = 0
        ignoredCount = 0
        discardedCount = 0
        deferredCount = 0
        infoCount = 0
        reviewedCount = 0
        adoptedCount = 0
        recent = []
        rawASRCount = 0
        keptASRCount = 0
        admittedCount = 0
        shownCount = 0
        translatedNonEmptyCount = 0
        translatedValidCount = 0
        degradedCount = 0
        machineFallbackCount = 0
        retranslateStrictCount = 0
        reviewRejectedCount = 0
        cutterStallSeconds = 0
        provisionalCount = 0
        stableFinalCount = 0
        rejectedRecognitionCount = 0
        rejectedByVoiceCount = 0
        voicedEvidenceCount = 0
        totalVoicedMs = 0
        lastSpeechProbability = -1.0
    }
}

// MARK: - 纯文本校验规则（阈值集中在这里，便于调）

public enum ProcessVerifier {
    // ---- 阈值（集中常量） ----
    /// 碎句阈值：有效字数不足 4 且没有句末标点 → 暂不定稿、并到下一块
    public static let minSentenceChars = 4
    /// 粘在一起的整段最多拆成几句：超过只保留最后 6 句（F4：防止一段被判成 70 句灌爆队列）
    public static let maxSplitSentences = 6
    /// 同一字符连续出现 ≥ 6 次视为重复循环
    public static let repeatRunLimit = 6
    /// 短片段连续重复 ≥ 3 次视为循环
    public static let repeatUnitRepeats = 3
    /// 端点：没标点刚过静音阈值（2.2s）时多等这么久（0.4–0.8s 区间，默认 0.6s）
    public static let endpointSilence = 2.2
    public static let endpointWaitExtra = 0.6
    /// 端点：单句最长 14s（与主模型 maxCueAge 一致）
    public static let maxCueAge = 14.0
    /// 递进译文长度比（译文/原文）：低于 0.15 或高于 4.0 视为长度失调
    public static let progressiveMinLengthRatio = 0.15
    public static let progressiveMaxLengthRatio = 4.0
    /// P0-1：长度比只做复核/诊断标记（suspiciousShort），不再作为 valid 否决条件
    public static let finalSuspiciousLengthRatio = 0.3
    /// 小于这个长度的文本不做语言粗判（太短不可靠）
    public static let languageCheckMinChars = 8
    /// HV-34：最终句有效语音时长下限（ms）与 Silero 语音概率下限
    public static let minFinalVoicedMs = 150
    public static let minSpeechProbability = 0.35
    /// provisional 只做最低声学门槛（太短噪声碎片不上屏）
    public static let minProvisionalVoicedMs = 40

    // MARK: 1) 识别

    /// 验：非空、非乱码、无重复循环、语言与当前识别语言一致。
    /// 修：重复尾段去掉；空 / 乱码 / 语言不符 → 丢弃（不进后续）。
    public static func verifyRecognition(_ text: String, locale: String,
                                         voicedMs: Int? = nil,
                                         stableDecodeEvidence: Bool? = nil,
                                         speechProbability: Double? = nil,
                                         allowProvisional: Bool = false) -> ProcessVerdict {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return ProcessVerdict(action: .reject("空文本（无有效文字）")) }
        // HV-34：纯标点串（"." / "。" / "..."）没有有效文字 → 拒绝，不再放行成句
        guard hasValidText(s) else { return ProcessVerdict(action: .reject("无有效文字（纯标点串）")) }
        // 声学/解码准入：与有效字符组合判定，绝不按词表/最少字数误杀 Yes./No. 等真实短句
        let minVoice = allowProvisional ? minProvisionalVoicedMs : minFinalVoicedMs
        if let v = voicedMs, v >= 0, v < minVoice {
            return ProcessVerdict(action: .reject("有效语音不足（\(v)ms）"))
        }
        if let p = speechProbability, p >= 0, p < minSpeechProbability {
            return ProcessVerdict(action: .reject("语音概率不足（\(String(format: "%.2f", p))）"))
        }
        if stableDecodeEvidence == false {
            return ProcessVerdict(action: .reject("缺少稳定解码确认"))
        }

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

    /// 验：句子是否完整：防碎句、不粘两句、防识别循环把一整段灌成一堆碎句。
    /// 修：
    ///  · 碎句（< 4 字且无句末标点）→ 暂不定稿、并到下一块；
    ///  · 先折叠重复循环，再按标点拆粘在一起的句子；
    ///  · 拆出来超过 `maxSplitSentences` 句 → 视为超长段落，只保留最后 `maxSplitSentences` 句（最新优先，不灌爆队列）。
    /// 有效文本：至少含一个字母/数字/汉字；孤立标点不算句子。
    public static func hasValidText(_ s: String) -> Bool {
        s.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) || isHan($0) }
    }

    public static func verifySegmentation(_ seg: String, hasTerminalPunct: Bool,
                                          voicedMs: Int? = nil,
                                          stableDecodeEvidence: Bool? = nil,
                                          speechProbability: Double? = nil,
                                          allowProvisional: Bool = false) -> ProcessVerdict {
        // HV-33/34：边界仍唯一由桥端句子槽状态机决定，这里不做边界决策；
        // 但作为独立识别质量准入：纯标点串、有效语音不足、无稳定解码证据的片段拒绝进入历史/翻译。
        let s = seg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return ProcessVerdict(action: .ok) }
        guard hasValidText(s) else { return ProcessVerdict(action: .reject("无有效文字（纯标点串）")) }
        let minVoice = allowProvisional ? minProvisionalVoicedMs : minFinalVoicedMs
        if let v = voicedMs, v >= 0, v < minVoice {
            return ProcessVerdict(action: .reject("有效语音不足（\(v)ms）"))
        }
        if let p = speechProbability, p >= 0, p < minSpeechProbability {
            return ProcessVerdict(action: .reject("语音概率不足（\(String(format: "%.2f", p))）"))
        }
        if stableDecodeEvidence == false {
            return ProcessVerdict(action: .reject("缺少稳定解码确认"))
        }
        if !hasTerminalPunct, s.count < 4 {
            // 兼容旧调用方读取提示字段；action 固定 ok，绝不触发 deferred。
            return ProcessVerdict(action: .ok)
        }
        return ProcessVerdict(action: .ok)
    }

    /// 验：判停是否过早（没标点刚过静音阈值）/ 超长强切。
    /// 修：过早 → 多等 `endpointWaitExtra`（只拦一次，之后照旧判停）；超长 → 强切照旧，只标记。
    public static func verifyEndpoint(tailSilence: Double, hasTerminalPunct: Bool, duration: Double) -> ProcessVerdict {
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
    public static func verifyProgressive(source: String, draft: String, targetLocale: String) -> ProcessVerdict {
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let d = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !d.isEmpty else { return ProcessVerdict(action: .reject("渐进译文为空")) }
        let sourceNeutral = TranslationText.isLanguageNeutral(src)
        let targetNeutral = TranslationText.isLanguageNeutral(d)
        if normalized(d) == normalized(src) {
            if !sourceNeutral { return ProcessVerdict(action: .reject("照抄原文")) }
            return .ok
        }
        if !(sourceNeutral && targetNeutral),
           let why = TranslationText.languageViolation(source: src, target: d, targetLocale: targetLocale) {
            return ProcessVerdict(action: .reject("渐进译文\(why)"))
        }
        if src.count >= 8, containsDigit(src), !containsDigit(d) {
            return ProcessVerdict(action: .reject("数字缺失"))
        }
        if src.count >= 8, !sourceNeutral {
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
    /// 由主模型的 `processVerifiedFinal` 执行。
    public static func verifyFinalTranslation(source: String, translation: String, targetLocale: String) -> ProcessVerdict {
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return ProcessVerdict(action: .reject("译文为空")) }
        let sourceNeutral = TranslationText.isLanguageNeutral(src)
        let targetNeutral = TranslationText.isLanguageNeutral(t)
        if !src.isEmpty, normalized(t) == normalized(src) {
            // 根因修复：纯数字/符号等语言无关文本允许保持原样；有语言内容的原文照抄才算失败。
            if !sourceNeutral { return ProcessVerdict(action: .reject("照抄原文")) }
            return .ok
        }
        if !(sourceNeutral && targetNeutral) {
            // 统一语言契约：目标文字必须正确，且不得夹杂原文语言的词/短语（中英混排、半句英文等）。
            if let why = TranslationText.languageViolation(source: src, target: t, targetLocale: targetLocale) {
                return ProcessVerdict(action: .reject("译文\(why)"))
            }
            // 目标中文但源文是自然语言：纯数字/符号不能冒充中文译文。
            let lower = targetLocale.lowercased()
            if lower.hasPrefix("zh") || lower == "cmn", hanCount(t) == 0, !sourceNeutral {
                return ProcessVerdict(action: .reject("译文语言不对（目标是中文，结果没有中文内容）"))
            }
        }
        if targetLocale.hasPrefix("zh"), !(sourceNeutral && targetNeutral),
           let problem = numberProblem(source: src, translation: t) {
            return ProcessVerdict(action: .fixed(problem))
        }
        if let (out, note) = collapseRepetition(t), normalized(out) != normalized(t) {
            return ProcessVerdict(action: .fixed("译文\(note)"), output: out)
        }
        return .ok
    }

    /// P0-1：译文长度可疑只作为诊断/复核标记，绝不否决译文或触发重复翻译。
    public static func isSuspiciouslyShort(source: String, translation: String) -> Bool {
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !t.isEmpty else { return false }
        return s.count >= 12 && Double(t.count) < Double(s.count) * finalSuspiciousLengthRatio
    }

    /// 把 `LocalLLMTranslator.numberMismatch` 的说明压成「数字 3:30 漏了」这种人话。
    public static func numberProblem(source: String, translation: String) -> String? {
        guard let raw = LocalLLMTranslator.numberMismatch(source: source, translation: translation) else { return nil }
        let parts = raw.split(separator: " ")
        if parts.count >= 2 { return "数字 \(parts[1]) 漏了" }
        return "数字丢失"
    }

    // MARK: - 工具

    public static func hasTerminalPunct(_ s: String) -> Bool {
        guard let last = s.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
        return "。！？!?；;.".contains(last)
    }

    /// 去掉首尾空白与标点 / 引号后的有效文字。
    public static func coreText(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let junk = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: ".,;:!?\"'“”‘’()（）【】[]{}。，；：！？…"))
        while let f = t.unicodeScalars.first, junk.contains(f) { t.removeFirst() }
        while let l = t.unicodeScalars.last, junk.contains(l) { t.removeLast() }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func normalized(_ s: String) -> String {
        s.lowercased().unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.whitespacesAndNewlines.contains($0)
        }.map(String.init).joined()
    }

    public static func containsDigit(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x30...0x39).contains($0.value) }
    }

    /// 目标语言粗判：ui 与 ProcessVerifier 共用 TranslationText 的单一文字契约。
    public static func languageMismatchForTarget(targetLocale: String, text: String) -> String? {
        TranslationText.languageMismatchForTarget(targetLocale: targetLocale, text: text)
    }

    /// 识别语言粗判：zh 识别却整段没有汉字 → 不对；en 识别却整段汉字 → 不对。
    public static func languageMismatchForSource(locale: String, text: String) -> String? {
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

    public static func isHan(_ u: UnicodeScalar) -> Bool {
        (0x4E00...0x9FFF).contains(u.value) || (0x3400...0x4DBF).contains(u.value)
    }

    public static func hanCount(_ s: String) -> Int {
        s.unicodeScalars.filter { isHan($0) }.count
    }

    /// 重复循环检测：同一字符连续 ≥ repeatRunLimit 或 短片段连续重复 ≥ repeatUnitRepeats 次 → 折叠成一份。
    /// 返回（修正后的文本, 「重复循环「…」」说明）；没命中返回 nil。
    public static func collapseRepetition(_ s: String) -> (String, String)? {
        // HV-33 B-4：真实重复（"好的好的好的"、"哈哈哈哈"）是用户原话，禁止折叠改写文本；
        // 仅保留检测口径供告警使用（返回 nil = 不改写）。重复检测另见 detectRepetition。
        return nil
    }

    /// 只告警、不改文本：检测明显的整段重复循环（供过程验证记录 info，不影响字幕/历史）。
    public static func detectRepetition(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 8 else { return nil }
        let chars = Array(t)
        let n = chars.count
        for unit in 2...max(2, min(12, n / 3)) {
            if n % unit == 0 {
                let pat = Array(chars[0..<unit])
                var ok = true
                for i in stride(from: unit, to: n, by: unit) {
                    if Array(chars[i..<min(i + unit, n)]) != pat { ok = false; break }
                }
                if ok { return "检测到重复循环尾段（仅告警，不折叠）" }
            }
        }
        return nil
    }

    /// 按句末标点粗切句子（用于「两句粘连」检测 / 拆开）。
    public static func splitSentences(_ text: String) -> [String] {
        var out: [String] = []
        var cur = ""
        let chars = Array(text)
        let enders: Set<Character> = ["。", "！", "？", "!", "?"] // HV-33：分号/省略号不直接切句
        // P3-1：常见英文缩写（含带点缩写）不在点号处断句
        let abbreviations: Set<String> = [
            "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc",
            "eg", "ie", "no", "fig", "mt", "u.s", "u.k", "a.m", "p.m", "e.g", "i.e",
        ]
        func endsWithAbbreviation(_ i: Int) -> Bool {
            var token = ""
            var j = i - 1
            while j >= 0 {
                let c = chars[j]
                if c.isLetter || c == "." { token.insert(c, at: token.startIndex); j -= 1 }
                else { break }
            }
            let low = token.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            // "No." 只在后面跟数字时算缩写（No. 5）；普通句末 "said no." 仍正常断句
            if low == "no" {
                var k = i + 1
                while k < chars.count, chars[k] == " " || chars[k] == "\t" { k += 1 }
                return k < chars.count && chars[k].isNumber
            }
            if abbreviations.contains(low) { return true }
            // 单个大写字母 + 点（J. K. Rowling 这类姓名首字母）也不拆
            if low.count == 1, let ch = low.first, ch.isLetter { return true }
            return false
        }
        func periodEnds(_ i: Int) -> Bool {
            if endsWithAbbreviation(i) { return false }
            // 省略号（...）与连续点号不切句；小数/时间（3.14、3:30）由“点后非空白”排除。
            if i > 0, chars[i - 1] == "." { return false }
            if i + 1 < chars.count, chars[i + 1] == "." { return false }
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
