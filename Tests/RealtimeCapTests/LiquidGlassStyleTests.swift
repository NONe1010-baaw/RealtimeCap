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
