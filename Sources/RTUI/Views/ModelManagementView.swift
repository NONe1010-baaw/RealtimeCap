import AppKit
import SwiftUI
import UniformTypeIdentifiers
import CoreTransferable
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation
import RTModels

let rtModelPackContentType: UTType = UTType(filenameExtension: "rtmodelpack") ?? .zip

/// 把已导出的临时包交给系统 `.fileExporter`（大文件直接走 SentTransferredFile，不读进内存）。
struct ModelPackTransferItem: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: rtModelPackContentType) { item in
            SentTransferredFile(item.url)
        }
    }
}

/// 模型管理页「模型与运行时」（2026-12-29）：
/// 顶部存储占用 + 检查更新；四段 Picker（已安装 / 获取模型 / 运行时 / 离线包）；
/// 底部固定操作栏（导入 / 生成离线包 / 打开模型目录）。全部状态与动作经 ModelPackStore，视图不读写文件。
public struct ModelManagementView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    @ObservedObject private var ui: WorkbenchUIState
    @ObservedObject private var store: ModelPackStore
    @State private var exportItem: ModelPackTransferItem?
    @State private var showExporter = false
    @State private var pendingSystemAsset: OfflineAssetPack?
    @State private var showSystemAssetCleanup = false

    public init(model: Model) {
        self._model = ObservedObject(wrappedValue: model)
        self._ui = ObservedObject(wrappedValue: model.workbenchUI)
        self._store = ObservedObject(wrappedValue: model.modelPackStore)
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            tabPicker
            Divider().opacity(0.5)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if store.isRunning { runningBanner }
                    if !store.hasAnyInstalledModel { uninstalledBanner }
                    switch ui.modelTab {
                    case .installed: installedTab
                    case .available: availableTab
                    case .runtime: runtimeTab
                    case .offline: offlineTab
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        .fileImporter(isPresented: $ui.showModelPackImporter,
                      allowedContentTypes: [rtModelPackContentType, .zip, .folder],
                      allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            Task { @MainActor in
                _ = await store.importPackage(from: url)
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
        }
        .fileExporter(isPresented: $showExporter,
                      item: exportItem,
                      contentTypes: [rtModelPackContentType],
                      defaultFilename: "实时翻译离线模型包") { result in
            let temp = exportItem?.url
            exportItem = nil
            switch result {
            case .success(let saved):
                if let temp { store.finishExport(tempURL: temp, savedURL: saved, cancelled: false, error: nil) }
            case .failure(let err):
                let ns = err as NSError
                let cancelled = ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError
                if let temp {
                    store.finishExport(tempURL: temp, savedURL: nil, cancelled: cancelled,
                                       error: cancelled ? nil : err.localizedDescription)
                }
            }
        }
        .confirmationDialog("移除模型包？", isPresented: removalDialogBinding, presenting: pendingRow) { row in
            Button("移除", role: .destructive) {
                ui.pendingRemoveRowID = nil
                Task { _ = await store.removeAsset(row) }
            }
            Button("取消", role: .cancel) { ui.pendingRemoveRowID = nil }
        } message: { row in
            Text("将移除「\(row.name)」所属模型包版本 \(row.version ?? "") 的全部文件。旧模型目录不会被移动或删除；此操作不可撤销。")
        }
        .confirmationDialog("删除系统语音资产？", isPresented: $showSystemAssetCleanup, presenting: pendingSystemAsset) { pack in
            Button("删除「\(pack.title)」（需要管理员授权）", role: .destructive) {
                let target = pack
                pendingSystemAsset = nil
                Task { _ = await store.deleteSystemAssets([target]) }
            }
            Button("打开系统设置清理") {
                pendingSystemAsset = nil
                SystemAssetCleaner.openSystemSettings()
            }
            Button("取消", role: .cancel) { pendingSystemAsset = nil }
        } message: { pack in
            Text("「\(pack.title)」约 \(OfflineAssetSummary.mbText(pack.bytes))。该目录由 macOS 管理，直接删除会弹出管理员授权；也可以打开系统设置 › 语言与地区 清理。")
        }
        .onChange(of: showSystemAssetCleanup) { _, shown in
            if !shown { pendingSystemAsset = nil }
        }
        .task {
            await store.refreshAsync()
            await store.refreshSystemAssets()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("模型与运行时")
    }

    private var pendingRow: ModelAssetRow? {
        guard let id = ui.pendingRemoveRowID else { return nil }
        return store.assetRows.first { $0.id == id }
    }

    private var removalDialogBinding: Binding<Bool> {
        Binding(get: { ui.pendingRemoveRowID != nil }, set: { if !$0 { ui.pendingRemoveRowID = nil } })
    }

    private var header: some View {
        let used = store.storage.totalBytes
        let capacity = max(store.storage.volumeCapacity, used, 1)
        return HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("模型与运行时")
                    .font(.title3.weight(.semibold))
                Text(store.storage.summaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                ProgressView(value: Double(min(used, capacity)), total: Double(capacity))
                    .frame(maxWidth: 280)
                    .accessibilityLabel("磁盘占用")
                    .accessibilityValue("已用 \(OfflineAssetFormatter.bytes(used))，磁盘总容量 \(OfflineAssetFormatter.bytes(capacity))")
            }
            Spacer(minLength: 8)
            Button("检查更新") { Task { await store.refreshAsync(invalidatingSizes: true) } }
                .disabled(store.phase.isBusy)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var uninstalledBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("尚未安装可用模型包。请到「获取模型」下载，或从本地导入离线包 / 模型文件夹。")
                .font(.callout)
                .foregroundStyle(.orange)
            Spacer(minLength: 8)
            Button("获取模型") { ui.modelTab = .available }
                .buttonStyle(.bordered)
                .disabled(store.phase.isBusy)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.orange.opacity(0.10)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("尚未安装可用模型包")
    }

    private var tabPicker: some View {
        HStack {
            Picker("", selection: $ui.modelTab) {
                ForEach(ModelManagementTab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("模型管理分类")
            .frame(maxWidth: 480)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
    }

    private var runningBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(.orange)
            Text("翻译运行中：请先停止翻译，才能添加、移除或回滚模型。")
                .font(.callout)
                .foregroundStyle(.orange)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.orange.opacity(0.10)))
    }

    // MARK: - 已安装

    @ViewBuilder
    private var installedTab: some View {
        let packs = store.installedPacks
        let legacyRows = store.assetRows.filter { $0.isLegacy }
        let installedRows = store.assetRows.filter { !$0.isLegacy && $0.isInstalled }
        let missingRows = store.assetRows.filter { !$0.isInstalled }

        if packs.isEmpty && legacyRows.isEmpty && installedRows.isEmpty {
            emptyState("还没有安装任何模型包", detail: "到「获取模型」下载标准包，或点下方「从本地导入模型包…」。")
        } else {
            if !packs.isEmpty {
                sectionTitle("已安装模型包")
                ForEach(packs) { pack in
                    installedPackCard(pack)
                }
            }
            if !installedRows.isEmpty {
                sectionTitle("模型组件")
                ForEach(installedRows) { row in
                    modelRow(row)
                }
            }
            if !legacyRows.isEmpty {
                sectionTitle("本机模型（兼容）")
                Text("来自旧模型目录的只读接入：不移动、不删除旧文件，不可移除。")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(legacyRows) { row in
                    modelRow(row)
                }
            }
            if !missingRows.isEmpty {
                sectionTitle("缺失 / 未安装")
                ForEach(missingRows) { row in
                    modelRow(row)
                }
            }
        }
        if !store.scanWarnings.isEmpty {
            sectionTitle("扫描提示")
            ForEach(store.scanWarnings, id: \.self) { w in
                Text(w).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 4)
    }

    private func installedPackCard(_ pack: InstalledModelPack) -> some View {
        let isFallback = pack.manifest.packID == ModelPackCatalog.fallbackPackID
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(pack.manifest.displayName.freeEditionWording).font(.headline)
                Text(pack.manifest.version).font(.caption).foregroundStyle(.secondary)
                if let usage = store.runtimeUsage.usageLabel(for: pack) {
                    tagBadge(usage, color: usage.hasPrefix("正在使用") ? .green : .orange)
                } else if pack.isActive {
                    tagBadge("已安装", color: .secondary)
                } else {
                    tagBadge("历史版本", color: .secondary)
                }
                if pack.isLegacy { tagBadge("只读", color: .secondary) }
                Spacer(minLength: 8)
                if !isFallback {
                    packMenu(pack)
                } else {
                    Button(model.runMode == .fallbackOnly ? "当前为仅兜底模式" : "启用仅兜底模式") {
                        _ = store.activateFallbackMode()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.isRunning || model.runMode == .fallbackOnly)
                    Button("查看文件") { model.revealModelPath(pack.rootURL.path) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
            Text(pack.manifest.summary.freeEditionWording)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Text("大小 \(OfflineAssetFormatter.bytes(pack.manifest.totalSize))")
                Text("最低内存 \(String(format: "%.0f", pack.manifest.minMemoryGB))GB")
                Text("来源 \(pack.source)")
                Text("许可证 \(pack.manifest.license)")
                Text("安装 \(pack.installedAt.prefix(19).replacingOccurrences(of: "T", with: " "))")
            }
            .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                if pack.manifest.variant == .uncensored { tagBadge("自由版", color: .orange) } else { tagBadge("官方", color: .blue) }
                ForEach(pack.manifest.tags, id: \.self) { t in tagBadge(t.label, color: .secondary) }
                Spacer(minLength: 0)
            }
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func packMenu(_ pack: InstalledModelPack) -> some View {
        Menu("操作") {
            Button("回滚到上一版本") {
                Task { _ = await store.rollback(packID: pack.manifest.packID) }
            }
            .disabled(store.isRunning || !store.canRollback(packID: pack.manifest.packID))
            Button("查看文件") { model.revealModelPath(pack.rootURL.path) }
            Divider()
            Button("移除…", role: .destructive) {
                if let row = store.assetRows.first(where: { $0.packID == pack.manifest.packID && $0.version == pack.manifest.version }) {
                    ui.pendingRemoveRowID = row.id
                }
            }
            .disabled(store.isRunning || pack.isLegacy || pack.manifest.packID == ModelPackCatalog.fallbackPackID)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("操作 \(pack.manifest.displayName)")
    }

    private func modelRow(_ row: ModelAssetRow) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: row.role == .translation || row.role == .review ? "character.bubble" : "waveform")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text(row.name).font(.body)
                Text(row.role.label).font(.caption).foregroundStyle(.secondary)
                if row.variant == .uncensored { tagBadge("自由版", color: .orange) } else { tagBadge("官方", color: .blue) }
                ForEach(row.tags.filter { $0 != .uncensored }, id: \.self) { t in tagBadge(t.label, color: .secondary) }
                Spacer(minLength: 8)
                Text(row.statusText)
                    .font(.caption)
                    .foregroundStyle(row.isInstalled ? (row.role != .review && row.isDefault ? Color.primary : .secondary) : .orange)
                rowMenu(row)
            }
            HStack(spacing: 12) {
                Text(row.sizeText)
                if row.minMemoryGB > 0 { Text("最低内存 \(String(format: "%.0f", row.minMemoryGB))GB") }
                if row.isLegacy { Text("旧模型 · 只读") }
                if !row.license.isEmpty { Text("许可证 \(row.license)") }
                if !row.supportedLanguages.isEmpty {
                    Text("语言 \(row.supportedLanguages.joined(separator: " / "))")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func rowMenu(_ row: ModelAssetRow) -> some View {
        Menu("操作") {
            Button(row.selectionActionLabel) { _ = store.setDefault(row) }
                .disabled(store.isRunning || !row.isInstalled)
            Button("查看文件") {
                if let p = row.path { model.revealModelPath(p) } else { model.openModelStorageFolder() }
            }
            Button("回滚到上一版本") {
                if let pid = row.packID { Task { _ = await store.rollback(packID: pid) } }
            }
            .disabled(store.isRunning || row.packID == nil || !store.canRollback(packID: row.packID ?? ""))
            Divider()
            Button("移除…", role: .destructive) { ui.pendingRemoveRowID = row.id }
                .disabled(store.isRunning || !row.isRemovable)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("操作 \(row.name)")
    }

    private func tagBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule(style: .continuous).fill(color.opacity(0.14)))
            .fixedSize()
    }

    // MARK: - 获取模型

    @ViewBuilder
    private var availableTab: some View {
        Text("内置模型包清单来自 ModelPackCatalog；下载链接来自 models_link.json（可编辑 App Support 下的同名文件覆盖），未配置时会明确报错，不会假装下载。")
            .font(.caption).foregroundStyle(.secondary)
        ForEach(store.builtInPacks) { pack in
            availablePackCard(pack)
        }
    }

    private func availablePackCard(_ pack: BuiltInModelPack) -> some View {
        let installed = store.isPackInstalled(pack)
        let busy = store.phase.isBusy
        let progress = store.downloadProgress(for: pack.id)
        let active = ui.onboardingActivePackID == pack.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(pack.title.freeEditionWording).font(.headline)
                if pack.isRecommended { tagBadge("推荐安装", color: .blue) }
                if pack.kind == .uncensored { tagBadge("自由版", color: .orange) }
                if pack.kind == .fallback { tagBadge("不下载权重", color: .secondary) }
                Spacer(minLength: 8)
                if installed { tagBadge("已安装", color: .green) }
            }
            Text(pack.manifest.summary.freeEditionWording)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(pack.componentSummary.freeEditionWording)
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 14) {
                Text("下载大小 \(pack.totalSizeText)")
                Text("最低内存 \(pack.minMemoryText)")
                if !pack.manifest.supportedLanguages.isEmpty {
                    Text("语言 \(pack.manifest.supportedLanguages.joined(separator: " / "))")
                }
            }
            .font(.caption).foregroundStyle(.secondary)

            if let p = progress, case .downloading(let pid, _) = store.phase, pid == pack.id {
                HStack(spacing: 8) {
                    ProgressView(value: min(max(p, 0), 1))
                    Text("\(Int((min(max(p, 0), 1)) * 100))%")
                        .font(.caption).monospacedDigit()
                }
            }
            if busy && active {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(phaseText).font(.caption).foregroundStyle(.secondary)
                }
            }
            if case .failed(let msg) = store.phase, active {
                VStack(alignment: .leading, spacing: 4) {
                    Text(msg).font(.caption).foregroundStyle(.red)
                    Button("重试") {
                        Task { _ = await store.downloadBuiltIn(pack) }
                    }
                    .disabled(store.isRunning || busy)
                }
            }
            HStack {
                // R2-7：按钮状态显式枚举，禁用时不再保留蓝色主按钮样式。
                switch downloadButtonState(pack: pack, installed: installed, busy: busy) {
                case .downloadable:
                    Button("下载并安装") {
                        ui.onboardingActivePackID = pack.id
                        Task { _ = await store.downloadBuiltIn(pack) }
                    }
                    .buttonStyle(.borderedProminent)
                case .installed:
                    Button("已安装") {}
                        .buttonStyle(.bordered)
                        .disabled(true)
                    Text("可在“已安装”页设为当前模型").font(.caption).foregroundStyle(.secondary)
                case .runningBusy:
                    Button("运行中不可安装") {}
                        .buttonStyle(.bordered)
                        .disabled(true)
                    Text("请先停止实时翻译").font(.caption).foregroundStyle(.secondary)
                case .downloading:
                    Button("正在下载…") {}
                        .buttonStyle(.bordered)
                        .disabled(true)
                case .noLink:
                    Button(pack.kind == .fallback ? "启用仅兜底模式" : "未配置下载链接") {
                        ui.onboardingActivePackID = pack.id
                        Task { _ = await store.downloadBuiltIn(pack) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(pack.kind != .fallback)
                    if pack.kind != .fallback {
                        Text("请在 models_link.json 配置该包下载链接").font(.caption).foregroundStyle(.orange)
                    }
                }
            }
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private enum DownloadButtonState { case downloadable, installed, runningBusy, downloading, noLink }

    private func downloadButtonState(pack: BuiltInModelPack, installed: Bool, busy: Bool) -> DownloadButtonState {
        if installed { return .installed }
        if let p = store.downloadProgress(for: pack.id), case .downloading(let pid, _) = store.phase, pid == pack.id { return .downloading }
        if store.isRunning { return .runningBusy }
        if busy { return .downloading }
        if pack.kind == .fallback { return .downloadable }
        if case .configuredFiles = ModelPackCatalog.downloadLink(for: pack) { return .downloadable }
        return .noLink
    }

    private var isFailedPhase: Bool {
        if case .failed = store.phase { return true }
        return false
    }

    private var phaseText: String {
        switch store.phase {
        case .downloading(_, let p): return "下载中 \(Int(p * 100))%"
        case .verifying: return "校验中…"
        case .installing: return "安装中…"
        case .exporting(let p): return "导出中 \(Int(p * 100))%"
        case .scanning: return "扫描中…"
        default: return ""
        }
    }

    // MARK: - 运行时

    private var runtimeControlsDisabled: Bool {
        store.isRunning || store.phase.isBusy || store.isRuntimeBusy || store.systemAssetBusy
    }

    private var missingRuntimeCount: Int {
        store.runtimeRows.filter { !$0.installed }.count
    }

    @ViewBuilder
    private var runtimeTab: some View {
        Text("运行时由 App 自动下载并安装到 Application Support/RealtimeCap/Runtime，无需命令行，也无需提前安装 Python 或 llama-server；已有的旧运行时继续可用。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 10) {
            Button("一键安装运行时（Python + llama.cpp）") {
                Task { _ = await store.installAllRuntime() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(runtimeControlsDisabled || missingRuntimeCount == 0)
            if missingRuntimeCount == 0 {
                Label("运行时已齐备", systemImage: "checkmark.circle.fill")
                    .font(.callout).foregroundStyle(.green)
            } else {
                Text("还需安装 \(missingRuntimeCount) 项")
                    .font(.caption).foregroundStyle(.orange)
            }
            Spacer(minLength: 8)
            Button("重新检查") {
                Task {
                    await store.refreshAsync(invalidatingSizes: true)
                    await store.refreshSystemAssets()
                }
            }
            .disabled(store.phase.isBusy || store.isRuntimeBusy)
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

        if let u = store.runtimeInstall {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("\(u.component.label) · \(u.detail)")
                        .font(.callout)
                        .lineLimit(2)
                }
                if let p = u.progress {
                    ProgressView(value: min(max(p, 0), 1)).progressViewStyle(.linear)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.08)))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("正在安装运行时：\(u.detail)")
        }
        if let msg = store.runtimeInstallMessage {
            Label(msg, systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let err = store.runtimeInstallError {
            VStack(alignment: .leading, spacing: 4) {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Text("请确认网络可访问 github.com / pypi.org 后重试；也可导入带运行时的离线包。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.red.opacity(0.07)))
        }

        ForEach(store.runtimeRows) { r in
            runtimeRowCard(r)
        }

        Divider().padding(.vertical, 4)
        systemAssetsSection
    }

    private func runtimeComponent(for row: ModelRuntimeRow) -> RuntimeComponent? {
        switch row.id {
        case "python": return .python
        case "llama": return .llama
        default: return nil
        }
    }

    private func runtimeRowCard(_ r: ModelRuntimeRow) -> some View {
        let comp = runtimeComponent(for: r)
        let installingThis = store.runtimeInstall?.component == comp
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: r.installed ? "checkmark.circle.fill" : "xmark.circle")
                    .foregroundStyle(r.installed ? .green : .orange)
                Text(r.name).font(.body.weight(.medium))
                Spacer(minLength: 8)
                Text(r.installed ? (r.inUse ? "正在使用" : "已安装 · 未使用") : "未安装")
                    .font(.caption)
                    .foregroundStyle(r.installed ? (r.inUse ? Color.primary : .secondary) : .orange)
                if let comp {
                    Button(r.installed ? "重新安装" : "安装") {
                        Task { _ = await store.installRuntime(comp) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(runtimeControlsDisabled)
                    .accessibilityLabel("\(r.installed ? "重新安装" : "安装")\(r.name)")
                }
            }
            Text(r.detail).font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Text("版本 \(r.version)")
                Text("大小 \(r.sizeText)")
                if !r.source.isEmpty { Text("来源 \(r.source)") }
            }
            .font(.caption).foregroundStyle(.secondary)
            if installingThis {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(store.runtimeInstall?.detail ?? "安装中…")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private var systemAssetsSection: some View {
        let summary = store.systemAssetSummary
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("系统语音资产（Apple 管理）").font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if store.systemAssetBusy {
                    ProgressView().controlSize(.small)
                }
                Button("打开系统设置") { SystemAssetCleaner.openSystemSettings() }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
            Text("Apple Speech 下载到本机的识别/翻译资产。App 可直接查看占用并删除；直接删除系统目录会请求管理员授权，也可以一键打开系统设置 › 语言与地区。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Text("合计 \(OfflineAssetSummary.mbText(summary.totalBytes))")
                Text("已装识别语言 \(summary.installedLocales.count) 个")
                if !summary.installedLocales.isEmpty {
                    Text(summary.installedLocales.prefix(6).joined(separator: " / "))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .font(.caption).foregroundStyle(.secondary)

            if summary.packs.isEmpty {
                Text("未检测到系统语音资产。").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(summary.packs) { pack in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: pack.kind == .speech ? "waveform" : "character.bubble")
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pack.title.freeEditionWording).font(.callout)
                            Text("\(pack.kind == .speech ? "语音识别" : (pack.kind == .translation ? "翻译" : "公共组件")) · \(OfflineAssetSummary.mbText(pack.bytes))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button("删除") {
                            pendingSystemAsset = pack
                            showSystemAssetCleanup = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(store.isRunning || store.systemAssetBusy || store.isRuntimeBusy)
                        .accessibilityLabel("删除 \(pack.title)")
                    }
                    .padding(8)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            if let msg = store.systemAssetMessage {
                Label(msg, systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.green)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let err = store.systemAssetError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("系统语音资产管理")
    }

    // MARK: - 离线包

    @ViewBuilder
    private var offlineTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("离线包选项").font(.subheadline.weight(.semibold))
            Toggle("包含运行时（Python / llama.cpp）", isOn: $store.exportIncludeRuntime)
                .disabled(store.phase.isBusy)
            Toggle("包含应用本体（实时翻译.app）", isOn: $store.exportIncludeApp)
                .disabled(store.phase.isBusy)
            Text("离线包只包含当前模型组合的完整模型文件（.rtmodelpack，不被已有模型包本体影响），可在其他 Mac 上通过「从本地导入模型包…」安装。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("生成离线包…") { exportPack() }
                    .disabled(store.phase.isBusy || store.isRunning)
                Button("从本地导入模型包…") { ui.showModelPackImporter = true }
                    .disabled(store.phase.isBusy || store.isRunning)
            }
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        sectionTitle("离线包操作历史")
        if store.history.isEmpty {
            Text("暂无历史记录").font(.callout).foregroundStyle(.secondary)
        } else {
            ForEach(store.history) { h in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: h.success ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(h.success ? .green : .red)
                        .font(.caption)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(h.action).font(.callout.weight(.medium))
                            Text("\(h.packID) \(h.version)").font(.caption).foregroundStyle(.secondary)
                        }
                        Text(h.detail).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(h.date.prefix(19).replacingOccurrences(of: "T", with: " "))
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            Button("从本地导入模型包…") { ui.showModelPackImporter = true }
                .disabled(store.phase.isBusy || store.isRunning)
            Button("生成离线包…") { exportPack() }
                .disabled(store.phase.isBusy || store.isRunning)
            Button("打开模型目录") { model.openModelStorageFolder() }
            Spacer(minLength: 8)
            if store.phase.isBusy {
                ProgressView().controlSize(.small)
                Text(phaseText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else if let msg = store.phase.message {
                Label(msg, systemImage: isFailedPhase ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(msg)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func exportPack() {
        guard !store.phase.isBusy else { return }
        Task { @MainActor in
            guard let temp = await store.prepareExportFile() else { return }
            exportItem = ModelPackTransferItem(url: temp)
            showExporter = true
        }
    }

    private func emptyState(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(detail).font(.callout).foregroundStyle(.secondary)
            Button("去获取模型") { ui.modelTab = .available }
                .buttonStyle(.borderedProminent)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
