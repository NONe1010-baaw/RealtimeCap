import XCTest
import Foundation
import RTModel
import RTCore
import RTVerify
import RTPipeline
import RTModels
import RTTranslation

private struct LCG {
    var state: UInt64
    init(state: UInt64) { self.state = state }
    mutating func next() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let v = Float((state >> 40) & 0x00FF_FFFF) / Float(0x00FF_FFFF)
        return v * 2 - 1
    }
}

@MainActor
final class R2RootCauseTests: XCTestCase {

    // MARK: A（R2-2/R2-3）译文位状态化：原文/目标语言不合格不得占位；停止后舞台无残留

    func testTargetStateValidatorRejectsSourcePlaceholderAndLeak() {
        let copied = TargetStateValidator.make(source: "No way.", candidate: "No way.",
                                               targetLocale: "zh-Hans", provisional: true)
        XCTAssertFalse(copied.isDisplayable)
        XCTAssertTrue(copied.isFailed)
        let leaked = TargetStateValidator.make(source: "No way.", candidate: "No way, impossible.",
                                               targetLocale: "zh-Hans", provisional: false)
        XCTAssertFalse(leaked.isDisplayable)
        let okay = TargetStateValidator.make(source: "No way.", candidate: "不可能。",
                                             targetLocale: "zh-Hans", provisional: false, verified: true)
        XCTAssertEqual(okay.displayableText, "不可能。")
        XCTAssertTrue(okay.verified)
        let empty = TargetStateValidator.make(source: "No way.", candidate: "   ",
                                              targetLocale: "zh-Hans", provisional: true)
        XCTAssertTrue(empty.isPending)
        XCTAssertFalse(empty.isDisplayable)
    }

    func testStageNeverDisplaysSourceOrLeakedTargetAndStopsClean() {
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "r2.stage.\(UUID().uuidString)")!)
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        stage.currentSource = "No way."
        stage.currentTarget = "No way."
        XCTAssertEqual(stage.currentTarget, "", "原文不得伪装成译文")
        XCTAssertFalse(stage.currentTargetState.isDisplayable)
        stage.currentTarget = "No way, impossible."
        XCTAssertEqual(stage.currentTarget, "", "目标语言泄漏不得占位")
        stage.currentTarget = "不可能。"
        XCTAssertEqual(stage.currentTarget, "不可能。")
        XCTAssertTrue(stage.currentTargetState.isDisplayable)
        stage.displayState = .live
        stage.clearOnScreen()
        XCTAssertEqual(stage.displayState, .stopped, "停止后舞台生命周期必须为 stopped，视图不得再显示翻译中占位")
        XCTAssertEqual(stage.currentTarget, "")
        XCTAssertEqual(stage.currentSource, "")
        XCTAssertFalse(stage.currentTargetState.isDisplayable)
    }

    // MARK: B（R2-4）复核偏好迁移：旧默认 same-as-translation 一次性迁到官方 4B

    func testReviewPreferenceLegacyDefaultMigratesOnceButExplicitChoicePersists() {
        let suite = "r2.review.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        d.set(ReviewModelPreference.sameAsTranslation.rawValue, forKey: ReviewModelPreference.defaultsKey)
        XCTAssertEqual(ReviewModelPreference.load(d), .official4b)
        XCTAssertEqual(ReviewModelPreference.load(d), .official4b,
                       "迁移后默认值必须落盘，第二次读取不能回到同模型自审")
        ReviewModelPreference.sameAsTranslation.save(d)
        XCTAssertEqual(ReviewModelPreference.load(d), .sameAsTranslation,
                       "迁移只做一次；用户之后显式再选同翻译模型应被尊重")
    }

    func testShortUtteranceRiskIsUniversalOnMultipleVariants() {
        for src in ["No way.", "Do I?", "Okay.", "Wait!", "What?", "This is three tables."] {
            XCTAssertTrue(ProcessReviewer.riskReasons(source: src, translation: "不可能。",
                                                      ruleFlagged: false, index: 1).contains(.shortUtterance),
                          "短句必须命中 shortUtterance: \(src)")
        }
        XCTAssertFalse(ProcessReviewer.riskReasons(
            source: "The weather today is pleasant and we plan to walk along the river after lunch.",
            translation: "今天天气不错，我们打算午饭后沿河散步。", ruleFlagged: false, index: 1).contains(.shortUtterance))
    }

    // MARK: E（R2-7）运行时使用投影与“版本激活”分离

    private func pack(_ id: String, active: Bool = true) -> InstalledModelPack {
        let m = ModelPackManifest(packID: id, version: "1.0.0", displayName: id,
                                  components: [], files: [], minMemoryGB: 1)
        return InstalledModelPack(manifest: m, rootURL: URL(fileURLWithPath: "/tmp/\(id)"),
                                  installedAt: "", source: "test", isActive: active)
    }

    func testRuntimeUsageMarksOnlySelectedPacksAndFallbackStandby() {
        let defaults = ModelDefaults(runMode: .autoFallback,
                                     asrTransformer: .qwen3_1_7b,
                                     asrFallback: .system,
                                     mtTransformer: .qwen3_4b_official,
                                     reviewPreference: .official4b)
        let usage = ModelRuntimeUsage(defaults: defaults)
        let high = pack("high-precision")
        let standard = pack("standard")
        let fallback = pack(ModelPackCatalog.fallbackPackID)
        XCTAssertTrue(usage.isInUse(high))
        XCTAssertTrue(usage.usage(for: high).roles.contains(.translation))
        XCTAssertTrue(usage.usage(for: high).roles.contains(.review))
        XCTAssertFalse(usage.isInUse(standard), "已安装但未选中的标准包不得显示正在使用")
        XCTAssertEqual(usage.usageLabel(for: standard), nil)
        XCTAssertEqual(usage.usageLabel(for: fallback), "兜底待命")
        XCTAssertFalse(usage.isInUse(fallback))
    }

    func testRuntimeUsageFallbackOnlyUsesOnlyFallbackPack() {
        let defaults = ModelDefaults(runMode: .fallbackOnly,
                                     asrTransformer: .qwen3_1_7b,
                                     asrFallback: .system,
                                     mtTransformer: .qwen3_4b_official,
                                     reviewPreference: .official4b)
        let usage = ModelRuntimeUsage(defaults: defaults)
        XCTAssertFalse(usage.isInUse(pack("high-precision")))
        XCTAssertTrue(usage.isInUse(pack(ModelPackCatalog.fallbackPackID)))
        XCTAssertTrue(usage.usageLabel(for: pack(ModelPackCatalog.fallbackPackID))?.hasPrefix("正在使用") ?? false)
    }

    // MARK: F（R2-9）回声残差路由：扬声器更响（mic > ref）也识别；近端噪声不误压

    func testEchoGuardAdaptiveResidualSuppressesLoudEchoAndPassesNearEndNoise() {
        let block = 320
        var rng = LCG(state: 20261229)
        let g = EchoGuard()
        var refs: [[Float]] = []
        var suppressed = 0
        for t in 0..<80 {
            let r = (0..<block).map { _ in rng.next() }
            refs.append(r)
            g.pushReferenceBlock(r)
            // 扬声器回声比参考更响：mic = 1.5 × ref（旧能量比 <0.8 会漏判）
            let mic: [Float] = t >= 2 ? refs[t - 2].map { $0 * 1.5 } : [Float](repeating: 0, count: block)
            let out = g.process(mic: mic, isTTSActive: false)
            if t >= 20, out.suppressed { suppressed += 1 }
        }
        XCTAssertGreaterThanOrEqual(suppressed, 50, "高音量回声必须被自适应残差判据压制")

        // 近端独立人声/噪声（与参考不相关）不应被压
        var rngA = LCG(state: 111), rngB = LCG(state: 222)
        let g2 = EchoGuard()
        var sup2 = 0
        for _ in 0..<40 {
            let ref = (0..<block).map { _ in rngA.next() * 0.6 }
            g2.pushReferenceBlock(ref)
            let mic = (0..<block).map { _ in rngB.next() * 0.6 }
            if g2.process(mic: mic, isTTSActive: false).suppressed { sup2 += 1 }
        }
        XCTAssertEqual(sup2, 0, "不相关近端声音不得误抑制")
    }

    // MARK: G（R2-4 补全）极短句双译一致性 + 独立复核携带第二译文

    func testShortUtteranceConsistencyJudgeVariants() {
        // 一致：标点/空白/语气差异不放大
        let ok = ShortUtteranceConsistency.judge(source: "No way.", primary: "不可能。",
                                                 alternate: "不可能！", targetLocale: "zh-Hans")
        XCTAssertTrue(ok.alternateUsable)
        XCTAssertFalse(ok.conflict, "同一译文的标点差异应视为一致: \(ok.reason)")

        // 分歧：主译文明显错译（“这真是一句” vs “不可能”）
        let bad = ShortUtteranceConsistency.judge(source: "No way.", primary: "这真是一句。",
                                                  alternate: "不可能。", targetLocale: "zh-Hans")
        XCTAssertTrue(bad.alternateUsable)
        XCTAssertTrue(bad.conflict, "双译差异超阈值必须标冲突送复核")
        XCTAssertLessThan(bad.similarity, ShortUtteranceConsistency.similarityThreshold)

        // 第二译文照抄原文（语言合同失败）→ 冲突且不可用
        let echo = ShortUtteranceConsistency.judge(source: "No way.", primary: "不可能。",
                                                   alternate: "No way.", targetLocale: "zh-Hans")
        XCTAssertFalse(echo.alternateUsable)
        XCTAssertTrue(echo.conflict)

        // 空/纯标点第二译文 → 冲突
        XCTAssertTrue(ShortUtteranceConsistency.judge(source: "Okay.", primary: "好的。",
                                                      alternate: "   ", targetLocale: "zh-Hans").conflict)
        XCTAssertTrue(ShortUtteranceConsistency.judge(source: "Okay.", primary: "好的。",
                                                      alternate: "...", targetLocale: "zh-Hans").conflict)

        // 边界：相同/全空/单字差异
        XCTAssertEqual(ShortUtteranceConsistency.similarity("", ""), 1, accuracy: 0.0001)
        XCTAssertEqual(ShortUtteranceConsistency.similarity("", "好"), 0, accuracy: 0.0001)
        XCTAssertEqual(ShortUtteranceConsistency.similarity("你好", "你好"), 1, accuracy: 0.0001)
        XCTAssertEqual(ShortUtteranceConsistency.similarity("你好", "您好"), 0.5, accuracy: 0.0001)
        // 长句即使在阈值边界外也不受这套极短句逻辑影响（纯函数，不按长度特判）
        XCTAssertTrue(ShortUtteranceConsistency.similarity("hello world", "hello world!") > 0.99)
    }

    func testAlternatePreservedAndReviewerReceivesSecondOpinion() async {
        let req = ProcessReviewer.Request(source: "No way.", translation: "这真是一句。",
                                          sentenceID: 7, revision: 2, ruleFlagged: false, index: 1,
                                          targetLocale: "zh-Hans", alternate: "不可能。", alternateConflict: true)
        let stamped = req.stamped(now: 100, ttl: 8)
        XCTAssertEqual(stamped.alternate, "不可能。")
        XCTAssertTrue(stamped.alternateConflict)
        let extended = stamped.withDeadline(200)
        XCTAssertEqual(extended.alternate, "不可能。")
        XCTAssertTrue(extended.alternateConflict)

        // 非短句本身无风险，但 alternateConflict=true 仍必须送复核，并把第二译文交给 invokeAlternate
        let longSrc = "The weather today is pleasant and we plan to walk along the river after lunch."
        let longTgt = "今天天气不错，我们打算午饭后沿河散步。"
        XCTAssertFalse(ProcessReviewer.shouldReview(source: longSrc, translation: longTgt,
                                                    ruleFlagged: false, index: 1))
        let r = ProcessReviewer()
        var gotAlt = ""
        var gotCtx = ""
        var gotSrc = ""
        let done = expectation(description: "reviewer called with alternate")
        r.canRun = { true }
        r.isTranslatorBusy = { false }
        r.invoke = { _, _, _ in
            XCTFail("有第二译文时必须走 invokeAlternate，避免把第二译文塞进对话上下文混淆")
            return ("OK", 1)
        }
        r.invokeAlternate = { src, _, alt, ctx in
            gotSrc = src; gotAlt = alt; gotCtx = ctx
            done.fulfill()
            return ("OK", 1)
        }
        r.consider(.init(source: longSrc, translation: longTgt, sentenceID: 8, revision: 1,
                         ruleFlagged: false, index: 1, targetLocale: "zh-Hans",
                         alternate: "今天天气宜人，我们计划午饭後に沿河散步。", alternateConflict: true))
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(gotSrc, longSrc)
        XCTAssertTrue(gotAlt.contains("今天天气宜人"))
        XCTAssertTrue(gotCtx.isEmpty)

        // 复核 user 消息把第二译文明确标成对照材料，不改主译文/原文两行
        let msg = LocalLLMTranslator.reviewUserMessage(source: "No way.", translation: "这真是一句。",
                                                       context: "上下文", alternate: "不可能。")
        XCTAssertTrue(msg.contains("原文：No way."))
        XCTAssertTrue(msg.contains("译文：这真是一句。"))
        XCTAssertTrue(msg.contains("另一份独立直译"))
        XCTAssertTrue(msg.contains("不可能。"))
        XCTAssertTrue(msg.contains("对话上下文"))
        // 没有第二译文时保持旧格式兼容
        let legacy = LocalLLMTranslator.reviewUserMessage(source: "Hello.", translation: "你好。")
        XCTAssertEqual(legacy, "原文：Hello.\n译文：你好。")

        // 直译提示词资源存在且目标语言中文
        XCTAssertTrue(LocalLLMTranslator.literalPrompt(target: "zh-Hans").contains("直译"))
        XCTAssertTrue(LocalLLMTranslator.literalPrompt(target: "en").contains("英语"))
        XCTAssertTrue(LocalLLMTranslator.literalPrompt(target: "zh-Hant").contains("繁体中文"))
    }

}
