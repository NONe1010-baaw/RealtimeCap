import Foundation
import RTModel

/// E（R2-7）：运行时“正在使用”投影。
/// 与 `InstalledModelPack.isActive`（仅表示某 packID 当前激活的安装版本）分离：
/// 只有被当前模型策略实际选中的组件才标“正在使用”，已安装但没被选中的包只显示“已安装”。
public struct ModelRuntimeUsage: Equatable, Sendable {
    public struct PackUsage: Equatable, Sendable {
        public var roles: [ModelComponentRole]
        public var isFallbackStandby: Bool
        public init(roles: [ModelComponentRole] = [], isFallbackStandby: Bool = false) {
            self.roles = roles
            self.isFallbackStandby = isFallbackStandby
        }
        public var isInUse: Bool { !roles.isEmpty }
    }

    public private(set) var byPackID: [String: PackUsage]
    public let runMode: RunMode
    public let activeRoles: [ModelComponentRole]

    public init(defaults: ModelDefaults?) {
        guard let d = defaults else {
            byPackID = [:]
            runMode = .autoFallback
            activeRoles = []
            return
        }
        runMode = d.runMode
        var roles: [ModelComponentRole] = []
        var byID: [String: PackUsage] = [:]
        if d.runMode == .fallbackOnly {
            roles = [.asrFallback, .systemSpeech, .systemTranslation]
            byID[ModelPackCatalog.fallbackPackID] = PackUsage(roles: roles)
        } else {
            // 识别：高精度/标准包里的 Transformer ASR 组件
            if let pack = Self.packID(for: .asrTransformer, modelID: d.asrTransformer.rawValue) {
                byID[pack, default: PackUsage()].roles.append(.asrTransformer)
                roles.append(.asrTransformer)
            }
            // 翻译：MT Transformer 组件
            if let pack = Self.packID(for: .translation, modelID: d.mtTransformer.rawValue) {
                byID[pack, default: PackUsage()].roles.append(.translation)
                roles.append(.translation)
            }
            // 复核：固定复核模型或“同翻译模型”解析到同一个 MT 组件
            let reviewModel = d.reviewPreference.fixedModel ?? d.mtTransformer
            if let pack = Self.packID(for: .review, modelID: reviewModel.rawValue)
                ?? Self.packID(for: .translation, modelID: reviewModel.rawValue) {
                if !(byID[pack]?.roles.contains(.review) ?? false) {
                    byID[pack, default: PackUsage()].roles.append(.review)
                    roles.append(.review)
                }
            }
            // 自动兜底模式下兜底包待命，但不算“正在使用”
            if d.runMode == .autoFallback {
                byID[ModelPackCatalog.fallbackPackID] = PackUsage(roles: [], isFallbackStandby: true)
            }
        }
        byPackID = byID
        activeRoles = roles
    }

    public func usage(for pack: InstalledModelPack) -> PackUsage {
        byPackID[pack.manifest.packID] ?? PackUsage()
    }

    public func isInUse(_ pack: InstalledModelPack) -> Bool {
        usage(for: pack).isInUse && pack.isActive
    }

    public func usageLabel(for pack: InstalledModelPack) -> String? {
        let u = usage(for: pack)
        if u.isInUse && pack.isActive {
            let labels = u.roles.map(\.label).joined(separator: "、")
            return "正在使用：\(labels)"
        }
        if u.isFallbackStandby, pack.manifest.packID == ModelPackCatalog.fallbackPackID {
            return "兜底待命"
        }
        return nil
    }

    /// 包清单的静态角色 → 包 ID 映射（与 ModelPackCatalog 保持一致）。
    public static func packID(for role: ModelComponentRole, modelID: String) -> String? {
        switch role {
        case .asrTransformer:
            if modelID == ASRTransformerModel.qwen3_1_7b.rawValue { return "high-precision" }
            if modelID == ASRTransformerModel.qwen3_0_6b.rawValue { return "standard" }
            return nil
        case .translation, .review:
            switch modelID {
            case TranslateTransformerModel.qwen3_4b_official.rawValue: return "high-precision"
            case TranslateTransformerModel.qwen3_0_8b.rawValue: return "standard"
            case TranslateTransformerModel.qwen3_4b.rawValue: return "high-precision-uncensored"
            case TranslateTransformerModel.qwen3_0_8b_uncensored.rawValue: return "standard-uncensored"
            default: return nil
            }
        case .asrFallback:
            return ModelPackCatalog.fallbackPackID
        default:
            return nil
        }
    }
}
