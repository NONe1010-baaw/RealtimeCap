import XCTest
import AVFoundation
import RTCore
import RTModel
import RTASR

/// B2 契约：桥端 `health` 事件（decode_slow / queue_drop）必须被 LocalASRBackend 解析并回调，
/// 这样自动兜底/复核压力控制才能在 ASR 结果返回前拿到前瞻过载信号。
final class ASRHealthContractTests: XCTestCase {

    func testHealthDecodeSlowEventIsParsedAndDeliveredBeforeResult() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-asr-health-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let modelDir = tmp.appendingPathComponent("model", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let script = tmp.appendingPathComponent("fake_bridge.sh")
        let body = """
        #!/bin/sh
        printf '%s\\n' '{"type":"ready","load_ms":1}'
        printf '%s\\n' '{"type":"health","kind":"decode_slow","decode_ms":1320.5,"budget_ms":1000.0,"consecutive":2,"stream_epoch":4}'
        printf '%s\\n' '{"type":"health","kind":"queue_drop","dropped_ms":800,"source":"queue_drop","stream_epoch":4,"new_stream_epoch":5}'
        cat >/dev/null
        printf '%s\\n' '{"type":"done"}'
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let gotSlow = expectation(description: "decode_slow health delivered")
        let gotDrop = expectation(description: "queue_drop health delivered")
        let lock = NSLock()
        var events: [ASRHealthEvent] = []
        let backend = LocalASRBackend(
            kind: .transformer(.qwen3_1_7b),
            locale: "en-US",
            clockStart: nil,
            runtimeOverride: .init(python: URL(fileURLWithPath: "/usr/bin/env"),
                                   bridge: script, modelDir: modelDir),
            onEvent: { _ in },
            onLatency: { _ in },
            onHealth: { h in
                lock.lock(); events.append(h); lock.unlock()
                if h.kind == .decodeSlow { gotSlow.fulfill() }
                if h.kind == .queueDrop { gotDrop.fulfill() }
            })
        try await backend.prepare()
        await fulfillment(of: [gotSlow, gotDrop], timeout: 3)
        backend.finish()

        lock.lock(); let snapshot = events; lock.unlock()
        let slow = snapshot.first(where: { $0.kind == .decodeSlow })
        XCTAssertEqual(slow?.decodeMs, 1320.5)
        XCTAssertEqual(slow?.budgetMs, 1000.0)
        XCTAssertEqual(slow?.consecutive, 2)
        XCTAssertEqual(slow?.streamEpoch, 4)
        let drop = snapshot.first(where: { $0.kind == .queueDrop })
        XCTAssertEqual(drop?.droppedMs, 800)
        XCTAssertEqual(drop?.source, "queue_drop")
        XCTAssertEqual(drop?.streamEpoch, 4, "queue_drop 的 stream_epoch 是丢弃前的旧 epoch")
    }

    func testASRStreamingPolicyDeclaresRealtimeDecodeBudget() {
        XCTAssertEqual(ASRTransformerModel.qwen3_0_6b.chunkSec, 0.5)
        XCTAssertEqual(ASRTransformerModel.qwen3_0_6b.decodeBudgetMs, 500.0)
        XCTAssertEqual(ASRTransformerModel.qwen3_0_6b.healthyDecodeBudgetMs, 400.0)
        XCTAssertEqual(ASRTransformerModel.qwen3_1_7b.chunkSec, 1.0)
        XCTAssertEqual(ASRTransformerModel.qwen3_1_7b.decodeBudgetMs, 1000.0)
        XCTAssertEqual(ASRTransformerModel.qwen3_1_7b.healthyDecodeBudgetMs, 800.0)
        XCTAssertEqual(ASRTransformerModel.qwen3_0_6b.maxAudioQueueSec, 4.0)
        XCTAssertEqual(ASRTransformerModel.qwen3_1_7b.maxAudioQueueSec, 4.0)
        let args = LocalASRBackend.bridgeArguments(kind: .transformer(.qwen3_1_7b),
                                                   modelDir: "/tmp/model", bridgePath: "/tmp/bridge.py",
                                                   locale: "en-US", vadPath: nil, context: "",
                                                   debugLevels: false, autoLanguage: false)
        guard let i = args.firstIndex(of: "--max-audio-queue-sec"), i + 1 < args.count else {
            return XCTFail("1.7B 桥参数必须显式携带按模型推导的队列容量")
        }
        XCTAssertEqual(args[i + 1], "4.0")
    }


}
