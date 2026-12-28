import XCTest
import RTModel
import RTPipeline

@MainActor
final class SettingsStoreTests: XCTestCase {

    func testDefaultsOnFreshUserDefaults() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }

        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.sourceLocale, "en-US")
        XCTAssertEqual(store.targetLocale, "zh-Hans")
        XCTAssertTrue(store.overlayOn)
        XCTAssertTrue(store.clickThrough)
        XCTAssertTrue(store.alwaysOnTop)
        XCTAssertEqual(store.translationMode, .online)
        XCTAssertEqual(store.runMode, .autoFallback)
        XCTAssertEqual(store.asrTransformerModel, .qwen3_0_6b)
        XCTAssertEqual(store.asrFallbackModel, .senseVoice)
        XCTAssertEqual(store.mtTransformerModel, .qwen3_0_8b)
        XCTAssertEqual(store.fallbackThresholdMs, 1800)
        XCTAssertTrue(store.autoInstallModels)
        XCTAssertTrue(store.canSwapLanguages)
    }

    func testInitialTranslationModeCompatibility() {
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }

        XCTAssertEqual(SettingsStore.initialTranslationMode(defaults), .online)

        defaults.set(true, forKey: "offlineOnly")
        XCTAssertEqual(SettingsStore.initialTranslationMode(defaults), .local)

        // 新键 translationMode 优先于旧键 offlineOnly
        defaults.set("online", forKey: "translationMode")
        XCTAssertEqual(SettingsStore.initialTranslationMode(defaults), .online)

        defaults.set("local", forKey: "translationMode")
        XCTAssertEqual(SettingsStore.initialTranslationMode(defaults), .local)

        // 非法新值退回旧键判断
        defaults.set("bogus", forKey: "translationMode")
        XCTAssertEqual(SettingsStore.initialTranslationMode(defaults), .local)
    }

    func testPersistenceAndChangeCallbacks() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }

        let store = SettingsStore(defaults: defaults)
        var targetLocaleChanges: [String] = []
        var overlayChanges: [Bool] = []
        var clickChanges: [Bool] = []
        var topChanges: [Bool] = []
        var modeChanges = 0
        var routingChanges = 0
        store.onTargetLocaleChange = { targetLocaleChanges.append($0) }
        store.onOverlayOnChange = { overlayChanges.append($0) }
        store.onClickThroughChange = { clickChanges.append($0) }
        store.onAlwaysOnTopChange = { topChanges.append($0) }
        store.onTranslationModeChange = { modeChanges += 1 }
        store.onRoutingChange = { routingChanges += 1 }

        store.sourceLocale = "ja-JP"
        XCTAssertEqual(defaults.string(forKey: "sourceLocale"), "ja-JP")

        store.targetLocale = "zh-Hant"
        XCTAssertEqual(defaults.string(forKey: "targetLocale"), "zh-Hant")
        store.targetLocale = "zh-Hant" // 值未变不回调
        XCTAssertEqual(targetLocaleChanges, ["zh-Hant"])

        store.overlayOn = false
        XCTAssertEqual(defaults.object(forKey: "overlayOn") as? Bool, false)
        XCTAssertEqual(overlayChanges, [false])

        store.clickThrough = false
        XCTAssertEqual(defaults.object(forKey: "clickThrough") as? Bool, false)
        XCTAssertEqual(clickChanges, [false])

        store.alwaysOnTop = false
        XCTAssertEqual(defaults.object(forKey: "alwaysOnTop") as? Bool, false)
        XCTAssertEqual(topChanges, [false])

        store.autoInstallModels = false
        XCTAssertEqual(defaults.object(forKey: "autoInstallModels") as? Bool, false)

        store.translationMode = .online // 与当前相同，不写不回调
        XCTAssertEqual(modeChanges, 0)
        store.translationMode = .local
        XCTAssertEqual(defaults.string(forKey: "translationMode"), "local")
        XCTAssertEqual(modeChanges, 1)
        store.translationMode = .local
        XCTAssertEqual(modeChanges, 1)

        // 路由字段：每个真实变更 persist + 回调一次；相同值不触发
        store.runMode = .transformer
        store.asrTransformerModel = .qwen3_1_7b
        store.asrFallbackModel = .zipformer
        store.mtTransformerModel = .qwen3_4b
        store.fallbackThresholdMs = 1900
        XCTAssertEqual(routingChanges, 5)
        XCTAssertEqual(defaults.string(forKey: ModelRoutingConfig.Keys.runMode), "transformer")
        XCTAssertEqual(defaults.string(forKey: ModelRoutingConfig.Keys.asrTransformer), "qwen3-asr-1.7b")
        XCTAssertEqual(defaults.string(forKey: ModelRoutingConfig.Keys.asrFallback), "zipformer")
        XCTAssertEqual(defaults.string(forKey: ModelRoutingConfig.Keys.mtTransformer), "qwen3.5-4b")
        XCTAssertEqual(defaults.double(forKey: ModelRoutingConfig.Keys.thresholdMs), 1900)

        store.runMode = .transformer
        store.asrTransformerModel = .qwen3_1_7b
        store.asrFallbackModel = .zipformer
        store.mtTransformerModel = .qwen3_4b
        store.fallbackThresholdMs = 1900
        XCTAssertEqual(routingChanges, 5)

        // 重新初始化应读回同一套设置
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.sourceLocale, "ja-JP")
        XCTAssertEqual(reloaded.targetLocale, "zh-Hant")
        XCTAssertFalse(reloaded.overlayOn)
        XCTAssertFalse(reloaded.clickThrough)
        XCTAssertFalse(reloaded.alwaysOnTop)
        XCTAssertFalse(reloaded.autoInstallModels)
        XCTAssertEqual(reloaded.translationMode, .local)
        XCTAssertEqual(reloaded.runMode, .transformer)
        XCTAssertEqual(reloaded.asrTransformerModel, .qwen3_1_7b)
        XCTAssertEqual(reloaded.asrFallbackModel, .zipformer)
        XCTAssertEqual(reloaded.mtTransformerModel, .qwen3_4b)
        XCTAssertEqual(reloaded.fallbackThresholdMs, 1900)
    }

    func testRoutingPersistPreservesNonUIFields() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }

        // 非界面字段（failStreak / recoverStreak / trialIntervalSec）由 defaults write 预设，UI 保存不能覆盖回默认
        defaults.set(4, forKey: ModelRoutingConfig.Keys.failStreak)
        defaults.set(5, forKey: ModelRoutingConfig.Keys.recoverStreak)
        defaults.set(22.0, forKey: ModelRoutingConfig.Keys.trialIntervalSec)

        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.currentRoutingConfig().policy.failStreak, 4)
        XCTAssertEqual(store.currentRoutingConfig().policy.recoverStreak, 5)
        XCTAssertEqual(store.currentRoutingConfig().policy.trialIntervalSec, 22)

        store.fallbackThresholdMs = 1800
        let persisted = ModelRoutingConfig.load(defaults)
        XCTAssertEqual(persisted.policy.thresholdMs, 1800)
        XCTAssertEqual(persisted.policy.failStreak, 4)
        XCTAssertEqual(persisted.policy.recoverStreak, 5)
        XCTAssertEqual(persisted.policy.trialIntervalSec, 22)
        XCTAssertEqual(store.currentRoutingConfig(), persisted)
    }

    func testLanguagePairMappingAndSwapEligibility() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }

        let store = SettingsStore(defaults: defaults)
        XCTAssertTrue(store.canSwapLanguages)
        XCTAssertEqual(SettingsStore.asrToMTLocale["zh-CN"], "zh-Hans")
        XCTAssertEqual(SettingsStore.mtToASRLocale["ja"], "ja-JP")
        XCTAssertNil(SettingsStore.asrToMTLocale["ru-RU"])

        store.sourceLocale = "ru-RU"
        XCTAssertFalse(store.canSwapLanguages)

        store.sourceLocale = "es-ES"
        store.targetLocale = "es"
        XCTAssertTrue(store.canSwapLanguages)

        store.targetLocale = "xx"
        XCTAssertFalse(store.canSwapLanguages)
    }
}