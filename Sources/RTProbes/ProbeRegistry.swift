import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTStyle
import RTVerify
import RTPipeline
import RTUI

/// RTCAP_* 探针挂起判定 + 分发表。
///
/// 阶段 1 从 `AppModel.init()` 的原 if 链逐项搬出（纯搬运，零行为变化）：
/// - 键名、默认延迟（`asyncAfter` 秒数）、调用的方法、挂起条件逐项照抄；
/// - 新增/调整探针只改这张表，不再往 `AppModel.init()` 里塞 if。
@MainActor
public enum ProbeRegistry {

    /// 旧探针断言的是「原流程逐字一致」的输出：带这些键启动的实例临时挂起过程验证（不改 enabled、不落盘，动完即弃）。
    /// 特例：RTCAP_PROCPROBE / RTCAP_REVIEWPROBE 不挂起；RTCAP_REVIEWLIVE 只给实机复核冒烟用（AUTOSTART+FEEDWAV+过程验证/复核都开）。
    public static let probeKeys: [String] = ["RTCAP_RATESPROBE", "RTCAP_ANIMPROBE", "RTCAP_DUPPROBE", "RTCAP_QUEUEPROBE", "RTCAP_CUEPROBE", "RTCAP_LLMPROBE",
                                      "RTCAP_SCREENPROBE", "RTCAP_LONGPROBE", "RTCAP_LONGPROBE_BILINGUAL", "RTCAP_FLOODPROBE",
                                      "RTCAP_RACEPROBE", "RTCAP_GAPPROBE", "RTCAP_TTSPROBE", "RTCAP_ECHOTEST", "RTCAP_MOUSEPROBE",
                                      "RTCAP_POSPROBE", "RTCAP_MODELPROBE", "RTCAP_MODEPROBE", "RTCAP_DISPLAYPROBE", "RTCAP_HOLDPROBE",
                                      "RTCAP_BACKLOGPROBE", "RTCAP_ENDPROBE", "RTCAP_LINEPROBE", "RTCAP_LATPROBE", "RTCAP_QPROBE",
                                      "RTCAP_NEARPROBE", "RTCAP_RANGEPROBE", "RTCAP_LOOPPROBE", "RTCAP_REPEATPROBE", "RTCAP_DUPUXPROBE",
                                      "RTCAP_FEEDWAV", "RTCAP_VERIFYPROBE", "RTCAP_AUTOSTART", "RTCAP_SETTINGSWRITE", "RTCAP_SETTINGSDUMP",
                                      "RTCAP_CAPTUREPROBE", "RTCAP_MEETINGPROBE", "RTCAP_PAUSEPROBE", "RTCAP_ECHOPROBE"]

    public struct Entry {
        let key: String
        let delay: Double
        let run: @MainActor (ProbeHost) -> Void
    }

    /// 与改造前 `AppModel.init()` 的 if 链顺序、延迟、调用逐项一致。
    public static let entries: [Entry] = [
        // 自动化验证用：后启动即自动开始,无需手动点按钮。
        Entry(key: "RTCAP_AUTOSTART", delay: 2.0) { $0.start() },
        // 浮层视觉效果验证用：不接音频,直接喂几段长短不一的字幕
        Entry(key: "RTCAP_DEMO", delay: 1.0) { $0.startDemo() },
        // 语音自激验证用：对照三组排除策略,看采集会不会拾取自己的朗读
        Entry(key: "RTCAP_ECHOTEST", delay: 1.0) { $0.runEchoTest() },
        // 朗读链路验证用：走真实的「定稿 → 朗读」路径
        Entry(key: "RTCAP_TTSPROBE", delay: 1.0) { $0.runTTSProbe() },
        // 朗读停顿验收：同一段模拟对白,对照「定稿才念」与「边说边念」
        Entry(key: "RTCAP_GAPPROBE", delay: 1.0) { $0.runGapProbe() },
        // 设置链路验证用：改样式 → 预览/浮层跟着变 → 防抖落盘
        Entry(key: "RTCAP_SETTINGSTEST", delay: 3.0) { $0.runSettingsProbe() },
        // 持久化验收 1：把内存里的当前生效设置打成一行 JSON,用于重启后比对
        Entry(key: "RTCAP_SETTINGSDUMP", delay: 1.5) { $0.dumpEffectiveSettings(reason: "restart") },
        // 持久化验收 2：模拟用户改设置(不打开设置窗口),再回读 style.json
        Entry(key: "RTCAP_SETTINGSWRITE", delay: 1.5) { $0.runSettingsWriteProbe() },
        // 本地模型管理验收：查状态 + 对已装语言点一次「下载」(应是幂等,不重下)
        Entry(key: "RTCAP_MODELPROBE", delay: 1.2) { $0.runModelProbe() },
        // 「手动管理」验收：用一个一定没装的语言走一遍真实构造 + prepare 决策
        Entry(key: "RTCAP_MODELPOLICY", delay: 1.0) { $0.runModelPolicyProbe() },
        // 「显示译文 / 显示原文」四种组合验收
        Entry(key: "RTCAP_DISPLAYPROBE", delay: 1.2) { $0.runDisplayProbe() },
        // 「字幕停留」验收：定稿留屏、到期清屏、旧句上移、计时不误伤新句
        Entry(key: "RTCAP_HOLDPROBE", delay: 1.2) { $0.runHoldProbe() },
        // 浮层过渡（字幕块交叉淡化）验收
        Entry(key: "RTCAP_ANIMPROBE", delay: 2.5) { $0.runAnimProbe() },
        // 「九宫格定位」验收
        Entry(key: "RTCAP_POSPROBE", delay: 1.0) { $0.runPositionProbe() },
        // 「打断循环」探针
        Entry(key: "RTCAP_LOOPPROBE", delay: 1.2) { $0.runLoopProbe() },
        // 「近似重复」探针
        Entry(key: "RTCAP_NEARPROBE", delay: 1.2) { $0.runNearProbe() },
        // 「音频区间判重」探针
        Entry(key: "RTCAP_RANGEPROBE", delay: 1.0) { $0.runRangeProbe() },
        // 「历史快照」探针（31s 后打印 cues 末尾 12 条）
        Entry(key: "RTCAP_CUESDUMP", delay: 31) { model in
            for c in model.cues.suffix(12) {
                model.trace("cuedump: [\(c.source)] => [\(c.target.isEmpty ? "无译文" : c.target)]")
            }
            model.trace("cuedump: done")
        },
        // 「排空速度」探针
        Entry(key: "RTCAP_BACKLOGPROBE", delay: 1.5) { $0.runBacklogProbe() },
        // 「端到端」探针
        Entry(key: "RTCAP_ENDPROBE", delay: 2.0) { $0.runEndToEndProbe() },
        // 「延迟」探针
        Entry(key: "RTCAP_LATPROBE", delay: 2.0) { $0.runLatencyProbe() },
        // 「行组合」探针
        Entry(key: "RTCAP_LINEPROBE", delay: 1.0) { $0.runLineProbe() },
        // 「保序队列」探针
        Entry(key: "RTCAP_QUEUEPROBE", delay: 1.5) { $0.runQueueProbe() },
        // 「记录上限」探针
        Entry(key: "RTCAP_FLOODPROBE", delay: 1.5) { $0.runFloodProbe() },
        // 「快语速抢占」探针
        Entry(key: "RTCAP_RACEPROBE", delay: 1.5) { $0.runRaceProbe() },
        // 「重复定稿」探针
        Entry(key: "RTCAP_DUPPROBE", delay: 1.5) { $0.runDuplicateProbe() },
        // 「连续长句」体验探针
        Entry(key: "RTCAP_LONGPROBE", delay: 1.5) { $0.runLongSentenceProbe() },
        // 队列「等译文超时 → 先走兜底机翻再上屏」验收探针
        Entry(key: "RTCAP_QPROBE", delay: 1.5) { $0.runQProbe() },
        // 「历史与落盘」判重 / 短句合并 / 同步落盘 验收探针
        Entry(key: "RTCAP_CUEPROBE", delay: 1.5) { $0.runCueProbe() },
        // Transformer 客户端并发合并 / 缓存 / 闸门 / 模拟延迟 验收探针
        Entry(key: "RTCAP_LLMPROBE", delay: 1.5) { $0.runLLMProbe() },
        // 旧「验证」页（体验验证 5 步）探针（页面已改为过程验证，探针保留）
        Entry(key: "RTCAP_VERIFYPROBE", delay: 1.5) { $0.runVerifyProbe() },
        // 过程验证探针
        Entry(key: "RTCAP_PROCPROBE", delay: 1.2) { $0.runProcProbe() },
        // Transformer 复核探针
        Entry(key: "RTCAP_REVIEWPROBE", delay: 1.2) { $0.runReviewProbe() },
        // B-4 验证前/后率对照探针
        Entry(key: "RTCAP_RATESPROBE", delay: 1.2) { $0.runRatesProbe() },
        // 「点击穿透命中区」验收探针
        Entry(key: "RTCAP_MOUSEPROBE", delay: 1.5) { $0.runMouseProbe() },
        // 「模型模式」验收探针
        Entry(key: "RTCAP_MODEPROBE", delay: 2.0) { $0.runModeProbe() },
        // 采集来源 / 会议模式 / 暂停 / 抗干扰 / 分开识别（2026-12-28）
        Entry(key: "RTCAP_CAPTUREPROBE", delay: 1.5) { $0.runCaptureProbe() },
        Entry(key: "RTCAP_MEETINGPROBE", delay: 1.5) { $0.runMeetingProbe() },
        Entry(key: "RTCAP_PAUSEPROBE", delay: 1.5) { $0.runPauseProbe() },
        Entry(key: "RTCAP_ECHOPROBE", delay: 1.5) { $0.runEchoProbe() },
    ]

    /// 过程验证挂起判定（与改造前逐字等价：特例键不挂起；命中任一旧探针键 → suspendedForProbe = true）。
    public static func suspendProcessVerificationIfNeeded(_ model: ProbeHost) {
        if !UserDefaults.standard.bool(forKey: "RTCAP_PROCPROBE"),
           !UserDefaults.standard.bool(forKey: "RTCAP_REVIEWPROBE"),
           !UserDefaults.standard.bool(forKey: "RTCAP_REVIEWLIVE"),
           !UserDefaults.standard.bool(forKey: "RTCAP_RATESPROBE") {
            if probeKeys.contains(where: { UserDefaults.standard.bool(forKey: $0) }) {
                model.processVerification.suspendedForProbe = true
            }
        }
    }

    /// `AppModel.init()` 末尾调用：先做过程验证挂起判定，再按表把命中的探针挂到主队列（延迟与改造前一致）。
    public static func install(into model: ProbeHost) {
        suspendProcessVerificationIfNeeded(model)
        for e in entries where UserDefaults.standard.bool(forKey: e.key) {
            DispatchQueue.main.asyncAfter(deadline: .now() + e.delay) { [weak model] in
                guard let model else { return }
                e.run(model)
            }
        }
    }
}