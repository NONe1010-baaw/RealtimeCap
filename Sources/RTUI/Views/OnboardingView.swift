import AppKit
import SwiftUI
import UniformTypeIdentifiers
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation
import RTModels

/// 首次启动页：「开始使用」独立窗口（760×600）。
/// 仅在首次启动且本机没有任何可用模型时自动弹出；已有模型不打扰；「稍后再说」持久化 dismissed。
public struct OnboardingView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    @ObservedObject private var ui: WorkbenchUIState
    @ObservedObject private var store: ModelPackStore
    @Environment(\.dismissWindow) private var dismissWindow

    public init(model: Model) {
        self._model = ObservedObject(wrappedValue: model)
        self._ui = ObservedObject(wrappedValue: model.workbenchUI)
        self._store = ObservedObject(wrappedValue: model.modelPackStore)
    }

    private var hasRuntime: Bool {
        let rows = store.runtimeRows
        let pythonOK = rows.first(where: { $0.id == "python" })?.installed ?? false
        let llamaOK = rows.first(where: { $0.id == "llama" })?.installed ?? false
        return pythonOK && llamaOK
    }

    private var orderedPacks: [BuiltInModelPack] {
        guard !hasRuntime else { return store.builtInPacks }
        return store.builtInPacks.sorted { a, b in
            if a.kind == .fallback { return true }
            if b.kind == .fallback { return false }
            return false
        }
    }

    private var localStatusText: String {
        let mem = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        let modelState = store.hasAnyInstalledModel ? "已有可用模型" : "尚未安装可用模型"
        return String(format: "本机：macOS · 内存 %.0fGB · %@", mem, modelState)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("开始使用实时翻译")
                        .font(.title.weight(.bold))
                    Text("选择一个模型包开始。模型与运行时只保存在本机，可随时在「模型管理」页管理。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Image(systemName: hasRuntime ? "checkmark.circle.fill" : "info.circle.fill")
                        .foregroundStyle(hasRuntime ? .green : .orange)
                    Text(localStatusText)
                        .font(.callout)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("本机状态")

                if !hasRuntime {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("未检测到完整的本地推理运行时。可点下方按钮由 App 自动安装 Python 识别运行时与 llama.cpp 翻译运行时，无需命令行；也可以先启用仅兜底包（系统语音资产 + 本机机翻语言包，不下载权重）。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Button("一键安装运行时（Python + llama.cpp）") {
                                Task { _ = await store.installAllRuntime() }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(store.phase.isBusy || store.isRuntimeBusy)
                            if let u = store.runtimeInstall {
                                ProgressView().controlSize(.small)
                                Text(u.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        if let err = store.runtimeInstallError {
                            Text(err).font(.caption).foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let msg = store.runtimeInstallMessage {
                            Label(msg, systemImage: "checkmark.circle.fill")
                                .font(.caption).foregroundStyle(.green)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.orange.opacity(0.08)))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("安装本地推理运行时")
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 215), spacing: 12, alignment: .top)],
                          alignment: .leading, spacing: 12) {
                    ForEach(orderedPacks) { pack in
                        onboardingPackCard(pack)
                    }
                }

                if ui.onboardingStarted, case .failed(let msg) = store.phase, ui.onboardingActivePackID == "__file__" {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(msg).font(.caption).foregroundStyle(.red)
                        Button("重新选择文件") { ui.showOnboardingImporter = true }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.red.opacity(0.07)))
                }

                if ui.onboardingStarted && store.phase.isBusy && ui.onboardingActivePackID == "__file__" {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(phaseText).font(.caption).foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 10) {
                    Button("从文件选择…") {
                        ui.showOnboardingImporter = true
                    }
                    .disabled(store.phase.isBusy)
                    .help("选择 .rtmodelpack 离线包、模型包目录或单独模型文件夹")
                    Spacer(minLength: 8)
                    Button("稍后再说") {
                        store.dismissedOnboarding = true
                        dismissWindow(id: "onboarding")
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(store.phase.isBusy)
                }
                .padding(.top, 2)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 760, height: 600)
        .fileImporter(isPresented: $ui.showOnboardingImporter,
                      allowedContentTypes: [rtModelPackContentType, .zip, .folder],
                      allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            ui.onboardingActivePackID = "__file__"
            ui.onboardingStarted = true
            let scoped = url.startAccessingSecurityScopedResource()
            Task { @MainActor in
                _ = await store.importPackage(from: url)
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
        }
        .task { await store.refreshAsync() }
        .onChange(of: store.phase) { _, newValue in
            guard ui.onboardingStarted else { return }
            if case .succeeded = newValue {
                dismissWindow(id: "onboarding")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("开始使用")
    }

    private var phaseText: String {
        switch store.phase {
        case .downloading(_, let p): return "下载中 \(Int(p * 100))%"
        case .verifying: return "正在校验模型包…"
        case .installing: return "正在安装模型包…"
        default: return "处理中…"
        }
    }

    private func onboardingPackCard(_ pack: BuiltInModelPack) -> some View {
        let installed = store.isPackInstalled(pack)
        let busy = store.phase.isBusy
        let active = ui.onboardingActivePackID == pack.id
        let progress = store.downloadProgress(for: pack.id)
        let recommended = pack.kind == .fallback && !hasRuntime ? true : pack.isRecommended
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(pack.title).font(.headline)
                if recommended {
                    Text("推荐")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule(style: .continuous).fill(Color.accentColor.opacity(0.14)))
                }
                if installed {
                    Text("已安装")
                        .font(.caption).foregroundStyle(.green)
                }
                Spacer(minLength: 8)
                Text("\(pack.totalSizeText) · 最低内存 \(pack.minMemoryText)")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Text(pack.manifest.summary)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(pack.componentSummary)
                .font(.caption).foregroundStyle(.secondary)

            if let p = progress, case .downloading(let pid, _) = store.phase, pid == pack.id {
                HStack(spacing: 8) {
                    ProgressView(value: min(max(p, 0), 1))
                    Text("\(Int((min(max(p, 0), 1)) * 100))%")
                        .font(.caption).monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("下载进度 \(Int((min(max(p, 0), 1)) * 100))%")
            }
            if busy && active {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(phaseText)
                        .font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(phaseText)
            }
            if case .failed(let msg) = store.phase, active {
                VStack(alignment: .leading, spacing: 4) {
                    Text(msg).font(.caption).foregroundStyle(.red)
                    Button("重试") {
                        ui.onboardingActivePackID = pack.id
                        ui.onboardingStarted = true
                        Task { _ = await store.downloadBuiltIn(pack) }
                    }
                    .disabled(store.isRunning || busy)
                }
            }
            HStack {
                if recommended {
                    Button(pack.kind == .fallback ? "启用仅兜底模式" : "下载并安装") {
                        ui.onboardingActivePackID = pack.id
                        ui.onboardingStarted = true
                        Task { _ = await store.downloadBuiltIn(pack) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(installed || busy)
                } else {
                    Button(pack.kind == .fallback ? "启用仅兜底模式" : "下载并安装") {
                        ui.onboardingActivePackID = pack.id
                        ui.onboardingStarted = true
                        Task { _ = await store.downloadBuiltIn(pack) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(installed || busy)
                }
                if installed {
                    Text("已安装").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(pack.title)
    }
}
