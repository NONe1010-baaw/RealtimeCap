import Foundation
import XCTest
import RTModel
import RTStyle
import RTPipeline

/// 单测公共夹具：隔离 UserDefaults / 样式文件 / 运行日志，不碰用户真实数据。
enum TestSupport {
    static func bootstrapLog() {
        if ProcessInfo.processInfo.environment["RTCAP_LOG_PATH"] == nil {
            setenv("RTCAP_LOG_PATH", NSTemporaryDirectory() + "rtcap-unit-tests.log", 1)
        }
    }

    static func makeDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let name = "RealtimeCapTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    static func cleanDefaults(_ suiteName: String) {
        UserDefaults().removePersistentDomain(forName: suiteName)
    }

    /// 创建只读写临时 style.json 的 StyleStore；holdSeconds 非空时写入固定停留时长并立即落盘到临时文件。
    @MainActor
    static func makeStyleStore(holdSeconds: Double? = nil) -> StyleStore {
        bootstrapLog()
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("rtcap-style-\(UUID().uuidString).json")
        let old = getenv("RTCAP_STYLE_PATH").map { String(cString: $0) }
        setenv("RTCAP_STYLE_PATH", tmp.path, 1)
        let store = StyleStore()
        if let holdSeconds {
            var s = store.style
            s.hold.mode = .fixed
            s.hold.seconds = holdSeconds
            store.style = s
            store.flush()
        }
        if let old {
            setenv("RTCAP_STYLE_PATH", old, 1)
        } else {
            unsetenv("RTCAP_STYLE_PATH")
        }
        return store
    }
}

@MainActor
final class FakeClock: Clock {
    var value: Double
    init(_ value: Double = 0) { self.value = value }
    func now() -> Double { value }
}

@MainActor
final class FakeOverlay: OverlayRendering {
    var isVisible = false
    var events: [String] = []
    var contents: [OverlayContent] = []
    var styles: [SubtitleStyle] = []
    var replaceBlocks: [Double] = []
    var settingsVisibleValues: [Bool] = []
    var previewingValues: [Bool] = []
    var onPositionEdited: ((Double, Double) -> Void)?
    var onPositionEditEnded: (() -> Void)?

    func show() {
        isVisible = true
        events.append("show")
    }

    func hide() {
        isVisible = false
        events.append("hide")
    }

    func setSettingsVisible(_ visible: Bool) {
        settingsVisibleValues.append(visible)
        events.append("settingsVisible")
    }

    func setPreviewing(_ active: Bool) {
        previewingValues.append(active)
        events.append("previewing")
    }

    func apply(_ content: OverlayContent) {
        contents.append(content)
        events.append("applyContent")
    }

    func applyStyle(_ style: SubtitleStyle) {
        styles.append(style)
        events.append("applyStyle")
    }

    func beginReplaceBlock(shownFor: Double) {
        replaceBlocks.append(shownFor)
        events.append("beginReplaceBlock")
    }
}