import XCTest
import RTModel
import RTStyle
import RTPipeline
import RTUI

@MainActor
final class SubtitleExperienceRootFixTests: XCTestCase {

    private struct Fixture {
        let settings: SettingsStore
        let defaultsSuite: String
        let styleStore: StyleStore
        let overlay: FakeOverlay
        let stage: SubtitleStage

        @MainActor
        init(holdSeconds: Double? = nil) {
            TestSupport.bootstrapLog()
            let (defaults, suite) = TestSupport.makeDefaults()
            defaultsSuite = suite
            settings = SettingsStore(defaults: defaults)
            styleStore = TestSupport.makeStyleStore(holdSeconds: holdSeconds)
            overlay = FakeOverlay()
            stage = SubtitleStage(settings: settings, styleStore: styleStore, overlay: overlay)
        }

        @MainActor
        func cleanup() {
            stage.clearOnScreen()
            TestSupport.cleanDefaults(defaultsSuite)
        }
    }

    private func key(_ origin: CaptureSourceTag, seq: Int, session: String = "s1") -> UtteranceKey {
        UtteranceKey(sessionID: session, origin: origin, streamEpoch: 1,
                     audioStartMs: seq * 1000, audioEndMs: seq * 1000 + 500, seq: seq)
    }

    func testLaneSwitchMovesWholeBlockOnlyOnNewUtteranceAndAvoidsDuplicatesOnReturn() {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage
        let clock = FakeClock(10)
        stage.clock = clock
        let first = key(.system, seq: 1)
        let second = key(.system, seq: 2)
        stage.presentLane(origin: .system, source: "Hello", target: "你好",
                          provisional: false, sentenceID: 1, revision: 1, utteranceKey: first)
        clock.value = 10.6
        stage.presentLane(origin: .system, source: "Hello", target: "您好",
                          provisional: false, sentenceID: 1, revision: 2, utteranceKey: first)
        XCTAssertTrue(f.overlay.replaceBlocks.isEmpty)
        stage.presentLane(origin: .system, source: "Hello", target: "",
                          provisional: true, sentenceID: 2, revision: 1, utteranceKey: second)
        XCTAssertEqual(f.overlay.replaceBlocks.count, 1)
        XCTAssertEqual(f.overlay.replaceBlocks.first ?? -1, 0.6, accuracy: 0.001)
        XCTAssertEqual(stage.previousUtteranceKey, first)
        XCTAssertEqual(stage.previousSource, "Hello")
        XCTAssertEqual(stage.previousTarget, "您好")
        stage.presentLane(origin: .mic, source: "Thanks", target: "谢谢",
                          provisional: true, sentenceID: 3, revision: 1, utteranceKey: key(.mic, seq: 1))
        XCTAssertEqual(f.overlay.replaceBlocks.count, 2)
        XCTAssertEqual(stage.previousOrigin, .system)
        XCTAssertEqual(stage.previousUtteranceKey, second)
        stage.updateLaneCaption(origin: .system, target: "你好", provisional: true,
                                degraded: false, revision: 1, expectedSentenceID: 2, expectedSource: "Hello")
        XCTAssertEqual(stage.previousTarget, "你好")
        XCTAssertEqual(stage.currentTarget, "谢谢")
        stage.clearLane(origin: .mic, keepDisplay: false)
        XCTAssertEqual(stage.currentOrigin, .system)
        XCTAssertEqual(stage.currentTarget, "你好")
        XCTAssertTrue(stage.previousSource.isEmpty)
        XCTAssertNil(stage.previousUtteranceKey)
    }

    // RC-1 原始失败用例：双车道末句 keepDisplay 定稿后，停留计时到期必须真的消失（旧实现直接 return 永不消失）。
    func testDualLaneKeepDisplayHoldExpiresAndClearsCaption() async {
        let f = Fixture(holdSeconds: 1.5)
        defer { f.cleanup() }
        let stage = f.stage
        let k = key(.system, seq: 1)

        stage.presentLane(origin: .system, source: "Hello", target: "你好",
                          provisional: false, sentenceID: 1, revision: 1, utteranceKey: k)
        stage.markLaneCommitted(origin: .system, historyMark: nil, utteranceKey: k)
        stage.clearLane(origin: .system, keepDisplay: true)
        XCTAssertNotNil(stage.laneCaptions[.system])
        XCTAssertEqual(stage.currentSource, "Hello")
        XCTAssertEqual(stage.currentTarget, "你好")
        XCTAssertTrue(stage.currentCommitted)

        try? await Task.sleep(nanoseconds: 1_900_000_000)
        XCTAssertNil(stage.laneCaptions[.system], "keepDisplay 后的末句必须被停留计时清掉")
        XCTAssertEqual(stage.currentSource, "")
        XCTAssertEqual(stage.currentTarget, "")
        XCTAssertNil(stage.currentOrigin)
        XCTAssertFalse(stage.currentCommitted)
    }

    // RC-1 变体/边界：非活跃车道的异步回填不得抢活跃车道，也不得把该车道自己的身份清空。
    func testInactiveLaneBackfillKeepsActiveLaneAndLaneIdentity() {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage
        let keyA = key(.system, seq: 1)
        let keyB = key(.mic, seq: 1)
        let markA = HistoryMark(id: 101, fingerprint: "fp-a", source: "Sys", origin: .system, utteranceKey: keyA)

        stage.presentLane(origin: .system, source: "Sys", target: "系统占位",
                          provisional: true, sentenceID: 10, revision: 1, utteranceKey: keyA)
        stage.presentLane(origin: .mic, source: "Mic", target: "现场占位",
                          provisional: true, sentenceID: 20, revision: 1, utteranceKey: keyB)
        stage.markLaneCommitted(origin: .system, historyMark: markA, utteranceKey: keyA)
        XCTAssertEqual(stage.currentOrigin, .mic)
        XCTAssertEqual(stage.currentSource, "Mic")

        // 旧车道异步翻译返回：只改电脑车道目标，不切活跃车道/不清身份。
        stage.updateLaneCaption(origin: .system, target: "系统译文", provisional: false,
                                degraded: false, revision: 2, historyMark: markA,
                                expectedSentenceID: 10, expectedSource: "Sys")
        XCTAssertEqual(stage.currentOrigin, .mic)
        XCTAssertEqual(stage.currentSource, "Mic")
        XCTAssertEqual(stage.currentTarget, "现场占位")
        XCTAssertEqual(stage.currentUtteranceKey, keyB)
        XCTAssertEqual(stage.laneCaptions[.system]?.target, "系统译文")
        XCTAssertEqual(stage.laneCaptions[.system]?.sentenceID, 10)

        // 清掉非活跃车道不影响当前活跃车道。
        stage.clearLane(origin: .system, keepDisplay: false)
        XCTAssertEqual(stage.currentOrigin, .mic)
        XCTAssertEqual(stage.currentTarget, "现场占位")

        // 活跃现场车道清掉后，回退到仍有内容的电脑车道并恢复其自己的 mark/key（不能是 nil）。
        stage.presentLane(origin: .system, source: "Sys", target: "系统占位",
                          provisional: true, sentenceID: 10, revision: 1, utteranceKey: keyA)
        stage.markLaneCommitted(origin: .system, historyMark: markA, utteranceKey: keyA)
        stage.clearLane(origin: .mic, keepDisplay: false)
        stage.updateLaneCaption(origin: .system, target: "系统译文", provisional: false,
                                degraded: false, revision: 2, historyMark: markA,
                                expectedSentenceID: 10, expectedSource: "Sys")
        stage.clearLane(origin: .mic, keepDisplay: false)
        XCTAssertEqual(stage.currentOrigin, .system)
        XCTAssertEqual(stage.currentTarget, "系统译文")
        XCTAssertEqual(stage.currentHistoryMark, markA)
        XCTAssertEqual(stage.currentUtteranceKey, keyA)
    }

    // RC-1 原始失败用例：同文新句（不同 sentenceID/utteranceKey）不能被旧句的异步定稿覆盖。
    func testSameSourceNewSentenceIsNotOverwrittenByStaleLaneUpdate() {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage
        let key1 = key(.system, seq: 1)
        let key2 = key(.system, seq: 2)
        let mark1 = HistoryMark(id: 1, fingerprint: "fp", source: "Hello", origin: .system, utteranceKey: key1)

        stage.presentLane(origin: .system, source: "Hello", target: "你好",
                          provisional: false, sentenceID: 1, revision: 1, utteranceKey: key1)
        stage.markLaneCommitted(origin: .system, historyMark: mark1, utteranceKey: key1)
        stage.clearLane(origin: .system, keepDisplay: true)

        stage.presentLane(origin: .system, source: "Hello", target: "你好（新句）",
                          provisional: false, sentenceID: 2, revision: 1, utteranceKey: key2)
        XCTAssertEqual(stage.laneCaptions[.system]?.sentenceID, 2)
        XCTAssertEqual(stage.currentHistoryMark, nil)
        XCTAssertEqual(stage.currentUtteranceKey, key2)

        // 旧句定稿迟到：即使 source 完全相同，也必须因 sentenceID 不匹配被拒绝。
        stage.updateLaneCaption(origin: .system, target: "旧句迟到译文", provisional: false,
                                degraded: false, revision: 1, historyMark: mark1,
                                expectedSentenceID: 1, expectedSource: "Hello")
        XCTAssertEqual(stage.laneCaptions[.system]?.target, "你好（新句）")
        XCTAssertEqual(stage.currentTarget, "你好（新句）")
        XCTAssertNil(stage.currentHistoryMark)

        // 旧 revision 的同句迟到更新也不得回退新版本。
        stage.updateLaneCaption(origin: .system, target: "旧版本", provisional: false,
                                degraded: false, revision: 0,
                                expectedSentenceID: 2, expectedSource: "Hello")
        XCTAssertEqual(stage.laneCaptions[.system]?.target, "你好（新句）")
        XCTAssertEqual(stage.currentTarget, "你好（新句）")

        // 同句更高 revision 才允许原地更新。
        stage.updateLaneCaption(origin: .system, target: "你好（修订）", provisional: false,
                                degraded: false, revision: 2,
                                expectedSentenceID: 2, expectedSource: "Hello")
        XCTAssertEqual(stage.laneCaptions[.system]?.target, "你好（修订）")
        XCTAssertEqual(stage.currentTarget, "你好（修订）")
    }

    // RC-2 原始失败用例：定稿停留期间内容更新（迟到译文/复核换字走 currentTarget）必须重排停留，旧计时失效。
    func testContentUpdateDuringCommittedHoldReschedulesExpiry() async {
        let f = Fixture(holdSeconds: 2.0)
        defer { f.cleanup() }
        let stage = f.stage

        stage.currentSource = "Hello"
        stage.currentTarget = "你好"
        stage.currentCommitted = true
        stage.scheduleHold()
        let oldGen = stage.holdGeneration
        XCTAssertEqual(oldGen, 1)

        try? await Task.sleep(nanoseconds: 1_200_000_000)
        // 迟到译文/复核采纳：内容变长
        stage.currentTarget = "你好，这是后来补上的更完整译文"
        XCTAssertEqual(stage.holdGeneration, oldGen + 1, "内容变化必须重排停留并作废旧计时")

        // 距第一次排计时 2.3s（旧计时已到期），距新内容仅约 1.1s：必须仍在屏上。
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        XCTAssertEqual(stage.currentSource, "Hello")
        XCTAssertEqual(stage.currentTarget, "你好，这是后来补上的更完整译文")
        XCTAssertTrue(stage.currentCommitted)
    }

    // RC-2 变体：双车道定稿停留期间，非活跃/活跃车道翻译回填（review/迟到译文同入口）也必须重排该车道停留。
    func testDualLaneBackfillDuringHoldReschedulesLaneExpiry() async {
        let f = Fixture(holdSeconds: 2.0)
        defer { f.cleanup() }
        let stage = f.stage
        let k = key(.system, seq: 1)

        stage.presentLane(origin: .system, source: "Hello", target: "你好",
                          provisional: false, sentenceID: 1, revision: 1, utteranceKey: k)
        stage.markLaneCommitted(origin: .system, historyMark: nil, utteranceKey: k)
        stage.clearLane(origin: .system, keepDisplay: true)
        XCTAssertTrue(stage.currentCommitted)

        try? await Task.sleep(nanoseconds: 1_200_000_000)
        stage.updateLaneCaption(origin: .system, target: "你好，复核修订后的完整译文。",
                                provisional: false, degraded: false, revision: 2,
                                expectedSentenceID: 1, expectedSource: "Hello")

        // 距首次排计时约 2.3s（旧计时到期），距修订内容仅约 1.1s：修订内容必须仍在屏上。
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        XCTAssertEqual(stage.laneCaptions[.system]?.target, "你好，复核修订后的完整译文。")
        XCTAssertEqual(stage.currentTarget, "你好，复核修订后的完整译文。")
        XCTAssertTrue(stage.currentCommitted)
    }

    // RC-3 原始失败用例：显式预览是独立模式；退出时先推空/最新内容快照，再关闭 previewing 层级，且恢复用户原 overlayOn。
    func testPreviewEndOrderAndRestoreOverlaySetting() async {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage
        let overlay = f.overlay
        f.settings.overlayOn = false
        stage.currentSource = "live source"
        stage.currentTarget = "实时译文"

        stage.previewOverlay(seconds: 0.06)
        XCTAssertTrue(f.settings.overlayOn)
        XCTAssertEqual(stage.displaySource, "This is the second sentence.")
        XCTAssertEqual(stage.displayTarget, "这是第二句。")
        XCTAssertEqual(overlay.contents.last?.source, "This is the second sentence.")
        XCTAssertEqual(overlay.contents.last?.target, "这是第二句。")

        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(stage.previewSample)
        XCTAssertFalse(f.settings.overlayOn, "预览结束后必须恢复用户原本关闭的浮层开关")
        XCTAssertEqual(stage.displaySource, "live source")
        XCTAssertEqual(stage.displayTarget, "实时译文")
        XCTAssertEqual(overlay.contents.last?.source, "live source")
        XCTAssertEqual(overlay.contents.last?.target, "实时译文")

        // 事务顺序：退出预览的 setPreviewing(false) 之前必须已经推送过 live 内容快照，
        // 否则 overlay 控制器会在 lowerBelowSettings 时仍看到非空 content。
        let lastPreviewingIndex = overlay.events.lastIndex(of: "previewing")!
        let applyCountBefore = overlay.events[..<lastPreviewingIndex].filter { $0 == "applyContent" }.count
        XCTAssertEqual(applyCountBefore, overlay.contents.count,
                       "预览结束时必须先推内容快照，再关 previewing")
        XCTAssertEqual(overlay.previewingValues.last, false)
    }

    // RC-3 变体：清屏（停止监听）必须同时结束预览，不能在停止后残留示例字幕继续压住设置窗口。
    func testClearOnScreenClearsActivePreviewAndRestoresOverlaySetting() {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage
        let overlay = f.overlay
        f.settings.overlayOn = false
        stage.currentSource = "live source"
        stage.currentTarget = "实时译文"

        stage.previewOverlay(seconds: 30)
        XCTAssertTrue(stage.isPreviewing)
        XCTAssertEqual(overlay.previewingValues.last, true)

        stage.clearOnScreen()
        XCTAssertNil(stage.previewSample)
        XCTAssertFalse(stage.isPreviewing)
        XCTAssertEqual(stage.displaySource, "")
        XCTAssertEqual(stage.displayTarget, "")
        XCTAssertFalse(f.settings.overlayOn)
        XCTAssertEqual(overlay.previewingValues.last, false)
        XCTAssertEqual(overlay.contents.last?.source, "")
        XCTAssertEqual(overlay.contents.last?.target, "")
    }

    // RC-4 原始失败用例：来源/降级徽标必须占据布局高度，fixedBox 要在文字上方预留 badge + 间距。
    func testBadgeMetricsReserveSpaceAboveText() {
        let style = SubtitleStyle.default
        let lines = style.lines(target: "这是一句译文", source: "This is a source line")
        let maxW: CGFloat = 1200
        let base = SubtitleMetrics.fixedBox(style: style, lines: lines, maxWidth: maxW)
        let originOnly = SubtitleMetrics.fixedBox(style: style, lines: lines, maxWidth: maxW,
                                                  origin: .system, degraded: false)
        let both = SubtitleMetrics.fixedBox(style: style, lines: lines, maxWidth: maxW,
                                            origin: .system, degraded: true)
        let originBadge = SubtitleMetrics.badgeSize(style: style, origin: .system, degraded: false)
        let bothBadge = SubtitleMetrics.badgeSize(style: style, origin: .system, degraded: true)

        XCTAssertGreaterThan(originBadge.height, 0)
        XCTAssertGreaterThan(originBadge.width, 0)
        XCTAssertGreaterThan(bothBadge.width, originBadge.width)
        XCTAssertGreaterThanOrEqual(bothBadge.height, originBadge.height)
        XCTAssertGreaterThanOrEqual(originOnly.height, base.height + originBadge.height + SubtitleMetrics.badgeSpacing)
        XCTAssertGreaterThanOrEqual(both.height, base.height + bothBadge.height + SubtitleMetrics.badgeSpacing)

        // 文字框仍贴底，且它上方至少留出了徽标行 + 间距（徽标不再叠在首行文字上）。
        let layout = SubtitleMetrics.textLayout(style: style, lines: lines, blockSize: both)
        let padV = CGFloat(style.background.paddingV)
        XCTAssertFalse(layout.overlap)
        XCTAssertGreaterThanOrEqual(layout.box.minY, padV + bothBadge.height + SubtitleMetrics.badgeSpacing - 0.5)
    }

    // RC-4 变体/边界：无徽标时度量保持原样；仅降级徽标也预留高度；自动宽块不能窄到装不下徽标。
    func testBadgeMetricsVariantsAndAutoWidth() {
        var style = SubtitleStyle.default
        style.position.autoWidth = true
        let lines = style.lines(target: "短句", source: "Hi")
        let maxW: CGFloat = 1200
        let base = SubtitleMetrics.fixedBox(style: style, lines: lines, maxWidth: maxW)
        XCTAssertEqual(SubtitleMetrics.badgeSize(style: style, origin: nil, degraded: false), .zero)

        let degradedOnly = SubtitleMetrics.fixedBox(style: style, lines: lines, maxWidth: maxW,
                                                    origin: nil, degraded: true)
        let degradedBadge = SubtitleMetrics.badgeSize(style: style, origin: nil, degraded: true)
        XCTAssertGreaterThan(degradedBadge.width, 0)
        XCTAssertGreaterThan(degradedBadge.height, 0)
        XCTAssertGreaterThanOrEqual(degradedOnly.height, base.height + degradedBadge.height + SubtitleMetrics.badgeSpacing)

        let withOrigin = SubtitleMetrics.fixedBox(style: style, lines: lines, maxWidth: maxW,
                                                  origin: .mic, degraded: false)
        let originBadge = SubtitleMetrics.badgeSize(style: style, origin: .mic, degraded: false)
        let padH = CGFloat(style.background.paddingH)
        XCTAssertGreaterThanOrEqual(withOrigin.width, min(maxW, originBadge.width + padH * 2))
    }

    // RC-5 原始失败用例与变体：屏幕绑定策略必须固定绑定屏，不被鼠标影响；拔屏才按 saved → main → first 迁移。
    func testScreenBindingPolicyIgnoresMouseAndMigratesOnRemoval() {
        // 已绑定屏存在时始终选中它，与主屏/保存值无关。
        XCTAssertEqual(ScreenBindingPolicy.resolve(boundID: 2, savedID: 1,
                                                   availableIDs: [1, 2, 3], mainID: 1), 2)
        // 绑定屏被拔掉：保存屏仍存在 → 迁移到保存屏。
        XCTAssertEqual(ScreenBindingPolicy.resolve(boundID: 2, savedID: 3,
                                                   availableIDs: [1, 3], mainID: 1), 3)
        // 绑定屏和保存屏都被拔掉 → 主屏。
        XCTAssertEqual(ScreenBindingPolicy.resolve(boundID: 2, savedID: 3,
                                                   availableIDs: [1, 4], mainID: 1), 1)
        // 首次创建：无绑定，使用有效保存屏。
        XCTAssertEqual(ScreenBindingPolicy.resolve(boundID: nil, savedID: 4,
                                                   availableIDs: [1, 4], mainID: 1), 4)
        // 保存屏无效且无主屏 ID → 第一块可用屏；空列表 → nil。
        XCTAssertEqual(ScreenBindingPolicy.resolve(boundID: nil, savedID: 9,
                                                   availableIDs: [5, 6], mainID: nil), 5)
        XCTAssertNil(ScreenBindingPolicy.resolve(boundID: 1, savedID: 1,
                                                 availableIDs: [], mainID: nil))
    }
}
