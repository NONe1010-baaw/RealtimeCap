import XCTest
import RTModel
import RTModels
import RTPipeline

@MainActor
final class ModelRecommendationTests: XCTestCase {
    private func hw(memory: Int = 16, app: String = "0.2.16",
                    rule: Int = ModelRecommendationRules.ruleVersion) -> HardwareProfile {
        HardwareProfile(machineModel: "Mac14,2", chip: "Apple M2", memoryGB: memory,
                        macOSVersion: "27.0", appVersion: app, ruleVersion: rule)
    }

    private func cand(_ stage: ModelStage, _ id: String, params: Double = 1.0,
                      minMem: Int = 8, official: Bool = true, installed: Bool = true,
                      available: Bool = true, fp: String? = nil) -> ModelCandidate {
        ModelCandidate(stage: stage, modelID: id, displayName: id,
                       parameterBillions: params, minimumMemoryGB: minMem,
                       isOfficial: official, isInstalled: installed,
                       isAvailableInCurrentMode: available,
                       modelFileFingerprint: fp ?? "fp-\(id)")
    }

    private func bench(_ stage: ModelStage, _ id: String, _ p90: Double,
                       valid: Bool = true, sampleCount: Int = 10,
                       hardware: HardwareProfile) -> ModelBenchmarkResult {
        ModelBenchmarkResult(stage: stage, modelID: id, p50Ms: p90, p90Ms: p90,
                             sampleCount: sampleCount, isValid: valid,
                             machineFingerprint: hardware.fingerprint,
                             samples: Array(repeating: ModelLatencySample(modelID: id, ms: p90),
                                            count: max(0, min(sampleCount, 10))))
    }

    private func bkey(_ stage: ModelStage, _ id: String) -> String {
        ModelBenchmarkResult.key(stage: stage, modelID: id)
    }

    // 1. 原始例子：0.6B 250ms vs 1.7B 900ms → 推荐 0.6B
    func testOriginalExamplePicksStableSmallerModel() {
        let h = hw()
        let candidates = [cand(.recognition, "qwen3-asr-0.6b", params: 0.6),
                          cand(.recognition, "qwen3-asr-1.7b", params: 1.7, minMem: 16)]
        let benchmarks = [bkey(.recognition, "qwen3-asr-0.6b"): bench(.recognition, "qwen3-asr-0.6b", 250, hardware: h),
                          bkey(.recognition, "qwen3-asr-1.7b"): bench(.recognition, "qwen3-asr-1.7b", 900, hardware: h)]
        let rec = ModelRecommender.recommend(stage: .recognition, candidates: candidates,
                                             benchmarks: benchmarks, hardware: h)
        XCTAssertEqual(rec.recommendedModelID, "qwen3-asr-0.6b")
        XCTAssertEqual(rec.basisP90Ms, 250)
        XCTAssertEqual(rec.fastestModelID, "qwen3-asr-0.6b")
    }

    // 2. 大参数模型也达标：0.6B 200ms / 1.7B 280ms → 参数量大优先，推荐 1.7B
    func testLargeQualifiedModelWinsByParameterCount() {
        let h = hw()
        let candidates = [cand(.recognition, "qwen3-asr-0.6b", params: 0.6),
                          cand(.recognition, "qwen3-asr-1.7b", params: 1.7, minMem: 16)]
        let benchmarks = [bkey(.recognition, "qwen3-asr-0.6b"): bench(.recognition, "qwen3-asr-0.6b", 200, hardware: h),
                          bkey(.recognition, "qwen3-asr-1.7b"): bench(.recognition, "qwen3-asr-1.7b", 280, hardware: h)]
        let rec = ModelRecommender.recommend(stage: .recognition, candidates: candidates,
                                             benchmarks: benchmarks, hardware: h)
        XCTAssertEqual(rec.recommendedModelID, "qwen3-asr-1.7b")
    }

    // 3. 翻译：0.8B 官方 260ms vs 4B 官方 420ms → 推荐 0.8B 官方；同参数官方优先于更快的自由版
    func testTranslationRuleAndOfficialPriority() {
        let h = hw()
        let c08 = cand(.translation, "qwen3.5-0.8b", params: 0.8, minMem: 8, official: true)
        let c4 = cand(.translation, "qwen3.5-4b-official", params: 4.0, minMem: 16, official: true)
        let bm = [bkey(.translation, "qwen3.5-0.8b"): bench(.translation, "qwen3.5-0.8b", 260, hardware: h),
                  bkey(.translation, "qwen3.5-4b-official"): bench(.translation, "qwen3.5-4b-official", 420, hardware: h)]
        let rec1 = ModelRecommender.recommend(stage: .translation, candidates: [c08, c4],
                                              benchmarks: bm, hardware: h)
        XCTAssertEqual(rec1.recommendedModelID, "qwen3.5-0.8b")

        let cFree = cand(.translation, "qwen3.5-0.8b-uncensored", params: 0.8, minMem: 8, official: false)
        let bm2 = [bkey(.translation, "qwen3.5-0.8b"): bench(.translation, "qwen3.5-0.8b", 280, hardware: h),
                   bkey(.translation, "qwen3.5-0.8b-uncensored"): bench(.translation, "qwen3.5-0.8b-uncensored", 250, hardware: h)]
        let rec2 = ModelRecommender.recommend(stage: .translation, candidates: [c08, cFree],
                                              benchmarks: bm2, hardware: h)
        XCTAssertEqual(rec2.recommendedModelID, "qwen3.5-0.8b")
        XCTAssertEqual(rec2.fastestModelID, "qwen3.5-0.8b-uncensored")
    }

    // 4. 无 ≤300ms 模型：不标推荐，只展示最快
    func testNoQualifiedModelShowsFastestButNoRecommendation() {
        let h = hw()
        let c = [cand(.translation, "qwen3.5-0.8b", params: 0.8),
                 cand(.translation, "qwen3.5-4b", params: 4.0, minMem: 16, official: false)]
        let bm = [bkey(.translation, "qwen3.5-0.8b"): bench(.translation, "qwen3.5-0.8b", 420, hardware: h),
                  bkey(.translation, "qwen3.5-4b"): bench(.translation, "qwen3.5-4b", 520, hardware: h)]
        let rec = ModelRecommender.recommend(stage: .translation, candidates: c, benchmarks: bm, hardware: h)
        XCTAssertNil(rec.recommendedModelID)
        XCTAssertFalse(rec.hasQualified)
        XCTAssertEqual(rec.fastestModelID, "qwen3.5-0.8b")
        XCTAssertEqual(rec.fastestP90Ms, 420)
    }

    // 5. 过滤：未安装 / 内存不够 / 测速无效 / 文件缺失 / 当前模式不可用都不参与
    func testEligibilityFiltering() {
        let h = hw(memory: 8)
        let notInstalled = cand(.translation, "not-installed", params: 4.0, minMem: 8, installed: false)
        let tooMuchMem = cand(.translation, "4b", params: 4.0, minMem: 16)
        let invalid = cand(.translation, "invalid", params: 4.0, minMem: 8)
        let missingFile = cand(.translation, "missing-file", params: 4.0, minMem: 8, fp: "")
        let unavailable = cand(.translation, "unavailable", params: 4.0, minMem: 8, available: false)
        let good = cand(.translation, "good", params: 0.8, minMem: 8)
        let bm = [
            bkey(.translation, "4b"): bench(.translation, "4b", 100, hardware: h),
            bkey(.translation, "invalid"): bench(.translation, "invalid", 100, valid: false, sampleCount: 0, hardware: h),
            bkey(.translation, "missing-file"): bench(.translation, "missing-file", 100, hardware: h),
            bkey(.translation, "unavailable"): bench(.translation, "unavailable", 100, hardware: h),
            bkey(.translation, "good"): bench(.translation, "good", 300, hardware: h),
        ]
        let rec = ModelRecommender.recommend(
            stage: .translation,
            candidates: [notInstalled, tooMuchMem, invalid, missingFile, unavailable, good],
            benchmarks: bm, hardware: h)
        XCTAssertEqual(rec.recommendedModelID, "good")
        XCTAssertEqual(rec.fastestModelID, "good")
    }

    // 6. 复核：4B 420ms vs 0.8B 240ms → 0.8B；「与当前翻译模型相同」不进入候选
    func testReviewRecommendationAndSameAsTranslationExcluded() {
        let h = hw()
        let c4 = cand(.review, "qwen3.5-4b-official", params: 4.0, minMem: 16)
        let c08 = cand(.review, "qwen3.5-0.8b", params: 0.8, minMem: 8)
        let bm = [bkey(.review, "qwen3.5-4b-official"): bench(.review, "qwen3.5-4b-official", 420, hardware: h),
                  bkey(.review, "qwen3.5-0.8b"): bench(.review, "qwen3.5-0.8b", 240, hardware: h)]
        let rec = ModelRecommender.recommend(stage: .review, candidates: [c4, c08],
                                             benchmarks: bm, hardware: h)
        XCTAssertEqual(rec.recommendedModelID, "qwen3.5-0.8b")

        let built = ModelRecommendationCenter.buildCandidates(stage: .review, runMode: .transformer, hardware: h)
        XCTAssertFalse(built.contains { $0.modelID == ReviewModelPreference.sameAsTranslation.rawValue })
        XCTAssertEqual(built.count, 4)
        XCTAssertFalse(built.contains { $0.modelID == "same-as-translation" })
    }

    // 6b. 复核测速格式门禁：只接受运行时输出契约 OK / FIX: ... / UNSURE，拒绝解释或空回复
    func testReviewReplyFormatValidation() {
        XCTAssertTrue(RealModelBenchmarker.isLegalReviewReply("OK"))
        XCTAssertTrue(RealModelBenchmarker.isLegalReviewReply("OK\n"))
        XCTAssertTrue(RealModelBenchmarker.isLegalReviewReply("unsure"))
        XCTAssertTrue(RealModelBenchmarker.isLegalReviewReply("不确定"))
        XCTAssertTrue(RealModelBenchmarker.isLegalReviewReply("FIX: 会议 3:30 开始。"))
        XCTAssertFalse(RealModelBenchmarker.isLegalReviewReply(""))
        XCTAssertFalse(RealModelBenchmarker.isLegalReviewReply("翻译正确，无需修改"))
        XCTAssertFalse(RealModelBenchmarker.isLegalReviewReply("OK 这句话翻译得不错，不需要改"))
        XCTAssertFalse(RealModelBenchmarker.isLegalReviewReply("FIX: 甲\nFIX: 乙"))
    }

    // 7. 缓存失效：换机/内存/App 版本/规则版本/模型文件变化，以及 JSON 损坏回退未测速
    func testCacheInvalidationAndCorruptFallback() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rtcap-rec-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ModelRecommendationStore(fileURL: dir.appendingPathComponent("rec.json"))
        let baseHW = hw()
        let modelID = "qwen3.5-0.8b"
        let fp = "fp-\(modelID)"
        let entry = CachedModelBenchmark(
            stage: .translation, modelID: modelID, modelFileFingerprint: fp,
            result: bench(.translation, modelID, 200, hardware: baseHW))
        XCTAssertTrue(store.save(ModelRecommendationCacheFile(
            hardwareFingerprint: baseHW.fingerprint, ruleVersion: ModelRecommendationRules.ruleVersion,
            entries: [bkey(.translation, modelID): entry])))

        let fake = FakeBenchmarker()
        let settings = makeSettings()
        let candidate: @MainActor (ModelStage, RunMode, HardwareProfile) -> [ModelCandidate] = { stage, _, _ in
            stage == .translation ? [self.cand(stage, modelID, params: 0.8, fp: fp)] : []
        }
        let center = ModelRecommendationCenter(settings: settings, store: store, benchmarker: fake,
                                               hardwareProvider: { baseHW }, candidateProvider: candidate)
        XCTAssertEqual(center.recommendation(for: .translation).recommendedModelID, modelID)
        XCTAssertTrue(center.hasAnyMeasurement(for: .translation))

        // App 版本变化 → 缓存失效
        let newApp = hw(app: "0.2.17")
        let center2 = ModelRecommendationCenter(settings: settings, store: store, benchmarker: fake,
                                                hardwareProvider: { newApp }, candidateProvider: candidate)
        XCTAssertNil(center2.recommendation(for: .translation).recommendedModelID)
        XCTAssertFalse(center2.hasAnyMeasurement(for: .translation))

        // 机器内存变化 → 缓存失效
        let newMem = hw(memory: 8)
        let center3 = ModelRecommendationCenter(settings: settings, store: store, benchmarker: fake,
                                                hardwareProvider: { newMem }, candidateProvider: candidate)
        XCTAssertNil(center3.recommendation(for: .translation).recommendedModelID)

        // 规则版本变化 → 缓存失效
        let newRule = hw(rule: ModelRecommendationRules.ruleVersion + 1)
        let center4 = ModelRecommendationCenter(settings: settings, store: store, benchmarker: fake,
                                                hardwareProvider: { newRule }, candidateProvider: candidate)
        XCTAssertNil(center4.recommendation(for: .translation).recommendedModelID)

        // 模型文件指纹变化（重装/更新）→ 缓存失效
        let candidateNewFP: @MainActor (ModelStage, RunMode, HardwareProfile) -> [ModelCandidate] = { stage, _, _ in
            stage == .translation ? [self.cand(stage, modelID, params: 0.8, fp: "fp-new")] : []
        }
        let center5 = ModelRecommendationCenter(settings: settings, store: store, benchmarker: fake,
                                                hardwareProvider: { baseHW }, candidateProvider: candidateNewFP)
        XCTAssertNil(center5.recommendation(for: .translation).recommendedModelID)

        // JSON 损坏 → load 返回 nil，安全回退未测速
        try Data("{not-json".utf8).write(to: store.fileURL)
        XCTAssertNil(store.load())
        let center6 = ModelRecommendationCenter(settings: settings, store: store, benchmarker: fake,
                                                hardwareProvider: { baseHW }, candidateProvider: candidate)
        XCTAssertNil(center6.recommendation(for: .translation).recommendedModelID)
        XCTAssertFalse(center6.hasAnyMeasurement(for: .translation))
    }

    // 8. 测速隔离：会话开始取消；运行中不启动；失败不参与推荐也不改当前模型
    func testBenchmarkCancelRunningGuardAndFailureIsolation() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rtcap-rec-center-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ModelRecommendationStore(fileURL: dir.appendingPathComponent("rec.json"))
        let h = hw()
        let settings = makeSettings()
        settings.mtTransformerModel = .qwen3_0_8b
        let fake = FakeBenchmarker()
        fake.delayNs = 3_000_000_000
        fake.results[bkey(.translation, "qwen3.5-0.8b")] = bench(.translation, "qwen3.5-0.8b", 220, hardware: h)
        let cp: @MainActor (ModelStage, RunMode, HardwareProfile) -> [ModelCandidate] = { stage, _, _ in
            stage == .translation ? [self.cand(stage, "qwen3.5-0.8b", params: 0.8)] : []
        }
        let center = ModelRecommendationCenter(settings: settings, store: store, benchmarker: fake,
                                               hardwareProvider: { h }, candidateProvider: cp)
        center.startBenchmark(force: true)
        XCTAssertTrue(center.isBenchmarking)
        center.cancelBenchmark()
        XCTAssertFalse(center.isBenchmarking)
        XCTAssertGreaterThanOrEqual(fake.cancelCount, 1)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(center.hasAnyMeasurement(for: .translation))
        XCTAssertEqual(settings.mtTransformerModel, .qwen3_0_8b)

        // 会话运行中不允许启动
        let callsBefore = fake.calls.count
        center.isRunningProvider = { true }
        center.startBenchmark(force: true)
        XCTAssertEqual(fake.calls.count, callsBefore)
        XCTAssertNotNil(center.lastError)
        center.isRunningProvider = { false }

        // 失败测试：不参与推荐、不改当前选择、不会每次自动重试
        let fake2 = FakeBenchmarker()
        fake2.failIDs = ["qwen3.5-0.8b"]
        let center2 = ModelRecommendationCenter(settings: settings, store: store, benchmarker: fake2,
                                                hardwareProvider: { h }, candidateProvider: cp)
        center2.startBenchmark(force: true)
        await waitUntil { !center2.isBenchmarking }
        XCTAssertTrue(center2.hasAnyMeasurement(for: .translation))
        XCTAssertNil(center2.recommendation(for: .translation).recommendedModelID)
        XCTAssertNil(center2.recommendation(for: .translation).fastestModelID)
        XCTAssertNotNil(center2.lastError)
        XCTAssertEqual(settings.mtTransformerModel, .qwen3_0_8b)
        let countAfter = fake2.calls.count
        center2.autoBenchmarkIfNeeded()
        XCTAssertEqual(fake2.calls.count, countAfter)
    }

    // 8b. 自动补测：首次无缓存会测一次，有合法缓存后 auto 不再重复；手动 force 会重测
    func testAutoBenchmarkOnlyMeasuresMissingOnce() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rtcap-rec-auto-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ModelRecommendationStore(fileURL: dir.appendingPathComponent("rec.json"))
        let h = hw()
        let settings = makeSettings()
        let fake = FakeBenchmarker()
        fake.delayNs = 5_000_000
        fake.results[bkey(.translation, "qwen3.5-0.8b")] = bench(.translation, "qwen3.5-0.8b", 210, hardware: h)
        let cp: @MainActor (ModelStage, RunMode, HardwareProfile) -> [ModelCandidate] = { stage, _, _ in
            stage == .translation ? [self.cand(stage, "qwen3.5-0.8b", params: 0.8)] : []
        }
        let center = ModelRecommendationCenter(settings: settings, store: store, benchmarker: fake,
                                               hardwareProvider: { h }, candidateProvider: cp)
        center.autoBenchmarkIfNeeded()
        await waitUntil { !center.isBenchmarking && center.recommendation(for: .translation).hasQualified }
        XCTAssertEqual(fake.calls.count, 1)
        center.autoBenchmarkIfNeeded()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(fake.calls.count, 1)
        center.startBenchmark(force: true)
        await waitUntil { !center.isBenchmarking && center.recommendation(for: .translation).hasQualified }
        XCTAssertEqual(fake.calls.count, 2)
    }

    // 9. 测速端口隔离、P90/P50 口径
    func testMetricsAndReservedPorts() {
        XCTAssertEqual(ModelBenchmarkMetrics.p90([100, 200, 300, 400, 500, 600, 700, 800, 900, 1000]), 900)
        XCTAssertEqual(ModelBenchmarkMetrics.p50([100, 200, 300]), 200)
        XCTAssertEqual(ModelBenchmarkMetrics.p50([100, 200, 300, 400]), 250)
        XCTAssertEqual(RealModelBenchmarker.reservedPorts, [8088, 8089, 8090, 8091])
        for _ in 0..<20 {
            let port = RealModelBenchmarker.allocateFreePort()
            XCTAssertGreaterThan(port, 0)
            XCTAssertFalse(RealModelBenchmarker.reservedPorts.contains(port))
        }
    }

    // 10. 渐进式翻译设置默认开 + 可持久化；自由版标签与旧称兼容归一
    func testProgressiveToggleAndFreeEditionWording() {
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let store = SettingsStore(defaults: defaults)
        XCTAssertTrue(store.progressiveTranslationOn)
        store.progressiveTranslationOn = false
        XCTAssertEqual(defaults.object(forKey: "progressiveTranslationOn") as? Bool, false)
        let store2 = SettingsStore(defaults: defaults)
        XCTAssertFalse(store2.progressiveTranslationOn)

        for m in TranslateTransformerModel.allCases where m.variant == .uncensored {
            XCTAssertTrue(m.label.contains("自由版"), "\(m.rawValue) 标签应显示自由版")
        }
        let legacy = "\u{65E0}\u{5BA1}\u{67E5}"
        XCTAssertEqual(("标准包" + legacy + "版").freeEditionWording, "标准包自由版")
        XCTAssertEqual(("Qwen3.5 4B " + legacy).freeEditionWording, "Qwen3.5 4B 自由版")
    }

    // 真机测速冒烟（默认跳过；设置 RTCAP_REAL_BENCH=1 时真实启动隔离桥/临时 llama-server 测一项）
    func testRealBenchmarkSmokeWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["RTCAP_REAL_BENCH"] == "1" else {
            throw XCTSkip("默认跳过真机测速；显式 RTCAP_REAL_BENCH=1 时运行")
        }
        let h = HardwareProfile.current()
        let benchmarker = RealModelBenchmarker()
        let asrID = ProcessInfo.processInfo.environment["RTCAP_BENCH_ASR"] ?? "qwen3-asr-0.6b"
        let mtID = ProcessInfo.processInfo.environment["RTCAP_BENCH_MT"] ?? "qwen3.5-0.8b"
        if ProcessInfo.processInfo.environment["RTCAP_BENCH_REVIEW_ONLY"] != "1" {
            let asr = try await benchmarker.benchmark(stage: .recognition, modelID: asrID, hardware: h)
            print("REAL-BENCH-ASR", asr.isValid, asr.p50Ms, asr.p90Ms, asr.sampleCount, asr.failureReason ?? "-")
            XCTAssertTrue(asr.isValid, "ASR 真机测速无效：\(asr.failureReason ?? "unknown")")
            XCTAssertEqual(asr.sampleCount, ModelRecommendationRules.measuredSampleCount)
            let mt = try await benchmarker.benchmark(stage: .translation, modelID: mtID, hardware: h)
            print("REAL-BENCH-MT", mt.isValid, mt.p50Ms, mt.p90Ms, mt.sampleCount, mt.failureReason ?? "-")
            XCTAssertTrue(mt.isValid, "翻译真机测速无效：\(mt.failureReason ?? "unknown")")
            XCTAssertEqual(mt.sampleCount, ModelRecommendationRules.measuredSampleCount)
        }
        if let rvList = ProcessInfo.processInfo.environment["RTCAP_BENCH_REVIEW"], !rvList.isEmpty {
            for rvID in rvList.split(separator: ",").map(String.init) {
                let rv = try await benchmarker.benchmark(stage: .review, modelID: rvID, hardware: h)
                print("REAL-BENCH-REVIEW", rvID, rv.isValid, rv.p50Ms, rv.p90Ms, rv.sampleCount, rv.failureReason ?? "-")
                XCTAssertTrue(rv.isValid, "复核真机测速无效：\(rv.failureReason ?? "unknown")")
                XCTAssertEqual(rv.sampleCount, ModelRecommendationRules.measuredSampleCount)
            }
        }
    }

    // MARK: - Helpers

    private func makeSettings() -> SettingsStore {
        let (defaults, suite) = TestSupport.makeDefaults()
        UserDefaults.standard.set(suite, forKey: "rtcap.rec.test.suite")
        // Keep suite alive for test duration; test process exits soon anyway.
        let s = SettingsStore(defaults: defaults)
        s.runMode = .transformer
        return s
    }

    private func waitUntil(timeout: Double = 3.0, _ condition: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

private final class FakeBenchmarker: ModelBenchmarking, @unchecked Sendable {
    private let lock = NSLock()
    var results: [String: ModelBenchmarkResult] = [:]
    var failIDs: Set<String> = []
    var delayNs: UInt64 = 0
    var calls: [(ModelStage, String)] = []
    var cancelCount = 0

    func benchmark(stage: ModelStage, modelID: String,
                   hardware: HardwareProfile) async throws -> ModelBenchmarkResult {
        lock.lock()
        calls.append((stage, modelID))
        let delay = delayNs
        let shouldFail = failIDs.contains(modelID)
        let result = results[ModelBenchmarkResult.key(stage: stage, modelID: modelID)]
        lock.unlock()
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        if shouldFail { throw NSError(domain: "FakeBenchmarker", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "模拟测速失败"]) }
        if let result { return result }
        return ModelBenchmarkResult(stage: stage, modelID: modelID, p50Ms: 200, p90Ms: 210,
                                    sampleCount: 10, isValid: true,
                                    machineFingerprint: hardware.fingerprint)
    }

    func cancel() {
        lock.lock(); cancelCount += 1; lock.unlock()
    }
}
