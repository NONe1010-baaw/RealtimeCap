import Foundation
import RTCore
import RTModel

/// B-4：复核模型选择与资源生命周期服务。
/// 负责把「用户选择 + 当前翻译模型 + 4B 模型文件是否存在」解析成实际复核模型，
/// 并在离开 4B / 关闭复核 / 切非 Transformer / 空闲 180s 时释放 8089 复核服务。
public enum ReviewModelService {

    public struct Resolution: Equatable, Sendable {
        /// 实际用于复核的模型
        public let model: TranslateTransformerModel
        /// 是否使用独立的 4B 复核模型（8089 服务端）
        public let usesBigModel: Bool
        /// 用户显式选了 4B 但文件缺失 → 已回退当前翻译模型（界面橙字 + 日志）
        public let missingBigModelFallback: Bool
        public let sharesTranslationServer: Bool
    }

    /// 纯函数解析（可单测）：不触碰磁盘时由调用方传入 hasBigModel。
    public static func resolve(choice: ProcessReviewModelChoice,
                               translationModel: TranslateTransformerModel,
                               hasBigModel: Bool) -> Resolution {
        switch choice {
        case .sameAsTranslation:
            return Resolution(model: translationModel, usesBigModel: translationModel == .qwen3_4b,
                              missingBigModelFallback: false,
                              sharesTranslationServer: true)
        case .qwen3_4b:
            if hasBigModel {
                return Resolution(model: .qwen3_4b, usesBigModel: true,
                                  missingBigModelFallback: false,
                                  sharesTranslationServer: translationModel == .qwen3_4b)
            }
            return Resolution(model: translationModel, usesBigModel: translationModel == .qwen3_4b,
                              missingBigModelFallback: true,
                              sharesTranslationServer: true)
        case .auto:
            if translationModel == .qwen3_4b {
                return Resolution(model: .qwen3_4b, usesBigModel: true,
                                  missingBigModelFallback: false,
                                  sharesTranslationServer: true)
            }
            if hasBigModel {
                return Resolution(model: .qwen3_4b, usesBigModel: true,
                                  missingBigModelFallback: false,
                                  sharesTranslationServer: false)
            }
            return Resolution(model: translationModel, usesBigModel: false,
                              missingBigModelFallback: false,
                              sharesTranslationServer: true)
        }
    }

    /// 真实文件检查 + 解析（LocalLLMTranslator.reviewModel 使用）。
    public static func current(choice: ProcessReviewModelChoice,
                               translationModel: TranslateTransformerModel) -> Resolution {
        let hasBig = LocalLLMTranslator.hasReviewBigModel
        let r = resolve(choice: choice, translationModel: translationModel, hasBigModel: hasBig)
        if r.missingBigModelFallback {
            // 同一次缺失只告警一次，避免每次翻译都刷日志
            missingWarnLock.lock()
            let key = "\(translationModel.rawValue)"
            let shouldLog = !missingWarned.contains(key)
            if shouldLog { missingWarned.insert(key) }
            missingWarnLock.unlock()
            if shouldLog {
                TranslationEngine.writeLog("procverify: 复核模型 Qwen3.5 4B 模型文件缺失，将退回当前翻译模型（\(translationModel.label)）")
            }
        }
        return r
    }

    private static let missingWarnLock = NSLock()
    private static var missingWarned: Set<String> = []

    /// 探针/测试用：清除缺失告警去重。
    public static func resetMissingWarningForProbe() {
        missingWarnLock.lock(); missingWarned.removeAll(); missingWarnLock.unlock()
    }

    /// 选择变更时的资源处理：离开 4B 复核（改成与当前翻译模型相同）立即停 8089 复核服务。
    public static func didChangeChoice(from old: ProcessReviewModelChoice,
                                       to new: ProcessReviewModelChoice,
                                       translationModel: TranslateTransformerModel? = nil) {
        if new == .sameAsTranslation {
            LocalLLMTranslator.shutdownReviewServer(reason: "复核模型切回与当前翻译模型相同")
            return
        }
        if old == .qwen3_4b && new == .auto && translationModel == .qwen3_0_8b {
            // auto 仍可能用 4B（若文件存在），保持服务由下次复核按需复用；不主动停
        }
    }

    /// 关闭总开关/复核开关/运行模式离开 Transformer 时：释放独立 4B 服务。
    public static func releaseOnDisable(reason: String) {
        LocalLLMTranslator.shutdownReviewServer(reason: reason)
    }

    /// 复核是否使用大模型（决定超时：4B 给足时间；0.8B 共用更快）。
    public static func timeoutSeconds(usesBigModel: Bool, small: TimeInterval = 12, big: TimeInterval = 25) -> TimeInterval {
        usesBigModel ? big : small
    }
}
