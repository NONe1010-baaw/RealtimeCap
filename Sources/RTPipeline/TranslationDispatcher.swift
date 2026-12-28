import Combine
import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

// MARK: - TranslationDispatcher（阶段 3.5）
//
// 翻译请求与补翻：实时渐进请求、定稿补翻、迟到译文归属判定、预览缓存、补翻计数、去重集合。
// 原 AppModel 的 busy / lastFire / lastTranslated / previewCache / completionTries / lastCompletionAt /
// finishInflight / finishSettled / animProbeActive / requestTranslation / finishTranslate /
// cachedTranslation / maybeCompleteOnScreen / updateCueTarget 原样搬出。

@MainActor
public final class TranslationDispatcher {

    public var settings: SettingsStore!
    public var stage: SubtitleStage!
    public var queue: SentenceQueue!
    public var recorder: CueRecorder!
    public var gate: ProcessGateAdapter!
    public var session: SessionController!
    public var speech: SpeechController!
    weak var coordinator: PipelineCoordinator?
    public let engine: TranslationEngine

    public var lastFire = -1.0
    public var lastTranslated = ""
    public var busy = false
    /// finishTranslate 去重：key = "sentenceID#revision"
    public var finishInflight: Set<String> = []
    public var finishSettled: Set<String> = []
    /// 实时行换得快时,译文可能为已过期的文本返回;缓存起来,等这句再成为当前行时用,
    /// 既不错配也不浪费一次翻译。
    public var previewCache: [String: String] = [:]
    /// 屏上这句已经补翻过几次(每句最多 1 次,避免刷接口)
    public var completionTries = 0
    public var lastCompletionAt: Double = 0
    /// 动效探针（RTCAP_ANIMPROBE）运行中：屏蔽 pushCurrentUp 触发的补翻，避免帧采样期间老句文字被改写。
    public var animProbeActive = false

    public init(engine: TranslationEngine) {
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

    /// 启动时复位（原 start() 里的几行）
    public func resetForStart() {
        lastTranslated = ""
        previewCache.removeAll()
    }

    /// 屏上这句的译文是否明显不完整(中文通常 ≥ 原文的 1/3)。
    /// 是就再补翻一次 —— 渐进翻译可能停在半句,不能只靠"句子结束"那一次。
    public func maybeCompleteOnScreen() {
        // 2026-12-27 P1：已有完整译文（非临时）就不再补翻；同一句最多补 1 次。
        guard stage.targetIsProvisional else { return }
        let src = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let dst = stage.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard src.count >= 12 else { return }
        guard completionTries < 1, RuntimeClock.now() - lastCompletionAt > 0.8 else { return }
        let isSourceFallback = !dst.isEmpty
            && CueText.normalizedForCompare(dst) == CueText.normalizedForCompare(src)
        let tooShort = dst.isEmpty || isSourceFallback
            || Double(dst.count) < Double(src.count) * 0.35
        guard tooShort else { return }
        completionTries += 1
        lastCompletionAt = RuntimeClock.now()
        RuntimeClock.trace("补翻: 屏上译文偏短(\(dst.count)/\(src.count)),第 \(completionTries) 次补")
        finishTranslate(src, sentenceID: queue.currentSentenceID, revision: queue.currentSourceRevision)
    }

    /// 句子结束时补翻完整文本。
    public func finishTranslate(_ text: String, sentenceID: Int? = nil,
                         revision: Int? = nil) {
        let dedupeKey: String? = sentenceID.map { "\($0)#\(revision ?? -1)" }
        if let k = dedupeKey, finishInflight.contains(k) || finishSettled.contains(k) { return }
        // 动效探针期间不补翻：探针直接改 currentSource/currentTarget，补翻回来会中途改写老句文字、打乱帧采样。
        if animProbeActive { return }
        if let k = dedupeKey {
            if finishSettled.count > 256 { finishSettled.removeAll() }
            finishInflight.insert(k)
        }
        Task { @MainActor in
            defer { if let k = dedupeKey { finishInflight.remove(k) } }
            do {
                var (out, elapsed) = try await engine.translate(text)
                // 在线通道对口语短句偶发原样返回(同一句有时翻、有时不翻)。
                // 结果等于原文时换端上通道再试一次 —— 对任何影视作品的口语对白都适用。
                if CueText.normalizedForCompare(out) == CueText.normalizedForCompare(text),
                   let offline = try? await engine.translateOffline(text),
                   CueText.normalizedForCompare(offline.0) != CueText.normalizedForCompare(text) {
                    RuntimeClock.trace("补翻: 在线未翻译,端上兜底成功")
                    out = offline.0
                    elapsed = offline.1
                }
                // 过程验证（定稿翻译）：补翻回来的完整译文也走同一套校验+修正（不重复计入「已校验句」）
                var reviewFlagged = false
                if gate.processVerification.isActive {
                    let verified = await gate.processVerifiedFinal(source: text, translation: out, elapsed: elapsed,
                                                                   countChecked: false)
                    out = verified.text
                    reviewFlagged = verified.flagged
                }
                // 归一化比较:引擎常把半角标点换成全角("甲句:…" → "甲句：…"),
                // 若只差标点,那仍是原文,不是译文 —— 用它覆盖会把正确译文写坏。
                guard !out.isEmpty,
                      CueText.normalizedForCompare(out) != CueText.normalizedForCompare(text) else {
                    RuntimeClock.trace("补翻: 两条通道都未翻译,放弃(\(text.count) 字)")
                    if let k = dedupeKey { finishSettled.insert(k) }
                    return
                }
                if let k = dedupeKey { finishSettled.insert(k) }
                if let sentenceID, let revision,
                   (queue.currentSentenceID == sentenceID && revision < queue.currentTargetRevision
                    || queue.previousSentenceID == sentenceID && revision < queue.previousTargetRevision) {
                    RuntimeClock.trace("补翻: 丢弃屏幕旧版本 #\(sentenceID) rev=\(revision)")
                    return
                }
                // 过程验证第二层：Transformer 复核（旁路异步，只排程、不阻塞）
                gate.scheduleTranslationReview(source: text, translation: out, sentenceID: sentenceID,
                                               revision: revision, ruleFlagged: reviewFlagged)
                recorder.backfillHistory(text: text, target: out, sentenceID: sentenceID,
                                         revision: revision, replaceExisting: true)
                // 屏幕上的那句也要换:补翻回来时 currentSource 可能只差标点,
                // 用等号比较会错过 → 历史是完整中文、字幕却停在半句(用户看到的就是这个)。
                let sameOnScreen = sentenceID.map { $0 == queue.currentSentenceID }
                    ?? CueText.matchesSameCue(text, stage.currentSource)
                if sameOnScreen {
                    let isLatestRevision = revision.map {
                        $0 >= queue.currentTargetRevision && $0 >= queue.currentSourceRevision
                    } ?? true
                    // 2026-12-27（字更新闪烁修复）：补翻与预览两通道写同一个 currentTarget，
                    // 写入前统一以 (revision ?? currentSourceRevision) >= currentTargetRevision 为准，旧版本一律不写。
                    let writeRev = revision ?? queue.currentSourceRevision
                    let canReplace = isLatestRevision && writeRev >= queue.currentTargetRevision
                        && (stage.targetIsProvisional || stage.currentTarget.isEmpty
                        || CueText.normalizedForCompare(stage.currentTarget)
                            == CueText.normalizedForCompare(stage.currentSource)
                        || out.count >= stage.currentTarget.count)
                    if canReplace {
                        stage.currentTarget = out
                        queue.currentTargetRevision = writeRev
                        stage.targetIsProvisional = false
                        stage.fullShownAt = RuntimeClock.now()
                        RuntimeClock.trace("补翻: 同步更新屏幕译文")
                    } else {
                        RuntimeClock.trace("补翻: 屏幕已有更完整译文,忽略较短结果")
                    }
                } else {
                    // 完整译文有时在下一句开始后才回来。pushCurrentUp 已把这句
                    // 移到上一句槽位,此时只补历史会让屏幕一直留着英文原文。
                    let sameAsPrevious = sentenceID.map { $0 == queue.previousSentenceID }
                        ?? CueText.matchesSameCue(text, stage.previousSource)
                    if sameAsPrevious {
                        let isLatestRevision = revision.map {
                            $0 >= queue.previousTargetRevision && $0 >= queue.previousSourceRevision
                        } ?? true
                        let canReplace = isLatestRevision
                            && (stage.previousTargetIsProvisional || stage.previousTarget.isEmpty
                            || CueText.normalizedForCompare(stage.previousTarget)
                                == CueText.normalizedForCompare(stage.previousSource)
                            || out.count >= stage.previousTarget.count)
                        if canReplace {
                            stage.previousTarget = out
                            queue.previousTargetRevision = revision ?? queue.previousSourceRevision
                            stage.previousTargetIsProvisional = false
                            RuntimeClock.trace("补翻: 同步更新上一句译文")
                        } else {
                            RuntimeClock.trace("补翻: 上一句已有更完整译文,忽略较短结果")
                        }
                    }
                }
                RuntimeClock.trace(String(format: "补翻: %.0fms %d 字 → %d 字", elapsed * 1000, text.count, out.count))
            } catch {
                RuntimeClock.trace("补翻失败 \(error)")
            }
        }
    }

    /// 取"这句已有译文的最近一次结果"。
    public func cachedTranslation(for text: String) -> String? {
        if let exact = previewCache[text], !exact.isEmpty { return exact }
        var bestKey = ""
        var bestValue: String?
        for (key, value) in previewCache where !value.isEmpty && text.hasPrefix(key) {
            if key.count > bestKey.count {
                bestKey = key
                bestValue = value
            }
        }
        return bestValue
    }

    public func requestTranslation(_ text: String, arrival: Double, audioEnd: Double,
                            final: Bool, sentenceID: Int? = nil,
                            revision: Int? = nil) {
        if !final { busy = true }
        lastFire = RuntimeClock.now()
        lastTranslated = text

        Task {
            defer { if !final { busy = false } }
            do {
                var (translated, elapsed) = try await engine.translate(text)
                var reviewFlagged = false
                // 过程验证：定稿 → 校验+修正（重试/兜底/降级）；递进 → 不合格草稿压回等定稿
                if final {
                    let v = await gate.processVerifiedFinal(source: text, translation: translated, elapsed: elapsed)
                    translated = v.text; elapsed = v.elapsed; reviewFlagged = v.flagged
                } else if let _ = gate.processProgressiveGate(source: text, draft: translated, sentenceID: sentenceID) {
                    translated = ""
                }
                stage.currentMtMs = elapsed * 1000
                // 定稿的译文按 id 回填到队列,不再直接写全局 currentTarget ——
                // 迟到的译文一旦写全局,就会落到"当前是别的句子"的身上。
                if final, let id = sentenceID {
                    let usable = !translated.isEmpty
                        && CueText.normalizedForCompare(translated) != CueText.normalizedForCompare(text)
                    // 过程验证第二层：Transformer 复核（旁路异步，只排程、不改本次返回）
                    if usable {
                        gate.scheduleTranslationReview(source: text, translation: translated, sentenceID: id,
                                                       revision: revision, ruleFlagged: reviewFlagged)
                    }
                    queue.completePending(id: id, target: usable ? translated : "",
                                          revision: revision)
                    return
                }
                // 实时行的译文:返回时 currentSource 可能已经换成下一句了。
                let belongsToLiveLine = sentenceID.map { $0 == queue.currentSentenceID }
                    ?? (!stage.currentSource.isEmpty && (text == stage.currentSource
                        || stage.currentSource.hasPrefix(text)
                        || text.hasPrefix(stage.currentSource)))
                let belongsToPreviousLine = sentenceID.map { $0 == queue.previousSentenceID }
                    ?? (!stage.previousSource.isEmpty && (text == stage.previousSource
                        || stage.previousSource.hasPrefix(text)
                        || text.hasPrefix(stage.previousSource)))
                // 不管这份译文属于当前行还是已经被顶掉的旧句,都先试着回填历史
                recorder.backfillHistory(text: text, target: translated, sentenceID: sentenceID,
                                         revision: revision)

                let isUsableTranslation = !translated.isEmpty
                    && CueText.normalizedForCompare(translated) != CueText.normalizedForCompare(text)

                if belongsToLiveLine {
                    let isNewerRevision = revision.map { $0 > queue.currentTargetRevision } ?? true
                    // 2026-12-27（字更新闪烁修复）：
                    // ① 只有「屏上还是占位」（空 / 等于原文）时，预览译文才标成灰色（targetIsProvisional = true）。
                    // ② 「不许变短」只对真正的译文生效（占位可以随时被替换）——去掉按 provisional 的判断。
                    let wasPlaceholder = stage.currentTarget.isEmpty
                        || CueText.normalizedForCompare(stage.currentTarget) == CueText.normalizedForCompare(stage.currentSource)
                    let wouldShrink = !stage.currentTarget.isEmpty && !wasPlaceholder
                        && translated.count < stage.currentTarget.count
                    if isUsableTranslation, isNewerRevision, !wouldShrink {
                        stage.currentTarget = translated
                        queue.currentTargetRevision = revision ?? queue.currentSourceRevision
                        if wasPlaceholder {
                            stage.targetIsProvisional = true
                            if !stage.progressiveRecorded {
                                stage.progressiveRecorded = true
                                stage.progressiveLatencyMs = max(0, RuntimeClock.now() - stage.cueStartedAt) * 1000
                            }
                        }
                        if !stage.targetIsProvisional { stage.fullShownAt = RuntimeClock.now() }
                    } else if isUsableTranslation, !isNewerRevision {
                        RuntimeClock.trace("渐进: 丢弃旧版本译文 rev=\(revision ?? -1) 当前=\(queue.currentTargetRevision)")
                    }
                    RuntimeClock.trace("渐进: 应用预览译文(\(translated.count) 字, 行 \(stage.currentSource.count) 字)")
                } else if belongsToPreviousLine {
                    let isNewerRevision = revision.map { $0 > queue.previousTargetRevision } ?? true
                    let wouldShrink = !stage.previousTarget.isEmpty
                        && stage.previousTarget != stage.previousSource
                        && translated.count < stage.previousTarget.count
                    if isUsableTranslation, isNewerRevision, !wouldShrink {
                        stage.previousTarget = translated
                        queue.previousTargetRevision = revision ?? queue.previousSourceRevision
                        stage.previousTargetIsProvisional = true
                        RuntimeClock.trace("渐进: 迟到译文补到上一句(\(translated.count) 字)")
                    } else if isUsableTranslation, !isNewerRevision {
                        RuntimeClock.trace("渐进: 丢弃上一句旧版本译文 rev=\(revision ?? -1) 当前=\(queue.previousTargetRevision)")
                    }
                    if isUsableTranslation {
                        previewCache[text] = translated
                        if previewCache.count > 8 {
                            previewCache.removeValue(forKey: previewCache.keys.first!)
                        }
                    }
                } else if isUsableTranslation {
                    // 这句已经被下一行顶掉了:缓存起来,它再回来时直接命中。
                    previewCache[text] = translated
                    if previewCache.count > 8 { previewCache.removeValue(forKey: previewCache.keys.first!) }
                    RuntimeClock.trace("translate: 预览译文先缓存(\(text.count) 字)")
                    return
                }
                if final {
                    // 定稿不撤屏:留在原处等「字幕停留」到期,或等下一句把它顶上去。
                    coordinator?.commitCurrent(final: true, leaveOnScreen: true)
                } else {
                    // 字幕已经往前推了一段,声音就跟到这一段。
                    speech.speakIncrementally()
                }
            } catch {
                // 不再静默。网络抖动很常见,记一次日志即可,不要把每句都弹成错误。
                let desc = "\(error)"
                RuntimeClock.trace("translate error: \(desc)")
                engine.noteBackend("重试中")
                if session.errorText == nil {
                    session.errorText = "翻译失败:\(desc)"
                }
            }
        }
    }
}