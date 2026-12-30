import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

// MARK: - 历史记录列表

public struct HistoryListView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    @ObservedObject private var styleStore: StyleStore
    public init(model: Model) {
        self._model = ObservedObject(wrappedValue: model)
        self._styleStore = ObservedObject(wrappedValue: model.styleStore)
    }

    // MARK: 历史

    public var body: some View { history }

    /// 历史上只展示“已定稿”或“已有可用译文”的记录；未定稿且译文为空的草稿行不露给用户，
    /// 避免出现纯原文/纯英文的无译文行（终稿回来后由同一行原位升级并出现）。
    private var visibleCues: [Cue] { model.cues.filter(\.isVisibleInHistory) }

    private var history: some View {
        VStack(spacing: 0) {
            HStack {
                Text("历史记录")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    model.clearHistory()
                } label: {
                    Label("清空历史", systemImage: "trash")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(visibleCues.isEmpty)
                .help("清空历史")
                .accessibilityLabel("清空历史")
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 4)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(visibleCues) { cue in
                            VStack(alignment: .leading, spacing: 2) {
                                // 译文缺失或与原文相同(引擎没翻)时只画一行。
                                // 以前会画两行一模一样的字,看起来像"翻译成了英文"。
                                if cue.target.isEmpty {
                                    // 过滤后只剩已定稿但译文不可用的记录：显示状态占位，绝不把原文塞到译文位。
                                    Text(cue.isFinal ? "翻译失败" : "翻译中…")
                                        .font(.body)
                                        .foregroundStyle(.secondary)
                                } else if !styleStore.style.sameSubtitleText(cue.target, cue.source) {
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        if let origin = cue.origin { originTag(origin) }
                                        if cue.degraded { degradedTag() }
                                        Text(cue.target)
                                            .font(.body)
                                    }
                                    Text(cue.source)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                } else {
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        if let origin = cue.origin { originTag(origin) }
                                        if cue.degraded { degradedTag() }
                                        Text(cue.source)
                                            .font(.body)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(cue.id)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
                    .padding(.bottom, 16)
                }
                .onChange(of: visibleCues.count) { _, _ in
                    if let last = visibleCues.last {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func originTag(_ origin: CaptureSourceTag) -> some View {
        Text(origin.displayName)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.08)))
            .fixedSize()
    }

    /// F6：过程验证定稿失败、保留原文/未修正结果时，历史行头加一个很小的「降级」标签
    private func degradedTag() -> some View {
        Text("降级")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.orange)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule(style: .continuous).fill(Color.orange.opacity(0.14)))
            .fixedSize()
    }
}
