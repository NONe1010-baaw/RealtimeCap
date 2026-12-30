import XCTest
import Foundation
@testable import RTTranslation
@testable import RTModel

/// B1 根因回归：4B 复核服务生命周期与容量准入。
/// 对应 0.2.14 真机日志：19:22:05 已降级 4B→0.8B，但 8090 直到 19:30:58 才停（8 分 53 秒），
/// 覆盖了 19:30:24 的 120 秒 ASR 解码卡死。根因是降级只改路由不释放服务，且 0.8B 共享复核
/// 仍刷新 4B 的空闲计时器。这里锁死不变量：
///   独立复核服务保留端口 ⇔ 当前有效复核目标确实使用该独立服务。
final class ReviewResourceLifecycleTests: XCTestCase {

    private func lowMemory() -> ReviewResourceSnapshot {
        ReviewResourceSnapshot(totalMemoryBytes: 16 * 1_073_741_824,
                               availableMemoryBytes: 900_000_000,
                               lowPowerModeEnabled: false, onBattery: false, batteryPercent: 80)
    }

    private func ampleMemory() -> ReviewResourceSnapshot {
        ReviewResourceSnapshot(totalMemoryBytes: 16 * 1_073_741_824,
                               availableMemoryBytes: 6 * 1_073_741_824,
                               lowPowerModeEnabled: false, onBattery: false, batteryPercent: 80)
    }

    func testDowngradeReconcilesToNoIndependentReviewPort() {
        let loc = LocalLLMTranslator(model: .qwen3_0_8b)
        loc.reviewPreferenceProvider = { .official4b }
        let lowSnap = self.lowMemory()
        loc.reviewResourceSnapshotProvider = { lowSnap }
        var calls: [(port: Int?, reason: String)] = []
        loc.reviewServerReconcileHandler = { port, reason in calls.append((port, reason)) }

        let eff = loc.effectiveReviewTarget()
        XCTAssertTrue(eff.didDowngrade)
        XCTAssertEqual(eff.target.model, .qwen3_0_8b)
        XCTAssertTrue(eff.target.sharesTranslationServer, "降级后的 0.8B 官方复核与 0.8B 官方翻译共用 8088")
        XCTAssertEqual(calls.count, 1)
        XCTAssertNil(calls.first?.port, "降级到共享 0.8B 后必须释放全部独立复核端口（8090）")
        XCTAssertTrue(calls.first?.reason.contains("资源保护降级") == true)
    }

    func testAmpleMemoryKeepsOnlyTheActive4BPort() {
        let loc = LocalLLMTranslator(model: .qwen3_0_8b)
        loc.reviewPreferenceProvider = { .official4b }
        let ampleSnap = self.ampleMemory()
        loc.reviewResourceSnapshotProvider = { ampleSnap }
        var calls: [(port: Int?, reason: String)] = []
        loc.reviewServerReconcileHandler = { port, reason in calls.append((port, reason)) }

        let eff = loc.effectiveReviewTarget()
        XCTAssertFalse(eff.didDowngrade)
        XCTAssertEqual(eff.target.model, .qwen3_4b_official)
        XCTAssertFalse(eff.target.sharesTranslationServer)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.port, LocalLLMTranslator.port(for: .qwen3_4b_official),
                       "资源充足时只保留当前有效 4B 官方复核端口 8090，不能误停")
    }

    func testSameAsTranslationPrefersSharedAndReleasesIndependentServer() {
        let loc = LocalLLMTranslator(model: .qwen3_0_8b_uncensored)
        loc.reviewPreferenceProvider = { .sameAsTranslation }
        let ampleSnap = self.ampleMemory()
        loc.reviewResourceSnapshotProvider = { ampleSnap }
        var calls: [(port: Int?, reason: String)] = []
        loc.reviewServerReconcileHandler = { port, reason in calls.append((port, reason)) }

        let eff = loc.effectiveReviewTarget()
        XCTAssertEqual(eff.target.model, .qwen3_0_8b_uncensored)
        XCTAssertTrue(eff.target.sharesTranslationServer)
        XCTAssertEqual(calls.last?.port, nil, "同一模型共享翻译服务时不需要独立复核服务")
    }

    func testIdleShutdownOnlyScheduledForSeparateReviewServer() {
        XCTAssertTrue(LocalLLMTranslator.shouldScheduleReviewIdleShutdown(separate: true))
        XCTAssertFalse(LocalLLMTranslator.shouldScheduleReviewIdleShutdown(separate: false),
                       "共享 0.8B 复核绝不能刷新 4B 的空闲计时器")
    }

    func testAdmissionRejectsNewIndependent4BUnderLowMemory() {
        let low = lowMemory()
        XCTAssertNotNil(ReviewResourcePolicy.admissionFailure(for: .qwen3_4b_official,
                                                              translationModel: .qwen3_0_8b,
                                                              snapshot: low))
        XCTAssertNotNil(ReviewResourcePolicy.admissionFailure(for: .qwen3_4b,
                                                              translationModel: .qwen3_0_8b,
                                                              snapshot: low))
        XCTAssertNil(ReviewResourcePolicy.admissionFailure(for: .qwen3_4b_official,
                                                           translationModel: .qwen3_0_8b,
                                                           snapshot: ampleMemory()),
                     "资源充足时允许独立 4B 复核服务")
        XCTAssertNil(ReviewResourcePolicy.admissionFailure(for: .qwen3_4b_official,
                                                           translationModel: .qwen3_4b_official,
                                                           snapshot: low),
                     "翻译本身就用 4B 时服务不是复核专属，不在此处拒绝")
        XCTAssertNil(ReviewResourcePolicy.admissionFailure(for: .qwen3_0_8b,
                                                           translationModel: .qwen3_4b_official,
                                                           snapshot: low),
                     "0.8B 复核不触发 4B 容量门")
    }

    func testAdmissionRequiresSixGBForNewIndependent4B() {
        let fourGB = ReviewResourceSnapshot(totalMemoryBytes: 16 * 1_073_741_824,
                                            availableMemoryBytes: 4_000_000_000,
                                            lowPowerModeEnabled: false, onBattery: false, batteryPercent: 80)
        XCTAssertNotNil(ReviewResourcePolicy.admissionFailure(for: .qwen3_4b_official,
                                                              translationModel: .qwen3_0_8b,
                                                              snapshot: fourGB),
                        "16GB M2 启动前只有 4GB 可用时不得再拉起 2.8GB 的 4B（会与 1.7B ASR 争抢）")
        let sixGB = ReviewResourceSnapshot(totalMemoryBytes: 16 * 1_073_741_824,
                                           availableMemoryBytes: 6_100_000_000,
                                           lowPowerModeEnabled: false, onBattery: false, batteryPercent: 80)
        XCTAssertNil(ReviewResourcePolicy.admissionFailure(for: .qwen3_4b_official,
                                                           translationModel: .qwen3_0_8b,
                                                           snapshot: sixGB))
    }

    func testResident4BHasHysteresisBetweenSpawnAndKeepThresholds() {
        let fourGB = ReviewResourceSnapshot(totalMemoryBytes: 16 * 1_073_741_824,
                                            availableMemoryBytes: 4_000_000_000,
                                            lowPowerModeEnabled: false, onBattery: false, batteryPercent: 80)
        let base = ReviewModelTarget(preference: .official4b, model: .qwen3_4b_official,
                                     isInstalled: true, sharesTranslationServer: false)
        let notResident = ReviewResourcePolicy.effectiveTarget(base: base, translationModel: .qwen3_0_8b,
                                                               snapshot: fourGB, currentlyResident: false)
        XCTAssertTrue(notResident.didDowngrade, "未驻留时 4GB 可用 < 6GB 启动门槛 → 不启动 4B")
        let resident = ReviewResourcePolicy.effectiveTarget(base: base, translationModel: .qwen3_0_8b,
                                                            snapshot: fourGB, currentlyResident: true)
        XCTAssertFalse(resident.didDowngrade, "已驻留时 4GB 可用 > 3GB 保持门槛 → 保持 4B，不来回拉起/停止")
        let tight = ReviewResourceSnapshot(totalMemoryBytes: 16 * 1_073_741_824,
                                           availableMemoryBytes: 2_000_000_000,
                                           lowPowerModeEnabled: false, onBattery: false, batteryPercent: 80)
        let stopped = ReviewResourcePolicy.effectiveTarget(base: base, translationModel: .qwen3_0_8b,
                                                           snapshot: tight, currentlyResident: true)
        XCTAssertTrue(stopped.didDowngrade, "已驻留但可用内存 < 3GB 保持门槛 → 降级并释放 4B")
    }

    func testDowngradeDecisionIsMemoizedAtPolicyLayerButReconcileIsIdempotent() {
        let loc = LocalLLMTranslator(model: .qwen3_0_8b)
        loc.reviewPreferenceProvider = { .official4b }
        let lowSnap = self.lowMemory()
        loc.reviewResourceSnapshotProvider = { lowSnap }
        var ports: [Int?] = []
        loc.reviewServerReconcileHandler = { port, _ in ports.append(port) }
        _ = loc.effectiveReviewTarget()
        _ = loc.reviewModel
        _ = loc.reviewSharesTranslationServer
        XCTAssertEqual(ports.count, 3)
        XCTAssertTrue(ports.allSatisfy { $0 == nil }, "多次调用仍只保留同一个权威结论：释放独立复核服务")
    }
}
