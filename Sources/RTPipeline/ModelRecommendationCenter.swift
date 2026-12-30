import Combine
import Foundation
import RTCore
import RTASR
import RTModel
import RTModels

// MARK: - 本机模型推荐中心（RTUI / AppModel 共用唯一状态源）

@MainActor
public final class ModelRecommendationCenter: ObservableObject {
    public typealias CandidateProvider = @MainActor (ModelStage, RunMode, HardwareProfile) -> [ModelCandidate]

    @Published public private(set) var recommendations: [ModelStage: ModelRecommendation] = [:]
    @Published public private(set) var isBenchmarking = false
    @Published public private(set) var progressText = ""
    @Published public private(set) var lastError: String?
    @Published public private(set) var lastBenchmarkAt: Date?

    /// 由 AppModel 注入：会话运行中不启动/继续测速；开始会话时由 AppModel 调 cancelBenchmark()。
    public var isRunningProvider: () -> Bool = { false }

    private let settings: SettingsStore
    private let store: ModelRecommendationStore
    private let benchmarker: ModelBenchmarking
    private let hardwareProvider: () -> HardwareProfile
    private let candidateProvider: CandidateProvider

    private var cacheEntries: [String: CachedModelBenchmark] = [:]
    private var currentRunMode: RunMode = .autoFallback
    private var generation = 0
    private var benchmarkTask: Task<Void, Never>?

    public init(settings: SettingsStore,
                store: ModelRecommendationStore = ModelRecommendationStore(),
                benchmarker: ModelBenchmarking = RealModelBenchmarker(),
                hardwareProvider: @escaping () -> HardwareProfile = { HardwareProfile.current() },
                candidateProvider: CandidateProvider? = nil) {
        self.settings = settings
        self.store = store
        self.benchmarker = benchmarker
        self.hardwareProvider = hardwareProvider
        self.candidateProvider = candidateProvider ?? Self.buildCandidates
        self.currentRunMode = settings.runMode
        refresh(runMode: settings.runMode)
    }

    // MARK: 读状态

    public func recommendation(for stage: ModelStage) -> ModelRecommendation {
        recommendations[stage] ?? ModelRecommendation(stage: stage)
    }

    public func hasAnyMeasurement(for stage: ModelStage) -> Bool {
        cacheEntries.values.contains { $0.stage == stage }
    }

    public func isRecommended(stage: ModelStage, modelID: String?) -> Bool {
        guard let modelID else { return false }
        return recommendation(for: stage).recommendedModelID == modelID
    }

    /// 当前选择不是推荐模型时，仅提示，不改设置。
    public func currentSelectionDiffersFromRecommendation(stage: ModelStage, currentModelID: String?) -> Bool {
        let rec = recommendation(for: stage)
        guard let recommended = rec.recommendedModelID, let current = currentModelID else { return false }
        return recommended != current
    }

    /// 测速按钮文案/状态；UI 直接读 isBenchmarking/progressText。
    public var canStartBenchmark: Bool { !isBenchmarking && !isRunningProvider() }

    // MARK: 缓存与重算

    public func refresh(runMode: RunMode? = nil) {
        let mode = runMode ?? settings.runMode
        currentRunMode = mode
        let hw = hardwareProvider()
        let loaded = store.load()
        var valid: [String: CachedModelBenchmark] = [:]
        if let loaded, loaded.hardwareFingerprint == hw.fingerprint,
           loaded.ruleVersion == hw.ruleVersion,
           loaded.schemaVersion == 1 {
            let candidates = allCandidates(mode: mode, hardware: hw)
            let byKey = Dictionary(uniqueKeysWithValues: candidates.map {
                (ModelBenchmarkResult.key(stage: $0.stage, modelID: $0.modelID), $0)
            })
            for (key, entry) in loaded.entries {
                guard let c = byKey[key],
                      c.modelFileFingerprint == entry.modelFileFingerprint,
                      entry.stage == c.stage,
                      entry.modelID == c.modelID,
                      entry.result.stage == entry.stage,
                      entry.result.modelID == entry.modelID,
                      entry.result.machineFingerprint == hw.fingerprint else { continue }
                valid[key] = entry
            }
        }
        cacheEntries = valid
        recompute(mode: mode, hardware: hw)
    }

    private func allCandidates(mode: RunMode, hardware: HardwareProfile) -> [ModelCandidate] {
        ModelStage.allCases.flatMap { candidateProvider($0, mode, hardware) }
    }

    private func recompute(mode: RunMode, hardware: HardwareProfile) {
        var out: [ModelStage: ModelRecommendation] = [:]
        for stage in ModelStage.allCases {
            let candidates = candidateProvider(stage, mode, hardware)
            let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.modelID, $0) })
            var benchmarks: [String: ModelBenchmarkResult] = [:]
            for (key, entry) in cacheEntries where entry.stage == stage {
                guard let c = byID[entry.modelID],
                      c.modelFileFingerprint == entry.modelFileFingerprint else { continue }
                benchmarks[key] = entry.result
            }
            out[stage] = ModelRecommender.recommend(stage: stage, candidates: candidates,
                                                     benchmarks: benchmarks, hardware: hardware)
        }
        recommendations = out
        lastBenchmarkAt = cacheEntries.values.map(\.result.measuredAt).max()
    }

    private func persistCache(_ hardware: HardwareProfile) {
        let file = ModelRecommendationCacheFile(
            hardwareFingerprint: hardware.fingerprint,
            ruleVersion: hardware.ruleVersion,
            entries: cacheEntries,
            updatedAt: Date())
        store.save(file)
    }

    // MARK: 测速（串行、可取消、不阻塞界面）

    public func autoBenchmarkIfNeeded(runMode: RunMode? = nil) {
        guard !isBenchmarking, !isRunningProvider() else { return }
        let mode = runMode ?? settings.runMode
        refresh(runMode: mode)
        startBenchmark(force: false, runMode: mode)
    }

    /// 手动“重新测速”传 force=true；首次安装自动测只补没有缓存的模型。
    public func startBenchmark(force: Bool = false, runMode: RunMode? = nil) {
        guard !isBenchmarking else { return }
        if isRunningProvider() {
            lastError = "正在字幕会话中，已取消测速"
            return
        }
        let mode = runMode ?? settings.runMode
        refresh(runMode: mode)
        let hw = hardwareProvider()
        var work: [(ModelStage, ModelCandidate, String)] = []
        for stage in ModelStage.allCases {
            for c in candidateProvider(stage, mode, hw) {
                guard c.isInstalled, c.isAvailableInCurrentMode,
                      hw.memoryGB >= c.minimumMemoryGB,
                      let fp = c.modelFileFingerprint, !fp.isEmpty else { continue }
                let key = ModelBenchmarkResult.key(stage: stage, modelID: c.modelID)
                if !force && cacheEntries[key] != nil { continue }
                work.append((stage, c, fp))
            }
        }
        guard !work.isEmpty else { return }
        isBenchmarking = true
        progressText = "准备测速…"
        lastError = nil
        generation += 1
        let gen = generation
        benchmarkTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            var firstError: String?
            for (index, item) in work.enumerated() {
                if Task.isCancelled || gen != self.generation || self.isRunningProvider() { break }
                self.progressText = "正在测速 \(item.1.displayName)（\(index + 1)/\(work.count)）…"
                let result: ModelBenchmarkResult
                do {
                    result = try await self.benchmarker.benchmark(stage: item.0, modelID: item.1.modelID, hardware: hw)
                } catch is CancellationError {
                    break
                } catch {
                    if Task.isCancelled || gen != self.generation { break }
                    result = ModelBenchmarkResult(
                        stage: item.0, modelID: item.1.modelID, p50Ms: 0, p90Ms: 0,
                        sampleCount: 0, isValid: false, machineFingerprint: hw.fingerprint,
                        failureReason: "\(error)")
                }
                if Task.isCancelled || gen != self.generation || self.isRunningProvider() { break }
                let key = ModelBenchmarkResult.key(stage: item.0, modelID: item.1.modelID)
                self.cacheEntries[key] = CachedModelBenchmark(
                    stage: item.0, modelID: item.1.modelID,
                    modelFileFingerprint: item.2, result: result)
                self.persistCache(hw)
                self.recompute(mode: self.currentRunMode, hardware: hw)
                if !result.isValid { firstError = result.failureReason ?? "测速无效" }
            }
            if gen == self.generation {
                self.isBenchmarking = false
                self.progressText = ""
                if let firstError { self.lastError = firstError }
                self.benchmarkTask = nil
            }
        }
    }

    /// 用户开始字幕会话时调用：立即取消未完成测速并释放临时服务。
    public func cancelBenchmark() {
        generation += 1
        benchmarkTask?.cancel()
        benchmarkTask = nil
        benchmarker.cancel()
        isBenchmarking = false
        progressText = ""
    }

    // MARK: 默认候选构建（按阶段过滤已安装 / 当前模式 / 内存）

    public static func buildCandidates(stage: ModelStage, runMode: RunMode,
                                       hardware: HardwareProfile) -> [ModelCandidate] {
        let available = runMode != .fallbackOnly
        switch stage {
        case .recognition:
            return ASRTransformerModel.allCases.map { m in
                let fp = ModelFileFingerprint.asr(m)
                return ModelCandidate(
                    stage: .recognition, modelID: m.rawValue, displayName: m.label,
                    parameterBillions: m.parameterBillions, minimumMemoryGB: m.minimumMemoryGB,
                    isOfficial: true, isInstalled: fp != nil,
                    isAvailableInCurrentMode: available, modelFileFingerprint: fp)
            }
        case .translation:
            return TranslateTransformerModel.allCases.map { m in
                let fp = ModelFileFingerprint.translation(m)
                return ModelCandidate(
                    stage: .translation, modelID: m.rawValue, displayName: m.label,
                    parameterBillions: m.parameterBillions, minimumMemoryGB: m.minimumMemoryGB,
                    isOfficial: m.isOfficial, isInstalled: fp != nil,
                    isAvailableInCurrentMode: available, modelFileFingerprint: fp)
            }
        case .review:
            return ReviewModelPreference.allCases.compactMap { pref -> ModelCandidate? in
                guard let m = pref.fixedModel else { return nil }
                let fp = ModelFileFingerprint.translation(m)
                return ModelCandidate(
                    stage: .review, modelID: m.rawValue, displayName: m.label,
                    parameterBillions: m.parameterBillions, minimumMemoryGB: m.minimumMemoryGB,
                    isOfficial: m.isOfficial, isInstalled: fp != nil,
                    isAvailableInCurrentMode: available, modelFileFingerprint: fp)
            }
        }
    }
}
