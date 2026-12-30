import XCTest
import Foundation
import AVFoundation
@testable import RTASR
@testable import RTTranslation
@testable import RTModel
import RTCore

/// 2026-12-30 真实《老友记》实测暴露问题的回归测试：
/// 1) auto_fallback 切换旧识别桥时，尾音 final 必须在 finish() 后仍被消费（回归修复前 handler 提前清空丢尾音）；
/// 2) 复核 llama-server 的 key 持久化与文件权限，避免强杀后孤儿服务随机 key 导致下次 401。
final class FriendsRootCauseTests: XCTestCase {

    func testFinishKeepsStdoutHandlerAndDeliversTailFinal() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-asr-finish-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let modelDir = tmp.appendingPathComponent("model", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let script = tmp.appendingPathComponent("fake_bridge.sh")
        let body = """
        #!/bin/sh
        printf '%s\\n' '{"type":"ready","load_ms":1}'
        cat >/dev/null
        printf '%s\\n' '{"type":"final","text":"tail final","audio_t":0.4,"stream_epoch":0,"seq":7,"audio_start_ms":0,"audio_end_ms":400}'
        printf '%s\\n' '{"type":"done"}'
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let collected = EventBox()
        let backend = LocalASRBackend(
            kind: .transformer(.qwen3_0_6b),
            locale: "en-US",
            clockStart: nil,
            runtimeOverride: .init(python: URL(fileURLWithPath: "/usr/bin/env"),
                                   bridge: script, modelDir: modelDir),
            onEvent: { collected.append($0) },
            onLatency: { _ in })
        try await backend.prepare()

        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                channels: 1, interleaved: false)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1600)!
        buf.frameLength = 1600
        for i in 0..<1600 { buf.floatChannelData![0][i] = 0.01 }
        backend.ingest(buf)
        // 关键：finish() 立即调用，模拟 auto_fallback 切换时旧后端收尾；尾音 final 必须仍送达。
        backend.finish()

        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline && !collected.hasFinal("tail final") {
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertTrue(collected.hasFinal("tail final"), "finish() 后必须保留 stdout 消费，收到 EOF 的尾音 final")
    }

    func testResourcePolicyDowngrades4BToSameStyle08B() {
        let ample = ReviewResourceSnapshot(totalMemoryBytes: 16 * 1_073_741_824,
                                           availableMemoryBytes: 6 * 1_073_741_824,
                                           lowPowerModeEnabled: false, onBattery: false, batteryPercent: 80)
        XCTAssertTrue(ReviewResourcePolicy.downgradeReasons(for: ample).isEmpty)
        XCTAssertNil(ReviewResourcePolicy.downgradeReason(for: ample))

        let lowMem = ReviewResourceSnapshot(totalMemoryBytes: 16 * 1_073_741_824,
                                            availableMemoryBytes: 1_000_000_000,
                                            lowPowerModeEnabled: false, onBattery: false, batteryPercent: 80)
        XCTAssertTrue(ReviewResourcePolicy.downgradeReasons(for: lowMem).joined().contains("可用内存"))

        let lowBattery = ReviewResourceSnapshot(totalMemoryBytes: 16 * 1_073_741_824,
                                                availableMemoryBytes: 6 * 1_073_741_824,
                                                lowPowerModeEnabled: false, onBattery: true, batteryPercent: 15)
        XCTAssertTrue(ReviewResourcePolicy.downgradeReasons(for: lowBattery).joined().contains("电池电量 15%"))

        let small = ReviewResourceSnapshot(totalMemoryBytes: 8 * 1_073_741_824,
                                           availableMemoryBytes: 3 * 1_073_741_824,
                                           lowPowerModeEnabled: false, onBattery: false, batteryPercent: nil)
        XCTAssertTrue(ReviewResourcePolicy.downgradeReasons(for: small).joined().contains("物理内存 8GB"))
        XCTAssertEqual(ReviewResourcePolicy.downgradedModel(for: .qwen3_4b_official), .qwen3_0_8b)
        XCTAssertEqual(ReviewResourcePolicy.downgradedModel(for: .qwen3_4b), .qwen3_0_8b_uncensored)

        let baseOfficial = ReviewModelTarget(preference: .official4b, model: .qwen3_4b_official,
                                             isInstalled: true, sharesTranslationServer: true)
        let eff = ReviewResourcePolicy.effectiveTarget(base: baseOfficial, translationModel: .qwen3_4b_official,
                                                       snapshot: lowBattery, isInstalled: { _ in true })
        XCTAssertTrue(eff.didDowngrade)
        XCTAssertEqual(eff.target.model, .qwen3_0_8b, "官方 4B 降为官方 0.8B")
        XCTAssertFalse(eff.target.sharesTranslationServer)
        XCTAssertNotNil(eff.downgradeReason)

        let baseUncensored = ReviewModelTarget(preference: .uncensored4b, model: .qwen3_4b,
                                               isInstalled: true, sharesTranslationServer: false)
        let effU = ReviewResourcePolicy.effectiveTarget(base: baseUncensored, translationModel: .qwen3_4b_official,
                                                        snapshot: lowMem, isInstalled: { _ in true })
        XCTAssertEqual(effU.target.model, .qwen3_0_8b_uncensored, "无审查 4B 降为无审查 0.8B")
        let effMissing = ReviewResourcePolicy.effectiveTarget(base: baseOfficial, translationModel: .qwen3_4b_official,
                                                              snapshot: lowMem, isInstalled: { _ in false })
        XCTAssertFalse(effMissing.didDowngrade)
        XCTAssertNotNil(effMissing.unavailableReason, "对应 0.8B 未安装时不偷换、明确提示")
        XCTAssertEqual(effMissing.target.model, .qwen3_4b_official)

        // pmset 输出解析
        let batt = ReviewResourcePolicy.parsePMSet("Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t15%; discharging present: true")
        XCTAssertTrue(batt.onBattery); XCTAssertEqual(batt.percent, 15)
        let ac = ReviewResourcePolicy.parsePMSet("Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t80%; AC attached; not charging present: true")
        XCTAssertFalse(ac.onBattery); XCTAssertEqual(ac.percent, 80)
    }

    func testTranslatorReviewModelFollowsResourceDowngrade() {
        let low = ReviewResourceSnapshot(totalMemoryBytes: 16 * 1_073_741_824,
                                         availableMemoryBytes: 900_000_000,
                                         lowPowerModeEnabled: false, onBattery: false, batteryPercent: nil)
        let loc = LocalLLMTranslator(model: .qwen3_4b_official)
        loc.reviewPreferenceProvider = { .official4b }
        loc.reviewResourceSnapshotProvider = { low }
        XCTAssertEqual(loc.reviewModel, .qwen3_0_8b, "低内存时实际复核模型自动降为官方 0.8B")
        XCTAssertFalse(loc.reviewSharesTranslationServer)
        XCTAssertTrue(loc.effectiveReviewTarget().didDowngrade)
    }

    func testReviewKeyPersistsWithPrivatePermissions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-keys-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let k1 = LocalLLMTranslator.loadOrCreateReviewKey(port: 8090, envName: "RTCAP_TEST_MISSING_ENV",
                                                          prefix: "rtcap-8090-", directory: dir)
        let k2 = LocalLLMTranslator.loadOrCreateReviewKey(port: 8090, envName: "RTCAP_TEST_MISSING_ENV",
                                                          prefix: "rtcap-8090-", directory: dir)
        XCTAssertEqual(k1, k2, "同一端口重启后必须复用持久化 key，孤儿 llama-server 才不会 401")
        XCTAssertTrue(k1.hasPrefix("rtcap-8090-"))
        let fm = FileManager.default
        let dirPerms = (try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        let filePerms = (try fm.attributesOfItem(atPath: dir.appendingPathComponent("port-8090.key").path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(dirPerms & 0o777, 0o700)
        XCTAssertEqual(filePerms & 0o777, 0o600)
        // 损坏/不合前缀的旧文件必须重新生成，而不是继续使用
        let file = dir.appendingPathComponent("port-8090.key")
        try "garbage".write(to: file, atomically: true, encoding: .utf8)
        let k3 = LocalLLMTranslator.loadOrCreateReviewKey(port: 8090, envName: "RTCAP_TEST_MISSING_ENV",
                                                          prefix: "rtcap-8090-", directory: dir)
        XCTAssertNotEqual(k3, "garbage")
        XCTAssertTrue(k3.hasPrefix("rtcap-8090-"))
        XCTAssertGreaterThan(k3.count, 20)
    }
}

private final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var finals: [String] = []
    func append(_ e: ASREvent) {
        if case .result(let r) = e, r.isSettled {
            lock.lock(); finals.append(r.text); lock.unlock()
        }
    }
    func hasFinal(_ text: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return finals.contains(text)
    }
}
