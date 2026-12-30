import XCTest
import RTModel
@testable import RTTranslation

/// B3 统一推理调度回归：
/// 1) 复核与翻译共享同一 llama-server 时必须走同一个 LLMGate（.review 最低优先级），独立 4B 服务端不占共享闸门；
/// 2) 闸门优先放行 final，再 preview，最后 review；
/// 3) 直译第二译文走 .review 最低优先级，不能冒充 preview 抢占主翻译/定稿。
final class UnifiedLLMDispatchTests: XCTestCase {

    func testReviewUsesSharedGateOnlyWhenSharingTranslationServer() {
        XCTAssertEqual(LocalLLMTranslator.reviewGatePriority(sharesTranslationServer: true), .review,
                       "共享 0.8B 时复核必须进入统一闸门，且优先级最低")
        XCTAssertNil(LocalLLMTranslator.reviewGatePriority(sharesTranslationServer: false),
                     "独立 4B 复核服务端不走 0.8B 翻译闸门")
    }

    func testGateReleasesHighestPriorityFinalBeforePreviewAndReview() async throws {
        let gate = LLMGate(maxInFlight: 1)
        try await gate.acquire(priority: .preview)
        let recorder = OrderRecorder()
        let review = Task {
            try await gate.acquire(priority: .review)
            recorder.append("review")
            await gate.release()
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        let preview = Task {
            try await gate.acquire(priority: .preview)
            recorder.append("preview")
            await gate.release()
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        let final = Task {
            try await gate.acquire(priority: .final)
            recorder.append("final")
            await gate.release()
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        await gate.release()
        try await review.value
        try await preview.value
        try await final.value
        XCTAssertEqual(recorder.values, ["final", "preview", "review"],
                       "闸门必须按 final > preview > review 放行，复核/双译不能压住主翻译")
    }

    func testCancelledWaiterDoesNotConsumeGateSlot() async throws {
        let gate = LLMGate(maxInFlight: 1)
        try await gate.acquire(priority: .preview)
        let cancelled = Task {
            try await gate.acquire(priority: .review)
            await gate.release()
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        cancelled.cancel()
        let after = Task {
            try await gate.acquire(priority: .final)
            await gate.release()
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        await gate.release()
        _ = try? await cancelled.value
        try await after.value
        // 若被取消的 waiter 仍占槽，after 会永远挂起 → 测试超时；能走到这里说明槽位释放给了 final。
    }

    private final class OrderRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        var values: [String] { lock.lock(); defer { lock.unlock() }; return items }
        func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    }
}
