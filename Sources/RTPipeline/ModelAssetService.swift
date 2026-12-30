import Combine
import Foundation
import RTCore
import Translation
import RTModel
import RTModels
import RTASR
import RTTranslation
import RTVerify
import RTStyle

// MARK: - ModelAssetService（阶段 3.9）
//
// 端侧/在线模型资产与翻译语言包：磁盘占用扫描、语言对体检、模型文件清单、Translation 配置。
// 原 AppModel 的 offlineSummary / offlineCheck / offlineChecking / localModelFiles / translationConfig /
// models(LocalModelManager) / refreshTranslationConfig / checkPairStatus / refreshOfflineInfo /
// refreshLocalModelFiles / checkOfflineModels 原样搬出。

@MainActor
public final class ModelAssetService: ObservableObject {

    public let settings: SettingsStore
    public let engine: TranslationEngine
    /// 本地模型的手动管理(查状态 / 主动下载)。
    /// 与 engine 分开放:一个管「用哪条通道」,一个管「通道背后的模型在不在」。
    public let models = LocalModelManager()

    /// 端侧模型的磁盘占用。扫描在后台线程做,不卡界面。
    @Published public private(set) var offlineSummary: OfflineAssetSummary?
    /// 本地模型体检结论(识别语言是否真的可用 + 翻译语言对是否就绪)
    @Published public private(set) var offlineCheck = ""
    @Published public private(set) var offlineChecking = false
    /// 本机模型文件清单（`models/asr`、`models/mt` 两个目录只读扫描）——模型页「模型文件」区用。
    @Published public private(set) var localModelFiles: [LocalModelFile] = []
    @Published public var translationConfig: TranslationSession.Configuration?

    public init(settings: SettingsStore, engine: TranslationEngine) {
        self.settings = settings
        self.engine = engine
    }

    // MARK: 翻译配置

    public func refreshTranslationConfig() {
        guard #available(macOS 26.4, *) else { return }
        let src = Locale.Language(identifier: settings.sourceLocale)
        let dst = Locale.Language(identifier: settings.targetLocale)
        // 用默认(高保真)策略。
        // 之前强制 .lowLatency 时 prepareTranslation() 会立即返回成功却什么也不做、
        // isReady 永远为 false——低延迟语言包在 macOS 27.2 上似乎并不存在,
        // 导致"无需下载"但实际不可用。默认策略才会走正常的下载流程。
        translationConfig = TranslationSession.Configuration(
            source: src, target: dst)
    }

    public func checkPairStatus() async {
        let src = Locale.Language(identifier: settings.sourceLocale)
        let dst = Locale.Language(identifier: settings.targetLocale)
        let st = await LanguageTranslator.status(source: src, target: dst)
        engine.setPairStatus("\(st)")
    }

    // MARK: 离线模型

    /// 扫描端侧模型的磁盘占用。遍历一千多个文件,必须离开主线程。
    public func refreshOfflineInfo() {
        Task.detached(priority: .utility) {
            var summary = OfflineModels.scan()
            let locales = await OfflineModels.installedSpeechLocales()
            summary.installedLocales = locales
            let finalSummary = summary
            await MainActor.run {
                self.offlineSummary = finalSummary
                let token = OfflineModels.token(for: self.settings.sourceLocale)
                RuntimeClock.trace(String(format: "offline space: asr=%dMB mt=%dMB shared=%dMB active=%dMB total=%dMB",
                    Int(finalSummary.speechBytes(sourceToken: token) / 1_048_576),
                    Int(finalSummary.translationBytes / 1_048_576),
                    Int(finalSummary.sharedBytes / 1_048_576),
                    Int(finalSummary.activeBytes(sourceToken: token) / 1_048_576),
                    Int(finalSummary.totalBytes / 1_048_576)))
            }
        }
    }

    /// 重扫本机模型文件（只读，不删不动权重）。设置页打开 / 点「重新检查」时调。
    public func refreshLocalModelFiles() {
        Task.detached(priority: .utility) {
            let files = LocalModelFiles.scan()
            await MainActor.run {
                self.localModelFiles = files
                let ready = files.filter { $0.exists }.count
                RuntimeClock.trace("modelfiles: 扫描完成 \(ready)/\(files.count) 存在")
            }
        }
    }

    /// 体检:识别语言是否真的装了、翻译语言对是否真的就绪。
    /// 这两个判断必须分开问框架,不能只看磁盘——文件在但框架未登记的情况真实存在。
    public func checkOfflineModels() async {
        offlineChecking = true
        defer { offlineChecking = false }

        refreshOfflineInfo()

        let srcLocale = settings.sourceLocale
        let dstLocale = settings.targetLocale
        let locales = await OfflineModels.installedSpeechLocales()
        let asrOK = OfflineModels.speechInstalled(srcLocale, in: locales)

        let src = Locale.Language(identifier: srcLocale)
        let dst = Locale.Language(identifier: dstLocale)
        let st = await LanguageTranslator.status(source: src, target: dst)
        // `.installed` 才是真的能离线用;`.supported` 只是「支持,但没下」
        let mtOK = (st == .installed)

        var parts: [String] = []
        parts.append("\(asrOK ? "✅" : "❌") 语音识别 \(srcLocale)")
        parts.append("\(mtOK ? "✅" : "❌") 翻译 \(srcLocale)→\(dstLocale)（\(st)）")
        if !asrOK || !mtOK {
            // 以前这里只能让用户自己去系统设置里翻，现在上面就有按钮。
            parts.append("缺的包到 设置 › 模型 里点「下载」即可。")
        }
        offlineCheck = parts.joined(separator: "\n")
        RuntimeClock.trace("offline check: asr=\(asrOK) mt=\(st)")
    }
}