import Combine
import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

// MARK: - TranslationDispatcher（阶段 3.5 / P0-1 / P0-2）
//
// 翻译请求与补翻：实时渐进请求、定稿补翻、迟到译文归属判定、预览缓存、补翻计数。
// P0-2：同一 `sentenceID#sourceRevision` 的 preview / final / backfill 共享一个 TranslationJob，
// 只调用一次 engine.translate；定稿复用已有 raw 结果时只补跑定稿校验，不重复请求。
// P0-1：替换/回填只按 revision + 译文状态判断，不用「更短/长度比例」启发式否决或触发补翻。

@MainActor
public final class TranslationDispatcher {

    public var settings: SettingsStore!
    public var stage: SubtitleStage!
    public var queue: SentenceQueue!
    public var recorder: CueRecorder!
    public var gate: ProcessGateAdapter!
    public var session: SessionController!
    public var speech: SpeechController!
    /// B-2：单一字幕准入服务（由 coordinator 注入）
    public var admission: SubtitleAdmissionService?
    weak var coordinator: PipelineCoordinator?
    public let engine: TranslationPerforming

    public var lastFire = -1.0
    public var lastTranslated = ""
    public var busy = false
    /// P1-5：同一句渐进预览最多换屏 3 次（后续结果只进缓存，不反复改写读者正在看的译文）。
    public static let maxProgressivePreviewUpdates = 3
    /// P1-5：真正取消在途被取代作业的次数（验收要求长句期间 ≤2；排队替换不计入取消）。
    public private(set) var supersededCancellationCount = 0
    /// 每句已应用的渐进预览次数（key 见 progressiveKey）。
    private var previewUpdateCounts: [String: Int] = [:]
    /// 每句是否已经发起过预览（首稿立即请求的判据）。
    private var previewRequestedKeys: Set<String> = []
    /// P1-5：最多 1 个在途 + 1 个排队；排队只保留最新 revision，不取消在途旧请求。
    private struct PendingPreviewRequest {
        let text: String
        let sentenceID: Int?
        let revision: Int?
        let arrival: Double
        let audioEnd: Double
    }
    private var queuedPreview: PendingPreviewRequest?
    private var inFlightPreview: TranslationJob?
    /// finishTranslate 去重：key = TranslationJobKey（sentence:id#rev / text:...）
    public var finishInflight: Set<String> = []
    public var finishSettled: Set<String> = []
    /// P0-2 单飞作业表：key = sentenceID#sourceRevision（或无句号文本键）
    public private(set) var jobs: [String: TranslationJob] = [:]
    /// 测试/诊断用：本 dispatcher 实际发起的 engine.translate 次数
    public private(set) var engineTranslateCount = 0
    public let maxCachedJobs = 64
    /// 实时行换得快时,译文可能为已过期的文本返回;缓存起来,等这句再成为当前行时用,
    /// 既不错配也不浪费一次翻译。
    public var previewCache: [String: String] = [:]
    /// 路由/语言/模型身份快照：变化时取消旧作业并清预览缓存。
    private var activeRouteSignature = ""
    /// 屏上这句已经补翻过几次(每句最多 1 次,避免刷接口)
    public var completionTries = 0
    public var lastCompletionAt: Double = 0
    /// 动效探针（RTCAP_ANIMPROBE）运行中：屏蔽 pushCurrentUp 触发的补翻，避免帧采样期间老句文字被改写。
    public var animProbeActive = false
    /// 根因修复：有界对话上下文（最近 2 条已定稿 source/target），供翻译/复核消解代词与专名；
    /// 不进结果、不写缓存，只影响模型提示参考。
    private var recentFinalContext: [(source: String, target: String)] = []
    public static let maxContextPairs = 2
    public static let maxContextChars = 360
    /// 翻译上下文只给最近已定稿的**源文**，不给前句译文：
    /// 2026-12-30 真实《老友记》实测 0.8B 在看到「前句原文+译文」后把前句整句译文复读到新句
    /// （"You're a shoe." 连续 3 次都输出前句长译文；"What if I want to be a purse?" 被前句否定句污染）。
    /// 源文足够帮助代词/称呼消解，又不给模型可照抄的现成译文；术语译法仍由 TerminologyContext 专名表提供。
    private var contextString: String {
        recentFinalContext.suffix(Self.maxContextPairs).map { "上一句原文：\($0.source)" }
            .joined(separator: "\n")
            .suffix(Self.maxContextChars).description
    }
    /// 复核用上下文只包含当前句之前已定稿的对话（不包含正在复核的这句本身）。
    public var reviewContext: String { contextString }

    /// P2-7：翻译/复核用的上下文 = 专有名词参考（放最前，防截断）+ 最近已定稿对话上下文。
    /// 专名来自最近 2 句与当前句的源文，保证 Maddie 这类人名在初译、定稿与复核间保持一致。
    public func contextForCurrentSource(_ source: String) -> String {
        let recent = recentFinalContext.map(\.source)
        return TerminologyContext.context(base: contextString, recentSources: recent, currentSource: source)
    }

    /// 复核上下文只给专名参考，不带前句译文：4B 复核容易把上下文里的旧译文当成当前句输出，
    /// 而复核本身只需要确认专名，不需要历史译文；翻译上下文仍用 contextForCurrentSource。
    public func reviewContextForCurrentSource(_ source: String) -> String {
        let recent = recentFinalContext.map(\.source)
        return TerminologyContext.glossaryContext(recentSources: recent, currentSource: source)
    }
    private func noteFinalContext(source: String, target: String) {
        guard !source.isEmpty, !target.isEmpty else { return }
        recentFinalContext.append((source, target))
        if recentFinalContext.count > Self.maxContextPairs {
            recentFinalContext.removeFirst(recentFinalContext.count - Self.maxContextPairs)
        }
    }
    private func makeRequest(_ text: String, priority: TranslationPriority,
                             context: String, deadlineSeconds: Double?,
                             maxTokens: Int? = nil) -> TranslationRequest {
        TranslationRequest(text: text,
                           sourceLocale: settings?.sourceLocale ?? "",
                           targetLocale: settings?.targetLocale ?? "zh-Hans",
                           context: context,
                           priority: priority,
                           maxTokens: maxTokens ?? (priority == .preview ? 96 : nil),
                           deadlineSeconds: deadlineSeconds)
    }

    /// 作业/缓存隔离键：源语言 + 目标语言 + 引擎路由身份（模型/运行模式）。
    public func currentRouteSignature() -> String {
        let src = settings?.sourceLocale ?? ""
        let dst = settings?.targetLocale ?? ""
        let identity = engine.translationIdentity
        if src.isEmpty && dst.isEmpty && identity.isEmpty { return "" }
        return "\(src)|\(dst)|\(identity)|\(settings?.translationMode.rawValue ?? "")"
    }

    /// 路由变化（切目标语言/翻译模型/运行模式）时清掉在途作业与预览缓存，避免旧语种/旧模型串台。
    public func syncRouteIfNeeded() {
        let sig = currentRouteSignature()
        guard sig != activeRouteSignature else { return }
        activeRouteSignature = sig
        invalidateForRouteChange()
    }

    public func invalidateForRouteChange() {
        for job in jobs.values {
            job.cancelled = true
            job.rawTask?.cancel()
            job.finalTask?.cancel()
            job.previewTask?.cancel()
        }
        jobs.removeAll()
        finishInflight.removeAll()
        finishSettled.removeAll()
        previewCache.removeAll()
        previewUpdateCounts.removeAll()
        previewRequestedKeys.removeAll()
        queuedPreview = nil
        inFlightPreview = nil
        busy = false
        supersededCancellationCount = 0
        completionTries = 0
        lastCompletionAt = 0
        lastTranslated = ""
        recentFinalContext.removeAll()
    }

    private func previewKey(_ text: String) -> String {
        let scope = currentRouteSignature()
        return scope.isEmpty ? text : "\(scope)\u{1F}\(text)"
    }

    /// 统一语言契约：所有草稿/定稿/回填/缓存都必须按当前目标语言过滤掉原文语言残留。
    private var targetLocale: String { settings?.targetLocale ?? "zh-Hans" }
    private func isUsable(_ source: String, _ target: String) -> Bool {
        TranslationText.isUsableTranslation(source: source, target: target, targetLocale: targetLocale)
    }

    public init(engine: TranslationPerforming) {
        self.engine = engine
    }

    /// 停采时清掉在途去重集合（原 stop() 里的那几行）
    public func resetInflight() {
        finishInflight.removeAll()
        finishSettled.removeAll()
    }

    /// 清屏时复位补翻计数（原 clearOnScreen 末尾）
    public func resetCompletion() {
        completionTries = 0
        lastCompletionAt = 0
    }

    /// 启动时复位（原 start() 里的那几行）
    public func resetForStart() {
        lastTranslated = ""
        lastFire = -1.0
        previewCache.removeAll()
        previewUpdateCounts.removeAll()
        previewRequestedKeys.removeAll()
        queuedPreview = nil
        inFlightPreview = nil
        busy = false
        supersededCancellationCount = 0
        completionTries = 0
        lastCompletionAt = 0
        for job in jobs.values {
            job.rawTask?.cancel()
            job.finalTask?.cancel()
            job.previewTask?.cancel()
        }
        jobs.removeAll()
        finishInflight.removeAll()
        recentFinalContext.removeAll()
        activeRouteSignature = currentRouteSignature()
    }

    // MARK: - P1-5 渐进预览配额 / 请求合并

    /// 渐进计数 key：优先 sentenceID；无句号时用当前话语实例，避免跨句共用配额。
    private func progressiveKey(sentenceID: Int?) -> String {
        if let sentenceID { return "sid:\(sentenceID)" }
        let key = stage?.currentUtteranceKey
        return "utt:\(key?.streamEpoch ?? 0)#\(key?.seq ?? 0)"
    }

    public func progressiveUpdateCount(sentenceID: Int?) -> Int {
        previewUpdateCounts[progressiveKey(sentenceID: sentenceID), default: 0]
    }

    public func hasRequestedPreview(sentenceID: Int?) -> Bool {
        previewRequestedKeys.contains(progressiveKey(sentenceID: sentenceID))
    }

    /// 预览换屏前消耗一次配额：文本未变化不消耗；达到上限返回 false（调用方只缓存/写历史，不换屏）。
    @discardableResult
    public func noteProgressiveUpdate(sentenceID: Int?, from previous: String, to next: String) -> Bool {
        let prev = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        let nxt = next.trimmingCharacters(in: .whitespacesAndNewlines)
        guard prev != nxt else { return true }
        let key = progressiveKey(sentenceID: sentenceID)
        let used = previewUpdateCounts[key, default: 0]
        guard used < Self.maxProgressivePreviewUpdates else { return false }
        previewUpdateCounts[key] = used + 1
        if previewUpdateCounts.count > 256 {
            previewUpdateCounts.removeAll()
            previewUpdateCounts[key] = used + 1
        }
        return true
    }

    // MARK: - P0-2 单飞作业

    /// 解析 revision：显式传入优先；否则从队列当前/上一句补齐同一版本。
    public func resolvedRevision(sentenceID: Int?, revision: Int?, text: String) -> Int? {
        if let revision { return revision }
        guard let sentenceID else { return nil }
        if let queue {
            if queue.currentSentenceID == sentenceID { return queue.currentSourceRevision }
            if queue.previousSentenceID == sentenceID { return queue.previousSourceRevision }
        }
        _ = text
        return nil
    }

    private func jobFor(source: String, sentenceID: Int?, revision: Int?) -> TranslationJob {
        syncRouteIfNeeded()
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = TranslationJobKey.make(text: src, sentenceID: sentenceID, revision: revision,
                                         scope: currentRouteSignature())
        if let existing = jobs[key] { return existing }
        let job = TranslationJob(key: key, source: src, sentenceID: sentenceID, revision: revision,
                                 createdAt: RuntimeClock.now())
        jobs[key] = job
        if jobs.count > maxCachedJobs {
            let removable = jobs.values
                .filter { $0.key != key && $0.rawTask == nil && $0.finalTask == nil && $0.previewTask == nil }
                .sorted { $0.createdAt < $1.createdAt }
            for old in removable.prefix(max(0, jobs.count - maxCachedJobs)) {
                jobs.removeValue(forKey: old.key)
            }
        }
        return job
    }


    /// 根因修复：同一句新 revision / 定稿到来时，立即取消旧 revision 的预览/未完成作业，
    /// 避免旧请求排在 FIFO 队首占用 GPU 并把终稿延迟到 1.5s 超时。
    private func cancelSupersededJobs(sentenceID: Int?, keepingKey: String, currentRevision: Int?) {
        guard let sentenceID else { return }
        for (key, job) in jobs where key != keepingKey && job.sentenceID == sentenceID {
            guard let oldRev = job.revision, let cur = currentRevision else { continue }
            // P1-5：只取消仍在途的旧作业；已自然完成的旧 revision 结果由 revision 校验丢弃即可，
            // 不再每个 partial 都“取消被取代作业”重新排队。
            let hasInflight = job.rawTask != nil || job.previewTask != nil || job.finalTask != nil
            guard hasInflight, !job.finalDelivered else { continue }
            if oldRev < cur || (oldRev == cur && !job.finalRequested) {
                if !job.cancelled {
                    job.cancelled = true
                    job.rawTask?.cancel()
                    job.previewTask?.cancel()
                    job.finalTask?.cancel()
                    supersededCancellationCount += 1
                    RuntimeClock.trace("translate: 取消被取代作业 #\(sentenceID) rev=\(oldRev) < \(cur)")
                }
            }
        }
    }

    private func startRawIfNeeded(_ job: TranslationJob, request: TranslationRequest) {
        guard job.rawTask == nil, job.rawResult == nil, job.isActive else { return }
        let engine = self.engine
        let source = job.source
        let gen = UUID()
        job.rawTaskGeneration = gen
        job.rawTaskRequest = request
        job.rawTask = Task { @MainActor [weak self] in
            guard let self else { return .failure("dispatcher_released") }
            guard job.isActive, !Task.isCancelled else { return .failure("cancelled") }
            self.engineTranslateCount += 1
            do {
                var (out, elapsed) = try await engine.translate(request)
                guard job.isActive, !Task.isCancelled else { return .failure("cancelled") }
                out = TranslationText.subtitleContent(out)
                // 在线通道对口语短句偶发原样返回 → 换端上通道再试一次；同一请求只做一次。
                if !isUsable(source, out),
                   let offline = try? await engine.translateOffline(source),
                   !Task.isCancelled, job.isActive {
                    let fallback = TranslationText.subtitleContent(offline.0)
                    if isUsable(source, fallback) {
                        RuntimeClock.trace("translate: 在线未翻译,端上兜底成功")
                        out = fallback
                        elapsed = offline.1
                    }
                }
                return .success(RawTranslation(text: out, elapsed: elapsed))
            } catch {
                return .failure(job.isActive ? "\(error)" : "cancelled")
            }
        }
    }

    /// 合并等待中的 raw 任务并写入成功结果；失败不缓存（允许同版本重试）。
    private func awaitRawTask(_ task: Task<RawTranslationResult, Never>, job: TranslationJob,
                              request: TranslationRequest, generation: UUID) async -> RawTranslationResult {
        let result = await task.value
        if job.rawTaskGeneration == generation {
            job.rawTask = nil
            job.rawTaskRequest = nil
            if case .success(let raw) = result, isUsable(job.source, raw.text) {
                job.rawResult = result
                job.rawResultRequest = request
            }
        }
        return result
    }

    /// 只有输入范围和上下文相容的请求才能共用结果。预览可以等待整句定稿。
    private func rawResult(for job: TranslationJob, request: TranslationRequest) async -> RawTranslationResult {
        func canReuse(_ previous: TranslationRequest) -> Bool {
            if request.priority == .preview && previous.priority == .final { return true }
            return previous.context == request.context && (!request.coversFullSource || previous.coversFullSource)
        }
        if let result = job.rawResult, let previous = job.rawResultRequest, canReuse(previous) {
            return result
        }
        if let existing = job.rawTask, let existingReq = job.rawTaskRequest {
            if canReuse(existingReq) {
                return await awaitRawTask(existing, job: job, request: existingReq,
                                          generation: job.rawTaskGeneration)
            }
            if request.priority == .final && existingReq.priority == .preview {
                // 终稿需要完整输入或不同的上下文，放弃在途预览
                existing.cancel()
                job.rawTask = nil
                job.rawTaskRequest = nil
                job.rawTaskGeneration = UUID()
            } else {
                return await awaitRawTask(existing, job: job, request: existingReq,
                                          generation: job.rawTaskGeneration)
            }
        }
        job.rawResult = nil
        job.rawResultRequest = nil
        startRawIfNeeded(job, request: request)
        guard let task = job.rawTask else { return .failure("no_raw_task") }
        return await awaitRawTask(task, job: job, request: request, generation: job.rawTaskGeneration)
    }

    /// 单飞执行「原始翻译」：同一 job key 无论被 preview/final/补翻调用多少次，只走一次 engine.translate。
    public func translateRawForTesting(source: String, sentenceID: Int? = nil, revision: Int? = nil) async -> RawTranslationResult {
        syncRouteIfNeeded()
        let rev = resolvedRevision(sentenceID: sentenceID, revision: revision, text: source)
        let job = jobFor(source: source, sentenceID: sentenceID, revision: rev)
        let request = makeRequest(job.source, priority: .preview, context: "", deadlineSeconds: 8.0)
        return await rawResult(for: job, request: request)
    }

    /// 单飞定稿：复用同上下文 raw；final 独立 15s 预算（不继承 preview 的 8s）；失败/空结果不缓存以允许重试。
    public func translateFinal(source: String, sentenceID: Int? = nil, revision: Int? = nil) async -> TranslationOutcome {
        syncRouteIfNeeded()
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let rev = resolvedRevision(sentenceID: sentenceID, revision: revision, text: src)
        let job = jobFor(source: src, sentenceID: sentenceID, revision: rev)
        job.finalRequested = true
        job.finalDeadline = max(job.finalDeadline ?? 0, RuntimeClock.now() + 15.0)
        cancelSupersededJobs(sentenceID: sentenceID, keepingKey: job.key, currentRevision: rev)
        if let outcome = job.finalOutcome { return outcome }
        if let task = job.finalTask {
            let outcome = await task.value
            if job.finalOutcome == nil, outcome.isDisplayable { job.finalOutcome = outcome }
            return outcome
        }
        let finalRequest = makeRequest(src, priority: .final, context: contextForCurrentSource(src), deadlineSeconds: 15.0)
        let task = Task { @MainActor [weak self] in
            guard let self else { return TranslationOutcome.requestFailed(reason: "dispatcher_released") }
            let raw = await self.rawResult(for: job, request: finalRequest)
            guard job.isActive else { return TranslationOutcome.requestFailed(reason: "cancelled_or_expired") }
            switch raw {
            case .failure(let msg):
                return TranslationOutcome.requestFailed(reason: msg)
            case .success(let r):
                if let gate = self.gate, gate.processVerification.isActive {
                    return await gate.finalizeSentence(source: job.source, translation: r.text,
                                                       elapsed: r.elapsed, countChecked: true)
                }
                let trimmed = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let nonEmpty = isUsable(job.source, r.text)
                let violation = TranslationText.languageViolation(source: job.source, target: trimmed, targetLocale: targetLocale)
                let suspicious = nonEmpty && ProcessVerifier.isSuspiciouslyShort(source: job.source, translation: r.text)
                return TranslationOutcome(text: r.text, elapsed: r.elapsed, route: .transformer,
                                          valid: nonEmpty, degraded: false, flagged: suspicious,
                                          status: nonEmpty ? .translated : (trimmed.isEmpty ? .empty : .ruleRejected),
                                          reason: nonEmpty ? (suspicious ? "suspicious_short" : "")
                                                           : (trimmed.isEmpty ? "empty_translation" : (violation ?? "unusable_translation")),
                                          suspiciousShort: suspicious)
            }
        }
        job.finalTask = task
        let outcome = await task.value
        job.finalTask = nil
        if outcome.isDisplayable { job.finalOutcome = outcome }
        return outcome
    }

    /// 单飞预览：与同一上下文定稿共享 rawTask；若定稿已排程/完成，直接复用定稿结果。
    public func translatePreview(source: String, sentenceID: Int? = nil, revision: Int? = nil) async -> TranslationOutcome {
        syncRouteIfNeeded()
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let rev = resolvedRevision(sentenceID: sentenceID, revision: revision, text: src)
        let job = jobFor(source: src, sentenceID: sentenceID, revision: rev)
        job.previewRequested = true
        if job.previewDeadline == nil { job.previewDeadline = job.createdAt + 8.0 }
        cancelSupersededJobs(sentenceID: sentenceID, keepingKey: job.key, currentRevision: rev)
        if let final = job.finalOutcome { return final }
        if let finalTask = job.finalTask { return await finalTask.value }
        if let preview = job.previewOutcome { return preview }
        if let previewTask = job.previewTask { return await previewTask.value }
        let previewRequest = makeRequest(src, priority: .preview, context: "", deadlineSeconds: 8.0)
        let task = Task { @MainActor [weak self] in
            guard let self else { return TranslationOutcome.requestFailed(reason: "dispatcher_released") }
            if let finalTask = job.finalTask { return await finalTask.value }
            // 端侧草稿只进 previewOutcome，绝不写入定稿共用的 rawResult。
            // 未安装、超时或校验不通过时继续走原模型的预览路径。
            if settings?.runMode == .autoFallback, settings?.translationMode == .local,
               let draft = await engine.quickLocalPreview(src) {
                guard job.isActive, !Task.isCancelled else { return .requestFailed(reason: "cancelled") }
                let clean = TranslationText.subtitleContent(draft.text)
                if isUsable(src, clean),
                   gate?.processProgressiveGate(source: src, draft: clean, sentenceID: sentenceID) == nil {
                    return TranslationOutcome(text: clean, elapsed: draft.elapsed, route: .machineFallback,
                                              valid: true, fallbackMachineUsed: true)
                }
            }
            guard job.isActive, !Task.isCancelled else { return .requestFailed(reason: "cancelled") }
            if let final = job.finalOutcome { return final }
            if let finalTask = job.finalTask { return await finalTask.value }
            let raw = await self.rawResult(for: job, request: previewRequest)
            // 等待 raw 期间定稿可能已经开始：直接复用定稿结果，避免多跑一次校验。
            if let finalTask = job.finalTask { return await finalTask.value }
            guard job.isActive else { return TranslationOutcome.requestFailed(reason: "cancelled_or_expired") }
            switch raw {
            case .failure(let msg):
                return TranslationOutcome.requestFailed(reason: msg)
            case .success(let r):
                let trimmed = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let nonEmpty = isUsable(job.source, r.text)
                guard nonEmpty else {
                    let violation = TranslationText.languageViolation(source: job.source, target: trimmed, targetLocale: targetLocale)
                    return TranslationOutcome(text: r.text, elapsed: r.elapsed, route: .transformer,
                                              valid: false, degraded: false, flagged: false,
                                              status: trimmed.isEmpty ? .empty : .ruleRejected,
                                              reason: trimmed.isEmpty ? "empty_translation" : (violation ?? "unusable_translation"))
                }
                if let gate = self.gate, gate.processVerification.isActive,
                   gate.processProgressiveGate(source: job.source, draft: r.text, sentenceID: sentenceID) != nil {
                    return TranslationOutcome(text: r.text, elapsed: r.elapsed, route: .transformer,
                                              valid: false, degraded: false, flagged: true,
                                              status: .ruleRejected, reason: "progressive_gate")
                }
                let suspicious = ProcessVerifier.isSuspiciouslyShort(source: job.source, translation: r.text)
                return TranslationOutcome(text: r.text, elapsed: r.elapsed, route: .transformer,
                                          valid: true, degraded: false, flagged: suspicious,
                                          status: .translated,
                                          reason: suspicious ? "suspicious_short" : "",
                                          suspiciousShort: suspicious)
            }
        }
        job.previewTask = task
        let outcome = await task.value
        job.previewTask = nil
        if outcome.isDisplayable { job.previewOutcome = outcome }
        return outcome
    }

    // MARK: - 屏上/上一句替换判据（P0-1：只用 revision + 状态，不用长度）

    /// 预览能否覆盖当前屏上译文：旧 revision 拒绝；同 revision 已有 verified/translated 时拒绝；
    /// placeholder/pending/provisional 允许升级；新 revision 允许替换旧 revision 的译文。
    public static func previewCanReplace(currentRevision: Int, targetRevision: Int,
                                         currentState: PendingTranslationState) -> Bool {
        if targetRevision < currentRevision { return false }
        if targetRevision > currentRevision { return true }
        switch currentState {
        case .pending, .placeholder, .failed:
            return true
        case .translated, .verified:
            return false
        }
    }

    /// 定稿能否覆盖：更高 revision 可覆盖旧译文；同 revision 仅在占位/未定稿/失败时写入，
    /// 已有 verified 或 translated（同版本有效译文）不重复覆盖。
    public static func finalCanReplace(currentRevision: Int, targetRevision: Int,
                                       currentState: PendingTranslationState) -> Bool {
        if targetRevision < currentRevision { return false }
        if targetRevision > currentRevision { return true }
        switch currentState {
        case .pending, .placeholder, .failed:
            return true
        case .translated, .verified:
            return false
        }
    }

    // MARK: - 屏幕/缓存应用

    private func applyPreview(outcome: TranslationOutcome, job: TranslationJob, source: String,
                              sentenceID: Int?, revision: Int?) {
        guard job.isActive, !job.finalDelivered, settings?.progressiveTranslationOn != false else { return }
        guard !job.previewApplied else { return }
        guard outcome.isDisplayable else { return }
        let clean = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isUsable(src, clean) else {
            return
        }
        job.previewApplied = true
        // 缓存只在确实是可用译文时写入；key 带路由/语言身份，切语言/模型不会命中旧语种
        previewCache[previewKey(source)] = clean
        if previewCache.count > 8, let first = previewCache.keys.first { previewCache.removeValue(forKey: first) }
        guard let stage, let queue else { return }
        let rev = revision ?? queue.currentSourceRevision
        let belongsToLiveLine = sentenceID.map { $0 == queue.currentSentenceID }
            ?? (!stage.currentSource.isEmpty && (source == stage.currentSource
                || stage.currentSource.hasPrefix(src) || src.hasPrefix(stage.currentSource)))
        let belongsToPreviousLine = sentenceID.map { $0 == queue.previousSentenceID }
            ?? (!stage.previousSource.isEmpty && (source == stage.previousSource
                || stage.previousSource.hasPrefix(src) || src.hasPrefix(stage.previousSource)))

        if belongsToLiveLine {
            guard CueText.canExtendPreview(from: src, to: stage.currentSource),
                  Self.previewCanReplace(currentRevision: queue.currentTargetRevision,
                                         targetRevision: rev,
                                         currentState: queue.currentTranslationState) else {
                RuntimeClock.trace("渐进: 丢弃预览旧版本/已完成译文 rev=\(rev) 当前=\(queue.currentTargetRevision) state=\(queue.currentTranslationState.rawValue)")
                return
            }
            if stage.currentTarget == clean {
                return
            }
            guard noteProgressiveUpdate(sentenceID: sentenceID, from: stage.currentTarget, to: clean) else {
                RuntimeClock.trace("渐进: 每句最多 \(Self.maxProgressivePreviewUpdates) 次预览更新，仅缓存不换屏 #\(sentenceID.map(String.init) ?? "-")")
                return
            }
            stage.currentMtMs = outcome.elapsed * 1000
            let wasPlaceholder = stage.currentTarget.isEmpty
                || !isUsable(stage.currentSource, stage.currentTarget)
            stage.currentTarget = clean
            queue.currentTargetRevision = rev
            if queue.currentTranslationState != .verified {
                queue.currentTranslationState = .pending
            }
            stage.targetIsProvisional = true
            stage.currentDegraded = outcome.degraded
            if wasPlaceholder, !stage.progressiveRecorded {
                stage.progressiveRecorded = true
                stage.progressiveLatencyMs = max(0, RuntimeClock.now() - stage.cueStartedAt) * 1000
            }
            RuntimeClock.trace("渐进: 应用预览译文(\(clean.count) 字, 行 \(stage.currentSource.count) 字)")
        } else if belongsToPreviousLine {
            guard CueText.canExtendPreview(from: src, to: stage.previousSource),
                  Self.previewCanReplace(currentRevision: queue.previousTargetRevision,
                                         targetRevision: rev,
                                         currentState: queue.previousTranslationState) else {
                return
            }
            if stage.previousTarget == clean { return }
            guard noteProgressiveUpdate(sentenceID: sentenceID, from: stage.previousTarget, to: clean) else {
                RuntimeClock.trace("渐进: 每句最多 \(Self.maxProgressivePreviewUpdates) 次预览更新，迟到译文仅缓存 #\(sentenceID.map(String.init) ?? "-")")
                return
            }
            if stage.setPreviousTarget(clean, provisional: true) {
                queue.previousTargetRevision = rev
                if queue.previousTranslationState != .verified {
                    queue.previousTranslationState = .pending
                }
                RuntimeClock.trace("渐进: 迟到译文补到上一句(\(clean.count) 字)")
            }
        } else {
            RuntimeClock.trace("translate: 预览译文先缓存(\(src.count) 字)")
        }
    }

    private func applyFinalWithoutSentenceID(outcome: TranslationOutcome, source: String, revision: Int?) {
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = outcome.isDisplayable ? outcome.text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let usable = isUsable(src, clean)
        guard let stage, let queue else { return }
        let rev = revision ?? queue.currentSourceRevision
        let state: PendingTranslationState = usable
            ? (outcome.valid && !outcome.degraded ? (gate?.processVerification.isActive == true ? .verified : .translated) : .failed)
            : .failed
        let belongsToLiveLine = !stage.currentSource.isEmpty
            && (source == stage.currentSource || stage.currentSource.hasPrefix(src) || src.hasPrefix(stage.currentSource))
        if belongsToLiveLine {
            if usable, Self.finalCanReplace(currentRevision: queue.currentTargetRevision, targetRevision: rev,
                                            currentState: queue.currentTranslationState) {
                stage.currentTarget = clean
                queue.currentTargetRevision = rev
                queue.currentTranslationState = state
                stage.targetIsProvisional = !(state == .verified || state == .translated)
                stage.currentDegraded = outcome.degraded
                stage.fullShownAt = RuntimeClock.now()
            } else if outcome.degraded {
                stage.currentDegraded = true
            }
        } else if !stage.previousSource.isEmpty,
                  (source == stage.previousSource || stage.previousSource.hasPrefix(src) || src.hasPrefix(stage.previousSource)) {
            if usable, Self.finalCanReplace(currentRevision: queue.previousTargetRevision, targetRevision: rev,
                                            currentState: queue.previousTranslationState) {
                if stage.setPreviousTarget(clean, provisional: false, degraded: outcome.degraded) {
                    queue.previousTargetRevision = rev
                    queue.previousTranslationState = state
                }
            }
        }
        if usable {
            recorder?.backfillHistory(text: source, target: clean, sentenceID: nil, revision: revision,
                                      replaceExisting: true)
        }
    }

    @discardableResult
    private func deliverFinal(outcome: TranslationOutcome, job: TranslationJob, source: String,
                              sentenceID: Int?, revision: Int?) -> Bool {
        guard !job.cancelled else {
            RuntimeClock.trace("补翻: 丢弃已取消作业 #\(sentenceID.map(String.init) ?? "-")")
            return false
        }
        guard !job.isExpired else {
            RuntimeClock.trace("补翻: 丢弃超期作业 #\(sentenceID.map(String.init) ?? "-")")
            return false
        }
        if job.finalDelivered { return true }
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = outcome.isDisplayable ? outcome.text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let usable = isUsable(src, clean)
        let verifyActive = gate?.processVerification.isActive == true
        let state: PendingTranslationState
        if usable && outcome.valid && !outcome.degraded {
            state = verifyActive ? .verified : .translated
        } else if usable && !outcome.degraded {
            state = .translated
        } else {
            state = .failed
        }
        // 复核上下文必须先于当前句入 context 抓取（否则会把正在复核的句子自己也当上下文）。
        let reviewContextSnapshot = reviewContextForCurrentSource(src)
        var reviewLowConfidence = false
        if let stage, sentenceID == nil || sentenceID == queue?.currentSentenceID {
            let p = stage.currentSpeechProbability
            reviewLowConfidence = p >= 0 && p < 0.55
        }
        if usable {
            noteFinalContext(source: src, target: clean)
        }
        // 统计指标只写给当前屏上的句子，避免旧句/迟到结果污染新句的 mt 时间。
        if let stage, sentenceID == nil || sentenceID == queue?.currentSentenceID {
            stage.currentMtMs = outcome.elapsed * 1000
        }
        if let gate, usable {
            gate.scheduleTranslationReview(source: src, translation: clean, sentenceID: sentenceID,
                                           revision: revision, ruleFlagged: outcome.flagged || outcome.suspiciousShort,
                                           lowConfidence: reviewLowConfidence,
                                           context: reviewContextSnapshot)
        }
        // 有队列时由 completePending 统一处理上屏、回填及历史标记，避免对同一条写两次。
        if let sid = sentenceID, let recorder {
            if usable && queue == nil && recorder.hasHistoryCue(sentenceID: sid) {
                recorder.finalizeHistory(sentenceID: sid, target: clean, revision: revision, verified: state == .verified)
            }
            if outcome.degraded || !usable,
               let idx = recorder.cues.lastIndex(where: { $0.sentenceID == sid }) {
                recorder.updateCueDegraded(idx, true)
            }
        }
        if let sid = sentenceID, let queue {
            queue.completePending(id: sid, target: usable ? clean : "", revision: revision,
                                  degraded: outcome.degraded || !usable && outcome.status != .empty,
                                  state: state, reason: outcome.reason)
        } else {
            applyFinalWithoutSentenceID(outcome: outcome, source: src, revision: revision)
        }
        RuntimeClock.trace(String(format: "补翻: %.0fms %d 字 → %d 字 state=%@ status=%@",
                                  outcome.elapsed * 1000, src.count, usable ? clean.count : 0,
                                  state.rawValue, outcome.status.rawValue))
        // 只有真正交付了可用终稿才算 settled；失败/空/过期不得缓存为完成，否则同版本永远无法重试。
        if usable {
            job.finalDelivered = true
            job.finalOutcome = outcome
        }
        return usable
    }

    // MARK: - 补翻门禁 / 定稿入口

    /// 屏上这句是否还在等定稿译文。P0-1：不再用「译文/原文长度比」触发额外补翻。
    public func maybeCompleteOnScreen() {
        syncRouteIfNeeded()
        // 根因修复（RC-1）：只有源句已终态且屏上句已经进入队列/历史（草稿或停留态）才允许补翻。
        // provisional 阶段的屏上占位不是“已入队句子”，绝不能提前发 final 翻译（否则结果无归属被丢弃）。
        guard stage.currentSourceFinal || stage.currentSentenceState == .stableFinal else { return }
        let sid = queue.currentSentenceID
        let hasHistoryRow = sid.map { id in
            recorder?.cues.contains(where: { $0.sentenceID == id && !$0.isFinal }) == true
        } ?? false
        guard stage.currentCommitted || hasHistoryRow else { return }
        guard stage.targetIsProvisional else { return }
        let src = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty else { return }
        if (admission ?? recorder?.admission)?.blockIfHistory(src, gate: "TranslationDispatcher.maybeCompleteOnScreen") == true {
            return
        }
        let dst = stage.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSourceFallback = dst.isEmpty
            || !isUsable(src, dst)
        guard isSourceFallback || queue.currentTranslationState == .placeholder
            || queue.currentTranslationState == .failed else { return }
        guard completionTries < 1, RuntimeClock.now() - lastCompletionAt > 0.8 else { return }
        completionTries += 1
        lastCompletionAt = RuntimeClock.now()
        RuntimeClock.trace("补翻: 屏上仍为占位/失败态，尝试定稿请求")
        finishTranslate(src, sentenceID: queue.currentSentenceID, revision: queue.currentSourceRevision)
    }

    /// 句子结束时补翻完整文本。P0-2：同一版本若已有在途/已完成作业，复用结果不重复请求；
    /// 同版本已有有效译文时直接跳过（不再固定 sourceRevision 重跑）。
    public func finishTranslate(_ text: String, sentenceID: Int? = nil,
                         revision: Int? = nil) {
        let src = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty else { return }
        syncRouteIfNeeded()
        // 动效探针期间不补翻：探针直接改 currentSource/currentTarget，补翻回来会中途改写老句文字、打乱帧采样。
        if animProbeActive { return }
        let resolved = resolvedRevision(sentenceID: sentenceID, revision: revision, text: src)
        let key = TranslationJobKey.make(text: src, sentenceID: sentenceID, revision: resolved,
                                         scope: currentRouteSignature())
        // 已完成的同版本有效译文：不重复请求引擎。
        if let job = jobs[key], job.finalDelivered || job.finalOutcome != nil { return }
        if let sid = sentenceID, let rev = resolved, let queue {
            if queue.currentSentenceID == sid, queue.currentSourceRevision == rev,
               (queue.currentTranslationState == .translated || queue.currentTranslationState == .verified) {
                return
            }
            if queue.previousSentenceID == sid, queue.previousSourceRevision == rev,
               (queue.previousTranslationState == .translated || queue.previousTranslationState == .verified) {
                return
            }
        }
        if finishInflight.contains(key) || finishSettled.contains(key) { return }
        finishInflight.insert(key)
        // P1-5：定稿已到，丢掉同句尚未开始的旧 preview 排队项，避免旧预览在 final 之后启动。
        if let queued = queuedPreview, sentenceID != nil, queued.sentenceID == sentenceID {
            queuedPreview = nil
        }
        cancelSupersededJobs(sentenceID: sentenceID, keepingKey: key, currentRevision: resolved)
        // 同版本预览可能继续等待定稿/校验。把预览名额交给下一句，不取消共用的定稿作业。
        if let sentenceID, inFlightPreview?.sentenceID == sentenceID {
            inFlightPreview = nil
            busy = false
            startQueuedPreviewIfAny()
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishInflight.remove(key) }
            let job = self.jobFor(source: src, sentenceID: sentenceID, revision: resolved)
            job.finalRequested = true
            job.finalDeadline = max(job.finalDeadline ?? 0, RuntimeClock.now() + 15.0)
            let outcome = await self.translateFinal(source: src, sentenceID: sentenceID, revision: resolved)
            let delivered = self.deliverFinal(outcome: outcome, job: job, source: src,
                                              sentenceID: sentenceID, revision: resolved)
            if delivered {
                if self.finishSettled.count > 512 { self.finishSettled.removeAll() }
                self.finishSettled.insert(key)
            }
        }
    }

    // MARK: - 分开识别车道定稿（复用同一单飞作业）

    public func finalizeLaneSentence(source: String, origin: CaptureSourceTag, row: Int,
                                     sentenceID: Int, revision: Int) {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.translateFinal(source: text, sentenceID: sentenceID, revision: revision)
            let clean = outcome.isDisplayable ? outcome.text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let elapsed = outcome.elapsed
            let usable = isUsable(text, clean)
            if usable {
                gate?.scheduleTranslationReview(source: text, translation: clean, sentenceID: sentenceID,
                                                revision: revision, ruleFlagged: outcome.flagged || outcome.suspiciousShort,
                                                lowConfidence: false, context: self.reviewContextForCurrentSource(text))
            }
            let degraded = outcome.degraded
            // R2-2/R2-3：不可用译文不得回填原文；队列/历史保持空译文位（failed/pending）。
            let finalTarget = usable ? clean : ""
            let cueIndex = recorder.cues.lastIndex(where: {
                $0.logRow == row && $0.origin == origin && $0.sentenceID == sentenceID
            })
            if let idx = cueIndex {
                let shouldUpdateTarget = usable || recorder.cues[idx].target.isEmpty
                if shouldUpdateTarget { recorder.updateCueTarget(idx, finalTarget) }
                recorder.updateCueDegraded(idx, degraded)
            } else if usable {
                (recorder?.subLog ?? SubtitleLog.shared).updateTarget(row: row, target: clean)
            }
            // 根因修复：车道定稿异步返回必须精确匹配句号+源文版本+原文，不能只比 source
            //（同文新句会被旧句定稿改写），且只更新目标车道，不切换活跃车道/不清身份。
            if let cap = stage.laneCaptions[origin],
               cap.sentenceID == sentenceID, cap.revision == revision, cap.source == text {
                let ownMark = cueIndex.flatMap { self.recorder.cues[$0].historyMark }
                stage.updateLaneCaption(origin: origin, target: finalTarget, provisional: false,
                                        degraded: degraded, revision: revision,
                                        historyMark: ownMark, expectedSentenceID: sentenceID,
                                        expectedSource: text,
                                        failedReason: usable ? nil : "定稿译文不可用")
            }
            if usable, let idx = cueIndex, let key = recorder.cues[idx].utteranceKey,
               stage.previousOrigin == origin, stage.previousUtteranceKey == key,
               stage.previousSource == text, recorder.cues[idx].revision == revision {
                stage.setPreviousTarget(clean, provisional: false, degraded: degraded)
            }
            RuntimeClock.trace(String(format: "lane[%@]: 定稿翻译 %.0fms %d 字 → %@",
                                      origin.displayName, elapsed * 1000, text.count,
                                      usable ? "\(finalTarget.count) 字" : "待翻译（不回填原文）"))
        }
    }

    /// 取"这句已有译文的最近一次结果"（当前路由/语言作用域内；不回退到旧语种/旧模型缓存）。
    public func cachedTranslation(for text: String, exactOnly: Bool = false) -> String? {
        syncRouteIfNeeded()
        let scope = currentRouteSignature()
        let prefix = scope.isEmpty ? "" : scope + "\u{1F}"
        let exactKey = previewKey(text)
        if let exact = previewCache[exactKey], !exact.isEmpty { return exact }
        guard !exactOnly else { return nil }
        var bestSource = ""
        var bestValue: String?
        for (key, value) in previewCache where !value.isEmpty {
            let sourceKey: String
            if prefix.isEmpty { sourceKey = key } else {
                guard key.hasPrefix(prefix) else { continue }
                sourceKey = String(key.dropFirst(prefix.count))
            }
            if text.hasPrefix(sourceKey), sourceKey.count > bestSource.count {
                bestSource = sourceKey
                bestValue = value
            }
        }
        return bestValue
    }

    // MARK: - 统一入口

    public func requestTranslation(_ text: String, arrival: Double, audioEnd: Double,
                            final: Bool, sentenceID: Int? = nil,
                            revision: Int? = nil) {
        syncRouteIfNeeded()
        // B-2：带标/已入历史的旧句不请求翻译（统一准入；不设 busy、不写 lastTranslated、不改屏幕/历史）
        if (admission ?? recorder?.admission)?.blockIfHistory(text, gate: "TranslationDispatcher.requestTranslation") == true {
            return
        }
        if final {
            finishTranslate(text, sentenceID: sentenceID, revision: revision)
            return
        }
        // 渐进式翻译开关：关闭后只翻译 final 定稿，不再对 partial 发预览翻译请求。
        if settings?.progressiveTranslationOn == false { return }
        let src = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty else { return }
        let resolved = resolvedRevision(sentenceID: sentenceID, revision: revision, text: src)
        let key = TranslationJobKey.make(text: src, sentenceID: sentenceID, revision: resolved,
                                         scope: currentRouteSignature())
        if let job = jobs[key], job.finalDelivered { return }
        if let existing = jobs[key], existing.finalDelivered || existing.finalRequested
            || existing.previewRequested || existing.previewApplied {
            return
        }
        // P1-5：不取消在途旧 preview；最多 1 个在途 + 1 个排队（排队只保留最新）。
        let now = RuntimeClock.now()
        lastFire = now
        lastTranslated = text
        let pkey = progressiveKey(sentenceID: sentenceID)
        if previewRequestedKeys.count > 256 { previewRequestedKeys.removeAll() }
        previewRequestedKeys.insert(pkey)
        let req = PendingPreviewRequest(text: src, sentenceID: sentenceID, revision: resolved,
                                        arrival: arrival, audioEnd: audioEnd)
        if inFlightPreview != nil {
            queuedPreview = req
            RuntimeClock.trace("translate: 合并预览请求 #\(sentenceID.map(String.init) ?? "-") rev=\(resolved ?? -1)（保留 1 在途 + 1 排队，不取消在途）")
            return
        }
        launchPreview(req)
    }

    /// P1-5：启动一个预览请求（调用方保证当前没有在途 preview）。
    private func launchPreview(_ req: PendingPreviewRequest) {
        syncRouteIfNeeded()
        let src = req.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty else {
            busy = false
            inFlightPreview = nil
            startQueuedPreviewIfAny()
            return
        }
        let key = TranslationJobKey.make(text: src, sentenceID: req.sentenceID, revision: req.revision,
                                         scope: currentRouteSignature())
        if let existing = jobs[key], existing.finalDelivered || existing.finalRequested
            || existing.previewRequested || existing.previewApplied {
            busy = false
            inFlightPreview = nil
            startQueuedPreviewIfAny()
            return
        }
        let job = jobFor(source: src, sentenceID: req.sentenceID, revision: req.revision)
        job.previewRequested = true
        busy = true
        inFlightPreview = job
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                // 旧作业晚回来时，新句可能已经占用预览名额。
                if self.inFlightPreview === job {
                    self.busy = false
                    self.inFlightPreview = nil
                    self.startQueuedPreviewIfAny()
                }
            }
            guard self.inFlightPreview === job, job.isActive,
                  self.settings?.progressiveTranslationOn != false else { return }
            let outcome = await self.translatePreview(source: src, sentenceID: req.sentenceID, revision: req.revision)
            guard self.jobs[key] === job, self.settings?.progressiveTranslationOn != false else { return }
            if outcome.status == .requestFailed {
                let desc = outcome.reason
                if !job.cancelled, desc != "cancelled", desc != "cancelled_or_expired" {
                    // P0-2：预览失败只写调试日志并隔离，不改后端状态、不污染错误条、不影响采集/看门狗/定稿。
                    RuntimeClock.trace("translate: 预览失败已隔离（\(desc)）")
                }
            } else {
                self.applyPreview(outcome: outcome, job: job, source: src,
                                  sentenceID: req.sentenceID, revision: req.revision)
                self.speech?.speakIncrementally()
            }
        }
    }

    /// P1-5：在途预览自然完成后，若还有排队的最新预览则启动它（只启动 1 个）。
    private func startQueuedPreviewIfAny() {
        guard inFlightPreview == nil, let next = queuedPreview else { return }
        queuedPreview = nil
        guard settings?.progressiveTranslationOn != false else { return }
        // 若同句定稿已到达/已超时（句子翻页），旧 preview 不再启动。
        if let sid = next.sentenceID {
            let hasFinal = jobs.values.contains { $0.sentenceID == sid && $0.finalRequested }
            if hasFinal { return }
        }
        launchPreview(next)
    }
}
