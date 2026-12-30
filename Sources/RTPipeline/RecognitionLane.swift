import AVFoundation
import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify

/// 「分开识别并标来源」的一条识别车道：独立 ASRFeed + 识别后端 + 当前句/端点状态。
/// 两条车道共用翻译引擎与历史/字幕舞台（通过 PipelineCoordinator 的扩展编排）。
@MainActor
public final class RecognitionLane {

    public let origin: CaptureSourceTag
    public let feed = ASRFeed()
    public private(set) var backend: ASRBackend?
    public private(set) var plan: ASRPlan = .none
    public weak var coordinator: PipelineCoordinator?
    /// 0.2.14：本车道音频中断重复 final 护栏（与主路同一判据）。
    public let repeatedFinalGuard = RepeatedFinalGuard()

    // 当前句
    public var currentSource = ""
    public var currentTarget = ""
    public var targetIsProvisional = false
    /// F6：定稿翻译降级（保留原文/未修正结果）标记
    public var degraded = false
    /// F5：端点验证本句是否已记过「多等一小段」/「超长强切标记」
    public var endpointWaitLogged = false
    public var endpointLongLogged = false
    public var cueStartedAt: Double = 0
    public var lastResultAt: Double = 0
    public var sourceRevision = 0
    public var sentenceID = 0
    /// HV-32：本车道当前/最近提交话语实例 key（同文重复只要 key 不同就是新句）。
    public var currentUtteranceKey: UtteranceKey?
    public var lastCommittedUtteranceKey: UtteranceKey?
    public var lastSettledUtteranceKey: UtteranceKey?
    /// HV-34：终态/声学证据（provisional 只显示不入历史）
    public var currentSentenceState: SentenceState?
    public var currentVoicedMs: Int = -1
    public var currentSpeechProbability: Double = -1.0

    // 渐进翻译节流
    public var lastTranslated = ""
    public var lastFire: Double = 0
    public var busy = false

    // 判重 / 回填
    public var lastCommittedSource = ""
    public var lastCommittedAt: Double = 0
    public var lastCommittedRow: Int?
    public var lastCommittedProvisional = false
    public var lastSettledRangeEnd: Double = -1
    public var lastSettledText = ""
    public var lastSettledAt: Double = 0

    public init(origin: CaptureSourceTag, coordinator: PipelineCoordinator) {
        self.origin = origin
        self.coordinator = coordinator
    }

    public func attach(backend: ASRBackend, plan: ASRPlan) {
        self.backend = backend
        self.plan = plan
        feed.set(backend)
    }

    public func replaceBackend(_ newBackend: ASRBackend, plan: ASRPlan) {
        let old = backend
        backend = newBackend
        self.plan = plan
        feed.set(newBackend)
        old?.finish()
    }

    public func detachBackend() {
        feed.set(nil)
        backend?.finish()
        backend = nil
        plan = .none
    }

    public func ingest(_ buffer: AVAudioPCMBuffer) {
        feed.ingest(buffer)
    }
}

extension PipelineCoordinator {

    // MARK: 双车道管理

    /// 创建两条独立识别车道（各自一个识别后端实例）。成功时释放单路主后端，避免多跑一套。
    @discardableResult
    public func startSeparateLanes(plan: ASRPlan? = nil) async -> Bool {
        guard lanes.isEmpty else { return true }
        let finalPlan = plan ?? (session.asrActivePlan == .none ? session.desiredASRPlan() : session.asrActivePlan)
        var createdSys: ASRBackend?
        do {
            let sys = RecognitionLane(origin: .system, coordinator: self)
            let mic = RecognitionLane(origin: .mic, coordinator: self)
            let bSys = try await session.makeBackend(finalPlan, origin: .system)
            createdSys = bSys
            let bMic = try await session.makeBackend(finalPlan, origin: .mic)
            sys.attach(backend: bSys, plan: finalPlan)
            mic.attach(backend: bMic, plan: finalPlan)
            lanes[.system] = sys
            lanes[.mic] = mic
            session.finishMainBackendForSeparate()
            session.asrActivePlan = finalPlan
            stage.clearLanes()
            RuntimeClock.trace("lane: 分开识别已启动 两条车道 plan=\(finalPlan.tag)")
            Log.write("capture: 分开识别双车道启动 plan=\(finalPlan.tag)")
            return true
        } catch {
            createdSys?.finish()
            RuntimeClock.trace("lane: 分开识别启动失败 \(error)")
            Log.write("capture: 分开识别启动失败 \(error)")
            session.errorText = "分开识别启动失败：\(error)"
            return false
        }
    }

    public func finishSeparateLanes() {
        guard !lanes.isEmpty else { return }
        for lane in lanes.values { lane.detachBackend() }
        lanes.removeAll()
        recentSystemTexts.removeAll()
        stage.clearLanes()
        RuntimeClock.trace("lane: 分开识别已停止")
    }

    /// 暂停/继续时按新的「双源识别方式」切换识别装配（保持暂停期间不丢已有车道状态）。
    /// 返回 false = 识别后端准备失败；调用方必须保持暂停，不能带着空识别继续采。
    @discardableResult
    public func syncRecognitionMode(separate: Bool) async -> Bool {
        if separate && lanes.isEmpty {
            return await startSeparateLanes()
        } else if !separate && !lanes.isEmpty {
            finishSeparateLanes()
            return await session.ensureMainBackend()
        } else if separate && !lanes.isEmpty {
            // 已有车道保留（暂停期间后端未销毁，继续后快速恢复）
            return true
        } else {
            return await session.ensureMainBackend()
        }
    }

    /// 自动兜底 / 手动切换：两条车道一起换新后端，旧后端 finish。
    public func switchLaneBackends(to plan: ASRPlan) async throws {
        guard let sys = lanes[.system], let mic = lanes[.mic] else { return }
        var createdSys: ASRBackend?
        do {
            let bSys = try await session.makeBackend(plan, origin: .system)
            createdSys = bSys
            let bMic = try await session.makeBackend(plan, origin: .mic)
            sys.replaceBackend(bSys, plan: plan)
            mic.replaceBackend(bMic, plan: plan)
            session.asrActivePlan = plan
        } catch {
            createdSys?.finish()
            throw error
        }
    }

    // MARK: 输入与事件

    public func handleLaneBuffer(_ buffer: AVAudioPCMBuffer, origin: CaptureSourceTag) {
        lanes[origin]?.ingest(buffer)
    }

    public func handleLaneEvent(_ origin: CaptureSourceTag, _ event: ASREvent) {
        guard let lane = lanes[origin] else { return }
        switch event {
        case .log(let msg):
            RuntimeClock.trace("\(origin.displayName)lane: \(msg)")
        case .failure(let msg):
            RuntimeClock.trace("\(origin.displayName)lane: 失败 \(msg)")
            session.errorText = "\(origin.fullName)识别失败：\(msg)"
        case .result(let t):
            handleLaneResult(origin: origin, text: t.text, rangeEnd: t.rangeEnd,
                             isSettled: t.isSettled, rangeStart: t.rangeStart,
                             utteranceMeta: t.utterance)
            _ = lane
        }
    }

    public func handleLaneResult(origin: CaptureSourceTag, text rawText: String,
                                 rangeEnd: Double, isSettled: Bool,
                                 rangeStart: Double? = nil, utteranceMeta: UtteranceMeta? = nil,
                                 explicitKey: UtteranceKey? = nil) {
        guard let lane = lanes[origin] else { return }
        let raw = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let now = RuntimeClock.now()
        lane.lastResultAt = now
        gate.processVerification.recordRawASR()
        let meta = utteranceMeta
        let metaState = meta?.sentenceState
        let isFinalEvent = metaState == .stableFinal || (metaState == nil && isSettled)
        let isProvisionalEvent = metaState == .provisional
        let voicedMs = meta?.voicedMs ?? -1
        let speechProb = meta?.speechProbability ?? -1.0
        let stableEvidence: Bool? = isFinalEvent
            ? (metaState == .stableFinal ? true : nil) : nil
        guard var text = gate.applyProcessRecognition(
            raw,
            voicedMs: voicedMs >= 0 ? voicedMs : nil,
            stableDecodeEvidence: stableEvidence,
            speechProbability: speechProb >= 0 ? speechProb : nil,
            allowProvisional: isProvisionalEvent) else { return }
        gate.processVerification.recordKeptASR()
        if isProvisionalEvent {
            gate.processVerification.recordProvisional()
        } else if isFinalEvent {
            gate.processVerification.recordStableFinal()
        }
        if voicedMs >= 0 {
            gate.processVerification.recordVoiceEvidence(voicedMs: voicedMs,
                                                         speechProbability: speechProb)
        }
        let key = explicitKey ?? makeUtteranceKey(origin: origin, meta: utteranceMeta,
                                                  rangeStart: rangeStart ?? max(0, rangeEnd - 0.2),
                                                  rangeEnd: rangeEnd, isSettled: isFinalEvent,
                                                  currentKey: lane.currentUtteranceKey)
        let replayCandidate = utteranceMeta?.isReplayCandidate ?? false
        if isFinalEvent {
            let ep = utteranceMeta?.streamEpoch ?? key.streamEpoch
            let sq = utteranceMeta?.seq ?? key.seq
            let rev = utteranceMeta?.revision ?? 0
            let a0 = utteranceMeta?.audioStartMs ?? key.audioStartMs
            let a1 = utteranceMeta?.audioEndMs ?? key.audioEndMs
            let br = utteranceMeta?.boundaryReason ?? "backend_final"
            RuntimeClock.trace("\(origin.displayName)lane sentence-final: key=epoch\(ep)#seq\(sq) rev=\(rev) audio=[\(a0),\(a1)] boundary=\(br)")
        }
        if isFinalEvent, !replayCandidate,
           admission.utterance(for: key) == nil,
           lane.repeatedFinalGuard.shouldDrop(text: text,
                                              epoch: key.streamEpoch,
                                              startMs: key.audioStartMs,
                                              endMs: key.audioEndMs,
                                              voicedMs: voicedMs) {
            RuntimeClock.trace("admission[\(origin.displayName)]: 音频中断重复 final 拦截 epoch\(key.streamEpoch)#seq\(key.seq) [\(String(text.prefix(24)))] (无新增有效语音)")
            return
        }
        // HV-33：句子边界只认桥端 sentenceKey；同 key revision 原位更新，新 key 才换句。
        let sameKeyRevisionUpdate = lane.currentUtteranceKey == key
            && !lane.currentSource.isEmpty
        if sameKeyRevisionUpdate, !replayCandidate {
            gate.processVerification.recordAdmitted()
        } else {
            switch admission.admit(text: text, origin: origin,
                                   gate: "RecognitionLane.handleLaneResult-\(origin.rawValue)",
                                   utteranceKey: key, isReplayCandidate: replayCandidate,
                                   isFinal: isFinalEvent) {
            case .reject:
                // 现场车道与电脑车道 ±3s 内的同一句属于 L3 回声重复：保留既有 echo 日志与清理语义。
                if origin == .mic, isEchoDuplicateForMic(text, at: now) {
                    dropEchoDuplicate(origin: origin, text: text)
                }
                return
            case .split(let kept, let rejected):
                gate.processVerification.recordAdmitted(kept.count)
                RuntimeClock.trace("admission[\(origin.displayName)]: 混合块保留 \(kept.count) 句新句 / 拒绝 \(rejected.count) 句旧句")
                guard !kept.isEmpty else { return }
                text = kept.joined(separator: " ")
            case .accept:
                gate.processVerification.recordAdmitted()
                break
            }
        }

        if isFinalEvent {
            lane.repeatedFinalGuard.noteAccepted(text: text, epoch: key.streamEpoch,
                                                 startMs: key.audioStartMs,
                                                 endMs: key.audioEndMs,
                                                 voicedMs: voicedMs)
            lane.lastSettledText = text
            lane.lastSettledRangeEnd = rangeEnd
            lane.lastSettledUtteranceKey = key
            lane.lastSettledAt = now
        }

        // HV-33：不同 sentenceKey = 新一句；同一 key revision 原位更新（不做文本相似度合并）。
        if !lane.currentSource.isEmpty, lane.currentUtteranceKey != key {
            let finished = lane.currentSource
            if lane.currentSentenceState == .provisional {
                // HV-34：provisional 只显示、不入历史；新句到来直接丢弃上一 provisional 屏显
                RuntimeClock.trace("\(origin.displayName)lane: provisional 换句丢弃 \(String(finished.prefix(12))) → \(String(text.prefix(12)))")
                lane.currentSource = ""
                lane.currentTarget = ""
                lane.currentUtteranceKey = nil
                lane.targetIsProvisional = false
                lane.busy = false
                lane.currentSentenceState = nil
                lane.currentVoicedMs = -1
                lane.currentSpeechProbability = -1.0
            } else {
                RuntimeClock.trace("\(origin.displayName)lane: 换句 \(String(finished.prefix(12))) → \(String(text.prefix(12)))")
                commitLane(origin, final: true)
            }
        }
        guard let laneNow = lanes[origin] else { return }
        let oldSource = laneNow.currentSource
        if laneNow.currentSource.isEmpty {
            laneNow.currentUtteranceKey = key
            laneNow.cueStartedAt = now
            laneNow.sourceRevision = 0
            laneNow.sentenceID = queue.nextSentenceID
            queue.nextSentenceID += 1
            laneNow.lastTranslated = ""
            laneNow.lastFire = 0
            laneNow.busy = false
            laneNow.targetIsProvisional = true
            laneNow.degraded = false
            laneNow.endpointWaitLogged = false
            laneNow.endpointLongLogged = false
            laneNow.currentSentenceState = metaState
            laneNow.currentVoicedMs = voicedMs
            laneNow.currentSpeechProbability = speechProb
        }
        if text != oldSource {
            laneNow.sourceRevision += 1
        }
        let sameLine = oldSource.isEmpty || laneNow.currentUtteranceKey == key
        laneNow.currentSource = text
        laneNow.currentSentenceState = metaState
        laneNow.currentVoicedMs = voicedMs
        laneNow.currentSpeechProbability = speechProb
        if laneNow.currentTarget.isEmpty || !sameLine || !CueText.canExtendPreview(from: oldSource, to: text) {
            // R2-2/R2-3：新句还没译文时保持空译文位（pending），不能把原文塞进 target。
            laneNow.currentTarget = ""
            laneNow.targetIsProvisional = true
        }
        // 字幕体验根因：实时事件走显式 presentLane（活跃车道显式切换、身份按句号/实例管理）。
        stage.presentLane(origin: origin, source: laneNow.currentSource,
                          target: laneNow.currentTarget, provisional: laneNow.targetIsProvisional,
                          degraded: laneNow.degraded, sentenceID: laneNow.sentenceID,
                          revision: laneNow.sourceRevision, utteranceKey: key,
                          sentenceState: metaState, voicedMs: voicedMs,
                          speechProbability: speechProb)

        let grew = text.count - laneNow.lastTranslated.count >= 4
        let waited = now - laneNow.lastFire >= 0.55
        let isShort = text.count <= 24
        if settings.progressiveTranslationOn && !laneNow.busy && text != laneNow.lastTranslated && (grew || waited || isShort) {
            laneNow.busy = true
            laneNow.lastTranslated = text
            laneNow.lastFire = now
            requestLaneTranslation(origin: origin, text: text, revision: laneNow.sourceRevision)
        }
        // 桥端 stable_final：双车道由句子事件定稿入史（不再等 App 墙钟端点）。
        if isFinalEvent {
            commitLane(origin, final: true, keepDisplay: true)
        }
    }

    /// L3 回声重复丢弃：保留原日志与清理语义（C 之后由 HistoryGate 拦住，不再依赖模糊回放规则）。
    private func dropEchoDuplicate(origin: CaptureSourceTag, text: String) {
        let msg = "echo: 丢弃现场重复句 \(String(text.prefix(24)))"
        Log.write(msg)
        RuntimeClock.trace(msg)
        if let lane = lanes[origin] {
            lane.currentSource = ""
            lane.currentTarget = ""
            lane.currentUtteranceKey = nil
            lane.targetIsProvisional = false
            lane.busy = false
            lane.currentSentenceState = nil
            lane.currentVoicedMs = -1
            lane.currentSpeechProbability = -1.0
        }
        stage.clearLane(origin: origin, keepDisplay: false)
    }

    // MARK: 渐进翻译

    private func requestLaneTranslation(origin: CaptureSourceTag, text: String, revision: Int) {
        guard let lane = lanes[origin] else { return }
        // B-2：带标旧句不请求翻译
        if admission.blockIfHistory(text, gate: "RecognitionLane.requestLaneTranslation") {
            lane.busy = false
            return
        }
        // 根因修复：异步请求返回时必须同时核对句号+话语实例+源文版本；只比 source/revision
        // 会把同文新句（新句号、revision 同为 1）误判为旧请求命中。
        let requestSentenceID = lane.sentenceID
        let requestKey = lane.currentUtteranceKey
        let requestRevision = revision
        let requestText = text
        let eng = engine
        Task { @MainActor [weak self, weak lane] in
            guard let self, let lane else { return }
            var translated: String?
            do {
                let (raw, _) = try await eng.translate(text)
                var out = TranslationText.subtitleContent(raw)
                // 过程验证（递进翻译）：不合格草稿压回、等定稿
                if !out.isEmpty, let _ = gate.processProgressiveGate(source: text, draft: out,
                                                                      sentenceID: requestSentenceID) {
                    out = ""
                }
                if !out.isEmpty,
                   TranslationText.isUsableTranslation(source: text, target: out, targetLocale: self.settings.targetLocale) {
                    translated = out
                }
            } catch {
                RuntimeClock.trace("\(origin.displayName)lane: 翻译失败 \(error)")
            }
            if lane.sentenceID == requestSentenceID, lane.sourceRevision == requestRevision,
               lane.lastTranslated == requestText {
                lane.busy = false
            }
            if let out = translated {
                if lane.currentSource == requestText, lane.sourceRevision == requestRevision,
                   lane.sentenceID == requestSentenceID, lane.currentUtteranceKey == requestKey,
                   self.lanes[origin] === lane {
                    lane.currentTarget = out
                    lane.targetIsProvisional = false
                    self.stage.updateLaneCaption(origin: origin, target: out, provisional: false,
                                                 degraded: lane.degraded, revision: requestRevision,
                                                 expectedSentenceID: requestSentenceID,
                                                 expectedSource: requestText)
                } else if lane.lastCommittedSource == requestText, let row = lane.lastCommittedRow,
                          let idx = self.recorder.cues.lastIndex(where: { $0.logRow == row && $0.origin == origin }) {
                    if !self.recorder.cues[idx].targetState.isDisplayable
                        || self.recorder.cues[idx].target.isEmpty {
                        self.recorder.updateCueTarget(idx, out)
                        RuntimeClock.trace("\(origin.displayName)lane: 补翻回填 [\(String(out.prefix(20)))]")
                    }
                }
            } else if lane.currentSource == requestText, lane.sourceRevision == requestRevision,
                      lane.sentenceID == requestSentenceID, lane.currentUtteranceKey == requestKey,
                      lane.targetIsProvisional, self.lanes[origin] === lane {
                lane.targetIsProvisional = false
                self.stage.updateLaneCaption(origin: origin, target: lane.currentTarget,
                                             provisional: false, degraded: lane.degraded,
                                             revision: requestRevision,
                                             expectedSentenceID: requestSentenceID,
                                             expectedSource: requestText)
            }
        }
    }

    // MARK: 端点与提交

    public func tickLaneEndpoints() {
        // HV-33 B-3：源句边界由桥端句子事件决定；App 端点计时器不再提交/切分源句。
    }

    public func commitAllLanes(final: Bool = true, keepDisplay: Bool = false) {
        guard !lanes.isEmpty else { return }
        for origin in [CaptureSourceTag.system, .mic] {
            commitLane(origin, final: final, keepDisplay: keepDisplay)
        }
    }

    /// 现场车道 L3 文本去重：与电脑车道 ±3s 内已提交句相似 → 丢弃现场句。
    private func isEchoDuplicateForMic(_ text: String, at now: Double) -> Bool {
        let norm = CueText.normalizedForCompare(text)
        for item in recentSystemTexts {
            guard abs(now - item.at) <= 3.0 else { continue }
            // HV-33 B-4：回声只按来源+时间重叠且同文（精确归一化）判断；不再用近似相似度吞另一车道新句。
            if CueText.normalizedForCompare(item.source) == norm {
                return true
            }
        }
        return false
    }

    public func commitLane(_ origin: CaptureSourceTag, final: Bool, keepDisplay: Bool = false) {
        guard let lane = lanes[origin] else { return }
        let src = lane.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = RuntimeClock.now()
        guard !src.isEmpty else {
            stage.clearLane(origin: origin, keepDisplay: false)
            return
        }
        if lane.currentSentenceState == .provisional {
            // HV-34：provisional 不得进入历史/拿 HistoryMark/触发定稿补念
            RuntimeClock.trace("\(origin.displayName)lane: 拒绝提交 provisional（不入历史）[\(String(src.prefix(16)))]")
            lane.currentSource = ""
            lane.currentTarget = ""
            lane.currentUtteranceKey = nil
            lane.targetIsProvisional = false
            lane.currentSentenceState = nil
            lane.currentVoicedMs = -1
            lane.currentSpeechProbability = -1.0
            // 被拒的 provisional 不再留在屏幕/车道上（keepDisplay 只服务于“成功提交的末句保留显示”）。
            stage.clearLane(origin: origin, keepDisplay: false)
            return
        }
        if origin == .mic, isEchoDuplicateForMic(src, at: now) {
            let msg = "echo: 丢弃现场重复句 \(String(src.prefix(24)))"
            Log.write(msg)
            RuntimeClock.trace(msg)
            lane.currentSource = ""
            lane.currentTarget = ""
            lane.targetIsProvisional = false
            lane.busy = false
            stage.clearLane(origin: origin, keepDisplay: false)
            return
        }
        // HV-32：仅同一话语实例在极短时间内重复提交才跳过；同文新实例（不同 key）正常写新历史行。
        if !lane.lastCommittedSource.isEmpty,
           now - lane.lastCommittedAt < 3.0,
           lane.lastCommittedUtteranceKey != nil,
           lane.lastCommittedUtteranceKey == lane.currentUtteranceKey {
            RuntimeClock.trace("\(origin.displayName)lane: 跳过同实例重复定稿")
            lane.currentSource = ""
            lane.currentTarget = ""
            lane.currentUtteranceKey = nil
            lane.targetIsProvisional = false
            stage.clearLane(origin: origin, keepDisplay: false)
            return
        }
        // R2-2/R2-3：译文不可用时保持空译文位（待翻译/失败），绝不写原文。
        var target = lane.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        if !TranslationText.isUsableTranslation(source: src, target: target, targetLocale: self.settings.targetLocale) {
            target = ""
        }
        // B-2：双车道写历史统一经准入层登记唯一 HistoryMark，落盘行尾带 #mark=<id>，Cue 挂同一 mark
        if admission.blockIfHistory(src, gate: "RecognitionLane.commitLane-\(origin.rawValue)") {
            lane.currentSource = ""
            lane.currentTarget = ""
            stage.clearLane(origin: origin, keepDisplay: false)
            return
        }
        let key = lane.currentUtteranceKey
        let mark0 = admission.registerHistory(text: src, origin: origin, row: nil, utteranceKey: key)
        let row = SubtitleLog.shared.append(source: src, target: target, origin: origin, markID: mark0?.id)
        var mark = mark0
        if let id = mark0?.id {
            admission.setHistoryRow(id: id, row: row)
            mark?.row = row
        }
        let cueTargetState: TargetState = target.isEmpty
            ? .pending
            : (lane.targetIsProvisional ? .provisional(target) : .final(target, verified: false))
        recorder.cues.append(Cue(
            source: src, target: target, targetState: cueTargetState,
            isFinal: final, asrMs: 0, mtMs: 0,
            sentenceID: lane.sentenceID, revision: lane.sourceRevision, logRow: row, origin: origin,
            spokenAt: Date(), degraded: lane.degraded, historyMark: mark, utteranceKey: key))
        if recorder.cues.count > CueRecorder.maxCuesInMemory {
            recorder.cues.removeFirst(recorder.cues.count - CueRecorder.maxCuesInMemory)
        }
        if origin == .system {
            recentSystemTexts.append((src, now))
            recentSystemTexts.removeAll { now - $0.at > 6.0 }
        }
        lane.lastCommittedSource = src
        lane.lastCommittedAt = now
        lane.lastCommittedUtteranceKey = key
        lane.lastCommittedRow = row
        lane.lastCommittedProvisional = target.isEmpty && lane.targetIsProvisional
        if lane.lastCommittedProvisional {
            RuntimeClock.trace("cue[\(origin.displayName)]: 提交占位句，定稿后补翻")
        }
        // 分开识别共用同一套定稿翻译 / 过程验证 / Transformer 复核（与单路一致）。
        if final {
            dispatcher.finalizeLaneSentence(source: src, origin: origin, row: row,
                                            sentenceID: lane.sentenceID, revision: lane.sourceRevision)
        }
        RuntimeClock.trace("cue[\(origin.displayName)]: \(String(src.prefix(24))) => \(String(target.prefix(24))) row=\(row)")
        lane.currentSource = ""
        lane.currentTarget = ""
        lane.currentUtteranceKey = nil
        lane.targetIsProvisional = false
        lane.degraded = false
        lane.endpointWaitLogged = false
        lane.endpointLongLogged = false
        lane.currentSentenceState = nil
        lane.currentVoicedMs = -1
        lane.currentSpeechProbability = -1.0
        // 翻译若还在途：保持 busy 直到回来/被新句开启重置；回填按 lastCommittedRow 找。
        // 保留展示时把 mark/key 存为该车道自己的身份（非活跃车道也保留，不能只写在 current* 上）。
        stage.markLaneCommitted(origin: origin, historyMark: mark, utteranceKey: key)
        stage.clearLane(origin: origin, keepDisplay: keepDisplay)
    }
}