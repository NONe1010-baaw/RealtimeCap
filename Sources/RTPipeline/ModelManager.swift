import Foundation
import Speech
import Translation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

/// 本地(端侧)模型的手动管理。
///
/// 之前这部分是"自动的":启动时若语言包缺失就一边加载一边下,失败了只报一句
/// 「请联网时下载」。用户没法主动决定装什么、也不知道装到哪一步了。
/// 这里把它做成可控的三件事:查状态、点按钮下载、报占用了多少。
///
/// 两个模型的下载机制完全不同,不能合并:
/// - 识别走 `AssetInventory.assetInstallationRequest`,直接可编程安装;
/// - 翻译没有安装 API,只能构造 `TranslationSession` 再 `prepareTranslation()`,
///   由系统弹它自己的下载确认框。所以一个能显示"进行中",另一个只能显示"等待系统"。
@MainActor
public final class LocalModelManager: ObservableObject {

    public enum Phase: Equatable {
        case checking
        case missing
        case downloading
        case ready
        case unavailable(String)

        public var isReady: Bool { self == .ready }
        public var isBusy: Bool { self == .downloading || self == .checking }
    }

    @Published public private(set) var asr: Phase = .checking
    @Published public private(set) var mt: Phase = .checking
    /// 最近一次操作的说明。失败原因写在这里,而不是吞掉。
    @Published public private(set) var note = ""
    /// 已经等了多久。系统不给下载进度,唯一诚实的信息就是时长。
    @Published public private(set) var waited = 0

    private var working = false

    // MARK: 查状态

    public func refresh(source: String, target: String) async {
        if !asr.isBusy { asr = .checking }
        if !mt.isBusy { mt = .checking }

        let installed = await OfflineModels.installedSpeechLocales()
        asr = OfflineModels.speechInstalled(source, in: installed) ? .ready : .missing
        mt = await Self.translationPhase(source: source, target: target)
    }

    public static func translationPhase(source: String, target: String) async -> Phase {
        guard #available(macOS 26.4, *) else {
            return .unavailable("系统版本过低,没有端侧翻译框架")
        }
        let st = await LanguageAvailability().status(
            from: Locale.Language(identifier: source),
            to: Locale.Language(identifier: target))
        switch st {
        case .installed: return .ready
        case .supported: return .missing
        case .unsupported: return .unavailable("系统不支持该语言对")
        @unknown default: return .unavailable("语言对状态未知(\(st))")
        }
    }

    // MARK: 下载识别模型

    /// 主动下载某个语言的识别模型。
    ///
    /// `assetInstallationRequest` 在"无需安装"时返回 nil,在"无法安装"时抛错,
    /// 两者含义完全不同 —— 必须先分辨再报文案,否则用户会看到"下载失败"
    /// 却其实早装好了。
    public func downloadASR(source: String) async {
        guard !working else { return }
        working = true
        defer { working = false; waited = 0 }

        let module = SpeechTranscriber(
            locale: Locale(identifier: source),
            preset: .progressiveTranscription)

        let request: AssetInstallationRequest?
        do {
            request = try await AssetInventory.assetInstallationRequest(supporting: [module])
        } catch {
            asr = .missing
            note = "系统拒绝了安装请求:\(error)"
            return
        }

        guard let request else {
            // nil:系统认为不需要安装。以框架的已装列表为准再确认一次。
            let installed = await OfflineModels.installedSpeechLocales()
            if OfflineModels.speechInstalled(source, in: installed) {
                asr = .ready
                note = "该语言的识别模型已在本机,无需下载。"
            } else {
                asr = .missing
                note = "系统未提供该语言的可安装模型。无法解析 Apple 资产服务器时也会出现此状态。"
            }
            return
        }

        asr = .downloading
        note = "正在下载识别模型…"
        let counter = startCounter()
        defer { counter.cancel() }

        // 下载调用本身可能永不返回(实测:内网 DNS 解析不到 Apple CDN 时,
        // 既不完成也不抛错),所以必须自己兜超时。
        let ok = await withTaskGroup(of: Bool.self) { group -> Bool in
            group.addTask {
                do { try await request.downloadAndInstall(); return true }
                catch { return false }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        let installed = await OfflineModels.installedSpeechLocales()
        if OfflineModels.speechInstalled(source, in: installed) {
            asr = .ready
            note = "识别模型已安装。"
        } else {
            asr = .missing
            note = ok
                ? "下载已结束,但框架尚未登记该语言。请稍后重试。"
                : "下载未完成(超时或已取消)。请确认可访问 updates.cdn-apple.com。"
        }
    }

    // MARK: 下载翻译模型

    /// 主动下载翻译语言包。
    ///
    /// 没有安装 API:只能构造 `TranslationSession` 并调 `prepareTranslation()`,
    /// 由系统决定是"直接就绪"还是"弹框让用户点下载"。因此这里**不 await 它** ——
    /// 实测该调用可能永不恢复,连超时都拿不回控制权;改成轮询 `status`。
    public func downloadTranslation(source: String, target: String) async {
        guard !working else { return }
        guard #available(macOS 26.4, *) else {
            mt = .unavailable("系统版本过低,没有端侧翻译框架")
            return
        }
        working = true
        defer { working = false; waited = 0 }

        if await Self.translationPhase(source: source, target: target).isReady {
            mt = .ready
            note = "翻译语言包已在本机,无需下载。"
            return
        }

        let session = TranslationSession(
            installedSource: Locale.Language(identifier: source),
            target: Locale.Language(identifier: target),
            preferredStrategy: .highFidelity)

        mt = .downloading
        note = "正在等待系统下载与确认。若出现对话框,请选择「下载」。"
        let counter = startCounter()
        defer { counter.cancel() }

        Task.detached {
            do { try await session.prepareTranslation() }
            catch { Self.log("翻译语言包下载出错:\(error)") }
        }

        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            if await Self.translationPhase(source: source, target: target).isReady {
                mt = .ready
                note = "翻译语言包已就绪。"
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }

        mt = await Self.translationPhase(source: source, target: target)
        note = "5 分钟内未完成。翻译语言包由系统下载,可能需要在系统设置中确认。"
    }

    // MARK: 内部

    /// 每秒把已等待秒数推给界面,结束(或被取消)时归零。
    private func startCounter() -> Task<Void, Never> {
        let start = Date()
        return Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                self.waited = Int(Date().timeIntervalSince(start))
            }
        }
    }

    nonisolated private static func log(_ s: String) {
        Log.write(s)
    }
}

extension LocalModelManager.Phase {
    public var label: String {
        switch self {
        case .checking: return "检测中"
        case .missing: return "未安装"
        case .downloading: return "下载中"
        case .ready: return "已安装"
        case .unavailable(let why): return why
        }
    }
}
