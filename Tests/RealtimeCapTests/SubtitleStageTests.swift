import XCTest
import RTModel
import RTStyle
import RTPipeline

@MainActor
final class SubtitleStageTests: XCTestCase {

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
            stage.holdTask?.cancel()
            stage.holdTask = nil
            TestSupport.cleanDefaults(defaultsSuite)
        }
    }

    // 原弱契约测试把「实时源文 + 预览译文」混排当成期望；现改为显式预览模式的强不变量：
    // 预览激活时所有 display* 字段只能来自预览快照，live 更新只在后台累积，退出预览后一次性恢复最新 live。
    func testPreviewModeIsExclusiveAndNeverMixesWithLive() {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage

        XCTAssertEqual(stage.displayTarget, "")
        XCTAssertEqual(stage.displaySource, "")

        stage.currentSource = "live source"
        stage.currentTarget = "实时译文"
        stage.previousSource = "prev live source"
        stage.previousTarget = "实时上一句"
        stage.previewSample = PreviewSample(
            source: "preview source", target: "预览译文",
            previousSource: "preview prev source", previousTarget: "预览上一句")
        XCTAssertTrue(stage.isPreviewing)
        XCTAssertEqual(stage.displayTarget, "预览译文")
        XCTAssertEqual(stage.displaySource, "preview source")
        XCTAssertEqual(stage.displayPreviousTarget, "预览上一句")
        XCTAssertEqual(stage.displayPreviousSource, "preview prev source")
        // 浮层快照同样只含预览内容，不能出现 live/预览混排。
        XCTAssertEqual(f.overlay.contents.last?.source, "preview source")
        XCTAssertEqual(f.overlay.contents.last?.target, "预览译文")
        XCTAssertEqual(f.overlay.contents.last?.previousSource, "preview prev source")
        XCTAssertEqual(f.overlay.contents.last?.previousTarget, "预览上一句")

        // 预览期间 live 继续更新：展示仍完全属于预览，live 不泄漏到任何一行。
        stage.currentSource = "new live source"
        stage.currentTarget = "新实时译文"
        stage.previousSource = "new prev live"
        stage.previousTarget = "新实时上一句"
        XCTAssertEqual(stage.displaySource, "preview source")
        XCTAssertEqual(stage.displayTarget, "预览译文")
        XCTAssertEqual(stage.displayPreviousSource, "preview prev source")
        XCTAssertEqual(stage.displayPreviousTarget, "预览上一句")
        XCTAssertEqual(f.overlay.contents.last?.source, "preview source")
        XCTAssertEqual(f.overlay.contents.last?.target, "预览译文")

        // 退出预览后回到最新的 live（不是预览前的旧 live）。
        stage.previewSample = nil
        XCTAssertFalse(stage.isPreviewing)
        XCTAssertEqual(stage.displaySource, "new live source")
        XCTAssertEqual(stage.displayTarget, "新实时译文")
        XCTAssertEqual(stage.displayPreviousSource, "new prev live")
        XCTAssertEqual(stage.displayPreviousTarget, "新实时上一句")
        XCTAssertEqual(f.overlay.contents.last?.source, "new live source")
        XCTAssertEqual(f.overlay.contents.last?.target, "新实时译文")
    }

    func testPushOverlayContentOnFieldChangesAndBacklogAlpha() {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage
        let overlay = f.overlay

        stage.currentSource = "Hello"
        stage.currentTarget = "你好"
        stage.targetIsProvisional = true
        let last = overlay.contents.last
        XCTAssertEqual(last?.source, "Hello")
        XCTAssertEqual(last?.target, "你好")
        XCTAssertEqual(last?.targetIsProvisional, true)
        XCTAssertEqual(last?.backlogAlpha, 1)

        let before = overlay.contents.count
        stage.setBacklogAlpha(0.75)
        XCTAssertEqual(stage.backlogAlpha, 0.75, accuracy: 1e-9)
        XCTAssertEqual(overlay.contents.count, before + 1)
        XCTAssertEqual(overlay.contents.last?.backlogAlpha, 0.75)

        // 相同值不重复推送
        stage.setBacklogAlpha(0.75)
        XCTAssertEqual(overlay.contents.count, before + 1)

        stage.targetIsProvisional = false
        XCTAssertEqual(overlay.contents.last?.targetIsProvisional, false)
    }

    func testShowOverlayPushesContentThenStyleThenShows() {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage
        let overlay = f.overlay
        stage.currentSource = "Hello"
        stage.currentTarget = "你好"
        stage.currentAsrMs = 120
        stage.currentMtMs = 45
        overlay.events.removeAll()

        stage.showOverlay()
        XCTAssertTrue(overlay.isVisible)
        XCTAssertEqual(overlay.events, ["applyContent", "applyStyle", "show"])
        XCTAssertEqual(overlay.styles.last, f.styleStore.style)
        XCTAssertEqual(overlay.contents.last, OverlayContent(target: "你好", source: "Hello",
                                                             targetIsProvisional: false, backlogAlpha: 1))
    }

    func testToggleOverlayFlipsSetting() {
        let f = Fixture()
        defer { f.cleanup() }
        XCTAssertTrue(f.settings.overlayOn)
        f.stage.toggleOverlay()
        XCTAssertFalse(f.settings.overlayOn)
        f.stage.toggleOverlay()
        XCTAssertTrue(f.settings.overlayOn)
    }

    func testClearOnScreenResetsStateAndCallbacksInOrder() {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage
        var calls: [String] = []
        stage.onResetQueueIDs = { calls.append("resetIDs") }
        stage.onClearOnScreen = { calls.append("clear") }
        stage.currentSource = "A"
        stage.currentTarget = "甲"
        stage.previousSource = "Prev"
        stage.previousTarget = "前"
        stage.previousTargetIsProvisional = true
        stage.targetIsProvisional = true
        stage.currentCommitted = true
        stage.fullShownAt = 12

        stage.clearOnScreen()
        XCTAssertEqual(stage.currentSource, "")
        XCTAssertEqual(stage.currentTarget, "")
        XCTAssertEqual(stage.previousSource, "")
        XCTAssertEqual(stage.previousTarget, "")
        XCTAssertFalse(stage.previousTargetIsProvisional)
        XCTAssertFalse(stage.targetIsProvisional)
        XCTAssertFalse(stage.currentCommitted)
        XCTAssertEqual(stage.fullShownAt, 0)
        XCTAssertEqual(calls, ["resetIDs", "clear"])
        XCTAssertEqual(f.overlay.contents.last, OverlayContent(target: "", source: "",
                                                               targetIsProvisional: false, backlogAlpha: 1))
    }

    func testTargetIsProvisionalUsesInjectedClockForFullShownAt() {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage
        let clock = FakeClock(42)
        stage.clock = clock

        stage.targetIsProvisional = true
        XCTAssertEqual(stage.fullShownAt, 0)

        clock.value = 99
        stage.targetIsProvisional = false
        XCTAssertEqual(stage.fullShownAt, 99)

        // 已是 false 再赋值 false 不刷新时刻
        clock.value = 150
        stage.targetIsProvisional = false
        XCTAssertEqual(stage.fullShownAt, 99)

        // 再次进入临时态清零，再退出时记录新时刻
        clock.value = 200
        stage.targetIsProvisional = true
        XCTAssertEqual(stage.fullShownAt, 0)
        clock.value = 321
        stage.targetIsProvisional = false
        XCTAssertEqual(stage.fullShownAt, 321)
    }

    func testPreviewOverlayShowsSampleAndAutoClears() async {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage
        let overlay = f.overlay
        f.settings.overlayOn = false

        stage.previewOverlay(seconds: 0.06)
        XCTAssertTrue(f.settings.overlayOn)
        XCTAssertTrue(overlay.isVisible)
        XCTAssertEqual(stage.previewSample?.target, "这是第二句。")
        XCTAssertEqual(stage.previewSample?.source, "This is the second sentence.")
        XCTAssertEqual(overlay.contents.last?.target, "这是第二句。")
        XCTAssertEqual(overlay.contents.last?.source, "This is the second sentence.")

        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNil(stage.previewSample)
        XCTAssertEqual(overlay.contents.last?.target, "")
        XCTAssertEqual(overlay.contents.last?.source, "")
        XCTAssertTrue(overlay.isVisible)
    }

    func testPreviewSignalsPreviewingSoOverlayRaisesAboveSettings() async {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage
        let overlay = f.overlay
        f.settings.overlayOn = false

        stage.previewOverlay(seconds: 0.06)
        // 显式预览必须通知浮层「压过设置窗口」，否则设置窗口在前台时点预览看不到任何东西。
        XCTAssertEqual(overlay.previewingValues, [true])
        XCTAssertTrue(overlay.isVisible)

        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNil(stage.previewSample)
        XCTAssertEqual(overlay.previewingValues, [true, false])
        XCTAssertEqual(overlay.contents.last?.target, "")
    }

    func testRepeatedPreviewKeepsLatestPreviewUntilItsOwnDeadline() async {
        let f = Fixture()
        defer { f.cleanup() }
        let stage = f.stage

        stage.previewOverlay(seconds: 0.2)
        try? await Task.sleep(nanoseconds: 80_000_000)
        stage.previewOverlay(seconds: 0.2)
        // 第一次预览的 0.2s 到期时，不应该把第二次预览提前清掉。
        try? await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertNotNil(stage.previewSample)
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertNil(stage.previewSample)
    }

    func testScheduleHoldClearsOnExpiry() async {
        let f = Fixture(holdSeconds: 1.5)
        defer { f.cleanup() }
        let stage = f.stage
        var resetCount = 0
        stage.onResetQueueIDs = { resetCount += 1 }
        stage.currentSource = "Hello"
        stage.currentTarget = "你好"
        stage.currentCommitted = true
        stage.fullShownAt = 10

        stage.scheduleHold()
        XCTAssertEqual(stage.holdGeneration, 1)
        try? await Task.sleep(nanoseconds: 1_900_000_000)

        XCTAssertEqual(stage.currentSource, "")
        XCTAssertEqual(stage.currentTarget, "")
        XCTAssertFalse(stage.currentCommitted)
        XCTAssertEqual(stage.fullShownAt, 0)
        XCTAssertEqual(resetCount, 1)
    }

    func testReschedulingHoldInvalidatesPreviousTimer() async {
        let f = Fixture(holdSeconds: 2.0)
        defer { f.cleanup() }
        let stage = f.stage

        stage.currentSource = "First"
        stage.currentTarget = "第一句"
        stage.scheduleHold()
        try? await Task.sleep(nanoseconds: 900_000_000)

        // 第一句的停留计时还没到点时换成第二句；第一句的旧计时必须失效
        stage.currentSource = "Second"
        stage.currentTarget = "第二句"
        stage.scheduleHold()
        XCTAssertEqual(stage.holdGeneration, 2)

        // 距第一句开始 2.2s（旧计时早该到期），距第二句仅约 1.3s：第二句不能被旧计时清掉
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertEqual(stage.currentSource, "Second")
        XCTAssertEqual(stage.currentTarget, "第二句")

        // 距第二句开始超过 2.0s 后正常到期清屏
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        XCTAssertEqual(stage.currentSource, "")
        XCTAssertEqual(stage.currentTarget, "")
    }
}