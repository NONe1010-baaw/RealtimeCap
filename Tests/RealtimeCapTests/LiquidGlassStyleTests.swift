import XCTest
import RTModel
import RTStyle

final class LiquidGlassStyleTests: XCTestCase {

    func testNewUserDefaults() {
        let s = SubtitleStyle()
        XCTAssertEqual(s.opacity, 0.35, accuracy: 1e-9)
        XCTAssertEqual(s.background.cornerRadius, 22, accuracy: 1e-9)
        XCTAssertEqual(s.background.kind, .blur)
    }

    func testOldUserStyleNotForcedToNewDefaults() throws {
        let old = #"{"opacity":0.47,"background":{"kind":"solid","cornerRadius":10,"paddingH":14,"paddingV":8}}"#
        let s = try JSONDecoder().decode(SubtitleStyle.self, from: Data(old.utf8))
        XCTAssertEqual(s.opacity, 0.47, accuracy: 1e-9)
        XCTAssertEqual(s.background.cornerRadius, 10, accuracy: 1e-9)
        XCTAssertEqual(s.background.kind, .liquidGlass)
    }

    func testTransitionChoiceOverridesHiddenLegacyFlagInStyleAndPreset() throws {
        let old = #"{"hold":{"mode":"fixed","seconds":5,"keepPrevious":false},"transition":{"mode":"fade","duration":1}}"#
        let preset = #"{"id":"A177BC01-89A4-4499-BC7F-E7D9E4A3AE14","name":"旧预设","style":\#(old)}"#
        let decoder = JSONDecoder()
        var style = try decoder.decode(SubtitleStyle.self, from: Data(old.utf8))
        XCTAssertTrue(style.hold.keepPrevious)
        XCTAssertEqual(style.hold.mode, .fixed)
        XCTAssertEqual(style.hold.seconds, 5)
        XCTAssertEqual(style.transition.duration, 1)
        XCTAssertEqual(try decoder.decode(StylePreset.self, from: Data(preset.utf8)).style, style)
        style.transition.mode = .cut
        XCTAssertFalse(style.hold.keepPrevious)
        style.transition.mode = .fade
        XCTAssertTrue(style.hold.keepPrevious)

        let direct = #"{"hold":{"mode":"fixed","seconds":6},"transition":{"mode":"cut"}}"#
        let cut = try decoder.decode(SubtitleStyle.self, from: Data(direct.utf8))
        XCTAssertFalse(cut.hold.keepPrevious)
        XCTAssertEqual(cut.hold.seconds, 6)
    }

    func testLiquidGlassOpacityMapsToTintConcentration() {
        XCTAssertEqual(LiquidGlassMetrics.tintAlpha(forOpacity: 0.2), 0.0, accuracy: 1e-9)
        XCTAssertEqual(LiquidGlassMetrics.tintAlpha(forOpacity: 0.5), 0.045, accuracy: 1e-9)
        XCTAssertEqual(LiquidGlassMetrics.tintAlpha(forOpacity: 1.0), 0.12, accuracy: 1e-9)
        XCTAssertEqual(LiquidGlassMetrics.tintAlpha(forOpacity: 0.35), 0.0225, accuracy: 1e-9)
        // 越界夹紧，不会出现超过 12% 的烟色
        XCTAssertEqual(LiquidGlassMetrics.tintAlpha(forOpacity: 2.0), 0.12, accuracy: 1e-9)
        XCTAssertEqual(LiquidGlassMetrics.tintAlpha(forOpacity: 0.0), 0.0, accuracy: 1e-9)
    }

    func testBackgroundKindThreeChoicesUnchanged() {
        XCTAssertEqual(BackgroundKind.allCases, [.blur, .liquidGlass, .none])
        XCTAssertEqual(BackgroundKind.liquidGlass.label, "液态玻璃")
    }
}
