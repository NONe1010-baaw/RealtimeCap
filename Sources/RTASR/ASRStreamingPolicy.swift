import Foundation
import RTCore
import RTModel

// MARK: - 识别流式参数（独立小模块，2026-12-27 从 ModelRouting.swift 拆出）
//
// 为什么单独一个文件：块长调优与运行模式/模型路由是两件事。放在这里可以单独审、单独改，
// 另一个对话改 ModelRouting.swift 时也不会互相覆盖。对外只暴露 ASRTransformerModel.chunkSec。
//
// 2026-12-27 20:2x 实测（机器空闲，35s 中/日 wav，Qwen3-ASR 0.6B 8bit）不同块长：
//   2.0s → 首字 2.22s、max_lag 0.87s、decode 均值 367ms、RTF 0.195、CER 1.89%(中) / 2.92%(日)
//   1.0s → 首字 1.16s、max_lag 0.61s、decode 均值 259ms、RTF 0.272、CER 0.63% / 2.92%
//   0.5s → 首字 0.63s、max_lag 0.52s、decode 均值 214ms、RTF 0.436、CER 0.63% / 2.92%
// 结论：0.6B 用 0.5s —— 准确度不降（CER 持平或更好）、首字提前 1.6s、滞后减半；
//       代价是占空比升到 ~44%（机器被占满时会滞后 → auto_fallback 接管）。
// 注意：块改小后 Qwen3 流式会在句中先猜句号（「下午。」→「下午三点。」），
//       需要 asr_bridge 的 SentenceCutter(confirm_wait=chunkSec)「等一块再确认」配合
//       （见 Resources/asr_sentence_cutter.py）。
// 1.7B 保持 1s（方案 §3.1 的实测推荐）。
extension ASRTransformerModel {
    public var chunkSec: Double {
        switch self {
        case .qwen3_0_6b: return 0.5
        case .qwen3_1_7b: return 1.0
        }
    }
}
