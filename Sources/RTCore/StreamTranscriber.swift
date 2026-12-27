import AVFoundation
import CoreMedia
import Foundation
import Speech

/// 流式语音识别封装。
///
/// 关键测量点:SpeechTranscriber.Result 同时带 `range`(对应音频时间段)和
/// `resultsFinalizationTime`(该结果定稿时刻),两者在同一个音频时间轴上。
/// 因此识别段延迟可以精确算成 `finalizationTime - range.end`,
/// 即「这句话说完」到「文本可用」的真实耗时。
public final class StreamTranscriber: @unchecked Sendable {

    public struct Transcription: Sendable {
        public let text: String
        public let rangeStart: Double
        public let rangeEnd: Double
        public let finalizationTime: Double
        /// 定稿时刻 − 音频结束时刻;负值或非有限值表示尚未定稿
        public let asrLatency: Double
        public let isSettled: Bool
        /// 诊断用:resultsFinalizationTime 是否有效
        public let finalizationValid: Bool
    }

    public enum Event: Sendable {
        case result(Transcription)
        case failure(String)
        case log(String)
    }

    private let locale: Locale
    private let onEvent: (Event) -> Void
    /// 手动管理:为真时**只检查不安装**。缺模型就抛 `ModelUnavailable`,
    /// 由界面把用户指到设置里的下载按钮上。
    private let manualInstall: Bool

    private var transcriber: SpeechTranscriber?
    private var analyzer: SpeechAnalyzer?
    private var converter: AnalyzerInputConverter?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var bufferContinuation: AsyncStream<AVAudioPCMBuffer>.Continuation?

    public init(locale: Locale,
                manualInstall: Bool = false,
                onEvent: @escaping (Event) -> Void) {
        self.locale = locale
        self.manualInstall = manualInstall
        self.onEvent = onEvent
    }

    /// 语音模型不可用。
    ///
    /// 实测根因:本机内网 DNS(192.168.251.8 等)**无法解析**
    /// `updates.cdn-apple.com`(Apple 资产 CDN),于是
    /// `AssetInventory.assetInstallationRequest` 拿到的请求永远停在 0%,
    /// `downloadAndInstall()` 既不完成也不抛错。换成公共 DNS(223.5.5.5)
    /// 立刻能解析,直接用 IP 连 CDN 的 TLS 握手只要 20ms——说明服务本身可达,
    /// 纯粹是 DNS 解析失败。这里把原因显式报出来,不让界面无限等待。
    public struct ModelUnavailable: Error, CustomStringConvertible {
        public let locale: String
        public let dnsBroken: Bool
        /// 「手动管理」下因为没装而停下,不是网络问题
        public let manual: Bool

        public init(locale: String, dnsBroken: Bool, manual: Bool = false) {
            self.locale = locale
            self.dnsBroken = dnsBroken
            self.manual = manual
        }

        public var description: String {
            if manual {
                return "语音模型(\(locale))未安装。已按「手动管理」停下,没有自动下载——到 设置 › 本地模型 点「下载」即可。"
            }
            if dnsBroken {
                return "语音模型(\(locale))未安装,且当前 DNS 无法解析 Apple 资产服务器 updates.cdn-apple.com,下载无法进行。"
            }
            return "语音模型(\(locale))未安装,下载未完成。"
        }
    }

    /// 预检 Apple 资产 CDN 的域名解析。
    /// 这一步能在"下载卡住"之前就给出确定答案,避免用户对着进度条干等。
    public static func assetCDNDNSOK() -> Bool {
        var hints = addrinfo(
            ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM,
            ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo("updates.cdn-apple.com", "443", &hints, &res)
        if rc == 0, let r = res { freeaddrinfo(r); return true }
        return false
    }

    /// 准备模型与分析器。首次调用可能触发模型下载。
    public func prepare() async throws {
        onEvent(.log("识别 locale: \(locale.identifier(.bcp47))"))

        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        transcriber = module

        // 注意:`AssetInventory.status(forModules:)` 不可靠——对**已安装**的
        // zh-CN 也返回 `.supported`。必须用 `SpeechTranscriber.installedLocales`
        // 判定,否则会把已装好的模型当成缺失,白白触发一次注定失败的下载。
        let installedList = await SpeechTranscriber.installedLocales
        let want = locale.identifier(.bcp47).replacingOccurrences(of: "_", with: "-")
        let isInstalled = installedList.contains {
            $0.identifier(.bcp47).replacingOccurrences(of: "_", with: "-") == want
        }
        let assetStatus = await AssetInventory.status(forModules: [module])
        onEvent(.log("模型状态: 已安装=\(isInstalled) asset=\(assetStatus)"))

        if !isInstalled {
            // 手动管理:到这儿就停。绝不"顺手装一下" —— 那个下载可能几十上百 MB,
            // 而且在受限网络下会卡住整个启动流程。
            if manualInstall {
                onEvent(.log("模型未安装,手动管理模式:不自动下载"))
                throw ModelUnavailable(locale: locale.identifier(.bcp47),
                                       dnsBroken: false, manual: true)
            }
            let dnsOK = Self.assetCDNDNSOK()
            onEvent(.log("模型未安装,DNS 预检=\(dnsOK ? "正常" : "失败")"))
            if !dnsOK {
                throw ModelUnavailable(locale: locale.identifier(.bcp47), dnsBroken: true)
            }

            onEvent(.log("正在下载语音模型,请稍候…"))
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else {
                throw ModelUnavailable(locale: locale.identifier(.bcp47), dnsBroken: false)
            }

            // 下载必须带超时:系统调用卡住时不会抛错,只能自己兜底。
            let finished = await withTaskGroup(of: Bool.self) { group -> Bool in
                group.addTask {
                    do { try await request.downloadAndInstall(); return true }
                    catch { return false }
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 180_000_000_000)
                    return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }

            let after = await SpeechTranscriber.installedLocales.contains {
                $0.identifier(.bcp47).replacingOccurrences(of: "_", with: "-") == want
            }
            onEvent(.log("下载结束 finished=\(finished) 已安装=\(after)"))
            guard after else {
                throw ModelUnavailable(locale: want, dnsBroken: false)
            }
            onEvent(.log("模型安装完成"))
        }

        onEvent(.log("step: 查询期望格式"))
        if let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) {
            onEvent(.log("step: 期望格式 \(fmt.sampleRate)Hz/\(fmt.channelCount)ch"))
        }

        onEvent(.log("step: 创建 converter"))
        let conv = try await AnalyzerInputConverter.converter(compatibleWith: [module])
        converter = conv
        onEvent(.log("step: converter 就绪"))

        let an = SpeechAnalyzer(modules: [module])
        analyzer = an
        onEvent(.log("step: analyzer 已创建"))

        let (inputStream, inputCont) = AsyncStream<AnalyzerInput>.makeStream()
        inputContinuation = inputCont

        let (bufStream, bufCont) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        bufferContinuation = bufCont

        // 缓冲 → 格式转换 → 分析器
        Task { [weak self] in
            guard let self, let conv = self.converter else { return }
            for await buffer in bufStream {
                do {
                    let inputs = try conv.convert(buffer, at: nil)
                    for i in inputs { self.inputContinuation?.yield(i) }
                } catch {
                    self.onEvent(.log("音频转换失败: \(error)"))
                }
            }
        }

        // 结果流
        Task { [weak self] in
            guard let self, let module = self.transcriber else { return }
            do {
                for try await result in module.results {
                    let text = String(result.text.characters)
                    let start = result.range.start.seconds
                    let end = result.range.end.seconds
                    let fin = result.resultsFinalizationTime
                    let finSeconds = fin.seconds

                    let validFin = fin.isValid && !fin.isIndefinite && finSeconds.isFinite
                    let settled = validFin && start.isFinite && end.isFinite && finSeconds > end
                    let latency = settled ? finSeconds - end : Double.nan

                    self.onEvent(.result(Transcription(
                        text: text,
                        rangeStart: start,
                        rangeEnd: end,
                        finalizationTime: finSeconds,
                        asrLatency: latency,
                        isSettled: settled,
                        finalizationValid: validFin)))
                }
            } catch {
                self.onEvent(.failure("结果流中断: \(error)"))
            }
        }

        Task { [weak self] in
            guard let self, let an = self.analyzer else { return }
            do {
                try await an.start(inputSequence: inputStream)
                self.onEvent(.log("分析器已启动"))
            } catch {
                self.onEvent(.failure("分析器启动失败: \(error)"))
            }
        }
    }

    public func ingest(_ buffer: AVAudioPCMBuffer) {
        bufferContinuation?.yield(buffer)
    }

    /// 收尾。注意:不等待 finalize —— 连续语音下 `finalizeAndFinishThroughEndOfInput`
    /// 可能长时间不返回,阻塞退出。尾部极少量音频丢失对字幕场景可接受。
    public func finish() {
        bufferContinuation?.finish()
        if let an = analyzer {
            Task.detached { try? await an.finalizeAndFinishThroughEndOfInput() }
        }
    }
}
