import Foundation
import RTCore
import RTModel

/// 本机模型文件（仓库 `models/asr`、`models/mt` 两个目录里手工放的模型）的一条只读记录。
/// 2026-12-27 模型页改动新增：模型页「模型文件」区只列这些，替掉原来混着的 Apple 系统资产统计。
/// 只读：不删文件、不动权重。
public struct LocalModelFile: Identifiable, Sendable {
    public enum Kind: Sendable, Equatable {
        case asrTransformer(ASRTransformerModel)
        case asrFallback(ASRFallbackModel)       // .system 不进列表（系统识别不读本地目录）
        case mtTransformer(TranslateTransformerModel)
    }

    public let kind: Kind
    /// 展示名："Qwen3-ASR 0.6B" / "SenseVoice" / "Qwen3.5 0.8B" …
    public let name: String
    /// 角色副标题："Transformer 识别" / "兜底识别" / "Transformer 翻译"
    public let role: String
    /// 磁盘路径（识别 = 模型目录；翻译 = GGUF 文件）
    public let path: String
    public let exists: Bool
    /// 识别 = 模型目录递归大小；翻译 = GGUF 所在目录大小（与 du 口径对齐：1.0 GB / 2.9 GB）
    public let bytes: Int64

    /// 身份按「模型种类」而不是磁盘路径：缺失模型 path 为空，按 path 会导致
    /// 多个缺失行共享 id=""，SwiftUI ForEach 把后一行错渲染成前一行（模型重复显示）。
    public var id: String {
        switch kind {
        case .asrTransformer(let m): return "asr-transformer-\(m.rawValue)"
        case .asrFallback(let m): return "asr-fallback-\(m.rawValue)"
        case .mtTransformer(let m): return "mt-transformer-\(m.rawValue)"
        }
    }

    public init(kind: Kind, name: String, role: String, path: String, exists: Bool, bytes: Int64) {
        self.kind = kind; self.name = name; self.role = role
        self.path = path; self.exists = exists; self.bytes = bytes
    }
}

public enum LocalModelFiles {

    /// 六个本机模型，固定顺序：Transformer 识别（0.6B / 1.7B）→ 兜底识别（SenseVoice / Zipformer）→ Transformer 翻译（0.8B / 4B）。
    /// 会遍历目录算体积，调用方放后台线程（AppModel.refreshLocalModelFiles 里是 Task.detached）。
    public static func scan() -> [LocalModelFile] {
        var out: [LocalModelFile] = []
        let fm = FileManager.default

        // 逐模型走 RuntimePaths（环境/用户覆盖 → App 内嵌 → Application Support 模型包 → 旧目录），
        // 这样模型包安装后的模型也能在设置 › 模型 › 模型文件里显示，不再只认旧 models/ 目录。
        for m in ASRTransformerModel.allCases {
            let found = RuntimePaths.speechModelDirectory(named: m.dirName)
            let p = found?.path ?? ""
            let exists = found != nil
            out.append(LocalModelFile(
                kind: .asrTransformer(m), name: m.label, role: "Transformer 识别",
                path: p, exists: exists, bytes: exists ? size(of: p) : 0))
        }

        for m in ASRFallbackModel.allCases where m != .system {
            let found = RuntimePaths.speechModelDirectory(named: m.dirName)
            let p = found?.path ?? ""
            let exists = found != nil
            out.append(LocalModelFile(
                kind: .asrFallback(m), name: m.label, role: "兜底识别",
                path: p, exists: exists, bytes: exists ? size(of: p) : 0))
        }

        for m in TranslateTransformerModel.allCases {
            let rel = m.relativeModelFile
            let found = RuntimePaths.translateModelFileURL(relativePath: rel)
            let p = found?.path ?? ""
            let exists = found != nil && fm.fileExists(atPath: p)
            let dir = (p as NSString).deletingLastPathComponent
            out.append(LocalModelFile(
                kind: .mtTransformer(m), name: m.label, role: m.isOfficial ? "Transformer 翻译（官方）" : "Transformer 翻译（无审查）",
                path: p, exists: exists, bytes: exists ? size(of: dir) : 0))
        }

        return out
    }

    /// 当前运行模式下会用到的模型（模型页默认列出的那几行）：
    ///   fallback_only → 兜底识别那一项（选系统识别时为空）
    ///   transformer   → Transformer 识别 + Transformer 翻译
    ///   auto_fallback → Transformer 识别 + 兜底识别（选系统识别则略）+ Transformer 翻译
    public static func relevant(_ all: [LocalModelFile],
                         runMode: RunMode,
                         asrTransformer: ASRTransformerModel,
                         asrFallback: ASRFallbackModel,
                         mtTransformer: TranslateTransformerModel,
                         reviewModelChoice: ProcessReviewModelChoice = .auto,
                         reviewPreference: ReviewModelPreference? = nil) -> [LocalModelFile] {
        let wantASRT: ASRTransformerModel? = runMode == .fallbackOnly ? nil : asrTransformer
        let wantFallback: ASRFallbackModel? = (runMode == .transformer || asrFallback == .system) ? nil : asrFallback
        let wantMT: TranslateTransformerModel? = runMode == .fallbackOnly ? nil : mtTransformer
        // B-4：复核选 4B（显式或自动优先）时把 4B 文件纳入当前模式清单与合计；
        // 与当前翻译模型相同（same-as-translation）不额外列。
        let reviewUsesBig = runMode != .fallbackOnly
            && (reviewModelChoice == .qwen3_4b || reviewModelChoice == .auto)
        let reviewModel: TranslateTransformerModel?
        if let pref = reviewPreference {
            if pref == .sameAsTranslation { reviewModel = wantMT }
            else { reviewModel = pref.fixedModel }
        } else {
            reviewModel = (runMode != .fallbackOnly && reviewUsesBig) ? .qwen3_4b : nil
        }
        return all.filter { f in
            switch f.kind {
            case .asrTransformer(let m): return m == wantASRT
            case .asrFallback(let m): return m == wantFallback
            case .mtTransformer(let m):
                if m == wantMT { return true }
                return m == reviewModel
            }
        }
    }

    /// 目录递归大小；给单个文件（翻译 GGUF）时取它所在目录的大小由调用方处理。
    private static func size(of path: String) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        let url = URL(fileURLWithPath: path)
        guard isDir.boolValue else {
            let n = (try? fm.attributesOfItem(atPath: path)[.size]) as? NSNumber
            return n?.int64Value ?? 0
        }
        var total: Int64 = 0
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        if let en = fm.enumerator(at: url, includingPropertiesForKeys: keys) {
            for case let u as URL in en {
                guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
                total += Int64(v.fileSize ?? 0)
            }
        }
        return total
    }
}
